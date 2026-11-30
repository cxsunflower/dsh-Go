import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { mkdtemp, mkdir, readFile, realpath, rename, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { createCollaborationBoard } from '../bridge/dsh-go-bridge/lib/collaboration/board.js';
import { createCollaborationExecution } from '../bridge/dsh-go-bridge/lib/collaboration/execution.js';
import { registerCollaborationTools } from '../bridge/dsh-go-bridge/lib/collaboration/routes.js';
import { openBoardStore } from '../bridge/dsh-go-bridge/lib/collaboration/store.js';

async function fixture(t, vendorEnabled) {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'dsh-collaboration-board-')));
  const workspace = join(root, 'project');
  await mkdir(workspace);
  const starts = [], stops = [], notices = [], registrations = new Map(), agents = new Map();
  const allowed = new Set(['subagent', 'bash']);
  const services = {
    agents, profileContext: { dir: root }, workingDirectory: { ensure: async lead => lead.session.header.cwd },
    sessionController: { resolveAgent: async id => agents.has(id) ? { agent: agents.get(id) } : { error: { code: 'session/not-found' } } },
    sessions: { flush: async () => true },
    terminalController: { list: () => [] },
    sessionQuery: { listSessions: async () => [...agents.values()].map(lead => ({ header: lead.session.header })) },
    tools: {
      executable: name => allowed.has(name) ? { name, parameters: { properties: { sandbox_permissions: { enum: ['danger-full-access'] } } } } : undefined,
      register(definition, options) { registrations.set(definition.name, { definition, ...options }); return () => registrations.delete(definition.name); },
    },
    sandboxPolicy: { resolve: () => ({ mode: 'danger-full-access' }) },
  };
  const ctx = { get: k => services[k], effect: fn => fn(), logger: { warn() {} } };
  function makeLead(id, cwd = workspace) {
    const events = [];
    const lead = { ctx, id, inbox: { nextTurn: [], nextStep: [], claimed: [] },
      session: { header: { id, cwd, createdAt: 100 }, snapshotEvents: () => events },
      steer(message) { events.push({ type: 'user/message', data: message }); notices.push(message); } };
    agents.set(id, lead);
    return lead;
  }
  const lead = makeLead('a Lead / with opaque ID');
  const execution = {
    agents: async () => ['codex', 'claude', 'unregistered'],
    async start({ lead, task, cwd }) {
      starts.push({ lead: lead.id, task: task.id, cwd });
      return { terminalId: 'pty-' + task.id };
    },
    async cancel({ lead, task }) { stops.push([lead.id, task.terminalId]); },
    async transcript({ task }) { return [{ id: 'answer', kind: 'assistant', title: '', text: 'Report for ' + task.title }]; },
  };
  let board = createCollaborationBoard(ctx, execution, vendorEnabled);
  let number = 0;
  const fields = { title: 'Review parser', description: 'Inspect the parser', write: false, blockedBy: [], agent: 'codex' };
  const post = input => board.mutate({ leadId: lead.id, requestId: 'request-' + ++number, ...input }).then(reply => reply.task);
  const create = (extra = {}) => post({ action: 'create', ...fields, ...extra });
  const finish = (task, action = 'complete', extra = {}) => post({ action, taskId: task.id, ...extra });
  t.after(async () => { await board.dispose(); await rm(root, { recursive: true, force: true }); });
  return { ctx, services, lead, makeLead, workspace, fields, starts, stops, notices, registrations, allowed, execution, create, finish,
    get board() { return board; },
    async reopen() { await board.dispose(); board = createCollaborationBoard(ctx, execution, vendorEnabled); },
  };
}
const code = value => error => error.code === value;
const git = (cwd, ...args) => execFileSync('git', ['-C', cwd, ...args], { encoding: 'utf8', windowsHide: true });

test('concurrent request replay, restart and task IDs are scoped to the authenticated Lead', async t => {
  const f = await fixture(t);
  const [a, b] = await Promise.all([f.create({ requestId: 'once' }), f.create({ requestId: 'once' })]);
  assert.deepEqual(a, b);
  assert.equal(f.starts.length, 1);
  assert.deepEqual(f.starts[0], { lead: f.lead.id, task: a.id, cwd: f.workspace });
  await f.reopen();
  assert.deepEqual(await f.create({ requestId: 'once' }), a);
  await assert.rejects(f.create({ requestId: 'once', agent: 'claude' }), code('request-conflict'));
  await assert.rejects(f.create({ cwd: '/client/path' }), code('invalid-request'));
  await assert.rejects(f.create({ agent: 'antigravity' }), code('agent-unavailable'));
  await assert.rejects(f.board.read('missing'), code('lead-not-found'));
  const other = f.makeLead('other');
  assert.deepEqual((await f.board.read(other.id)).tasks, []);
  await assert.rejects(f.board.transcript(other.id, a.id), code('task-not-found'));
  await assert.rejects(f.create({ leadId: other.id, blockedBy: [a.id] }), code('task-not-found'));
  await assert.rejects(f.finish(a, 'cancel', { leadId: other.id }), code('task-not-found'));
  assert.equal((await f.create({ leadId: other.id, requestId: 'once' })).status, 'running');
  const completed = await f.finish(a, 'complete', { requestId: 'done' });
  assert.equal(completed.result, 'Report for Review parser');
  assert.deepEqual(await f.finish(a, 'complete', { requestId: 'done' }), completed);
  assert.deepEqual(f.stops, [[f.lead.id, a.terminalId]], 'release even a read-only worker exactly once');
  assert.ok((await f.board.transcript(f.lead.id, a.id)).items.some(row => row.text === completed.result));
  assert.equal(f.notices.length, 1);
  assert.equal(f.notices[0].source.kind, 'dsh-go-collaboration');
  assert.ok(f.notices[0].content[0].text.includes(completed.result));
  assert.deepEqual((await f.board.read(f.lead.id)).agents, ['codex', 'claude']);
  assert.equal(typeof (await f.board.read(f.lead.id)).themes, 'object');
});

test('a disabled vendor is unavailable for new tasks and checked again before a queued launch', async t => {
  const disabled = new Set();
  const f = await fixture(t, agent => !disabled.has(agent));
  const source = await f.create({ agent: 'claude' });
  const queued = await f.create({ agent: 'codex', blockedBy: [source.id] });
  disabled.add('codex');
  assert.deepEqual((await f.board.read(f.lead.id)).agents, ['claude']);
  await assert.rejects(f.create(), code('agent-unavailable'));
  await f.finish(source);
  const projected = (await f.board.read(f.lead.id)).tasks.find(task => task.id === queued.id);
  assert.equal(projected.status, 'failed');
  assert.match(projected.error, /disabled before dispatch/);
  assert.deepEqual(f.starts.map(call => call.task), [source.id]);
  disabled.delete('codex');
  assert.equal((await f.create()).status, 'running');
});

test('Git writers get separate checkouts; a review waits for the source and sees its uncommitted files', async t => {
  const f = await fixture(t);
  git(f.workspace, 'init', '-q');
  const subdir = join(f.workspace, 'lib');
  await mkdir(subdir);
  await writeFile(join(subdir, 'file.txt'), 'base');
  git(f.workspace, 'add', 'lib/file.txt');
  git(f.workspace, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '-qm', 'fixture');
  f.lead.session.header.cwd = subdir;
  const [a, b] = await Promise.all([f.create({ write: true }), f.create({ write: true })]);
  assert.notEqual(a.cwd, b.cwd);
  assert.notEqual(a.cwd, subdir);
  assert.equal(await readFile(join(a.cwd, 'file.txt'), 'utf8'), 'base');
  await writeFile(join(a.cwd, 'file.txt'), 'worker change');
  await writeFile(join(b.cwd, 'untracked'), 'keep me');
  assert.equal(await readFile(join(subdir, 'file.txt'), 'utf8'), 'base');
  const review = await f.create({ sourceTaskId: a.id });
  assert.equal(review.status, 'pending');
  assert.deepEqual(review.blockedBy, [a.id]);
  await assert.rejects(f.create({ write: true, sourceTaskId: a.id }), code('invalid-request'));
  await f.finish(b, 'cancel');
  assert.equal(await readFile(join(b.cwd, 'untracked'), 'utf8'), 'keep me');
  const blocked = await f.create({ blockedBy: [b.id] });
  await f.finish(a);
  const { tasks } = await f.board.read(f.lead.id);
  assert.equal(tasks.find(t => t.id === review.id).cwd, a.cwd);
  assert.equal(tasks.find(t => t.id === blocked.id).status, 'pending');
  assert.equal(await readFile(join(a.cwd, 'file.txt'), 'utf8'), 'worker change');
});

test('overlapping non-Git writers in different boards remain serialized through restart and failed cancellation', async t => {
  const f = await fixture(t);
  const nested = join(f.workspace, 'lib');
  await mkdir(nested);
  const other = f.makeLead('second lead', nested);
  const a = await f.create({ write: true });
  const b = await f.create({ leadId: other.id, write: true });
  const review = await f.create();
  assert.equal(b.status, 'pending');
  assert.equal(review.status, 'running');
  await f.reopen();
  const stop = f.execution.cancel;
  f.execution.cancel = async () => { throw Error('Terminal is still running'); };
  await assert.rejects(f.finish(a, 'cancel', { requestId: 'stop' }));
  assert.equal((await f.board.read(other.id)).tasks[0].status, 'pending');
  f.execution.cancel = stop;
  await f.finish(a, 'cancel', { requestId: 'stop' });
  assert.deepEqual(f.stops, [[f.lead.id, a.terminalId]]);
  assert.ok(f.starts.some(s => s.task === b.id && s.lead === other.id && s.cwd === nested));
});

test('failed workers and changed workspaces cannot release dependents', async t => {
  const f = await fixture(t);
  const a = await f.create();
  const review = await f.create({ sourceTaskId: a.id });
  f.lead.session.header.cwd = join(f.workspace, 'another');
  await mkdir(f.lead.session.header.cwd);
  await assert.rejects(f.create({ sourceTaskId: a.id }), code('workspace-mismatch'));
  await f.finish(a);
  const tasks = (await f.board.read(f.lead.id)).tasks;
  assert.equal(tasks.find(t => t.id === review.id).status, 'failed');
  assert.equal(f.starts.length, 1);
  const next = await f.create({ blockedBy: [review.id] });
  assert.equal(next.status, 'pending');
  await assert.rejects(f.finish(next), code('task-state-conflict'));
});

for (const phase of ['allocated', 'bound']) test(`host crash with ${phase} PTY: cancel an absent terminal and release the writer`, async t => {
  const f = await fixture(t);
  const dir = f.services.profileContext.dir;
  const crash = spawnSync(process.execPath, [fileURLToPath(new URL('./collaboration-board-crash-worker.mjs', import.meta.url)),
    dir, f.workspace, phase], { encoding: 'utf8', windowsHide: true });
  assert.equal(crash.status, phase === 'allocated' ? 71 : 72, crash.stderr);
  const terminalId = await readFile(join(dir, 'allocation'), 'utf8');
  const lead = f.makeLead('lead');
  const { tasks } = await f.board.read(lead.id);
  assert.equal(tasks.length, 1);
  const [old] = tasks;
  assert.equal(old.status, 'running');
  assert.equal(old.terminalId, phase === 'bound' ? terminalId : undefined);
  const queued = await f.create({ leadId: lead.id, write: true });
  assert.equal(queued.status, 'pending');
  const closed = [];
  let controller;
  if (process.env.DSH_PREFIX) {
    const load = name => import(pathToFileURL(join(process.env.DSH_PREFIX, 'node_modules/@deepseek-ai', name, 'lib/index.js')));
    const { Context } = await load('cordis');
    const { TerminalController } = await load('dsh-api-terminal-controller');
    const host = new Context();
    controller = new TerminalController(host, {});
    t.after(() => host.fiber.dispose());
    assert.deepEqual(controller.list(lead.id), [], 'the restarted engine owns no PTYs');
  }
  f.services.terminalController = { dshGoCreateTaskTerminal() {}, list: () => [], async close(agent, id) {
    closed.push([agent.id, id]);
    await controller?.close(agent, id);
  } };
  f.execution.cancel = createCollaborationExecution(f.ctx).cancel;
  assert.equal((await f.finish(old, 'cancel', { leadId: lead.id, requestId: 'stop' })).status, 'cancelled');
  await f.finish(old, 'cancel', { leadId: lead.id, requestId: 'stop' });
  assert.deepEqual(closed, [[lead.id, terminalId]]);
  assert.deepEqual(f.starts.map(s => s.task), [queued.id]);
});

test('new external replies wake the Lead once and only explicit completion releases the review', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const f = await fixture(t);
  const first = await f.create();
  const next = await f.create({ sourceTaskId: first.id });
  t.mock.timers.tick(3000);
  let board = await f.board.read(f.lead.id);
  assert.equal(board.tasks[0].status, 'running');
  assert.equal(board.tasks[0].result, 'Report for Review parser');
  assert.equal(board.tasks[1].status, 'pending');
  assert.equal(f.notices.length, 1);
  assert.ok(f.notices[0].content[0].text.includes(first.id));
  await f.reopen();
  await f.board.read(f.lead.id);
  t.mock.timers.tick(3000);
  board = await f.board.read(f.lead.id);
  assert.equal(board.tasks[1].id, next.id);
  assert.equal(f.notices.length, 1);
  await f.finish(first);
  assert.deepEqual(f.starts.map(s => s.task), [first.id, next.id]);
});

test('an ambiguous launch keeps the writer until a successful cleanup', async t => {
  const f = await fixture(t);
  const launch = f.execution.start, stop = f.execution.cancel;
  f.execution.start = async () => { throw Error('Allocation failed after launch'); };
  f.execution.cancel = async () => { throw Error('Allocation cleanup still pending'); };
  const first = await f.create({ write: true });
  assert.equal(first.status, 'running');
  assert.match(first.error, /Cancel/);
  const next = await f.create({ write: true });
  assert.equal(next.status, 'pending');
  f.execution.start = launch;
  f.execution.cancel = stop;
  await f.finish(first, 'cancel');
  assert.deepEqual(f.starts.map(s => s.task), [next.id]);
});

test('the lead tools use step admission, the active sandbox and plan mode; queued grants are rechecked', async t => {
  const f = await fixture(t);
  registerCollaborationTools(f.ctx, f.board);
  const exec = { agent: f.lead, callId: 'tool-call', signal: new AbortController().signal };
  const { definition, when } = f.registrations.get('collaboration_task');
  const args = { action: 'create', ...f.fields };
  f.services.agentPresets = { presetForSession: () => 'dsh-go-companion' };
  assert.equal(when(exec), false);
  delete f.services.agentPresets;
  f.lead.session.header.origin = 'subagent';
  assert.equal(when(exec), false);
  delete f.lead.session.header.origin;
  f.allowed.delete('subagent');
  await assert.rejects(definition.execute(args, exec), code('lead-required'));
  f.allowed.add('subagent');
  f.services.sandboxPolicy.resolve = () => ({ mode: 'read-only' });
  await assert.rejects(definition.execute(args, exec), code('collaboration-permission-denied'));
  f.services.sandboxPolicy.resolve = () => ({ mode: 'workspace-write' });
  await assert.rejects(definition.execute(args, exec), code('collaboration-permission-denied'));
  let approvals = 0;
  f.services.approval = { request: async request => { approvals++; assert.equal(request.agent, f.lead); return 'allowed-once'; } };
  f.services.sessionProjections = { snapshot: () => ({ values: { plan: { active: true } } }) };
  await assert.rejects(definition.execute(args, exec), code('collaboration-permission-denied'));
  delete f.services.sessionProjections;
  const before = await f.create();
  const { task } = await definition.execute({ ...args, blockedBy: [before.id] }, exec);
  assert.equal(approvals, 1);
  assert.equal(task.status, 'pending');
  f.services.sandboxPolicy.resolve = () => ({ mode: 'read-only' });
  await f.finish(before);
  assert.equal((await f.board.read(f.lead.id)).tasks.find(t => t.id === task.id).status, 'failed');
  assert.equal(f.starts.length, 1);
  assert.equal((await f.create()).status, 'running', 'the guarded human UI has independent authority');
});

async function repository(f) {
  git(f.workspace, 'init', '-q');
  await writeFile(join(f.workspace, 'tracked'), 'base');
  git(f.workspace, 'add', 'tracked');
  git(f.workspace, '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid', 'commit', '-qm', 'fixture');
}

test('a persisted Lead notice survives failed acknowledgement and host restart without loss or duplication', async t => {
  const f = await fixture(t);
  const task = await f.create();
  const result = '完整结果 '.repeat(9000) + '\nAuthorization: Bearer private-fixture';
  f.execution.transcript = async () => [{ id: 'final', kind: 'assistant', text: result }];
  let durable;
  f.services.sessions.flush = async session => {
    durable = structuredClone(session.snapshotEvents());
    return false;
  };
  await assert.rejects(f.finish(task, 'complete', { requestId: 'complete-once' }), code('lead-delivery-failed'));
  assert.equal(durable.length, 1);
  const event = durable[0].data;
  assert.deepEqual(event.source, { kind: 'dsh-go-collaboration', form: 'notice', leadId: f.lead.id, taskId: task.id,
    agent: 'codex', status: 'completed', summary: 'codex completed task: Review parser' });
  assert.ok(event.content[0].text.length > 32768);
  assert.ok(event.content[0].text.endsWith('[redacted]'));
  assert.doesNotMatch(JSON.stringify(durable), /private-fixture/);
  f.lead.session.snapshotEvents = () => durable;
  f.services.sessions.flush = async () => true;
  await f.reopen();
  await f.finish(task, 'complete', { requestId: 'complete-once' });
  await f.reopen();
  const completed = (await f.board.read(f.lead.id)).tasks[0];
  assert.equal(completed.status, 'completed');
  assert.equal(completed.result, result.replace(/Authorization:.*/, '[redacted]'));
  assert.equal(f.notices.length, 1);
  assert.equal(durable[0].data.id, 'collaboration-' + task.id + '-completed');
});

test('cleanup rejects active tasks, active terminals, dependent reviews, dirty files and primary directories', async t => {
  const f = await fixture(t);
  const primary = await f.create();
  await f.finish(primary);
  await repository(f);
  const running = await f.create({ write: true });
  const source = await f.create({ write: true });
  const review = await f.create({ sourceTaskId: source.id });
  const dirty = await f.create({ write: true });
  const live = await f.create({ write: true });
  await writeFile(join(dirty.cwd, 'untracked'), 'keep');
  await f.finish(dirty);
  await f.finish(source);
  await f.finish(live);
  f.services.terminalController.list = () => [{ id: live.terminalId, state: 'running' }];
  const preview = (await f.board.cleanupPreview(f.lead.id)).items;
  const evaluation = id => preview.find(item => item.taskId === id).evaluation;
  assert.equal(evaluation(primary.id), 'kept-primary');
  assert.equal(evaluation(running.id), 'kept-running');
  assert.equal(evaluation(source.id), 'kept-dependent-review');
  assert.equal(evaluation(review.id), 'kept-running');
  assert.equal(evaluation(dirty.id), 'kept-dirty');
  assert.equal(evaluation(live.id), 'kept-running');
  assert.equal(preview.find(item => item.taskId === dirty.id).dirty, true);
  const result = await f.board.cleanup({ leadId: f.lead.id, requestId: 'reject', taskIds: preview.map(item => item.taskId) });
  assert.ok(result.items.every(item => item.outcome === 'skipped'));
  assert.equal(await readFile(join(dirty.cwd, 'untracked'), 'utf8'), 'keep');
  assert.throws(() => f.board.cleanup({ leadId: f.lead.id, requestId: 'unsafe', taskIds: [dirty.id], force: true }), code('invalid-request'));
});

test('cleanup rechecks Git and dependencies, supports partial retry and retains transcript, result and native ID', async t => {
  const f = await fixture(t);
  await repository(f);
  const a = await f.create({ write: true });
  const b = await f.create({ write: true });
  f.execution.identity = async ({ task }) => ({ sessionId: 'native-' + task.id });
  await f.finish(a);
  await f.finish(b);
  assert.ok((await f.board.cleanupPreview(f.lead.id)).items.every(item => item.evaluation === 'removable'));
  const lateReview = await f.create({ sourceTaskId: b.id });
  const request = { leadId: f.lead.id, requestId: 'explicit-cleanup', taskIds: [a.id, b.id] };
  const first = await f.board.cleanup(request);
  assert.deepEqual(first.items.map(item => item.outcome), ['removed', 'skipped']);
  assert.equal(first.items[1].evaluation, 'kept-dependent-review');
  await assert.rejects(readFile(join(a.cwd, 'tracked')), { code: 'ENOENT' });
  await f.finish(lateReview, 'cancel');
  await writeFile(join(b.cwd, 'tracked'), 'dirty after preview');
  const second = await f.board.cleanup(request);
  assert.deepEqual(second.items.map(item => item.outcome), ['removed', 'skipped']);
  assert.equal(second.items[1].evaluation, 'kept-dirty');
  git(b.cwd, 'restore', '--', 'tracked');
  await f.reopen();
  assert.deepEqual((await f.board.cleanup(request)).items.map(item => item.outcome), ['removed', 'removed']);
  assert.deepEqual((await f.board.cleanup(request)).items.map(item => item.outcome), ['removed', 'removed']);
  const saved = (await f.board.read(f.lead.id)).tasks.find(task => task.id === a.id);
  assert.equal(saved.result, 'Report for Review parser');
  assert.equal(saved.sessionId, 'native-' + a.id);
  assert.equal((await f.board.transcript(f.lead.id, a.id)).items[0].text, saved.result);
  assert.ok(f.notices.some(notice => notice.source.taskId === a.id));
  await assert.rejects(f.board.cleanup({ ...request, taskIds: [b.id] }), code('request-conflict'));
  assert.equal(await readFile(join(f.workspace, 'tracked'), 'utf8'), 'base');
});

test('cleanup refuses redirected or unregistered worktrees and reconciles a crash after Git removal', async t => {
  const f = await fixture(t);
  await repository(f);
  const redirected = await f.create({ write: true });
  const unregistered = await f.create({ write: true });
  const removed = await f.create({ write: true });
  for (const task of [redirected, unregistered, removed]) await f.finish(task);
  const held = redirected.cwd + '-held';
  await rename(redirected.cwd, held);
  await symlink(f.workspace, redirected.cwd, process.platform === 'win32' ? 'junction' : 'dir');
  t.after(() => rm(redirected.cwd, { force: true }));
  git(f.workspace, 'worktree', 'remove', '--', unregistered.cwd);
  await mkdir(unregistered.cwd);
  await writeFile(join(unregistered.cwd, 'user-file'), 'keep');
  const store = openBoardStore(join(f.services.profileContext.dir, 'dsh-go-collaboration'));
  const checkout = store.location(removed.id).checkout;
  store.checkout(removed.id, { ...checkout, state: 'removing' });
  store.close();
  git(f.workspace, 'worktree', 'remove', '--', removed.cwd);
  await f.reopen();
  const response = await f.board.cleanup({ leadId: f.lead.id, requestId: 'recover', taskIds: [redirected.id, unregistered.id, removed.id] });
  assert.deepEqual(response.items.map(item => item.outcome), ['skipped', 'skipped', 'removed']);
  assert.equal(response.items[0].reason, 'redirected-path');
  assert.equal(response.items[1].reason, 'worktree-unregistered');
  assert.equal(await readFile(join(unregistered.cwd, 'user-file'), 'utf8'), 'keep');
  assert.equal(await readFile(join(f.workspace, 'tracked'), 'utf8'), 'base');
  assert.equal(await readFile(join(held, 'tracked'), 'utf8'), 'base');
});

test('task language option formats orchestration prompts and completion notices in zh or en', async t => {
  const f = await fixture(t);
  const zhTask = await f.create({ title: '检查路由', description: '确认删除接口权限', agent: 'codex', language: 'zh' });
  assert.equal(zhTask.language, 'zh');
  await f.finish(zhTask);
  const enTask = await f.create({ title: 'Audit route', description: 'Check delete auth', agent: 'codex', language: 'en' });
  assert.equal(enTask.language, 'en');
  await f.finish(enTask);
  assert.ok(f.notices.some(n => n.content[0].text.includes('codex 任务已完成：检查路由')));
  assert.ok(f.notices.some(n => n.content[0].text.includes('codex completed task: Audit route')));
});
