import assert from 'node:assert/strict';
import { chmod, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { delimiter, dirname, join, resolve } from 'node:path';
import { PassThrough } from 'node:stream';
import { test } from 'node:test';
import { pathToFileURL } from 'node:url';
import { createCollaborationExecution } from '../bridge/dsh-go-bridge/lib/collaboration/execution.js';
import { createAgentAdapters } from '../bridge/dsh-go-bridge/lib/agent-conversations/adapters.js';

// The fixture replaces only the vendor CLI. Allocation, process transport, xterm,
// attachment control, output recovery, exit and cleanup are the pinned engine's.
const fixtureCLI = `#!/usr/bin/env node
const fs = require('node:fs');
const child = require('node:path').basename(process.cwd()) === 'worktree two'
  ? require('node:child_process').spawn(process.execPath, ['-e', 'setInterval(() => {}, 60000)'], { stdio: 'ignore', windowsHide: true })
  : undefined;
fs.writeFileSync('received.json', JSON.stringify({ argv: process.argv.slice(2), cwd: process.cwd(), tty: process.stdin.isTTY && process.stdout.isTTY, pid: process.pid, childPid: child?.pid }));
process.stdin.setRawMode(true);
process.stdin.on('data', chunk => {
  if (chunk.toString() === 'q') process.exit(0);
  else process.stdout.write('REPLY-' + chunk.toString() + '\\r\\n');
});
process.stdout.write('WORKER-READY\\r\\n');
`;

function attach(ctx, lead, id) {
  const input = new PassThrough({ objectMode: true });
  const cancel = new AbortController();
  const invocation = { uplink: () => input };
  const service = ctx.extend({ invocation }).get('terminalController');
  const frames = service.attach(lead, id, cancel.signal);
  const output = [];
  let sequence = 0;
  return {
    next: () => frames.next().then(frame => frame.value),
    write: data => input.write({ type: 'write', sequence: ++sequence, data }),
    async until(predicate) {
      for await (const frame of { [Symbol.asyncIterator]: () => ({ next: () => frames.next() }) }) {
        if (frame.type === 'snapshot' || frame.type === 'output') output.push(frame.screen ?? frame.data);
        if (predicate(frame, output.join(''))) return frame;
      }
      assert.fail('Terminal stream ended before the expected frame');
    },
    async detach() { input.end(); cancel.abort(); await frames.return(); },
  };
}

test('real host PTYs preserve argv, independent worktrees, attach, reconnect, exit and cancellation', {
  skip: !process.env.DSH_PREFIX && 'Set DSH_PREFIX to the patched 0.2.2-rc.1 runtime',
  timeout: 30000,
}, async t => {
  const require = createRequire(resolve(process.env.DSH_PREFIX, 'package.json'));
  const load = name => import(pathToFileURL(require.resolve('@deepseek-ai/' + name)));
  const [{ Context }, { LocalSubprocessRuntime }, { TerminalController }] = await Promise.all([
    load('cordis'), load('dsh-subprocess-local'), load('dsh-api-terminal-controller'),
  ]);
  const root = await mkdtemp(join(tmpdir(), 'collab-pty-'));
  const ctx = new Context();
  const oldPath = process.env.PATH;
  t.after(async () => {
    try { await ctx.fiber.dispose(); }
    finally { process.env.PATH = oldPath; await rm(root, { recursive: true, force: true }); }
  });
  const bin = join(root, 'cli with spaces');
  const win = process.platform === 'win32';
  const cli = win ? join(bin, 'node_modules/@openai/codex/bin/codex.js') : join(bin, 'codex');
  await mkdir(dirname(cli), { recursive: true });
  await writeFile(cli, fixtureCLI);
  if (win) await writeFile(join(bin, 'codex.cmd'), '@exit /b 93\r\n');
  else await chmod(cli, 0o755);
  process.env.PATH = [bin, dirname(process.execPath), ...(win ? [join(process.env.SystemRoot, 'System32')] : ['/usr/bin', '/bin'])].join(delimiter);
  ctx.provide('profileContext', { dir: root });
  ctx.provide('workingDirectory', { ensure: () => root });
  ctx.provide('sandboxPolicy', {});
  const subprocess = new LocalSubprocessRuntime(ctx);
  new TerminalController(ctx, {
    maxTerminals: 3, maxCols: 150, maxRows: 100, maxBufferedBytes: 128 * 1024, maxInputBytes: 4096,
    scrollback: 200, disposeGraceMs: 1500, unattendedTimeoutMs: 0, cleanupRetryMs: 5000, activityPollIntervalMs: 30000,
  });
  const controller = ctx.get('terminalController');
  const execution = createCollaborationExecution(ctx);
  const lead = { id: 'lead', ctx, session: { header: { createdAt: 42 } } };
  const description = '--unknown "two words"\n雪 %PATH% & (one) | $(echo literal) \\"end"';
  async function start(id) {
    const cwd = join(root, 'worktree ' + id);
    await mkdir(cwd);
    const task = { id, agent: 'codex', title: '--version', description, cwd, write: false };
    const args = { lead, task, cwd };
    const [first, duplicate] = await Promise.all([execution.start(args), execution.start(args)]);
    assert.deepEqual(first, duplicate);
    return Object.assign(task, first);
  }
  const a = await start('one'), b = await start('two');
  assert.notEqual(a.terminalId, b.terminalId);
  assert.equal(controller.list(lead.id).length, 2);
  for (const info of controller.list(lead.id)) assert.deepEqual(info.shell.args, []);
  const first = attach(ctx, lead, a.terminalId);
  const second = attach(ctx, lead, b.terminalId);
  t.after(() => Promise.all([first.detach(), second.detach()]));
  const ready = (_, screen) => screen.includes('WORKER-READY');
  await Promise.all([first.until(ready), second.until(ready)]);
  for (const task of [a, b]) {
    const received = JSON.parse(await readFile(join(task.cwd, 'received.json'), 'utf8'));
    assert.equal(received.cwd, task.cwd);
    assert.equal(received.tty, true);
    assert.deepEqual(received.argv.slice(0, -1), ['--no-daemon', '--sandbox', 'read-only', '--']);
    assert.equal(received.argv.at(-1), ['Collaboration task ' + task.id, task.title, description,
      'Review only. Leave workspace files unchanged.'].join('\n\n'));
  }
  first.write('A'); second.write('B');
  await Promise.all([first.until((_, s) => s.includes('REPLY-A')), second.until((_, s) => s.includes('REPLY-B'))]);
  await first.detach();
  const again = attach(ctx, lead, a.terminalId);
  t.after(() => again.detach());
  const snapshot = await again.next();
  assert.equal(snapshot.writable, true);
  assert.match(snapshot.screen, /REPLY-A/);
  assert.doesNotMatch(snapshot.screen, /REPLY-B/);
  const foreign = { ...lead, id: 'foreign' };
  assert.throws(() => attach(ctx, foreign, a.terminalId), /no longer exists/);
  again.write('q');
  await again.until(frame => frame.type === 'state' && frame.info.state === 'exited' && !frame.writable);
  again.write('x');
  await again.until(frame => frame.type === 'ack' && frame.refusal === 'not-running');
  await execution.cancel({ lead, task: a });
  await execution.cancel({ lead, task: a });
  const { pid, childPid } = JSON.parse(await readFile(join(b.cwd, 'received.json'), 'utf8'));
  assert.ok(childPid > 0);
  if (win) {
    const [running] = subprocess.terminals;
    assert.equal(running.pid, pid);
    // Withhold signals to the live fixture child once. The pinned provider must
    // observe the survivor, retain the terminal, and terminate it on real retry.
    const signalMembers = running.signalMembers;
    running.signalMembers = (members, signal) => signalMembers.call(running, members.filter(m => m.pid !== childPid), signal);
    try {
      await assert.rejects(execution.cancel({ lead, task: b }), error =>
        error.code === 'terminal-close-failed' && error.cause.message.includes(String(childPid)));
      assert.doesNotThrow(() => process.kill(childPid, 0));
      assert.ok(controller.list(lead.id).some(row => row.id === b.terminalId));
    } finally {
      running.signalMembers = signalMembers;
    }
  }
  await execution.cancel({ lead, task: b });
  for (const stopped of [pid, childPid]) assert.throws(() => process.kill(stopped, 0), { code: 'ESRCH' });
  assert.deepEqual(controller.list(lead.id), []);
  const immediate = await start('immediate');
  const [handle] = subprocess.terminals;
  await execution.cancel({ lead, task: immediate });
  assert.ok(handle.pid > 0, 'cleanup acquired the identity of the spawned process');
  assert.throws(() => process.kill(handle.pid, 0), { code: 'ESRCH' });
  await execution.cancel({ lead, task: immediate });
  await assert.rejects(controller.create(lead, { id: a.terminalId, cols: 80, rows: 30, argv: ['anything'] },
    new AbortController().signal), /Task terminals/);

  const cwd = join(root, 'standalone');
  await mkdir(cwd);
  const standalone = { ...lead, id: 'standalone-owner', session: { header: { cwd, createdAt: 42 } } };
  const profiles = join(root, 'profiles.json');
  await writeFile(profiles, JSON.stringify({ agents: { codex: { env: { CODEX_HOME: root }, models: ['fixture'] } } }));
  const previous = process.env.DSH_GO_AGENT_PROFILES;
  process.env.DSH_GO_AGENT_PROFILES = profiles;
  t.after(() => {
    if (previous === undefined) delete process.env.DSH_GO_AGENT_PROFILES;
    else process.env.DSH_GO_AGENT_PROFILES = previous;
  });
  const adapters = createAgentAdapters(ctx);
  const launch = { lead: standalone, id: 'launch', agent: 'codex', cwd, model: 'fixture', prompt: description };
  const reserved = adapters.terminalId(launch);
  await assert.rejects(controller.create(standalone, { id: reserved, cols: 80, rows: 30 },
    new AbortController().signal), /Task terminals/);
  assert.equal((await adapters.start(launch)).terminalId, reserved);
  const live = attach(ctx, standalone, reserved);
  try {
    await live.until(ready);
    const received = JSON.parse(await readFile(join(cwd, 'received.json'), 'utf8'));
    assert.equal(received.tty, true);
    assert.equal(received.cwd, cwd);
    assert.deepEqual(received.argv, ['--model', 'fixture', '--no-daemon', '--', description]);
    assert.deepEqual(controller.list(standalone.id)[0].shell.args, []);
  } finally {
    await live.detach();
    await controller.close(standalone, reserved);
  }
});
