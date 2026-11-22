import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join, win32 } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { test } from 'node:test';
import { pathToFileURL } from 'node:url';
import { createCollaborationExecution } from '../bridge/dsh-go-bridge/lib/collaboration/execution.js';
import { executable } from '../bridge/dsh-go-bridge/lib/collaboration/pty-command.js';
import { samePath } from '../bridge/dsh-go-bridge/lib/collaboration/pty-transcript.js';

const input = '--option "quoted text"\n雪 & | $(echo literal) %PATH%';

function env(t, name, value) {
  const previous = process.env[name];
  process.env[name] = value;
  t.after(() => { if (previous === undefined) delete process.env[name]; else process.env[name] = previous; });
}

function provider(platform = 'posix', files = ['codex', 'agy', 'claude', 'node']) {
  const available = new Set(files);
  return {
    spawnTerminal() { throw new Error('Unexpected spawn'); },
    async terminalEnvironment() { return { platform }; },
    async resolveExecutable(name) {
      if (available.has(name)) return platform === 'windows' ? win32.resolve('C:/Program Files/tools', name) : '/bin/' + name;
      throw Object.assign(new Error('Missing executable'), { name: 'SubprocessExecutableNotFoundError' });
    },
  };
}

async function fixture(t, subprocess = provider()) {
  const profile = await mkdtemp(join(tmpdir(), 'team-exec-'));
  t.after(() => rm(profile, { recursive: true, force: true }));
  const terminals = new Map();
  const controller = {
    async dshGoCreateTaskTerminal(lead, id, spec) { terminals.set(id, { id, lead, spec }); },
    async close(lead, id) { assert.equal(terminals.get(id)?.lead, lead); terminals.delete(id); },
    list(id) { return [...terminals.values()].filter(row => row.lead.id === id); },
  };
  const services = { subprocess, profileContext: { dir: profile }, terminalController: controller };
  const ctx = { get: key => services[key] };
  const lead = { id: 'lead', session: { header: { createdAt: 1234 } }, ctx };
  const execution = createCollaborationExecution(ctx);
  const cwd = join(profile, 'assigned checkout');
  await mkdir(cwd);
  async function start(agent, write = false) {
    const task = { id: randomUUID(), agent, cwd, write, title: '-p', description: input };
    Object.assign(task, await execution.start({ lead, task, cwd }));
    return { task, spec: terminals.get(task.terminalId).spec };
  }
  return { profile, execution, start, ctx, lead, cwd, services, terminals };
}

test('discovery checks fixed installed names and requires a host PTY and the pinned grant', async t => {
  const f = await fixture(t, provider('posix', ['agy', 'node', 'claude']));
  assert.deepEqual(await f.execution.agents(), ['antigravity', 'claude']);
  f.services.subprocess.capabilities = { pty: false };
  assert.deepEqual(await f.execution.agents(), []);
  delete f.services.subprocess.capabilities;
  delete f.services.terminalController.dshGoCreateTaskTerminal;
  assert.deepEqual(await f.execution.agents(), []);
  await assert.rejects(f.start('claude'), { code: 'agent-unavailable' });
});

test('review controls, literal arguments, write defaults and exact task ownership', async t => {
  const f = await fixture(t);
  for (const [id, executable, review] of [
    ['codex', 'codex', ['--sandbox', 'read-only']], ['antigravity', 'agy', ['--mode', 'plan', '--sandbox']],
    ['claude', 'claude', ['--permission-mode', 'plan']],
  ]) {
    const { task, spec } = await f.start(id);
    assert.equal(spec.argv[0], '/bin/' + executable);
    assert.equal(spec.cwd, f.cwd);
    assert.deepEqual(spec.argv.slice(-review.length - 2, -2), review);
    assert.equal(spec.argv.at(-2), id === 'antigravity' ? '--prompt-interactive' : '--');
    assert.ok(spec.argv.at(-1).includes(input));
    assert.equal(spec.argv.filter(arg => arg.includes(input)).length, 1);
    assert.equal((await f.start(id, true)).spec.argv.includes(review[0]), false);
    const replacement = { ...f.lead, session: { header: { createdAt: 1235 } } };
    await assert.rejects(f.execution.cancel({ lead: replacement, task }), { code: 'task-mismatch' });
    await assert.rejects(f.execution.transcript({ lead: f.lead, task: { ...task, id: 'other' } }), { code: 'task-mismatch' });
    await f.execution.cancel({ lead: f.lead, task });
    await assert.rejects(f.execution.start({ lead: f.lead, task, cwd: f.cwd }), { code: 'terminal-unavailable' });
  }
  await assert.rejects(f.start('cmd.exe'), { code: 'agent-unavailable' });
  await assert.rejects(f.execution.start({ lead: f.lead, cwd: f.cwd,
    task: { id: 'invalid', agent: 'codex', title: 'NUL', description: 'a\0b' } }), { code: 'invalid-request' });
});

test('Windows resolves native binaries and known npm entry points without invoking batch or PowerShell', async () => {
  const bin = 'C:\\Program Files\\tools';
  const js = win32.join(bin, 'node_modules/@openai/codex/bin/codex.js');
  const claude = win32.join(bin, 'node_modules/@anthropic-ai/claude-code/bin/claude.exe');
  const sub = provider('windows', ['agy.exe', 'node.exe', 'codex.cmd', 'claude.cmd', js, claude]);
  assert.deepEqual((await executable(sub, 'windows', 'codex')).argv, [win32.join(bin, 'node.exe'), js]);
  assert.deepEqual((await executable(sub, 'windows', 'claude')).argv, [claude]);
  assert.deepEqual((await executable(sub, 'windows', 'antigravity')).argv, [win32.join(bin, 'agy.exe')]);
  assert.equal(await executable(provider('windows', ['codex.cmd', 'node.exe']), 'windows', 'codex'), undefined);
  const broken = { async resolveExecutable() { throw new Error('execution provider disconnected'); } };
  await assert.rejects(executable(broken, 'posix', 'codex'), /disconnected/);
});

test('a failed process-tree close leaves the same terminal available for cancellation', async t => {
  const f = await fixture(t);
  const { task } = await f.start('claude');
  const controller = f.services.terminalController;
  const close = controller.close;
  const failure = new Error('process tree is still running');
  controller.close = async () => { throw failure; };
  await assert.rejects(f.execution.cancel({ lead: f.lead, task }), { code: 'terminal-close-failed', cause: failure });
  assert.ok(f.terminals.has(task.terminalId));
  controller.close = close;
  await f.execution.cancel({ lead: f.lead, task });
  assert.ok(!f.terminals.has(task.terminalId));
});

test('Windows compares ordinary and device paths for local and UNC worktrees', { skip: process.platform !== 'win32' }, () => {
  for (const path of ['C:\\Users\\test\\workshop', '\\\\server\\share\\workshop']) {
    assert.ok(samePath(path, win32.toNamespacedPath(path.toUpperCase())));
    assert.ok(samePath(win32.toNamespacedPath(path), path));
    assert.ok(!samePath(path, win32.toNamespacedPath(path + '-other')));
  }
});

async function jsonl(file, rows, suffix = '') {
  await mkdir(dirname(file), { recursive: true });
  await writeFile(file, rows.map(row => JSON.stringify(row) + '\n').join('') + suffix);
}

test('Claude reads only the minted session, projects text and tools, and recovers on a new bridge instance', async t => {
  const f = await fixture(t);
  env(t, 'CLAUDE_CONFIG_DIR', join(f.profile, 'claude'));
  const { task, spec } = await f.start('claude');
  const id = spec.argv[2];
  assert.equal(task.sessionId, id);
  const project = join(process.env.CLAUDE_CONFIG_DIR, 'projects', f.cwd.replace(/[^a-zA-Z0-9]/g, '-'));
  const row = (sessionId, type, content, uuid) => ({ sessionId, type, cwd: f.cwd, message: { content }, uuid });
  const other = randomUUID();
  await jsonl(join(project, other + '.jsonl'), [row(other, 'assistant', 'other session')]);
  const read = () => createCollaborationExecution(f.ctx).transcript({ lead: f.lead, task });
  assert.deepEqual(await read(), []);
  await jsonl(join(project, id + '.jsonl'), [
    row(id, 'user', 'question', 'u'),
    row(other, 'assistant', 'foreign row', 'x'),
    row(id, 'assistant', [{ type: 'thinking', thinking: 'private' }, { type: 'tool_use', name: 'Read', input: { token: 'private' } }], 'a'),
    row(id, 'user', [{ type: 'tool_result', content: 'private tool output' }], 'r'),
    row(id, 'assistant', [{ type: 'text', text: 'done\nCookie: private=fixture' }], 'b'),
  ], '{"incomplete":');
  const items = await read();
  assert.deepEqual(items.map(i => i.kind), ['user', 'tool', 'tool-result', 'assistant']);
  assert.deepEqual(items[1], { id: 'a-1', kind: 'tool', title: 'Read', text: '' });
  assert.equal(items.at(-1).text, 'done\n[redacted]');
  assert.doesNotMatch(JSON.stringify(items), /private|foreign/);
  await assert.rejects(f.execution.transcript({ lead: f.lead, task: { ...task, sessionId: other } }), { code: 'task-mismatch' });
});

function codexThreads(db) {
  db.exec('CREATE TABLE threads(id TEXT, cwd TEXT, rollout_path TEXT, first_user_message TEXT, source TEXT, title TEXT, updated_at INT, model TEXT)');
  return db.prepare('INSERT INTO threads(id, cwd, rollout_path, first_user_message, source, updated_at) VALUES(?,?,?,?,?,1700000000)');
}

test('Codex verifies the launch originator and worktree, then retains the exact thread ID', async t => {
  let db;
  t.after(() => db?.close());
  const f = await fixture(t);
  env(t, 'CODEX_HOME', join(f.profile, 'codex'));
  env(t, 'CODEX_SQLITE_HOME', join(f.profile, 'codex'));
  await mkdir(process.env.CODEX_HOME);
  const { task, spec } = await f.start('codex');
  const id = randomUUID();
  const read = () => f.execution.transcript({ lead: f.lead, task });
  assert.deepEqual(await read(), []);
  const rollout = id => join(process.env.CODEX_HOME, 'sessions', '2026', '10', '01', 'rollout-2026-10-01-' + id + '.jsonl');
  const path = rollout(id);
  const nativePath = p => process.platform === 'win32' ? win32.toNamespacedPath(p) : p;
  const prompt = spec.argv.at(-1);
  const originator = spec.env.CODEX_INTERNAL_ORIGINATOR_OVERRIDE;
  const sessionMeta = (id, cwd = f.cwd, patch = {}) => ({
    type: 'session_meta', payload: { id, cwd: nativePath(cwd), source: 'cli', originator, ...patch },
  });
  db = new DatabaseSync(join(process.env.CODEX_HOME, 'state_5.sqlite'));
  const insert = codexThreads(db);
  const foreign = randomUUID();
  insert.run(foreign, f.cwd, rollout(foreign), prompt, 'cli');
  await jsonl(rollout(foreign), [sessionMeta(foreign, f.cwd, { originator: 'another-launch' })]);
  const otherCwd = randomUUID();
  insert.run(otherCwd, f.profile, rollout(otherCwd), prompt, 'cli');
  await jsonl(rollout(otherCwd), [sessionMeta(otherCwd, f.profile)]);
  assert.deepEqual(await read(), []);
  insert.run(id, nativePath(f.cwd), nativePath(path), prompt, 'cli');
  const duplicate = randomUUID();
  await jsonl(path, [
    sessionMeta(id),
    { type: 'event_msg', payload: { type: 'user_message', message: 'ask' } },
    { type: 'response_item', payload: { type: 'function_call', name: 'read', arguments: 'private tool args' } },
    { type: 'event_msg', payload: { type: 'agent_message', message: 'answer' } },
  ]);
  insert.run(duplicate, f.cwd, rollout(duplicate), prompt, 'cli');
  await jsonl(rollout(duplicate), [sessionMeta(duplicate)]);
  assert.deepEqual(await read(), []);
  db.prepare('DELETE FROM threads WHERE id = ?').run(duplicate);
  assert.deepEqual((await read()).map(i => [i.kind, i.text]), [['user', 'ask'], ['tool', ''], ['assistant', 'answer']]);
  insert.run(duplicate, f.cwd, rollout(duplicate), prompt, 'cli');
  db.close();
  db = null;
  assert.equal((await read()).at(-1).text, 'answer');
  assert.deepEqual(await f.execution.transcript({ lead: f.lead, task: { ...task, cwd: f.profile } }), []);

  const event = (type, fields) => ({ type: 'event_msg', payload: { type, ...fields } });
  const completed = (type, itemId, text, phase, thread = id) => event('item_completed', {
    thread_id: thread, turn_id: 'first', item: { type, id: itemId, phase, content: [
      { type: type === 'UserMessage' ? 'text' : 'Text', text }, { type: 'private', text: 'hidden block' },
    ] },
  });
  await jsonl(path, [
    sessionMeta(id),
    event('task_started', { turn_id: 'first' }),
    { type: 'response_item', payload: { type: 'message', role: 'user', content: [{ type: 'input_text', text: 'injected context' }] } },
    event('user_message', { message: 'ask' }), completed('UserMessage', 'u', 'ask'),
    completed('Reasoning', 'r', 'private reasoning'),
    completed('AgentMessage', 'foreign', 'foreign thread', 'commentary', duplicate),
    completed('AgentMessage', 'a', 'same reply', 'commentary'), event('agent_message', { message: 'same reply' }),
    { type: 'response_item', payload: { type: 'message', role: 'assistant', content: [{ type: 'output_text', text: 'same reply' }] } },
    completed('AgentMessage', 'b', 'same reply', 'final_answer'), completed('AgentMessage', 'b', 'same reply', 'final_answer'),
    event('task_complete', { turn_id: 'first', last_agent_message: 'same reply' }),
    event('task_started', { turn_id: 'second' }), event('agent_message', { message: 'same reply' }),
  ]);
  const mixed = await read();
  assert.deepEqual(mixed.map(i => [i.kind, i.text]), [
    ['user', 'ask'], ['assistant', 'same reply'], ['assistant', 'same reply'], ['assistant', 'same reply'],
  ]);
  assert.deepEqual(mixed.slice(0, 3).map(i => i.id), ['u', 'a', 'b']);
  assert.equal(new Set(mixed.map(i => i.id)).size, 4);
  await jsonl(path, [sessionMeta(duplicate),
    { type: 'event_msg', payload: { type: 'agent_message', message: 'foreign' } }]);
  assert.deepEqual(await read(), []);
  await rm(path);
  const history = new DatabaseSync(join(process.env.CODEX_HOME, 'thread_history_1.sqlite'));
  history.exec('CREATE TABLE thread_items(thread_id TEXT, item_id TEXT, rollout_ordinal INT, item_json BLOB)');
  for (const [thread, text] of [[id, 'projected answer'], [randomUUID(), 'foreign answer']]) {
    history.prepare('INSERT INTO thread_items VALUES(?,?,?,?)').run(thread, 'msg', 3, Buffer.from(JSON.stringify({ type: 'agentMessage', text })));
  }
  history.close();
  assert.deepEqual(await read(), []);
  await jsonl(path, [sessionMeta(id)]);
  assert.deepEqual(await read(), [{ id: 'msg', kind: 'assistant', title: '', text: 'projected answer' }]);
});

test('Codex binds one user root across cli and vscode origins and excludes forks before binding', async t => {
  let db;
  t.after(() => db?.close());
  const f = await fixture(t);
  const home = join(f.profile, 'codex');
  env(t, 'CODEX_HOME', home);
  env(t, 'CODEX_SQLITE_HOME', home);
  await mkdir(home);
  const { task, spec } = await f.start('codex');
  const read = () => f.execution.transcript({ lead: f.lead, task });
  db = new DatabaseSync(join(home, 'state_5.sqlite'));
  const insert = codexThreads(db);
  const originator = spec.env.CODEX_INTERNAL_ORIGINATOR_OVERRIDE;
  async function thread(source, meta = {}) {
    const id = randomUUID();
    const path = join(home, 'sessions', 'rollout-' + id + '.jsonl');
    insert.run(id, f.cwd, path, spec.argv.at(-1), source);
    await jsonl(path, [
      { type: 'session_meta', payload: { id, cwd: f.cwd, source, originator, thread_source: 'user', ...meta } },
      { type: 'event_msg', payload: { type: 'item_completed', thread_id: id,
        item: { id: 'msg-' + id, type: 'AgentMessage', phase: 'final_answer', content: [{ type: 'Text', text: id }] } } },
    ]);
    return id;
  }
  const parent = randomUUID();
  await thread('vscode', { forked_from_id: parent });
  await thread('cli', { parent_thread_id: parent });
  await thread('vscode', { thread_source: 'subagent' });
  await thread('cli', { source: { subagent: { thread_spawn: { parent_thread_id: parent } } } });
  assert.deepEqual(await read(), []);
  const legitimate = await thread('vscode');
  const competing = await thread('cli');
  assert.deepEqual(await read(), []);
  db.prepare('DELETE FROM threads WHERE id=?').run(competing);
  assert.deepEqual(await read(), [{ id: 'msg-' + legitimate, kind: 'assistant', title: '', text: legitimate }]);
  await thread('cli');
  assert.equal((await createCollaborationExecution(f.ctx).transcript({ lead: f.lead, task }))[0].text, legitimate);
});

test('Antigravity accepts only the first conversation ID reported by this CLI in its checkout', async t => {
  const windows = process.platform === 'win32';
  const cli = windows ? provider('windows', ['agy.exe']) : provider();
  const f = await fixture(t, { ...cli, resolveExecutable: name =>
    name === (windows ? 'node.exe' : 'node') ? process.execPath : cli.resolveExecutable(name) });
  env(t, process.platform === 'win32' ? 'USERPROFILE' : 'HOME', f.profile);
  env(t, 'GEMINI_HOME', join(f.profile, 'custom Gemini home'));
  const { task, spec } = await f.start('antigravity');
  const id = randomUUID();
  const other = randomUUID();
  const { command } = JSON.parse(spec.argv[spec.argv.indexOf('--settings') + 1]).title;
  const report = (conversation_id, cwd) => new Promise((resolve, reject) => {
    // agy passes the title command as one argument to the platform shell.
    const child = execFile(windows ? process.env.ComSpec : '/bin/sh', [windows ? '/c' : '-c', command],
      { env: { ...process.env, ...spec.env }, windowsHide: true },
      (error, stdout) => error ? reject(error) : resolve(stdout));
    child.stdin.end(JSON.stringify({ conversation_id, cwd, email: 'private identity', transcript_path: 'private/path' }));
  });
  const file = id => join(process.env.GEMINI_HOME, 'antigravity-cli', 'brain', id, '.system_generated', 'logs', 'transcript.jsonl');
  await jsonl(file(other), [{ type: 'PLANNER_RESPONSE', source: 'MODEL', step_index: 1, content: 'foreign' }]);
  await report(other, f.profile);
  assert.deepEqual(await f.execution.transcript({ lead: f.lead, task }), []);
  assert.equal(await report(id, f.cwd), 'Antigravity');
  await report(other, f.cwd);
  assert.equal(await readFile(spec.env.DSH_GO_TASK_IDENTITY, 'utf8'), id);
  const agy = join(process.env.GEMINI_HOME, 'antigravity-cli');
  const summaries = new DatabaseSync(join(agy, 'conversation_summaries.db'));
  try {
    summaries.exec('CREATE TABLE conversation_summaries(conversation_id, workspace_uris, title, last_modified_time, app_data_dir, parent_conversation_id, nesting_depth)');
    summaries.prepare('INSERT INTO conversation_summaries VALUES(?,?,?,?,?,?,?)')
      .run(id, JSON.stringify([pathToFileURL(f.cwd).href]), 'Task', '2026-11-01 23:04:05+00', 'antigravity-cli', '', 0);
  } finally { summaries.close(); }
  await mkdir(join(agy, 'conversations'));
  const trajectory = new DatabaseSync(join(agy, 'conversations', id + '.db'));
  try {
    trajectory.exec('CREATE TABLE trajectory_meta(cascade_id)');
    trajectory.prepare('INSERT INTO trajectory_meta VALUES(?)').run(id);
  } finally { trajectory.close(); }
  await jsonl(file(id), [
    { type: 'USER_INPUT', source: 'USER_EXPLICIT', step_index: 1, content: '<USER_REQUEST>ask</USER_REQUEST> private workspace context' },
    { type: 'PLANNER_RESPONSE', source: 'MODEL', step_index: 2, content: 'answer', tool_calls: [{ name: 'read', args: 'private' }] },
  ]);
  const rows = await f.execution.transcript({ lead: f.lead, task });
  assert.deepEqual(rows.map(row => [row.kind, row.title, row.text]), [['user', '', 'ask'], ['assistant', '', 'answer'], ['tool', 'read', '']]);
});
