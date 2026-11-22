import { createHash, randomUUID } from 'node:crypto';
import { mkdirSync } from 'node:fs';
import { isAbsolute, join, resolve } from 'node:path';
import { BoardError, identifier, invalid, sessionItems, visibleText } from '../collaboration/engine.js';
import { samePath } from '../collaboration/pty-transcript.js';
import { sqlite } from '../collaboration/store.js';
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
const providerOf = ({ profileId, hostId }) => profileId === undefined ? undefined : { profileId, hostId };
const nativeKey = (agent, cwd, nativeId, provider) => agent + ':' + hash([
  process.platform === 'win32' ? resolve(cwd).toLowerCase() : resolve(cwd), nativeId,
  ...(provider ? [provider.hostId, provider.profileId] : []),
]);

function command(input) {
  if (!input || !['create', 'resume'].includes(input.op) || !identifier(input.requestId)) throw invalid('Expected an operation and request ID');
  const { op, id, agent, cwd, workspaceId, model, surface = 'chat', prompt, permissionMode } = input;
  const fields = op === 'create' ? ['agent', 'cwd', 'workspaceId', 'model', 'prompt', 'permissionMode'] : ['id'];
  if (Object.keys(input).some(k => !['op', 'requestId', 'surface', ...fields].includes(k))
    || !['chat', 'cli'].includes(surface)) throw invalid('Invalid conversation fields or surface');
  if (op === 'resume') {
    if (!identifier(id)) throw invalid('A conversation ID is required');
    return { op, id, surface };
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
    CREATE TABLE IF NOT EXISTS vendor_settings (id INTEGER PRIMARY KEY CHECK(id = 1), data TEXT NOT NULL);`);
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
    lastMessage: clean(h.lastMessage), canResume: h.canResume !== false };
}

function after(row, at, id) {
  return row.updatedAt < at || (row.updatedAt === at && row.id > id);
}

export function createAgentConversations(ctx, adapters, board) {
  let db;
  let closed = false;
  let tail = Promise.resolve();
  const controller = () => ctx.get('sessionController');
  const supported = () => !closed && !!sqlite() && isAbsolute(ctx.get('profileContext')?.dir ?? '')
    && typeof controller()?.create === 'function' && typeof controller()?.resolveAgent === 'function' && typeof controller()?.list === 'function';
  const store = () => db ??= openStore(ctx.get('profileContext').dir);
  const readSettings = () => {
    const row = store().prepare('SELECT data FROM vendor_settings WHERE id = 1').get();
    return row ? JSON.parse(row.data) : defaults;
  };
  const bindingFor = id => {
    const row = store().prepare('SELECT data FROM bindings WHERE id = ?').get(id);
    return row && JSON.parse(row.data);
  };
  // Only host-issued handles and placement go to disk. Titles, prompts, previews,
  // adapter settings and transcripts stay with the engine or native CLI.
  const save = b => store().prepare('INSERT OR REPLACE INTO bindings VALUES (?, ?)').run(b.id, JSON.stringify(b));
  const terminalLive = (owner, id) => !!id && !!ctx.get('terminalController')?.list(owner)
    .some(t => t.id === id && t.state === 'running');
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
  async function capture(b, lead, needNative = true) {
    if (!lead || !b.launchId) return;
    if (lead.id !== b.ownerSessionId || lead.dshGoDeleting || !samePath(lead.session.header.cwd, b.cwd)
      || lead.session.header.createdAt !== b.ownerCreatedAt) throw mismatch();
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
    const live = terminalLive(b.ownerSessionId, b.terminalId);
    return { ...history, id: b.id, agent: b.agent, cwd: b.cwd, nativeId: b.nativeId, ownerSessionId: b.ownerSessionId,
      terminalId: live ? b.terminalId : undefined, model: b.model ?? history?.model, theme: b.theme ?? history?.theme, title: history?.title ?? b.agent,
      leadId: b.leadId ?? history?.leadId, taskId: b.taskId ?? history?.taskId, [provenance]: providerOf(b),
      status: live ? 'running' : 'idle', updatedAt: history && history.updatedAt > b.updatedAt ? history.updatedAt : b.updatedAt,
      canResume: live || !!b.nativeId };
  }
  async function discover({ agent, cwd }, wanted) {
    const rows = new Map();
    let canonical = wanted;
    const taskOnly = wanted?.startsWith('task:');
    const archived = new Set(ctx.get('workspaceRegistry')?.archivedSessionIds);
    if (!taskOnly && (!agent || agent === 'dsh')) {
      const { items } = await controller().list({}, signal());
      for (const s of items) {
        if (s.sessionId.startsWith(ownerPrefix) || archived.has(s.sessionId) || !s.cwd || (cwd && !samePath(cwd, s.cwd))) continue;
        const row = dshRow(s);
        rows.set(row.id, row);
      }
    }
    if (!taskOnly && agent !== 'dsh') {
      for (const h of await adapters.history({ agent, cwd })) {
        if ((agent && agent !== h.agent) || (cwd && !samePath(cwd, h.cwd))) continue;
        const row = historyRow(h);
        if (row) rows.set(row.id, row);
      }
      let coldOwners;
      for (const { data } of store().prepare('SELECT data FROM bindings').all()) {
        const b = JSON.parse(data);
        if ((agent && agent !== b.agent) || (cwd && !samePath(cwd, b.cwd))) continue;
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
        const key = b.nativeId && nativeKey(b.agent, b.cwd, b.nativeId, providerOf(b));
        if (key === wanted) canonical = b.id;
        const row = boundRow(b, rows.get(key));
        rows.delete(key);
        rows.set(row.id, row);
      }
    }
    if (board?.supported()) {
      for (const { task, workspace: root, leadId, updatedAt } of await board.conversations()) {
        if ((agent && task.agent !== agent) || archived.has(leadId)) continue;
        const provider = providerOf(task);
        const key = task.sessionId && (task.agent === 'dsh' ? dshId(task.sessionId) : nativeKey(task.agent, task.cwd, task.sessionId, provider));
        if (cwd && !samePath(root, cwd) && !samePath(task.cwd, cwd)) continue;
        const id = task.agent === 'dsh' && key ? key : 'task:' + task.id;
        if (key === wanted) canonical = id;
        if (rows.has(id) && id !== key) {
          rows.delete(key);
          continue;
        }
        const live = terminalLive(leadId, task.terminalId);
        let native = rows.get(key);
        if (!native && taskOnly && id === wanted && !live && key && task.agent !== 'dsh') {
          const matches = (await adapters.history({ agent: task.agent, cwd: task.cwd, nativeId: task.sessionId }))
            .map(historyRow).filter(row => row?.id === key);
          if (matches.length === 1) native = matches[0];
        }
        rows.delete(key);
        rows.set(id, { ...native, id, agent: task.agent, title: clean(task.title), cwd: task.cwd, status: task.status,
          updatedAt: iso(Math.max(updatedAt, native ? Date.parse(native.updatedAt) : 0)), nativeId: task.sessionId, ownerSessionId: task.agent === 'dsh' ? task.sessionId : leadId,
          leadId, taskId: task.id, [provenance]: provider, terminalId: live ? task.terminalId : undefined, lastMessage: clean(task.result),
          canResume: live || (task.agent !== 'dsh' && native?.canResume === true) });
      }
    }
    if (!wanted) return [...rows.values()];
    const row = rows.get(canonical);
    if (!row) throw missing();
    return row;
  }
  async function lookup(id) {
    if (!identifier(id)) throw invalid('A conversation ID is required');
    const binding = bindingFor(id);
    if (binding) {
      // The transcript poll only needs one owner and one native store, even
      // immediately after restart when the delayed identity was not captured yet.
      if (binding.ownerCreatedAt !== undefined) {
        const lead = ctx.get('agents')?.get(binding.ownerSessionId) ?? await resolveSession(binding.ownerSessionId);
        await capture(binding, lead);
      }
      return boundRow(binding);
    }
    const prefix = id.split(':', 1)[0];
    return discover({ agent: prefix === 'task' ? undefined : prefix }, id);
  }
  async function list({ scope = 'workspace', cwd, agent, query, cursor } = {}) {
    if (!['workspace', 'all'].includes(scope) || (cwd !== undefined && !validDirectory(cwd))) throw invalid('Invalid workspace scope');
    cwd = scope === 'workspace' ? cwd ?? process.cwd() : undefined;
    const filter = hash([cwd, agent, query]);
    let boundary;
    if (cursor !== undefined) {
      try { boundary = JSON.parse(Buffer.from(cursor, 'base64url')); } catch { throw invalid('Invalid history cursor'); }
      if (!Array.isArray(boundary) || boundary[0] !== filter || typeof boundary[1] !== 'string' || !identifier(boundary[2])) throw invalid('Invalid history cursor');
    }
    const needle = query?.toLowerCase();
    const matches = (await discover({ cwd, agent })).filter(row => (!needle || [row.title, row.lastMessage, row.agent, row.cwd]
      .some(v => v?.toLowerCase().includes(needle))) && (!boundary || after(row, boundary[1], boundary[2])));
    matches.sort((a, b) => after(a, b.updatedAt, b.id) ? 1 : -1);
    const conversations = matches.slice(0, pageSize);
    const last = conversations.at(-1);
    const nextCursor = matches.length > pageSize ? Buffer.from(JSON.stringify([filter, last.updatedAt, last.id])).toString('base64url') : null;
    return { version: 1, conversations, nextCursor };
  }
  async function transcript(id) {
    const row = await lookup(id);
    let items;
    if (row.taskId && !bindingFor(row.id)) return board.transcript(row.leadId, row.taskId);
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
  async function mutate(input) {
    const op = command(input);
    const key = hash(input.requestId);
    const signature = hash(op);
    const db = store();
    const receipt = db.prepare('SELECT * FROM requests WHERE key = ?').get(key);
    if (receipt && receipt.signature !== signature) throw new BoardError(409, 'request-conflict', 'Request ID already identifies another operation');
    const id = receipt?.id ?? op.id ?? op.agent + ':' + randomUUID();
    if (receipt?.done) return { version: 1, conversation: { ...await lookup(id), id } };
    const finish = row => {
      db.prepare('UPDATE requests SET done = 1 WHERE key = ?').run(key);
      return { version: 1, conversation: { ...row, id } };
    };
    let row = op.op === 'resume' ? await lookup(id) : undefined;
    const prior = receipt && bindingFor(row?.id ?? id);
    if (prior?.launchId && (prior.launchRequest === key || op.op === 'create')) {
      // Reconcile an interrupted allocation before probing installed programs.
      // A live PTY remains attachable even if the executable has since been removed.
      const live = terminalLive(prior.ownerSessionId, prior.terminalId);
      await capture(prior, await resolveSession(prior.ownerSessionId), !live);
      if (!live && !prior.nativeId) throw unavailable();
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
      : bindingFor(row?.id ?? id)?.permissionMode;
    if (mode !== undefined && !available.permissionModes?.includes(mode)) throw modeUnsupported();
    const provider = await adapters.profileIdentity?.(agent);
    if (row?.[provenance] && !row.terminalId && (row[provenance].profileId !== provider?.profileId
      || row[provenance].hostId !== provider?.hostId)) throw unavailable();
    if (!receipt) db.prepare('INSERT INTO requests (key, signature, id) VALUES (?, ?, ?)').run(key, signature, id);
    if ((row?.taskId && row.terminalId) || (row?.agent === 'dsh' && row.leadId)) {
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
      let b = bindingFor(row?.id ?? id);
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
      if (!terminalLive(b.ownerSessionId, b.terminalId)) {
        // A lost first-launch reply cannot justify starting a second, unrelated native conversation.
        if (!b.nativeId && (b.launchId || op.op === 'resume')) throw unavailable();
        b.ownerCreatedAt = lead.session.header.createdAt;
        b.launchRequest = key;
        b.launchId = randomUUID();
        const launch = { lead, id: b.launchId, agent, cwd, model: b.model, nativeId: b.nativeId, prompt: op.prompt,
          permissionMode: mode, ...providerOf(b) };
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
          || (b.nativeId && started.nativeId && b.nativeId !== started.nativeId)) throw mismatch();
        b.terminalId = started.terminalId;
        b.nativeId ??= started.nativeId;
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
