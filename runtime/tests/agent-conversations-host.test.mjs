import assert from 'node:assert/strict';
import { once } from 'node:events';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { createAgentConversations } from '../bridge/dsh-go-bridge/lib/agent-conversations/service.js';
import { createCollaborationBoard } from '../bridge/dsh-go-bridge/lib/collaboration/board.js';
import { BoardError } from '../bridge/dsh-go-bridge/lib/collaboration/engine.js';

async function fixture(t) {
  const dir = await mkdtemp(join(tmpdir(), 'agent-conversations-host-'));
  const agents = new Map(), sessions = new Map(), terminals = new Map(), identities = new Map();
  const creates = [], starts = [], prompts = [], reads = [], histories = [], effects = [], routes = [];
  const ws = { path: dir, sessionIds: [], async attachSession(id) { ws.sessionIds.push(id); } };
  const services = {
    profileContext: { dir }, agents, workspaceRegistry: { get: id => id === 'workspace' ? ws : undefined },
    workingDirectory: { ensure: async lead => lead.session.header.cwd },
    sessionQuery: {
      listSessions: async () => [...sessions.values()].map(s => ({ header: s.header })),
      async observeSession(id) {
        const session = sessions.get(id);
        return { ...session, inheritedEventCount: session.inherited ?? 0, [Symbol.dispose]() {} };
      },
    },
    sessionController: {
      async resolveAgent(id) {
        if (!sessions.has(id)) return { error: { code: 'session/not-found' } };
        if (!agents.has(id)) agents.set(id, { id, ctx, session: sessions.get(id) });
        return { agent: agents.get(id) };
      },
      async create({ sessionId, workspaceId, cwd }) {
        assert.ok(!sessions.has(sessionId));
        assert.ok(!workspaceId || !cwd);
        creates.push(sessionId);
        addSession(sessionId, workspaceId ? ws.path : cwd);
        if (workspaceId) await ws.attachSession(sessionId);
        return { sessionId };
      },
      async list() {
        return { items: [...sessions.values()].map(({ header: h, model }) => ({ cwd: h.cwd, sessionId: h.id, updatedAt: h.createdAt,
          origin: h.origin, parentSessionId: h.parentSession, projections: { values: { title: h.id, modelSelection: { next: { model } } } } })) };
      },
      async modelCatalog() { return { groups: [{ id: 'provider', models: [{ id: 'fixture-model' }] }] }; },
      async selectModel({ sessionId, provider, model }) { assert.equal(provider, 'provider'); sessions.get(sessionId).model = model; },
      async prompt(request) {
        prompts.push(request);
        sessions.get(request.sessionId).events.push({ seq: 1, type: 'user/message', data: { content: request.content } });
      },
    },
    terminalController: { list: id => [...terminals.values()].filter(t => t.owner === id) },
    connection: { requestRejection: req => req.headers.origin ? 403 : req.headers.cookie === 'fixture=owner' ? undefined : 401 },
  };
  const ctx = { get: name => services[name], webServer: { register: r => { routes.push(r); }, registerUpgrade() {}, tapIndex() {} },
    provide() {}, on() {}, inject(_keys, fn) { fn(this); }, effect(fn) { const d = fn(); if (typeof d === 'function') effects.push(d); } };
  function addSession(id, cwd = dir, extra = {}) {
    const session = { header: { id, cwd, createdAt: 1700000000000, ...extra }, events: [] };
    sessions.set(id, session);
    agents.set(id, { id, ctx, session });
    return session;
  }
  const adapters = {
    terminalId: o => 'pty-' + o.id,
    async catalog() { return [{ id: 'codex', models: ['fixture-cli'], model: 'fixture-cli', theme: 'dark', chat: true, cli: true }]; },
    async start(o) {
      starts.push(o);
      const terminalId = 'pty-' + o.id;
      terminals.set(terminalId, { id: terminalId, owner: o.lead.id, state: 'running' });
      return { terminalId, nativeId: o.nativeId };
    },
    async identity({ id }) { return identities.get(id); },
    async history() { return histories; }, // Exercise service-side cwd and agent checks too.
    async transcript(o) { reads.push(o); return [{ id: '1', kind: 'assistant', title: '', text: o.nativeId }]; },
  };
  let service = createAgentConversations(ctx, adapters);
  t.after(async () => {
    for (const dispose of effects.reverse()) await dispose();
    await service.dispose();
    await rm(dir, { recursive: true, force: true });
  });
  return { ctx, services, adapters, routes, sessions, creates, starts, prompts, reads, histories, identities, terminals, dir, ws, addSession,
    get service() { return service; },
    async reopen(board) { await service.dispose(); service = createAgentConversations(ctx, adapters, board); } };
}

test('external create survives concurrent retries and restart, late identity merges only the exact native workspace row', async t => {
  const f = await fixture(t);
  const op = { op: 'create', agent: 'codex', cwd: f.dir, workspaceId: 'workspace', model: 'fixture-cli',
    surface: 'chat', prompt: 'private fixture prompt', requestId: 'private-request-id' };
  const [a, b] = await Promise.all([f.service.mutate(op), f.service.mutate(op)]);
  assert.equal(a.conversation.id, b.conversation.id);
  const row = a.conversation;
  assert.match(row.ownerSessionId, /^dsh-go-agent-owner-/);
  assert.equal(f.starts[0].lead.id, row.ownerSessionId);
  assert.equal(row.terminalId, 'pty-' + f.starts[0].id);
  assert.equal(f.starts[0].prompt, op.prompt);
  assert.equal(f.starts[0].model, op.model);
  assert.deepEqual(f.ws.sessionIds, []);
  await assert.rejects(f.service.mutate({ ...op, model: 'changed' }), { code: 'request-conflict' });
  await f.reopen();
  assert.equal((await f.service.mutate(op)).conversation.id, row.id);
  assert.equal(f.starts.length, 1);
  assert.deepEqual(f.creates, [row.ownerSessionId]);
  assert.deepEqual((await f.service.transcript(row.id)).items, []);
  const h = { agent: 'codex', nativeId: 'native-1', title: 'provider title', updatedAt: '2024-11-01T00:00:00Z', cwd: f.dir };
  f.histories.push(h, { ...h, cwd: join(f.dir, 'other') }, { ...h, nativeId: 'native-2' });
  f.identities.set(f.starts[0].id, h.nativeId);
  f.services.agents.clear();
  const page = await f.service.list({ cwd: f.dir });
  assert.equal(f.services.agents.size, 0, 'discovery reconciles a delayed identity without activating cold owners');
  assert.equal(page.conversations.length, 2);
  assert.deepEqual(page.conversations.map(r => r.nativeId).sort(), ['native-1', 'native-2']);
  assert.equal(page.conversations.find(r => r.id === row.id).title, h.title);
  assert.equal((await f.service.list({ scope: 'all' })).conversations.length, 3);
  assert.equal((await f.service.transcript(row.id)).items[0].text, h.nativeId);
  assert.deepEqual(f.reads, [{ agent: h.agent, cwd: f.dir, nativeId: h.nativeId }]);
  f.terminals.clear();
  const resume = { op: 'resume', id: row.id, surface: 'cli', requestId: 'resume-once' };
  const resumed = (await f.service.mutate(resume)).conversation;
  assert.equal(resumed.id, row.id);
  assert.notEqual(resumed.terminalId, row.terminalId);
  assert.equal(resumed.ownerSessionId, row.ownerSessionId);
  assert.equal(f.starts[1].nativeId, h.nativeId);
  assert.equal(f.starts[1].prompt, undefined);
  await f.reopen();
  assert.equal((await f.service.mutate(resume)).conversation.terminalId, resumed.terminalId);
  assert.equal(f.starts.length, 2);
  const disk = await readFile(join(f.dir, 'dsh-go-agent-conversations', 'conversations.sqlite'));
  for (const secret of [op.prompt, op.requestId, h.title]) assert.equal(disk.includes(Buffer.from(secret)), false);
});

test('history-only conversations resume by exact native ID; a closed unbound terminal never guesses by title or cwd', async t => {
  const f = await fixture(t);
  f.histories.push(...['one', 'two'].map(nativeId => ({ agent: 'codex', nativeId, cwd: f.dir, title: 'same', updatedAt: 17 })));
  const found = (await f.service.list({ cwd: f.dir })).conversations.find(row => row.nativeId === 'two');
  const request = { op: 'resume', requestId: 'open', id: found.id };
  assert.equal((await f.service.mutate(request)).conversation.id, found.id);
  assert.equal(f.starts[0].nativeId, 'two');
  assert.deepEqual((await f.service.transcript(found.id)).items.map(i => i.text), ['two']);
  const { conversation } = await f.service.mutate({ op: 'create', agent: 'codex', cwd: f.dir, requestId: 'new' });
  f.terminals.clear();
  await assert.rejects(f.service.mutate({ ...request, requestId: 'again', id: conversation.id }), { code: 'resume-unavailable' });
  assert.equal(f.starts.length, 2);
  assert.deepEqual((await f.service.transcript(conversation.id)).items, []);
});

test('vendor enablement, global surface and launch permissions survive a host restart', async t => {
  const f = await fixture(t);
  const [codex] = await f.adapters.catalog();
  f.adapters.catalog = async () => [
    { ...codex, permissionModes: ['default', 'read-only', 'workspace-write'] },
    { id: 'gemini', installed: true, chat: false, cli: true, models: [], permissionModes: ['default', 'plan'] },
  ];
  const agents = async () => (await f.service.catalog()).agents;
  const create = (agent, requestId, surface) => f.service.mutate({ op: 'create', agent, cwd: f.dir, requestId, surface });
  assert.equal((await agents()).find(row => row.id === 'gemini').enabled, false);
  await assert.rejects(create('gemini', 'disabled', 'cli'), { code: 'agent-unavailable' });
  const settings = {
    defaultAgentId: 'dsh', defaultSurface: 'cli', vendors: {
      gemini: { enabled: true, surface: 'cli', permissionMode: 'plan' },
      codex: { enabled: true, surface: 'chat', permissionMode: 'read-only' },
    },
  };
  await f.service.saveVendorSettings(settings);
  await f.reopen();
  assert.deepEqual((await f.service.vendorSettings()).settings, settings);
  assert.equal((await agents()).find(row => row.id === 'gemini').enabled, true);
  await assert.rejects(create('gemini', 'no-chat', 'chat'), { code: 'agent-unavailable' });
  await create('gemini', 'opt-in', 'cli');
  assert.equal(f.starts.at(-1).permissionMode, 'plan');
  const { conversation } = await create('codex', 'restricted', 'chat');
  const launch = f.starts.at(-1);
  assert.equal(launch.permissionMode, 'read-only');
  f.terminals.clear();
  f.identities.set(launch.id, 'restricted-native');
  await f.service.saveVendorSettings({
    ...settings, defaultAgentId: 'gemini', defaultSurface: 'chat',
    vendors: { ...settings.vendors, codex: { enabled: false, surface: 'chat', permissionMode: 'workspace-write' } },
  });
  await assert.rejects(create('codex', 'disabled-after-launch', 'chat'), { code: 'agent-unavailable' });
  await f.service.mutate({ op: 'resume', requestId: 'resume-restricted', id: conversation.id, surface: 'chat' });
  assert.equal(f.starts.at(-1).nativeId, 'restricted-native');
  assert.equal(f.starts.at(-1).permissionMode, 'read-only');
});

test('bound transcript polling verifies one owner and consults no global history, binding list or board', async t => {
  const f = await fixture(t);
  const { conversation: row } = await f.service.mutate({ op: 'create', agent: 'codex', cwd: f.dir, requestId: 'poll' });
  f.identities.set(f.starts[0].id, 'exact');
  const forbid = () => assert.fail('bound reads must not enumerate history');
  f.adapters.history = forbid;
  f.services.sessionController.list = forbid;
  await f.reopen({ supported: () => true, conversations: forbid });
  f.services.agents.clear();
  assert.equal((await f.service.transcript(row.id)).items[0].text, 'exact');
  f.adapters.identity = forbid;
  assert.equal((await f.service.transcript(row.id)).items[0].text, 'exact');
  f.sessions.get(row.ownerSessionId).header.createdAt++;
  await assert.rejects(f.service.transcript(row.id), { code: 'identity-mismatch' });
});

test('an interrupted first launch can recover its exact native identity without sending the first prompt twice', async t => {
  const f = await fixture(t);
  const op = { op: 'create', agent: 'codex', cwd: f.dir, requestId: 'interrupted', prompt: 'one prompt' };
  const start = f.adapters.start;
  f.adapters.start = async args => {
    await start(args);
    throw Error('host lost the launch reply');
  };
  await assert.rejects(f.service.mutate(op), /lost the launch reply/);
  f.terminals.clear();
  f.services.agents.clear();
  await f.reopen();
  await assert.rejects(f.service.mutate(op), { code: 'resume-unavailable' });
  f.identities.set(f.starts[0].id, 'exact');
  const recovered = (await f.service.mutate(op)).conversation;
  assert.equal(recovered.nativeId, 'exact');
  assert.equal(recovered.terminalId, undefined);
  assert.equal(recovered.canResume, true);
  f.adapters.start = start;
  await f.service.mutate({ op: 'resume', id: recovered.id, requestId: 'explicit-resume' });
  assert.deepEqual(f.starts.map(s => [s.nativeId, s.prompt]), [[undefined, 'one prompt'], ['exact', undefined]]);
});

test('correcting a definite pre-spawn failure permits the same draft and request to start once', async t => {
  const f = await fixture(t);
  const op = { op: 'create', agent: 'codex', cwd: f.dir, requestId: 'fix-installation', prompt: 'start once' };
  const start = f.adapters.start;
  f.adapters.start = async () => { throw new BoardError(409, 'agent-unavailable', 'Missing executable'); };
  await assert.rejects(f.service.mutate(op), { code: 'agent-unavailable' });
  await f.reopen();
  f.adapters.start = start;
  const { conversation } = await f.service.mutate(op);
  assert.equal((await f.service.mutate(op)).conversation.id, conversation.id);
  assert.equal(f.starts.length, 1);
  assert.equal(f.creates.length, 1);
});

test('lost launch ACK reattaches only the reserved terminal allocated for that request', async t => {
  const f = await fixture(t);
  const op = { op: 'create', agent: 'codex', cwd: f.dir, requestId: 'lost-live' };
  const start = f.adapters.start;
  f.adapters.start = async args => {
    await start(args);
    throw new BoardError(503, 'terminal-start-failed', 'Lost acknowledgment');
  };
  await assert.rejects(f.service.mutate(op), { code: 'terminal-start-failed' });
  const [exact] = f.terminals.values();
  f.terminals.set('unrelated', { id: 'unrelated', owner: exact.owner, state: 'running' });
  await f.reopen();
  f.adapters.catalog = async () => [];
  f.adapters.identity = () => assert.fail('No native history is needed to recover a live terminal');
  const { conversation } = await f.service.mutate(op);
  assert.equal(conversation.terminalId, exact.id);
  assert.equal(conversation.ownerSessionId, exact.owner);
  assert.equal(conversation.nativeId, undefined);
  assert.equal(f.starts.length, 1);
});

test('DSH uses session creation, workspace placement, model selection and normal prompt admission exactly once', async t => {
  const f = await fixture(t);
  const op = { op: 'create', agent: 'dsh', requestId: 'dsh-once', model: 'fixture-model', cwd: f.dir, workspaceId: 'workspace', prompt: 'hello' };
  await assert.rejects(f.service.mutate({ ...op, cwd: join(f.dir, 'other') }), { code: 'workspace-mismatch' });
  await assert.rejects(f.service.mutate({ ...op, prompt: 'invalid\0prompt' }), { code: 'invalid-request' });
  const { conversation } = await f.service.mutate(op);
  await f.reopen();
  await f.service.mutate(op);
  assert.deepEqual(f.creates, [conversation.nativeId]);
  assert.deepEqual(f.ws.sessionIds, f.creates);
  assert.equal(conversation.model, op.model);
  assert.equal(conversation.ownerSessionId, conversation.nativeId);
  assert.equal(f.prompts.length, 1);
  assert.equal((await f.service.transcript(conversation.id)).items[0].text, 'hello');
  const resumed = await f.service.mutate({ op: 'resume', id: conversation.id, requestId: 'again' });
  assert.equal(resumed.conversation.nativeId, conversation.nativeId);
  assert.equal(f.starts.length, 0);
  f.sessions.delete(conversation.nativeId);
  await assert.rejects(f.service.mutate(op), { code: 'conversation-not-found' });
});

test('raw prompts pass to the CLI verbatim and stay out of the bridge database', async t => {
  const f = await fixture(t);
  const prompt = 'What does Cookie: mean in HTTP?\n' + '界'.repeat(40000);
  const op = { op: 'create', agent: 'codex', requestId: 'long-prompt', cwd: f.dir, prompt };
  await f.service.mutate(op);
  assert.equal(f.starts[0].prompt, prompt);
  const db = await readFile(join(f.dir, 'dsh-go-agent-conversations', 'conversations.sqlite'));
  assert.ok(!db.includes(Buffer.from('What does Cookie:')));
  assert.ok(!db.includes(Buffer.from('界'.repeat(16))));
  await assert.rejects(f.service.mutate({ ...op, prompt: '界'.repeat(90000) }), { code: 'too-large' });
});

test('workspace discovery projects collaboration children without running the board or reviving a replaced Lead', async t => {
  const f = await fixture(t);
  const board = createCollaborationBoard(f.ctx, {
    agents: async () => ['codex'], start: async () => ({ terminalId: 'task-pty', sessionId: 'child-native' }),
    transcript: async () => [{ id: 'child', kind: 'assistant', text: 'child reply', title: '' }],
  });
  f.ctx.effect(() => () => board.dispose());
  const lead = f.addSession('Lead');
  const { task } = await board.mutate({ action: 'create', requestId: 'task-1', leadId: 'Lead', agent: 'codex', title: 'Review', description: 'Fixture' });
  f.terminals.set('task-pty', { id: 'task-pty', state: 'running', owner: 'Lead' });
  f.histories.push({ nativeId: 'child-native', agent: 'codex', cwd: f.dir, updatedAt: 10 });
  await f.reopen(board);
  const { conversations } = await f.service.list({ cwd: f.dir, agent: 'codex' });
  assert.equal(conversations.length, 1);
  const [row] = conversations;
  assert.equal(row.taskId, task.id);
  assert.equal(row.ownerSessionId, 'Lead');
  assert.equal((await f.service.transcript(row.id)).items[0].text, 'child reply');
  assert.equal((await f.service.mutate({ op: 'resume', id: row.id, requestId: 'reuse' })).conversation.terminalId, 'task-pty');
  assert.equal(f.starts.length, 0);
  lead.header.createdAt++;
  await assert.rejects(f.service.transcript(row.id), { code: 'conversation-not-found' });
});

test('external metadata is explicit, request-idempotent and durable when late identity is confirmed', async t => {
  const f = await fixture(t);
  const { conversation: initial } = await f.service.mutate({ op: 'create', agent: 'codex', cwd: f.dir, requestId: 'external' });
  const patch = (requestId, fields) => f.service.mutate({ op: 'update', id: initial.id, requestId, ...fields });
  const provider = { agent: 'codex', nativeId: 'native-late', cwd: f.dir, updatedAt: 12, title: 'Generated provider title' };
  f.histories.push(provider);
  const [discovered] = (await f.service.list({ cwd: f.dir, query: provider.title })).conversations;
  assert.notEqual(discovered.id, initial.id);
  assert.equal(discovered.title, provider.title);
  assert.equal(discovered.customTitle, undefined);
  assert.equal(discovered.pinned, false);
  assert.equal(discovered.archived, false);

  const title = '👨‍👩‍👧‍👦'.repeat(39) + 'e\u0301'.repeat(40) + '🇨🇳';
  for (const fields of [{}, { title: '  ' }, { title: title + '界' }, { title: 'two\nlines' },
    { title: 'Cookie: secret-value' }, { pinned: 'true' }, { archived: null }]) {
    await assert.rejects(patch('invalid', fields), { code: 'invalid-request' });
  }
  const rename = { title: '  ' + title + '  ', pinned: true };
  const [a, b] = await Promise.all([patch('rename', rename), patch('rename', rename)]);
  assert.deepEqual(a, b);
  assert.equal(a.conversation.title, title);
  assert.equal(a.conversation.customTitle, title);
  assert.equal(a.conversation.pinned, true);
  await assert.rejects(patch('rename', { pinned: false }), { code: 'request-conflict' });
  f.identities.set(f.starts[0].id, provider.nativeId);
  assert.deepEqual((await f.service.list({ cwd: f.dir })).conversations.map(r => r.id), [initial.id]);
  assert.equal((await f.service.mutate({ op: 'update', id: discovered.id, requestId: 'linked-pinned', pinned: true })).conversation.id,
    initial.id);
  assert.equal((await f.service.list({ cwd: f.dir, query: 'Generated provider title' })).conversations.length, 0);
  assert.equal((await f.service.list({ cwd: f.dir, query: '🇨🇳' })).conversations[0].id, initial.id);

  const archive = { archived: true, title: 'codex' };
  const terminal = f.terminals.get(initial.terminalId);
  for (const state of ['running', 'allocating', 'closing']) {
    terminal.state = state;
    await assert.rejects(patch('archive', archive), { code: 'conversation-active' });
    assert.equal((await patch('rename', rename)).conversation.title, title);
  }
  terminal.state = 'exited';
  const { conversation: archived } = await patch('archive', archive);
  assert.equal(archived.archived, true);
  assert.equal(archived.canResume, false);
  assert.equal(archived.id, initial.id);
  assert.equal(f.terminals.get(initial.terminalId), terminal);
  await f.reopen();

  const open = { cwd: f.dir, agent: 'codex' };
  assert.deepEqual((await f.service.list(open)).conversations, []);
  const archivedPage = await f.service.list({ ...open, archived: 'true', query: 'codex' });
  assert.equal(archivedPage.archived, true);
  assert.equal(archivedPage.conversations.length, 1);
  assert.equal(archivedPage.conversations[0].customTitle, 'codex');
  assert.equal(archivedPage.conversations[0].pinned, true);
  await assert.rejects(f.service.mutate({ op: 'resume', id: initial.id, requestId: 'resume-archived', restart: true }),
    { code: 'conversation-archived' });
  await assert.rejects(f.service.mutate({ op: 'resume', id: discovered.id, requestId: 'resume-old-id' }),
    { code: 'conversation-archived' });
  assert.equal((await f.service.transcript(initial.id)).items[0].text, provider.nativeId);
  assert.equal(f.starts.length, 1);

  const restored = (await patch('restore', { archived: false })).conversation;
  assert.equal(restored.archived, false);
  assert.equal(restored.pinned, true);
  assert.equal(restored.canResume, true);
  assert.equal((await patch('archive', archive)).conversation.archived, false, 'replaying an earlier archive does not undo restore');
  assert.deepEqual((await f.service.list({ ...open, archived: true })).conversations, []);
  const unpinned = (await patch('unpin', { pinned: false })).conversation;
  assert.equal(unpinned.pinned, false);
  assert.equal(unpinned.customTitle, 'codex');
  const disk = await readFile(join(f.dir, 'dsh-go-agent-conversations', 'conversations.sqlite'));
  assert.equal(disk.includes(Buffer.from(provider.title)), false);
  assert.equal(disk.includes(Buffer.from('secret-value')), false);
});

test('native, task and standalone bindings share canonical metadata only for the exact provider identity', async t => {
  const f = await fixture(t);
  const profile = { profileId: 'one-profile', hostId: 'host' };
  const h = { ...profile, agent: 'codex', nativeId: 'same-native', cwd: f.dir, updatedAt: 13, title: 'Provider history' };
  f.histories.push(h);
  f.adapters.profileIdentity = async () => profile;
  const query = { agent: 'codex', scope: 'all' };
  const [native] = (await f.service.list(query)).conversations;
  const update = (id, requestId, fields) => f.service.mutate({ op: 'update', id, requestId, ...fields });
  await update(native.id, 'native-pin', { title: 'Native override', pinned: true });

  const task = { id: 'later-task', agent: h.agent, cwd: h.cwd, title: 'Task description', status: 'pending' };
  const board = { supported: () => true, conversations: async () => [{ task, leadId: 'lead', workspace: f.dir, updatedAt: 15 }] };
  const taskId = 'task:' + task.id;
  await f.reopen(board);
  assert.equal((await f.service.list(query)).conversations.length, 2);
  await assert.rejects(update(taskId, 'pending-archive', { archived: true }), { code: 'conversation-active' });
  await update(taskId, 'task-rename', { title: 'Latest user title' });

  Object.assign(task, profile, { sessionId: h.nativeId, terminalId: 'task-pty', status: 'completed' });
  f.terminals.set(task.terminalId, { id: task.terminalId, owner: 'lead', state: 'closing' });
  f.histories.push({ ...h, profileId: 'other-profile' }, { ...h, cwd: join(f.dir, 'other-cwd') });
  f.services.workspaceRegistry.archivedSessionIds = ['lead'];
  await assert.rejects(update(native.id, 'archive-alias', { archived: true }), { code: 'conversation-active' });
  delete f.services.workspaceRegistry.archivedSessionIds;
  const merged = (await f.service.list(query)).conversations;
  assert.equal(merged.length, 3);
  assert.equal(merged[0].id, native.id);
  assert.equal(merged[0].customTitle, 'Latest user title');
  assert.equal(merged[0].pinned, true);
  assert.ok(merged.slice(1).every(row => row.customTitle === undefined && !row.pinned));

  f.terminals.delete(task.terminalId);
  assert.equal((await update(taskId, 'archive-task', { archived: true })).conversation.id, native.id);
  assert.equal((await f.service.list({ ...query, archived: true })).conversations[0].id, native.id);
  await assert.rejects(f.service.mutate({ op: 'resume', id: taskId, requestId: 'resume-alias' }), { code: 'conversation-archived' });
  await update(native.id, 'restore-task', { archived: false });
  const resumed = (await f.service.mutate({ op: 'resume', id: native.id, requestId: 'resume-task' })).conversation;
  assert.equal(resumed.id, native.id);
  assert.equal(f.starts.at(-1).nativeId, h.nativeId);
  await f.reopen(board);
  const [bound] = (await f.service.list(query)).conversations;
  assert.equal(bound.id, native.id);
  assert.equal(bound.terminalId, resumed.terminalId);
  assert.equal(bound.customTitle, 'Latest user title');
  assert.equal(bound.pinned, true);
  await assert.rejects(update(taskId, 'archive-running-binding', { archived: true }), { code: 'conversation-active' });
});

test('a canonical resume reuses the live terminal on a previously separate alias', async t => {
  const f = await fixture(t);
  const { conversation: created } = await f.service.mutate({ op: 'create', agent: 'codex', cwd: f.dir, requestId: 'create-first' });
  const h = { agent: 'codex', title: 'Discovered separately', nativeId: 'same-native', cwd: f.dir, updatedAt: 44 };
  f.histories.push(h);
  const [alias] = (await f.service.list({ cwd: f.dir, query: h.title })).conversations;
  const resumed = (await f.service.mutate({ op: 'resume', id: alias.id, requestId: 'resume-alias' })).conversation;
  f.identities.set(f.starts[0].id, h.nativeId);
  f.terminals.delete(created.terminalId);
  await f.reopen();

  const page = await f.service.list({ cwd: f.dir });
  assert.deepEqual(page.conversations.map(row => [row.id, row.terminalId]), [[created.id, resumed.terminalId]]);
  const open = await f.service.mutate({ op: 'resume', id: created.id, requestId: 'resume-canonical' });
  assert.equal(open.conversation.terminalId, resumed.terminalId);
  assert.equal(f.starts.length, 2);
  await assert.rejects(f.service.mutate({ op: 'update', id: alias.id, requestId: 'reject-active-alias', archived: true }),
    { code: 'conversation-active' });
});

test('an external task can be restored and deleted while its native Lead stays archived', async t => {
  const f = await fixture(t);
  f.addSession('archived-lead');
  const history = { agent: 'codex', nativeId: 'task-native', cwd: f.dir, updatedAt: 17, title: 'Provider history' };
  f.histories.push(history);
  const task = { id: 'archived-lead-task', agent: history.agent, cwd: f.dir, title: 'Task',
    sessionId: history.nativeId, status: 'completed' };
  const items = [{ id: 'message', kind: 'assistant', title: '', text: 'Task reply' }];
  const deleted = [];
  await f.reopen({ supported: () => true,
    conversations: async () => deleted.length ? [] : [{ task, leadId: 'archived-lead', workspace: f.dir, updatedAt: 18 }],
    transcript: async (leadId, taskId) => { assert.deepEqual([leadId, taskId], ['archived-lead', task.id]); return { version: 1, items }; },
    async deleteTask(leadId, taskId) { deleted.push([leadId, taskId]); },
  });
  f.adapters.deleteHistory = async target => {
    assert.deepEqual(target, { agent: history.agent, cwd: f.dir, nativeId: history.nativeId });
    f.histories.length = 0;
  };
  const q = { scope: 'all' };
  const id = 'task:' + task.id;
  assert.ok((await f.service.list(q)).conversations.some(row => row.id === id));
  const update = (requestId, archived) => f.service.mutate({ op: 'update', requestId, id, archived });
  await update('archive-task', true);
  f.services.workspaceRegistry.archivedSessionIds = ['archived-lead'];
  assert.deepEqual((await f.service.list({ ...q, archived: true })).conversations.map(row => row.id), [id]);
  assert.deepEqual((await f.service.transcript(id)).items, items);

  const restored = (await update('restore-task', false)).conversation;
  assert.equal(restored.archived, false);
  assert.deepEqual((await f.service.list(q)).conversations.map(row => row.id), [restored.id]);
  assert.deepEqual((await f.service.list({ ...q, archived: true })).conversations, []);
  assert.deepEqual((await f.service.transcript(id)).items, items);
  const resumed = (await f.service.mutate({ op: 'resume', requestId: 'resume-restored-task', id })).conversation;
  assert.equal(resumed.id, id);
  assert.equal(f.starts.at(-1).nativeId, history.nativeId);
  assert.deepEqual(f.services.workspaceRegistry.archivedSessionIds, ['archived-lead']);
  f.terminals.delete(resumed.terminalId);

  await update('archive-again', true);
  const remove = { op: 'delete', requestId: 'delete-archived-task', id };
  assert.deepEqual(await f.service.mutate(remove), { version: 1, deleted: true, id });
  assert.deepEqual(await f.service.mutate(remove), { version: 1, deleted: true, id });
  assert.deepEqual(deleted, [['archived-lead', task.id]]);
  assert.deepEqual((await f.service.list({ ...q, archived: true })).conversations, []);
});

test('canonical deletion stops the live terminal on a late-bound alias before recording success', async t => {
  const f = await fixture(t);
  f.services.terminalController.close = async (_owner, id) => f.terminals.delete(id);
  f.adapters.deleteHistory = async () => { f.histories.length = 0; };
  const { conversation: first } = await f.service.mutate({ op: 'create', agent: 'codex', cwd: f.dir, requestId: 'first' });
  const history = { agent: 'codex', nativeId: 'same-native', cwd: f.dir, updatedAt: 17, title: 'Native history' };
  f.histories.push(history);
  const [{ id: alias }] = (await f.service.list({ scope: 'all', query: history.title })).conversations;
  const { conversation: second } = await f.service.mutate({ op: 'resume', id: alias, requestId: 'second' });
  f.identities.set(f.starts[0].id, history.nativeId);
  f.terminals.delete(first.terminalId);
  const [row] = (await f.service.list({ scope: 'all' })).conversations;
  assert.deepEqual([row.id, row.terminalId], [first.id, second.terminalId]);

  const remove = { op: 'delete', id: row.id, requestId: 'delete-canonical' };
  const receipt = { version: 1, deleted: true, id: row.id };
  assert.deepEqual(await f.service.mutate(remove), receipt);
  assert.equal(f.terminals.has(second.terminalId), false);
  await f.reopen();
  assert.deepEqual(await f.service.mutate(remove), receipt);
  assert.deepEqual((await f.service.list({ scope: 'all' })).conversations, []);
});

test('canonical deletion retries partial terminal closure and also stops the collaboration PTY', async t => {
  const f = await fixture(t);
  f.addSession('lead');
  const history = { agent: 'codex', nativeId: 'same-native', cwd: f.dir, updatedAt: 17, title: 'Native history' };
  const task = { id: 'canonical-task', agent: history.agent, cwd: f.dir, sessionId: history.nativeId,
    title: 'Collaboration task', status: 'running', terminalId: 'task-pty' };
  const { conversation: first } = await f.service.mutate({ op: 'create', agent: 'codex', cwd: f.dir, requestId: 'first' });
  f.histories.push(history);
  const [{ id: alias }] = (await f.service.list({ scope: 'all', query: history.title })).conversations;
  const { conversation: second } = await f.service.mutate({ op: 'resume', id: alias, requestId: 'second' });
  f.identities.set(f.starts[0].id, history.nativeId);
  f.terminals.set(task.terminalId, { id: task.terminalId, owner: 'lead', state: 'running' });
  let taskDeleted = false;
  const board = { supported: () => true,
    conversations: async () => taskDeleted ? [] : [{ task, leadId: 'lead', workspace: f.dir, updatedAt: 18 }],
    async deleteTask(leadId, taskId) {
      assert.deepEqual([leadId, taskId], ['lead', task.id]);
      assert.equal(f.terminals.has(task.terminalId), false);
      taskDeleted = true;
    },
  };
  await f.reopen(board);
  assert.equal((await f.service.list({ scope: 'all' })).conversations[0].id, first.id);
  const closed = [];
  const attempted = [];
  f.services.terminalController.close = async (owner, id) => {
    attempted.push(id);
    assert.equal(owner.id, f.terminals.get(id)?.owner);
    if (attempted.length === 2) throw new Error('Fixture close failed');
    if (attempted.length === 3) {
      f.terminals.get(id).state = 'closing';
      return;
    }
    f.terminals.delete(id);
    closed.push(id);
  };
  f.adapters.deleteHistory = async () => { assert.equal(f.terminals.size, 0); f.histories.length = 0; };
  const remove = { op: 'delete', id: first.id, requestId: 'retry-canonical-delete' };
  await assert.rejects(f.service.mutate(remove), { code: 'conversation-active' });
  assert.equal(closed.length, 1);
  assert.equal(f.histories.length, 1);
  assert.equal(taskDeleted, false);
  await f.reopen(board);
  await assert.rejects(f.service.mutate(remove), { code: 'conversation-active' });
  assert.equal(attempted[1], attempted[2]);
  assert.equal(f.histories.length, 1);
  assert.equal(taskDeleted, false);
  assert.deepEqual(await f.service.mutate(remove), { version: 1, deleted: true, id: first.id });
  assert.deepEqual(new Set(closed), new Set([first.terminalId, second.terminalId, task.terminalId]));
  assert.equal(f.terminals.size, 0);
  assert.equal(taskDeleted, true);
  assert.deepEqual((await f.service.list({ scope: 'all' })).conversations.map(row => row.id), ['dsh:lead']);
});

test('late identity keeps previously unassociated archived history visible until its terminal stops', async t => {
  const f = await fixture(t);
  const { conversation: created } = await f.service.mutate({ op: 'create', agent: 'codex', cwd: f.dir, requestId: 'create-live' });
  const h = { agent: 'codex', nativeId: 'late', title: 'New native history', cwd: f.dir, updatedAt: 2 };
  f.histories.push(h);
  const q = { cwd: f.dir, agent: 'codex' };
  const [discovered] = (await f.service.list({ ...q, query: h.title })).conversations;
  await f.service.mutate({ op: 'update', id: discovered.id, requestId: 'archive-history', archived: true });
  f.identities.set(f.starts[0].id, h.nativeId);

  const [live] = (await f.service.list(q)).conversations;
  assert.equal(live.id, created.id);
  assert.equal(live.archived, false);
  assert.deepEqual((await f.service.list({ ...q, archived: true })).conversations, []);
  const resumed = await f.service.mutate({ op: 'resume', id: live.id, requestId: 'attach-live' });
  assert.equal(resumed.conversation.terminalId, created.terminalId);
  assert.equal(f.starts.length, 1);
  await assert.rejects(f.service.mutate({ op: 'resume', id: live.id, requestId: 'cannot-restart', restart: true }),
    { code: 'conversation-archived' });

  f.terminals.delete(created.terminalId);
  assert.deepEqual((await f.service.list(q)).conversations, []);
  assert.equal((await f.service.list({ ...q, archived: true })).conversations[0].id, created.id);
});

test('keyset pagination retains tied timestamps and binds the cursor to its workspace and search', async t => {
  const f = await fixture(t);
  for (let i = 0; i < 54; ++i) f.addSession('entry-' + i);
  f.addSession('entry-extra', join(f.dir, 'other'));
  const q = { cwd: f.dir, query: 'Entry', agent: 'dsh' };
  const first = await f.service.list(q);
  const next = await f.service.list({ ...q, cursor: first.nextCursor });
  assert.equal(new Set([...first.conversations, ...next.conversations].map(r => r.id)).size, 54);
  assert.equal(next.nextCursor, null);
  await assert.rejects(f.service.list({ ...q, query: 'other', cursor: first.nextCursor }), { code: 'invalid-request' });
  await assert.rejects(f.service.list({ ...q, cursor: '%' }), { code: 'invalid-request' });
});

test('external pins apply before pagination and archive is part of the cursor filter', async t => {
  const f = await fixture(t);
  const h = { agent: 'codex', nativeId: 'old', cwd: f.dir, title: 'Old entry', updatedAt: 1 };
  f.histories.push(h, ...Array.from({ length: 51 }, (_, i) => ({ ...h, nativeId: 'new-' + i, title: 'New entry', updatedAt: 2 })));
  const q = { agent: 'codex', cwd: f.dir };
  const [row] = (await f.service.list({ ...q, query: 'Old entry' })).conversations;
  await f.service.mutate({ op: 'update', id: row.id, requestId: 'pin-old', pinned: true });
  const first = await f.service.list(q);
  assert.equal(first.conversations[0].id, row.id);
  assert.equal(first.conversations[0].pinned, true);
  const next = await f.service.list({ ...q, cursor: first.nextCursor });
  assert.equal(new Set([...first.conversations, ...next.conversations].map(r => r.id)).size, 52);
  assert.equal(next.nextCursor, null);
  await assert.rejects(f.service.list({ ...q, cursor: first.nextCursor, archived: true }), { code: 'invalid-request' });
});

test('HTTP entry guards every conversation route and advertises support only on capable hosts', async t => {
  const f = await fixture(t);
  const { apply } = await import('../bridge/dsh-go-bridge/lib/index.js');
  apply(f.ctx, { persist: false, guardRoutes: false });
  const server = createServer(f.routes.find(r => r.path === '/dsh-go').handler).listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(async () => { server.closeAllConnections(); await new Promise(resolve => server.close(resolve)); });
  const base = 'http://127.0.0.1:' + server.address().port + '/dsh-go/v1/';
  const path = base + 'agent-conversations';
  const auth = { cookie: 'fixture=owner', 'content-type': 'application/json' };
  const post = body => fetch(path, { method: 'POST', headers: auth, body });
  for (const url of [path, path + '/catalog', path + '/transcript?id=x', path + '/settings']) {
    assert.equal((await fetch(url)).status, 401);
  }
  assert.equal((await fetch(path, { method: 'POST', headers: { ...auth, origin: 'https://untrusted.invalid' } })).status, 403);
  const cliRequest = { method: 'POST', body: JSON.stringify({ agent: 'codex', action: 'install' }) };
  assert.equal((await fetch(path + '/cli', cliRequest)).status, 401);
  assert.equal((await fetch(path + '/cli', { ...cliRequest, headers: { ...auth, origin: 'https://untrusted.invalid' } })).status, 403);
  assert.equal((await (await fetch(path + '/cli', { ...cliRequest, headers: auth })).json()).error.code, 'agent-cli-action-unavailable');
  assert.equal(f.creates.length, 0);
  const get = url => fetch(url, { headers: auth });
  const { capabilities } = await (await get(base + 'capabilities')).json();
  assert.ok(capabilities.includes('agent-conversations'));
  assert.ok(capabilities.includes('agent-conversation-management'));
  const catalog = await get(path + '/catalog');
  assert.equal(catalog.headers.get('cache-control'), 'no-store');
  assert.ok((await catalog.json()).agents.some(a => a.id === 'dsh' && a.chat));
  const settings = { defaultAgentId: 'dsh', defaultSurface: 'cli', vendors: {} };
  const postSettings = () => fetch(path + '/settings', { method: 'POST', headers: auth, body: JSON.stringify(settings) });
  assert.deepEqual(await (await postSettings()).json(), { version: 1, settings });
  assert.deepEqual(await (await get(path + '/settings')).json(), { version: 1, settings });
  assert.equal((await get(path + '/catalog')).status, 200);
  const request = JSON.stringify({ op: 'create', agent: 'dsh', cwd: f.dir, requestId: 'http', prompt: 'HTTP test' });
  const created = await (await post(request)).json();
  assert.equal(created.version, 1);
  const { id, updatedAt } = created.conversation;
  assert.equal(new Date(updatedAt).toISOString(), updatedAt);
  const list = await (await get(path + '?' + new URLSearchParams({ agent: 'dsh', cwd: f.dir }))).json();
  assert.deepEqual(list.conversations, [created.conversation]);
  const archived = await get(path + '?scope=all&archived=true');
  assert.deepEqual(await archived.json(), { version: 1, conversations: [], nextCursor: null, archived: true });
  assert.equal((await get(path + '?archived=wrong')).status, 400);
  const nativeUpdate = await post(JSON.stringify({ op: 'update', id, requestId: 'no-dsh-update', pinned: true }));
  assert.equal(nativeUpdate.status, 400);
  assert.equal((await nativeUpdate.json()).error.code, 'invalid-request');
  assert.deepEqual(f.creates, [created.conversation.nativeId]);
  assert.deepEqual((await (await get(path + '/transcript?' + new URLSearchParams({ id }))).json()).items,
    [{ id: '1', kind: 'user', title: '', text: 'HTTP test' }]);
  assert.equal((await (await post(JSON.stringify({ op: 'resume', id, requestId: 'resume' }))).json()).conversation.id, id);
  assert.equal((await post('{')).status, 400);
  assert.equal((await post(' '.repeat(256 * 1024 + 1))).status, 413);
  assert.equal((await fetch(path, { method: 'POST', headers: { cookie: auth.cookie }, body: '{}' })).status, 415);
  assert.equal((await fetch(path + '/catalog', { method: 'POST', headers: auth })).status, 405);
  assert.equal((await (await get(path + '/transcript?id=dsh:missing')).json()).error.code, 'conversation-not-found');
  delete f.services.sessionController;
  assert.equal((await (await get(path)).json()).error.code, 'route-not-found');
  const unavailable = await (await get(base + 'capabilities')).json();
  assert.equal(unavailable.capabilities.includes('agent-conversation-management'), false);
});

test('resume with restart closes the live terminal and spawns a new one; delete removes history and closes PTY', async t => {
  const f = await fixture(t);
  let closed = [];
  f.services.terminalController.close = async (lead, id) => {
    closed.push({ lead: lead.id, id });
    f.terminals.delete(id);
  };
  let deletedHistory = [];
  f.adapters.deleteHistory = async args => {
    deletedHistory.push(args);
    for (let i = f.histories.length - 1; i >= 0; i--) {
      if (f.histories[i].nativeId === args.nativeId) f.histories.splice(i, 1);
    }
  };
  const created = (await f.service.mutate({
    op: 'create', agent: 'codex', cwd: f.dir, surface: 'cli', requestId: 'create-restart',
  })).conversation;
  assert.ok(created.terminalId);
  assert.equal(f.starts.length, 1);

  const restarted = (await f.service.mutate({
    op: 'resume', id: created.id, surface: 'cli', restart: true, requestId: 'restart-once',
  })).conversation;
  assert.equal(restarted.id, created.id);
  assert.notEqual(restarted.terminalId, created.terminalId);
  assert.equal(f.starts.length, 2);
  assert.equal(f.starts[1].restart, true);
  assert.deepEqual(closed, [{ lead: created.ownerSessionId, id: created.terminalId }]);

  const del = await f.service.mutate({ op: 'delete', id: created.id, requestId: 'delete-once' });
  assert.equal(del.deleted, true);
  assert.equal(closed.length, 2);
  assert.equal(closed[1].id, restarted.terminalId);
  assert.deepEqual((await f.service.list({ scope: 'all' })).conversations, []);
});
