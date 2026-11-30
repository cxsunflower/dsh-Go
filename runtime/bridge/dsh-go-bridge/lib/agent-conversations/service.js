import { createHash, randomUUID } from 'node:crypto';
import { mkdirSync } from 'node:fs';
import { isAbsolute, join, resolve } from 'node:path';
import { BoardError, identifier, invalid, sanitizedText, sessionItems, visibleText } from '../collaboration/engine.js';
import { samePath } from '../collaboration/pty-transcript.js';
import { sqlite } from '../collaboration/store.js';
import { conversationMetadata, metadataSchema } from './metadata.js';
import { vendors } from './vendors.js';

const ownerPrefix = 'dsh-go-agent-owner-';
const pageSize = 50;
export const maxRequestBytes = 256 * 1024;
const hash = value => createHash('sha256').update(JSON.stringify(value)).digest('hex');
const missing = () => new BoardError(404, 'conversation-not-found', 'Conversation not found');
const mismatch = () => new BoardError(409, 'identity-mismatch', 'Conversation identity changed on the host');
const unavailable = () => new BoardError(409, 'resume-unavailable', 'No exact conversation is available to resume');
const catalogUnavailable = () => new BoardError(409, 'agent-unavailable', 'The selected agent surface is unavailable');
const modeUnsupported = () => new BoardError(400, 'permission-mode-unsupported', 'The selected agent does not support this permission mode');
// These adapter errors originate during grant, profile, executable or history
// validation, before dshGoCreateTaskTerminal. A terminal-start-failed is ambiguous.
const beforeSpawn = new Set(['invalid-request', 'agent-unavailable', 'agent-profile-invalid', 'workspace-mismatch',
  'history-unavailable', 'resume-unavailable', 'permission-mode-unsupported']);
const signal = () => new AbortController().signal;
const iso = value => new Date(value).toISOString();
const clean = value => typeof value === 'string' && value ? visibleText(value) : undefined;
const dshId = nativeId => 'dsh:' + nativeId;
const provenance = Symbol('provider identity');
const active = Symbol('active work');
const bound = Symbol('terminal binding');
const taskActive = status => ['pending', 'running', 'starting'].includes(status);
const graphemes = new Intl.Segmenter('und', { granularity: 'grapheme' });
const providerOf = ({ profileId, hostId }) => profileId === undefined ? undefined : { profileId, hostId };
const nativeKey = (agent, cwd, nativeId, provider) => agent + ':' + hash([
  process.platform === 'win32' ? resolve(cwd).toLowerCase() : resolve(cwd), nativeId,
  ...(provider ? [provider.hostId, provider.profileId] : []),
]);

function command(input) {
  if (!input || !['create', 'resume', 'delete', 'update'].includes(input.op) || !identifier(input.requestId)) throw invalid('Expected an operation and request ID');
  const { op, id, agent, cwd, workspaceId, model, surface = 'chat', prompt, permissionMode, restart } = input;
  if (op === 'delete') {
    if (Object.keys(input).some(k => !['op', 'requestId', 'id'].includes(k)) || !identifier(id)) {
      throw invalid('A conversation ID is required');
    }
    return { op, id };
  }
  if (op === 'update') {
    const { title, pinned, archived } = input;
    if (!identifier(id) || Object.keys(input).some(k => !['op', 'requestId', 'id', 'title', 'pinned', 'archived'].includes(k))
      || (pinned !== undefined && typeof pinned !== 'boolean') || (archived !== undefined && typeof archived !== 'boolean')
      || (title === undefined && pinned === undefined && archived === undefined)) throw invalid('Invalid conversation update');
    if (title !== undefined) {
      const text = typeof title === 'string' ? title.trim() : '';
      if (!text || /[\u0000-\u001f\u007f-\u009f\u2028\u2029]/.test(text) || !text.isWellFormed()) {
        throw invalid('A conversation title must contain one line of text');
      }
      if (sanitizedText(text) !== text) throw invalid('Remove credentials from the conversation title');
      let count = 0;
      for (const _ of graphemes.segment(text)) {
        if (++count > 80) throw invalid('A conversation title may contain at most 80 characters');
      }
      return { op, id, title: text, pinned, archived };
    }
    return { op, id, pinned, archived };
  }
  const fields = op === 'create' ? ['agent', 'cwd', 'workspaceId', 'model', 'prompt', 'permissionMode'] : ['id', 'restart'];
  if (Object.keys(input).some(k => !['op', 'requestId', 'surface', ...fields].includes(k))
    || !['chat', 'cli'].includes(surface)) throw invalid('Invalid conversation fields or surface');
  if (op === 'resume') {
    if (!identifier(id) || (restart !== undefined && typeof restart !== 'boolean')) throw invalid('A conversation ID is required');
    return { op, id, surface, ...(restart && { restart: true }) };
  }
  if (!identifier(agent) || (workspaceId !== undefined && !identifier(workspaceId))
    || (cwd !== undefined && !validDirectory(cwd)) || (model !== undefined && !identifier(model))
    || (permissionMode !== undefined && !identifier(permissionMode))) {
    throw invalid('Invalid agent, workspace, model or permission mode');
  }
  if (prompt !== undefined) {
    if (typeof prompt !== 'string' || !prompt.trim()) throw invalid('Prompt must contain text');
    if (prompt.includes('\0')) throw invalid('Prompt cannot contain NUL');
    if (Buffer.byteLength(prompt) > maxRequestBytes) throw new BoardError(413, 'too-large', 'Prompt exceeds 256 KiB');
  }
  return { op, agent, cwd, workspaceId, model, surface, prompt, permissionMode };
}

function validDirectory(cwd) {
  return typeof cwd === 'string' && isAbsolute(cwd) && !/[\x00-\x1f]/.test(cwd);
}

function openStore(profile) {
  const directory = join(profile, 'dsh-go-agent-conversations');
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  const db = new (sqlite().DatabaseSync)(join(directory, 'conversations.sqlite'));
  db.exec(`PRAGMA busy_timeout = 3000;
    CREATE TABLE IF NOT EXISTS requests (key TEXT PRIMARY KEY, signature TEXT NOT NULL, id TEXT NOT NULL, done INTEGER DEFAULT 0);
    CREATE TABLE IF NOT EXISTS bindings (id TEXT PRIMARY KEY, data TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS deleted_conversations (id TEXT PRIMARY KEY);
    CREATE TABLE IF NOT EXISTS vendor_settings (id INTEGER PRIMARY KEY CHECK(id = 1), data TEXT NOT NULL);
    ${metadataSchema}`);
  return db;
}

const object = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const defaults = { defaultAgentId: 'dsh', defaultSurface: 'chat', vendors: {} };
const defaultEnabled = agent => agent.chat === true;
const surfaces = ['chat', 'cli'];
const validSurface = (agent, surface) => surfaces.includes(surface) && agent?.[surface] === true;
const availableAgent = agent => agent?.installed !== false && surfaces.some(surface => validSurface(agent, surface));

function checkSettings(input, agents, previous) {
  if (!object(input) || !object(input.vendors) || !identifier(input.defaultAgentId) || !surfaces.includes(input.defaultSurface)
    || Object.keys(input).some(key => !Object.hasOwn(defaults, key))) throw invalid('Invalid vendor settings');
  const configured = {};
  for (const [id, preference] of Object.entries(input.vendors)) {
    if (!Object.hasOwn(vendors, id) || !object(preference) || typeof preference.enabled !== 'boolean'
      || !identifier(preference.permissionMode) || !surfaces.includes(preference.surface)
      || Object.keys(preference).some(key => !['enabled', 'surface', 'permissionMode'].includes(key))) {
      throw invalid('Invalid vendor preference');
    }
    const vendor = vendors[id];
    const agent = agents.find(row => row.id === id);
    if (!Object.hasOwn(vendor.modes, preference.permissionMode) || (agent && !(agent.permissionModes ?? ['default']).includes(preference.permissionMode))) {
      throw modeUnsupported();
    }
    if (!validSurface({ chat: vendor.chat, cli: true }, preference.surface)) throw catalogUnavailable();
    if (preference.enabled && (!validSurface(agent, preference.surface) || agent.installed === false)
      && !previous.vendors[id]?.enabled) throw catalogUnavailable();
    configured[id] = { enabled: preference.enabled, surface: preference.surface, permissionMode: preference.permissionMode };
  }
  const { defaultAgentId, defaultSurface } = input;
  const selected = agents.find(row => row.id === defaultAgentId);
  if (!availableAgent(selected) || !(configured[defaultAgentId]?.enabled ?? defaultEnabled(selected))) throw catalogUnavailable();
  return { defaultAgentId, defaultSurface, vendors: configured };
}

function dshRow(s) {
  const child = s.origin === 'subagent';
  const p = s.projections?.values;
  const model = p?.modelSelection?.next ?? p?.modelSelection?.lastUsed;
  return { id: dshId(s.sessionId), nativeId: s.sessionId, ownerSessionId: s.sessionId, agent: 'dsh',
    cwd: s.cwd, title: clean(p?.title) ?? s.sessionId, updatedAt: iso(s.updatedAt), status: s.running ? 'running' : 'idle',
    model: clean(model?.model), ...(child && { leadId: s.parentSessionId }), canResume: !child };
}

function historyRow(h) {
  const { agent, nativeId, cwd } = h;
  if (!identifier(nativeId) || !validDirectory(cwd)) return;
  const provider = providerOf(h);
  return { id: nativeKey(agent, cwd, nativeId, provider), [provenance]: provider, agent, nativeId, cwd, title: clean(h.title) ?? agent,
    updatedAt: iso(h.updatedAt), status: h.status ?? 'idle', model: clean(h.model), theme: clean(h.theme),
    lastMessage: clean(h.lastMessage), canResume: h.canResume !== false, [active]: taskActive(h.status) };
}

function compareRows(a, b, archived) {
  if (!archived && a.pinned !== b.pinned) return a.pinned ? -1 : 1;
  if (a.updatedAt !== b.updatedAt) return a.updatedAt > b.updatedAt ? -1 : 1;
  return a.id === b.id ? 0 : a.id < b.id ? -1 : 1;
}

export function createAgentConversations(ctx, adapters, board) {
  let db, metadata;
  let closed = false;
  let tail = Promise.resolve();
  const controller = () => ctx.get('sessionController');
  const supported = () => !closed && !!sqlite() && isAbsolute(ctx.get('profileContext')?.dir ?? '')
    && typeof controller()?.create === 'function' && typeof controller()?.resolveAgent === 'function' && typeof controller()?.list === 'function';
  const store = () => db ??= openStore(ctx.get('profileContext').dir);
  const records = () => metadata ??= conversationMetadata(store());
  const canonical = id => records().canonical(id);
  const readSettings = () => {
    const row = store().prepare('SELECT data FROM vendor_settings WHERE id = 1').get();
    return row ? JSON.parse(row.data) : defaults;
  };
  const bindingFor = id => {
    const row = store().prepare('SELECT data FROM bindings WHERE id = ?').get(id);
    return row && JSON.parse(row.data);
  };
  const canonicalBinding = id => {
    const row = store().prepare(`
      SELECT bindings.data FROM conversation_ids
      JOIN bindings ON bindings.id = conversation_ids.alias
      WHERE conversation_ids.canonical = ?
      ORDER BY bindings.rowid DESC LIMIT 1
    `).get(id);
    return row && JSON.parse(row.data);
  };
  const nativeKeyFor = (row, provider) => row.nativeId && nativeKey(row.agent, row.cwd, row.nativeId, provider);
  // Only host-issued handles and placement go to disk. Titles, prompts, previews,
  // adapter settings and transcripts stay with the engine or native CLI.
  const save = b => {
    records().link(b.id, nativeKeyFor(b, providerOf(b)));
    store().prepare('INSERT OR REPLACE INTO bindings VALUES (?, ?)').run(b.id, JSON.stringify(b));
  };
  const terminalState = (owner, id) => {
    if (!id) return 'closed';
    const terminal = ctx.get('terminalController');
    if (!terminal?.list) return 'unknown';
    const entry = terminal.list(owner).find(t => t.id === id);
    return entry ? entry.state : 'closed';
  };
  const terminalLive = (owner, id) => terminalState(owner, id) === 'running';
  const terminalActive = state => !['exited', 'closed'].includes(state);
  async function dshCatalog() {
    const catalog = await controller().modelCatalog?.();
    const choices = (catalog?.groups ?? []).flatMap(g => g.models.map(m => ({ provider: g.id, model: m.id })));
    const models = [...new Set(choices.map(m => m.model))];
    const agent = { id: 'dsh', models, model: models.includes(catalog?.default?.model) ? catalog.default.model : undefined, chat: true, cli: false };
    return { agent, choices, provider: catalog?.default?.provider };
  }
  async function catalog(preferences = readSettings()) {
    const agents = [(await dshCatalog()).agent, ...await adapters.catalog()];
    return { version: 1, agents: agents.map(agent => ({ ...agent,
      enabled: preferences.vendors[agent.id]?.enabled ?? defaultEnabled(agent) })) };
  }
  async function vendorSettings() {
    const saved = readSettings();
    const { agents } = await catalog(saved);
    const selected = agents.find(agent => agent.id === saved.defaultAgentId);
    const settings = availableAgent(selected) && selected.enabled ? saved : { ...saved, defaultAgentId: defaults.defaultAgentId };
    return { version: 1, settings };
  }
  async function saveVendorSettings(input) {
    const previous = readSettings();
    const { agents } = await catalog(previous);
    const settings = checkSettings(input, agents, previous);
    store().prepare('INSERT OR REPLACE INTO vendor_settings VALUES (1, ?)').run(JSON.stringify(settings));
    return { version: 1, settings };
  }
  function workspace(op) {
    if (op.workspaceId === undefined) return op.cwd ?? process.cwd();
    const ws = ctx.get('workspaceRegistry')?.get(op.workspaceId);
    if (!ws) throw new BoardError(404, 'workspace-not-found', 'Workspace not found');
    if (op.cwd && !samePath(ws.path, op.cwd)) throw new BoardError(409, 'workspace-mismatch', 'Working directory differs from the workspace');
    return ws.path;
  }
  async function resolveSession(id, create) {
    const host = controller();
    const found = await host.resolveAgent(id);
    if (found.error?.code === 'session/not-found' && create) {
      const result = await host.create({ sessionId: id, ...create });
      if (result.sessionId !== id) throw mismatch();
      return resolveSession(id);
    }
    if (found.error?.code === 'session/not-found') throw missing();
    if (found.error) throw new BoardError(409, 'session-unavailable', 'The engine could not open this session');
    if (found.agent?.id !== id || found.agent.dshGoDeleting) throw mismatch();
    return found.agent;
  }
  function verifyBindingOwner(b, lead) {
    if (lead.id !== b.ownerSessionId || lead.dshGoDeleting || !samePath(lead.session.header.cwd, b.cwd)
      || lead.session.header.createdAt !== b.ownerCreatedAt) throw mismatch();
  }
  async function capture(b, lead, needNative = true) {
    if (!lead || !b.launchId) return;
    verifyBindingOwner(b, lead);
    if (b.nativeId || !needNative) return;
    const result = await adapters.identity({ lead, id: b.launchId, agent: b.agent, cwd: b.cwd, ...providerOf(b) });
    const nativeId = typeof result === 'string' ? result : result?.nativeId;
    if (nativeId) {
      if (!identifier(nativeId)) throw mismatch();
      b.nativeId = nativeId;
      save(b);
    }
  }
  function boundRow(b, history) {
    const state = terminalState(b.ownerSessionId, b.terminalId);
    const live = state === 'running';
    return { ...history, id: b.id, agent: b.agent, cwd: b.cwd, nativeId: b.nativeId, ownerSessionId: b.ownerSessionId,
      terminalId: live ? b.terminalId : undefined, model: b.model ?? history?.model, theme: b.theme ?? history?.theme, title: history?.title ?? b.agent,
      leadId: b.leadId ?? history?.leadId, taskId: b.taskId ?? history?.taskId, [provenance]: providerOf(b),
      status: terminalActive(state) ? 'running' : 'idle', updatedAt: history && history.updatedAt > b.updatedAt ? history.updatedAt : b.updatedAt,
      canResume: live || !!b.nativeId, [active]: terminalActive(state), [bound]: b };
  }
  function present(row) {
    const id = row.agent === 'dsh' ? row.id : canonical(row.id);
    const saved = row.agent === 'dsh' ? {} : records().read(id);
    // A separately discovered history row can be archived before its exact
    // relationship to a live terminal is known. Keep that work visible.
    const archived = saved.archived === 1 && !row[active];
    return { ...row, id, title: saved.title ?? row.title, customTitle: saved.title, pinned: saved.pinned === 1,
      archived, canResume: row.canResume && (saved.archived !== 1 || !!row.terminalId) };
  }
  async function discover({ agent, cwd, taskOnly, includeArchivedLeads, deletion }, wanted) {
    const rows = new Map();
    const archivedSessions = new Set(ctx.get('workspaceRegistry')?.archivedSessionIds);
    const deleted = new Set(store().prepare('SELECT id FROM deleted_conversations').all().map(r => r.id));
    const histories = new Map(), bindings = [], tasks = [];
    if (!taskOnly && (!agent || agent === 'dsh')) {
      const { items } = await controller().list({}, signal());
      for (const s of items) {
        if (s.sessionId.startsWith(ownerPrefix) || archivedSessions.has(s.sessionId) || deleted.has(dshId(s.sessionId))
          || !s.cwd || (cwd && !samePath(cwd, s.cwd))) continue;
        const row = dshRow(s);
        rows.set(row.id, row);
      }
    }
    if (!taskOnly && agent !== 'dsh') {
      for (const h of await adapters.history({ agent, cwd })) {
        if ((agent && agent !== h.agent) || (cwd && !samePath(cwd, h.cwd))) continue;
        const row = historyRow(h);
        if (row && !deleted.has(row.id)) histories.set(row.id, row);
      }
      let coldOwners;
      for (const { data } of store().prepare('SELECT data FROM bindings').all()) {
        const b = JSON.parse(data);
        if (deleted.has(b.id) || (agent && agent !== b.agent) || (cwd && !samePath(cwd, b.cwd))) continue;
        let owner = ctx.get('agents')?.get(b.ownerSessionId);
        if (!owner && b.ownerCreatedAt !== undefined) {
          // The identity adapter consumes only the verified owner ID and header.
          // Listing a workspace must not activate every cold terminal owner.
          coldOwners ??= new Map((await ctx.get('sessionQuery').listSessions()).map(({ header }) => [header.id, header]));
          const header = coldOwners.get(b.ownerSessionId);
          if (!header) continue;
          owner = { id: header.id, session: { header } };
        }
        if (owner && b.ownerCreatedAt !== undefined && owner.session.header.createdAt !== b.ownerCreatedAt) continue;
        await capture(b, owner);
        const key = nativeKeyFor(b, providerOf(b));
        if (key && deleted.has(key)) continue;
        records().link(b.id, key);
        bindings.push({ b, key });
      }
    }
    if (board?.supported()) {
      for (const { task, workspace: root, leadId, updatedAt } of await board.conversations()) {
        if (agent && task.agent !== agent) continue;
        const provider = providerOf(task);
        if (cwd && !samePath(root, cwd) && !samePath(task.cwd, cwd)) continue;
        const key = task.sessionId && (task.agent === 'dsh' ? dshId(task.sessionId) : nativeKey(task.agent, task.cwd, task.sessionId, provider));
        const id = task.agent === 'dsh' && key ? key : 'task:' + task.id;
        if (deleted.has(id) || (key && deleted.has(key))) {
          histories.delete(key);
          rows.delete(key);
          continue;
        }
        // An explicit external archive or restore takes precedence over the
        // Lead's archive state. Native sessions still follow the registry.
        if (archivedSessions.has(leadId) && (task.agent === 'dsh' || (!includeArchivedLeads
          && records().read(canonical(id)).archived === undefined
          && (!key || records().read(canonical(key)).archived === undefined)))) continue;
        if (task.agent !== 'dsh') records().link(id, key);
        tasks.push({ task, leadId, root, updatedAt, id, key, provider });
      }
    }
    function add(row) {
      const id = row.agent === 'dsh' ? row.id : canonical(row.id);
      if (deleted.has(id)) return;
      const prior = rows.get(id);
      const keepPrior = (prior?.terminalId && !row.terminalId) || (prior?.[active] && !row[active]);
      const primary = keepPrior ? prior : row;
      const other = keepPrior ? row : prior;
      rows.set(id, { ...primary, id, leadId: primary.leadId ?? other?.leadId,
        taskId: primary.taskId ?? other?.taskId,
        updatedAt: other && other.updatedAt > primary.updatedAt ? other.updatedAt : primary.updatedAt,
        [active]: primary[active] || other?.[active] });
    }
    for (const row of histories.values()) add(row);
    for (const { task, leadId, root, updatedAt, id, key, provider } of tasks) {
      const state = terminalState(leadId, task.terminalId);
      const live = state === 'running';
      const native = histories.get(key) ?? (task.agent === 'dsh' ? rows.get(key) : undefined);
      add({ ...native, id, agent: task.agent, title: clean(task.title), cwd: task.cwd ?? root, status: task.status,
        updatedAt: iso(updatedAt), nativeId: task.sessionId, ownerSessionId: task.agent === 'dsh' ? task.sessionId : leadId,
        leadId, taskId: task.id, [provenance]: provider, terminalId: live ? task.terminalId : undefined,
        lastMessage: clean(task.result) ?? native?.lastMessage,
        canResume: live || (task.agent !== 'dsh' && native?.canResume === true),
        [active]: taskActive(task.status) || terminalActive(state) });
    }
    for (const { b, key } of bindings) add(boundRow(b, histories.get(key) ?? rows.get(canonical(b.id))));
    // A task handle is usable only while its verified task or standalone
    // binding can still be found. Do not revive a task of a replaced Lead.
    for (const [id, row] of rows) {
      if (id.startsWith('task:') && !row.taskId) rows.delete(id);
    }
    if (!wanted) return [...rows.values()];
    const row = rows.get(canonical(wanted));
    if (!row || (wanted.startsWith('task:') && !row.taskId)) throw missing();
    return deletion ? { row, tasks: tasks.filter(task => canonical(task.id) === row.id) } : row;
  }
  async function lookup(id, { sources = false, transcript = false, includeArchivedLeads = false, deletion = false } = {}) {
    if (!identifier(id)) throw invalid('A conversation ID is required');
    const resolved = canonical(id);
    const deleted = store().prepare('SELECT 1 FROM deleted_conversations WHERE id IN (?, ?)').get(id, resolved);
    if (deleted) throw missing();
    const binding = !sources && !deletion && (bindingFor(resolved) ?? canonicalBinding(resolved));
    if (binding) {
      // The transcript poll only needs one owner and one native store, even
      // immediately after restart when the delayed identity was not captured yet.
      if (binding.ownerCreatedAt !== undefined) {
        const lead = ctx.get('agents')?.get(binding.ownerSessionId) ?? await resolveSession(binding.ownerSessionId);
        await capture(binding, lead);
      }
      return { ...boundRow(binding), id: canonical(binding.id) };
    }
    const prefix = id.split(':', 1)[0];
    return discover({
      agent: prefix === 'task' ? undefined : prefix,
      taskOnly: transcript && prefix === 'task',
      includeArchivedLeads,
      deletion,
    }, id);
  }
  async function list({ scope = 'workspace', cwd, agent, query, cursor, archived = false } = {}) {
    if (!['workspace', 'all'].includes(scope) || (cwd !== undefined && !validDirectory(cwd))) throw invalid('Invalid workspace scope');
    if (![true, false, 'true', 'false'].includes(archived)) throw invalid('Invalid archived filter');
    archived = archived === true || archived === 'true';
    cwd = scope === 'workspace' ? cwd ?? process.cwd() : undefined;
    const filter = hash(archived ? [cwd, agent, query, archived] : [cwd, agent, query]);
    let boundary;
    if (cursor !== undefined) {
      let decoded;
      try { decoded = JSON.parse(Buffer.from(cursor, 'base64url')); } catch { throw invalid('Invalid history cursor'); }
      if (!Array.isArray(decoded) || decoded[0] !== filter || typeof decoded[1] !== 'string' || !identifier(decoded[2])
        || (decoded.length !== 3 && (decoded.length !== 4 || typeof decoded[3] !== 'boolean'))) throw invalid('Invalid history cursor');
      boundary = { updatedAt: decoded[1], id: decoded[2], pinned: decoded[3] ?? false };
    }
    const needle = query?.toLowerCase();
    const matches = (await discover({ cwd, agent, includeArchivedLeads: archived })).map(present)
      .filter(row => row.archived === archived && (!needle || [row.title, row.lastMessage, row.agent, row.cwd]
        .some(v => v?.toLowerCase().includes(needle))) && (!boundary || compareRows(row, boundary, archived) > 0));
    matches.sort((a, b) => compareRows(a, b, archived));
    const conversations = matches.slice(0, pageSize);
    records().remember(...conversations.filter(row => row.agent !== 'dsh').map(row => row.id));
    const last = conversations.at(-1);
    const nextCursor = matches.length > pageSize ? Buffer.from(JSON.stringify([filter, last.updatedAt, last.id, last.pinned])).toString('base64url') : null;
    return { version: 1, conversations, nextCursor, ...(archived && { archived }) };
  }
  async function transcript(id) {
    const row = await lookup(id, { transcript: true });
    let items;
    if (row.taskId && !row[bound]) return board.transcript(row.leadId, row.taskId);
    if (row.agent === 'dsh') {
      const view = await ctx.get('sessionQuery').observeSession(row.nativeId, { projectionMode: 'none' });
      try {
        if (view.header.id !== row.nativeId || (row.leadId && view.header.parentSession !== row.leadId)) throw mismatch();
        items = sessionItems(view);
      } finally { view[Symbol.dispose](); }
    } else {
      if (vendors[row.agent]?.chat === false) {
        throw new BoardError(409, 'transcript-unavailable', 'Native chat is unavailable for this CLI');
      }
      items = row.nativeId ? await adapters.transcript({ agent: row.agent, nativeId: row.nativeId, cwd: row.cwd, ...row[provenance] }) : [];
    }
    return { version: 1, items };
  }
  async function stopForDeletion(ownerId, terminalId, binding) {
    if (!terminalActive(terminalState(ownerId, terminalId))) return;
    const refusal = () => new BoardError(409, 'conversation-active', 'A conversation terminal could not be stopped');
    try {
      const owner = await resolveSession(ownerId);
      if (binding) verifyBindingOwner(binding, owner);
      await ctx.get('terminalController')?.close?.(owner, terminalId);
    } catch {
      throw refusal();
    }
    if (terminalActive(terminalState(ownerId, terminalId))) throw refusal();
  }
  async function mutate(input) {
    const op = command(input);
    const key = hash(input.requestId);
    const signature = hash(op);
    const db = store();
    const findReceipt = () => {
      const receipt = db.prepare('SELECT * FROM requests WHERE key = ?').get(key);
      if (receipt && receipt.signature !== signature) throw new BoardError(409, 'request-conflict', 'Request ID already identifies another operation');
      return receipt;
    };
    const receipt = findReceipt();
    const id = receipt?.id ?? op.id ?? op.agent + ':' + randomUUID();
    if (op.op === 'update') {
      const nativeSession = () => invalid('Use the native session API for DSH conversations');
      if (id.startsWith('dsh:')) throw nativeSession();
      const row = await lookup(id, { sources: true, includeArchivedLeads: true });
      if (row.agent === 'dsh') throw nativeSession();
      if (!receipt?.done) {
        if (op.archived && row[active]) throw new BoardError(409, 'conversation-active', 'Stop active work before archiving this conversation');
        records().remember(row.id);
        records().transaction(() => {
          if (findReceipt()) return;
          const target = canonical(row.id);
          const { lastInsertRowid } = db.prepare('INSERT INTO requests (key, signature, id, done) VALUES (?, ?, ?, 1)')
            .run(key, signature, target);
          records().write(target, op, lastInsertRowid);
        });
      }
      return { version: 1, conversation: present(row) };
    }
    if (op.op === 'delete') {
      if (receipt?.done) return { version: 1, deleted: true, id };
      let target;
      try {
        target = await lookup(id, { deletion: true, includeArchivedLeads: true });
      } catch (error) {
        if (!(error instanceof BoardError && error.code === 'conversation-not-found')) throw error;
        const binding = bindingFor(id) ?? canonicalBinding(canonical(id));
        if (!binding && !receipt) throw error;
        target = { row: binding && boundRow(binding), tasks: [] };
      }
      const { row, tasks } = target;
      const canonicalId = canonical(row?.id ?? id);
      const nKey = row?.agent === 'dsh' && row.nativeId ? dshId(row.nativeId) : row && nativeKeyFor(row, row[provenance]);
      const bindings = db.prepare('SELECT data FROM bindings').all().map(({ data }) => JSON.parse(data))
        .filter(b => canonical(b.id) === canonicalId || (row?.agent !== 'dsh' && nKey && nativeKeyFor(b, providerOf(b)) === nKey));
      if (!receipt) db.prepare('INSERT INTO requests (key, signature, id) VALUES (?, ?, ?)').run(key, signature, id);
      // Keep bindings, history and the pending receipt available on failure.
      // A retry skips terminals that were already stopped by the first attempt.
      for (const b of bindings) await stopForDeletion(b.ownerSessionId, b.terminalId, b);
      for (const { task, leadId } of tasks) await stopForDeletion(leadId, task.terminalId);
      if (nKey && row.agent !== 'dsh') {
        await adapters.deleteHistory?.({ agent: row.agent, nativeId: row.nativeId, cwd: row.cwd, ...row[provenance] });
      }
      for (const { task, leadId } of tasks) await board.deleteTask?.(leadId, task.id);
      records().transaction(() => {
        const markDeleted = db.prepare('INSERT OR IGNORE INTO deleted_conversations VALUES (?)');
        for (const removed of new Set([id, canonicalId, nKey, ...bindings.map(b => b.id)])) {
          if (removed) markDeleted.run(removed);
        }
        const removeBinding = db.prepare('DELETE FROM bindings WHERE id = ?');
        for (const b of bindings) removeBinding.run(b.id);
        records().clear(canonicalId);
        db.prepare('UPDATE requests SET done = 1 WHERE key = ?').run(key);
      });
      return { version: 1, deleted: true, id };
    }
    const resume = op.op === 'resume';
    let row = resume || receipt?.done ? await lookup(id, { sources: resume }) : undefined;
    const response = row => {
      const conversation = present(row);
      if (conversation.agent !== 'dsh') records().remember(conversation.id);
      // A legacy resume caller expects the ID it supplied, even for an alias.
      return { version: 1, conversation: op.op === 'resume' ? { ...conversation, id } : conversation };
    };
    if ((resume || (receipt && !receipt.done)) && records().read(canonical(row?.id ?? id)).archived === 1) {
      // A late identity match can leave an archived record with a live PTY.
      // Return that attachment directly so a concurrent exit cannot start a new one.
      if (!resume || op.restart || !terminalLive(row.ownerSessionId, row.terminalId)) {
        throw new BoardError(409, 'conversation-archived', 'Restore this conversation before resuming');
      }
      if (!receipt) db.prepare('INSERT INTO requests (key, signature, id, done) VALUES (?, ?, ?, 1)').run(key, signature, id);
      else if (!receipt.done) db.prepare('UPDATE requests SET done = 1 WHERE key = ?').run(key);
      return response(row);
    }
    if (receipt?.done) return response(row);
    const finish = row => {
      db.prepare('DELETE FROM deleted_conversations WHERE id = ?').run(id);
      if (row.id) db.prepare('DELETE FROM deleted_conversations WHERE id = ?').run(row.id);
      if (row.nativeId && row.cwd) {
        const nKey = row.agent === 'dsh' ? dshId(row.nativeId) : nativeKey(row.agent, row.cwd, row.nativeId, row[provenance]);
        db.prepare('DELETE FROM deleted_conversations WHERE id = ?').run(nKey);
      }
      db.prepare('UPDATE requests SET done = 1 WHERE key = ?').run(key);
      return response(row);
    };
    const prior = receipt && (row?.[bound] ?? bindingFor(id));
    if (prior?.launchId && (prior.launchRequest === key || op.op === 'create')) {
      // Reconcile an interrupted allocation before probing installed programs.
      // A live PTY remains attachable even if the executable has since been removed.
      const live = terminalLive(prior.ownerSessionId, prior.terminalId);
      await capture(prior, await resolveSession(prior.ownerSessionId), !live);
      if (!live && !prior.nativeId && !op.restart) throw unavailable();
      return finish(boundRow(prior));
    }
    const agent = row?.agent ?? op.agent;
    const cwd = row?.cwd ?? workspace(op);
    const dsh = agent === 'dsh' ? await dshCatalog() : undefined;
    const preference = dsh ? undefined : readSettings().vendors[agent];
    const available = dsh?.agent ?? (await adapters.catalog()).find(a => a.id === agent);
    if (!validSurface(available, op.surface) || available.installed === false
      || (op.op === 'create' && !(preference?.enabled ?? defaultEnabled(available)))) throw catalogUnavailable();
    if (op.model && !available.models.includes(op.model)) throw invalid('Unknown model for this agent');
    const mode = op.op === 'create' ? op.permissionMode ?? preference?.permissionMode
      : row?.[bound]?.permissionMode;
    if (mode !== undefined && !available.permissionModes?.includes(mode)) throw modeUnsupported();
    const provider = await adapters.profileIdentity?.(agent);
    if (row?.[provenance] && !row.terminalId && (row[provenance].profileId !== provider?.profileId
      || row[provenance].hostId !== provider?.hostId)) throw unavailable();
    if (!receipt) db.prepare('INSERT INTO requests (key, signature, id) VALUES (?, ?, ?)').run(key, signature, id);
    if (((row?.taskId && row.terminalId) && !op.restart) || (row?.agent === 'dsh' && row.leadId)) {
      if (!row.canResume) throw unavailable();
    } else if (agent === 'dsh') {
      const nativeId = id.slice(4);
      const placement = op.workspaceId ? { workspaceId: op.workspaceId } : { cwd };
      const lead = await resolveSession(nativeId, op.op === 'create' && placement);
      if (!samePath(cwd, lead.session.header.cwd)) throw mismatch();
      if (op.workspaceId) {
        const ws = ctx.get('workspaceRegistry').get(op.workspaceId);
        if (!ws.sessionIds.includes(nativeId)) await ws.attachSession(nativeId);
      }
      if (op.model) {
        const models = dsh.choices.filter(m => m.model === op.model);
        const selection = models.find(m => m.provider === dsh.provider) ?? models[0];
        await controller().selectModel({ sessionId: nativeId, ...selection });
      }
      if (op.prompt) await controller().prompt({ sessionId: nativeId, requestId: key, content: [{ type: 'text', text: op.prompt }] }, signal());
      row = await lookup(id);
    } else {
      if (op.restart && row?.taskId && row.terminalId && !row[bound]) {
        const taskOwnerId = row.ownerSessionId ?? row.leadId;
        if (taskOwnerId && terminalLive(taskOwnerId, row.terminalId)) {
          const taskLead = ctx.get('agents')?.get(taskOwnerId) ?? await resolveSession(taskOwnerId).catch(() => null);
          if (taskLead) await ctx.get('terminalController')?.close?.(taskLead, row.terminalId).catch(() => {});
        }
      }
      let b = row?.[bound] ?? bindingFor(id);
      if (!b) {
        if (row && !row.canResume) throw unavailable();
        b = { id: row?.id ?? id, cwd, agent, model: op.model ?? row?.model ?? available.model, theme: available.theme,
          permissionMode: mode ?? (available.permissionModes?.includes('default') ? 'default' : undefined),
          ownerSessionId: ownerPrefix + randomUUID(),
          leadId: row?.leadId, taskId: row?.taskId, ...provider,
          nativeId: row?.nativeId, updatedAt: iso(Date.now()) };
        save(b);
      }
      const lead = await resolveSession(b.ownerSessionId, b.ownerCreatedAt === undefined && { cwd });
      if (!samePath(cwd, lead.session.header.cwd) || (b.ownerCreatedAt !== undefined && b.ownerCreatedAt !== lead.session.header.createdAt)) throw mismatch();
      await capture(b, lead);
      let state = terminalState(b.ownerSessionId, b.terminalId);
      if (op.restart && terminalActive(state)) {
        await ctx.get('terminalController')?.close?.(lead, b.terminalId);
        await capture(b, lead, false);
        state = terminalState(b.ownerSessionId, b.terminalId);
      }
      if (terminalActive(state) && (state !== 'running' || op.restart)) {
        throw new BoardError(409, 'conversation-active', 'The previous terminal has not stopped');
      }
      if (state !== 'running') {
        // A lost first-launch reply cannot justify starting a second, unrelated native conversation.
        if (!b.nativeId && !op.restart && (b.launchId || op.op === 'resume')) throw unavailable();
        b.ownerCreatedAt = lead.session.header.createdAt;
        b.launchRequest = key;
        b.launchId = randomUUID();
        const launch = { lead, id: b.launchId, agent, cwd, model: b.model, nativeId: b.nativeId, prompt: op.prompt,
          permissionMode: mode, ...(op.restart && { restart: true }), ...providerOf(b) };
        b.terminalId = adapters.terminalId?.(launch);
        save(b);
        let started;
        try { started = await adapters.start(launch); } catch (error) {
          if (error instanceof BoardError && beforeSpawn.has(error.code)) {
            delete b.launchRequest;
            delete b.launchId;
            delete b.terminalId;
            save(b);
          }
          throw error;
        }
        if (!identifier(started?.terminalId) || (b.terminalId && started.terminalId !== b.terminalId)
          || (!op.restart && b.nativeId && started.nativeId && b.nativeId !== started.nativeId)) throw mismatch();
        b.terminalId = started.terminalId;
        if (op.restart) b.nativeId = started.nativeId;
        else b.nativeId ??= started.nativeId;
        b.updatedAt = iso(Date.now());
        save(b);
      }
      row = boundRow(b, row);
    }
    return finish(row);
  }
  // Capture of a delayed native identity also writes a binding, so discovery and
  // mutations use the same ordering within this host.
  function run(fn) {
    if (!supported()) throw new BoardError(503, 'host-unavailable', 'Agent conversations unavailable');
    const result = tail.then(fn);
    tail = result.catch(() => {});
    return result;
  }
  return { supported, catalog: () => run(() => catalog()), list: q => run(() => list(q)),
    vendorSettings: () => run(vendorSettings), saveVendorSettings: input => run(() => saveVendorSettings(input)),
    vendorEnabled: id => !supported() || readSettings().vendors[id]?.enabled !== false,
    mutate: input => run(() => mutate(input)), transcript: id => run(() => transcript(id)),
    async dispose() { closed = true; await tail; db?.close(); } };
}
