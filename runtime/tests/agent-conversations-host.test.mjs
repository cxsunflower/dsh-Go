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
  assert.ok((await (await get(base + 'capabilities')).json()).capabilities.includes('agent-conversations'));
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
});
