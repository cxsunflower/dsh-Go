import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';
import { pathToFileURL } from 'node:url';
import test from 'node:test';

test('pinned web host hides reserved PTY owners from legacy lists, added events and control baselines; exact RPC lookup still works', {
  skip: !process.env.DSH_PREFIX && 'Set DSH_PREFIX to a patched engine', timeout: 45000,
}, async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agent-owner-web-'));
  const observer = join(dir, 'observe.mjs');
  await writeFile(observer, `export function apply(ctx) {
    ctx.on('api-session/added', row => process.send({ added: row.sessionId }));
    process.on('message', async ({ owner }) => {
      const controller = ctx.get('sessionController');
      const stream = controller.control(new AbortController().signal);
      try {
        const baseline = (await stream.next()).value.value.projections;
        const found = await controller.resolveAgent(owner);
        process.send({ baseline: Object.keys(baseline), resolved: found.agent?.id });
      } finally { await stream.return(); }
    });
  }`);
  const patch = join(dir, 'fixture.json');
  await writeFile(patch, JSON.stringify([
    ...['session-title-llm', 'session-telemetry-otel', 'desktop-product-telemetry', 'llm-deepseek-account', 'llm-pi-ai']
      .map(id => ({ id, disabled: true })),
    { insert: [
      { id: 'dsh-go-bridge', name: new URL('../bridge/dsh-go-bridge/lib/index.js', import.meta.url).href },
      { id: 'owner-observer', name: pathToFileURL(observer).href },
    ] },
  ]));
  const env = { DSH_HOME: dir, HOME: dir, USERPROFILE: dir, CODEX_HOME: dir, GEMINI_HOME: dir, CLAUDE_CONFIG_DIR: dir,
    DSH_TELEMETRY_DISABLED: '1' };
  for (const name of ['SystemRoot', 'ComSpec', 'PATH', 'PATHEXT', 'TMP', 'TEMP', 'TMPDIR', 'LANG']) {
    if (process.env[name]) env[name] = process.env[name];
  }
  const child = spawn(process.execPath, [join(process.env.DSH_PREFIX, 'node_modules/@deepseek-ai/dsh/lib/bin.js'),
    'web', '--patch', patch, '--host', '127.0.0.1', '--port', '0', '--no-open'],
  { cwd: dir, env, windowsHide: true, stdio: ['ignore', 'pipe', 'pipe', 'ipc'] });
  const closed = once(child, 'close');
  t.after(async () => {
    child.kill();
    await closed;
    await rm(dir, { recursive: true, force: true });
  });
  const ready = Promise.withResolvers();
  const timeout = setTimeout(() => ready.reject(Error('Timed out starting isolated web host')), 25000);
  let banner = '';
  function read(chunk) {
    banner = (banner + chunk).slice(-8192);
    const url = banner.match(/http:\/\/127\.0\.0\.1:\d+\/\?token=[\w-]+/);
    if (url) ready.resolve(new URL(url[0]));
  }
  child.stdout.on('data', read);
  child.stderr.on('data', read);
  child.on('exit', code => ready.reject(Error('Isolated host exited with ' + code + ': ' +
    banner.replace(/token=[^\s]+/gi, 'token=[redacted]').slice(-1800))));
  const url = await ready.promise.finally(() => clearTimeout(timeout));
  const login = await fetch(url, { redirect: 'manual' });
  const cookie = login.headers.get('set-cookie')?.split(';')[0];
  assert.ok(cookie, 'isolated host issued a session');
  const headers = { cookie, 'content-type': 'application/json' };
  const added = [];
  child.on('message', msg => { if (msg.added) added.push(msg.added); });
  async function rpc(method, args) {
    const reply = await fetch(url.origin + '/api/' + method, { method: 'POST', headers,
      body: JSON.stringify({ type: 'client-request', rpcId: randomUUID(), method, payload: { args } }) });
    const body = await reply.json();
    assert.ok(reply.ok && body.result.ok, method + ' ' + (body.result.error?.code ?? reply.status));
    return body.result.value;
  }
  const owner = 'dsh-go-agent-owner-' + randomUUID();
  assert.equal((await rpc('session/create', { request: { sessionId: owner, cwd: dir } })).sessionId, owner);
  const base = url.origin + '/dsh-go/v1/agent-conversations';
  const create = () => fetch(base, { method: 'POST', headers,
    body: JSON.stringify({ op: 'create', requestId: 'ordinary', agent: 'dsh', cwd: dir }) }).then(r => r.json());
  const response = await create();
  assert.equal(response.version, 1, response.error?.code);
  const ordinary = response.conversation.nativeId;
  assert.equal((await create()).conversation.nativeId, ordinary);
  const list = await rpc('session/list', { _request: {} });
  assert.ok(list.items.some(i => i.sessionId === ordinary));
  assert.ok(!list.items.some(i => i.sessionId === owner));
  const history = await (await fetch(base + '?' + new URLSearchParams({ cwd: dir, agent: 'dsh' }), { headers })).json();
  assert.deepEqual(history.conversations.map(i => i.nativeId), [ordinary]);
  const observed = new Promise(resolve => child.on('message', msg => { if (msg.baseline) resolve(msg); }));
  child.send({ owner });
  const { baseline, resolved } = await observed;
  assert.ok(baseline.includes(ordinary));
  assert.ok(!baseline.includes(owner));
  assert.ok(added.includes(ordinary));
  assert.ok(!added.includes(owner));
  assert.equal(resolved, owner);
});
