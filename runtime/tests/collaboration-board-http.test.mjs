import assert from 'node:assert/strict';
import { once } from 'node:events';
import { mkdtemp, realpath, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { apply } from '../bridge/dsh-go-bridge/lib/index.js';

test('collaboration routes use the bridge Connection guard and share one owner across board, task and transcript', async t => {
  const dir = await realpath(await mkdtemp(join(tmpdir(), 'collaboration-http-')));
  const routes = [], effects = [], leads = new Map(), launches = [];
  const webServer = { tapIndex() {}, register: route => { routes.push(route); }, registerUpgrade() {} };
  const services = {
    connection: { requestRejection: req => req.headers.origin === 'https://untrusted.invalid' ? 403
      : req.headers.cookie === 'fixture=owner' ? undefined : 401 },
    profileContext: { dir }, agents: leads, workingDirectory: { ensure: async () => dir },
    sessionController: { resolveAgent: async id => leads.has(id) ? { agent: leads.get(id) } : { error: { code: 'session/not-found' } } },
    subprocess: { capabilities: { pty: true }, spawnTerminal() {}, terminalEnvironment: async () => ({ platform: 'linux' }),
      resolveExecutable: async name => '/fixture/' + name },
    terminalController: { async dshGoCreateTaskTerminal(lead, id, program) { launches.push([lead.id, id, program.cwd]); } },
  };
  const ctx = { get: name => services[name], webServer, on() {}, provide() {},
    effect(fn) { const d = fn(); if (typeof d === 'function') effects.push(d); }, inject(_keys, fn) { fn(this); } };
  const lead = { id: 'test lead', session: { header: { createdAt: 10 } }, ctx };
  leads.set(lead.id, lead);
  apply(ctx, { guardRoutes: false, persist: false });
  const handler = routes.find(r => r.path === '/dsh-go').handler;
  const server = createServer(handler).listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(async () => {
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
    for (const dispose of effects.reverse()) await dispose();
    await rm(dir, { recursive: true, force: true });
  });
  const url = `http://127.0.0.1:${server.address().port}/dsh-go/v1/`;
  const auth = { cookie: 'fixture=owner', 'content-type': 'application/json' };
  const post = body => fetch(url + 'collaboration', { method: 'POST', headers: auth, body: JSON.stringify(body) });
  assert.equal((await fetch(url + 'collaboration?leadId=test')).status, 401);
  assert.equal((await fetch(url + 'collaboration', { method: 'POST', headers: { ...auth, origin: 'https://untrusted.invalid' } })).status, 403);
  assert.ok((await (await fetch(url + 'capabilities', { headers: auth })).json()).capabilities.includes('collaboration'));
  const workersUrl = url + 'collaboration/workers';
  assert.equal((await fetch(workersUrl)).status, 401);
  const discovery = await fetch(workersUrl, { headers: auth });
  assert.equal(discovery.status, 200);
  assert.ok((await discovery.json()).agents.includes('claude'));
  assert.equal(launches.length, 0);
  assert.equal((await fetch(workersUrl, { method: 'POST', headers: auth })).status, 405);
  const request = { leadId: lead.id, requestId: 'stable', action: 'create', agent: 'claude', title: 'Review', description: 'Inspect', write: false, blockedBy: [] };
  const reply = await post(request);
  assert.equal(reply.status, 200);
  assert.equal(reply.headers.get('cache-control'), 'no-store');
  const { task } = await reply.json();
  assert.equal(task.status, 'running', task.error);
  assert.equal((await (await post(request)).json()).task.id, task.id);
  assert.deepEqual(launches, [[lead.id, task.terminalId, dir]]);
  const query = new URLSearchParams({ leadId: lead.id, taskId: task.id });
  const board = await (await fetch(url + 'collaboration?' + query, { headers: auth })).json();
  assert.equal(board.version, 1);
  assert.deepEqual(board.tasks, [task]);
  assert.deepEqual(board.agents, ['codex', 'antigravity', 'claude']);
  assert.equal(typeof board.themes, 'object');
  assert.deepEqual(await (await fetch(url + 'collaboration/transcript?' + query, { headers: auth })).json(), { version: 1, items: [] });
  const cleanupPath = url + 'collaboration/cleanup';
  const cleanupRequest = { leadId: lead.id, taskIds: [task.id], requestId: 'clean' };
  const postCleanup = (body, headers = auth) =>
    fetch(cleanupPath, { method: 'POST', headers, body: JSON.stringify(body) });
  assert.equal((await fetch(cleanupPath + '?' + query)).status, 401);
  assert.equal((await postCleanup(cleanupRequest, { ...auth, origin: 'https://untrusted.invalid' })).status, 403);
  const preview = await fetch(cleanupPath + '?' + query, { headers: auth });
  assert.equal(preview.headers.get('cache-control'), 'no-store');
  const { items } = await preview.json();
  assert.deepEqual(items.map(({ taskId, evaluation, reason }) => [taskId, evaluation, reason]),
    [[task.id, 'kept-running', 'task-active']]);
  assert.deepEqual(await (await postCleanup(cleanupRequest)).json(), {
    version: 1, items: [{ ...items[0], outcome: 'skipped' }],
  });
  assert.equal((await postCleanup({ ...cleanupRequest, force: true })).status, 400);
  assert.equal((await postCleanup({ ...cleanupRequest, leadId: 'missing' })).status, 404);
  assert.equal((await post({ ...request, cwd: dir })).status, 400);
  const missing = await fetch(url + 'collaboration?leadId=missing', { headers: auth });
  assert.equal(missing.status, 404);
  assert.equal((await missing.json()).error.code, 'lead-not-found');
  delete services.sessionController;
  assert.equal((await (await fetch(url + 'collaboration?' + query, { headers: auth })).json()).error.code, 'route-not-found');
});
