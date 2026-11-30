import assert from 'node:assert/strict';
import { randomBytes, randomUUID } from 'node:crypto';
import { mkdir, mkdtemp, readFile, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { test } from 'node:test';
import { pathToFileURL } from 'node:url';
import { zstdCompressSync } from 'node:zlib';
import { createAgentAdapters } from '../bridge/dsh-go-bridge/lib/agent-conversations/adapters.js';
import { createAgentConversations } from '../bridge/dsh-go-bridge/lib/agent-conversations/service.js';
import { deleteProviderSession } from '../bridge/dsh-go-bridge/lib/agent-conversations/provider-stores.js';
import { openCodexRoot, readCodexRoot } from '../bridge/dsh-go-bridge/lib/collaboration/pty-transcript.js';

const prompt = '--model "two words"\n  雪 & | $(echo literal) %PATH%  ';
const secret = 'private-fixture-credential';
async function fixture(t) {
  const dir = await mkdtemp(join(tmpdir(), 'agent-adapters-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const cwd = join(dir, 'a.b'), other = join(dir, 'a-b');
  const claude = join(dir, 'claude'), codex = join(dir, 'codex'), sqlite = join(dir, 'sqlite'), gemini = join(dir, 'gemini');
  const agy = join(gemini, 'antigravity-cli');
  for (const d of [cwd, other, claude, codex, sqlite, agy]) await mkdir(d, { recursive: true });
  const agents = {};
  for (const [agent, env] of Object.entries({
    claude: { CLAUDE_CONFIG_DIR: claude }, codex: { CODEX_HOME: codex, CODEX_SQLITE_HOME: sqlite },
    antigravity: { GEMINI_HOME: gemini, HOME: dir, USERPROFILE: dir },
  })) agents[agent] = { env: { ...env, FIXTURE_API_KEY: secret }, model: 'default', models: ['default', 'other'] };
  const profiles = join(dir, 'profiles.json');
  await writeFile(profiles, JSON.stringify({ agents }));
  const previous = process.env.DSH_GO_AGENT_PROFILES;
  process.env.DSH_GO_AGENT_PROFILES = profiles;
  t.after(() => {
    if (previous === undefined) delete process.env.DSH_GO_AGENT_PROFILES;
    else process.env.DSH_GO_AGENT_PROFILES = previous;
  });
  const calls = [];
  const services = { profileContext: { dir }, terminalController: {
    dshGoCreateTaskTerminal(lead, id, spec) { calls.push({ id, spec }); },
    list() { return []; },
  }, subprocess: { spawnTerminal() {}, terminalEnvironment: () => ({ platform: 'posix' }),
    resolveExecutable: name => '/bin/' + name } };
  const ctx = { get: k => services[k] };
  const lead = { id: 'owner', ctx, session: { header: { cwd, createdAt: 1 } } };
  const adapters = createAgentAdapters(ctx);
  const launch = (agent, extra) => ({ lead, agent, cwd, id: randomUUID(), ...extra });
  return { dir, cwd, other, claude, codex, sqlite, agy, calls, services, profiles, adapters, launch, ctx };
}

async function jsonl(path, rows, compressed = false) {
  await mkdir(dirname(path), { recursive: true });
  const data = Buffer.from(rows.map(row => JSON.stringify(row) + '\n').join(''));
  await writeFile(path + (compressed ? '.zst' : ''), compressed ? zstdCompressSync(data) : data);
}

test('catalog and launch keep host settings private, allocate reserved PTYs and preserve the entire first prompt', async t => {
  const f = await fixture(t);
  const catalog = await f.adapters.catalog();
  assert.deepEqual(catalog.map(a => a.id).sort(), ['antigravity', 'claude', 'codex']);
  for (const row of catalog) {
    assert.deepEqual(row.models, ['default', 'other']);
    assert.ok(row.chat && row.cli);
    assert.doesNotMatch(JSON.stringify(row), /credential|CONFIG_DIR|HOME|API_KEY/);
    const req = f.launch(row.id, { prompt, model: 'other' });
    const first = await f.adapters.start(req);
    assert.equal(f.adapters.terminalId(req), first.terminalId);
    assert.deepEqual(await f.adapters.start(req), first);
    const { argv, cwd, env } = f.calls.at(-1).spec;
    assert.equal(cwd, f.cwd);
    assert.equal(env.FIXTURE_API_KEY, secret);
    assert.match(first.terminalId, /^dsh-go-task-agent-[0-9a-f]{64}$/);
    assert.equal(argv[0], '/bin/' + (row.id === 'antigravity' ? 'agy' : row.id));
    assert.equal(argv.at(-1), prompt);
    assert.equal(argv.at(-2), row.id === 'antigravity' ? '--prompt-interactive' : '--');
    assert.equal(argv[argv.indexOf('--model') + 1], 'other');
    assert.equal(argv.includes(secret), false);
    await assert.rejects(f.adapters.start({ ...req, cwd: f.other }), { code: 'workspace-mismatch' });
    await assert.rejects(f.adapters.start({ ...req, nativeId: 'latest' }), { code: 'resume-unavailable' });
    await assert.rejects(f.adapters.start({ ...req, model: 'unknown' }), { code: 'invalid-request' });
    await assert.rejects(f.adapters.start({ ...req, prompt: 'bad\0prompt' }), { code: 'invalid-request' });
  }
  f.services.subprocess.capabilities = { pty: false };
  assert.deepEqual(await f.adapters.catalog(), []);
  await assert.rejects(f.adapters.start(f.launch('claude')), { code: 'agent-unavailable' });
});

test('the service can recover an allocated standalone PTY after a lost launch reply', async t => {
  let service;
  t.after(() => service?.dispose());
  const f = await fixture(t), agents = new Map(), sessions = new Map();
  f.services.agents = agents;
  f.services.sessionController = {
    create({ sessionId, cwd }) {
      sessions.set(sessionId, { id: sessionId, ctx: f.ctx, session: { header: { cwd, createdAt: 1 } } });
      agents.set(sessionId, sessions.get(sessionId));
      return { sessionId };
    },
    resolveAgent: id => sessions.has(id) ? { agent: sessions.get(id) } : { error: { code: 'session/not-found' } },
    list: () => ({ items: [] }),
  };
  const terminals = [];
  f.services.terminalController = {
    list: owner => terminals.filter(row => row.owner === owner),
    dshGoCreateTaskTerminal(lead, id, program) {
      assert.equal(program.argv.at(-1), prompt);
      terminals.push({ id, owner: lead.id, state: 'running' });
      throw new Error('Lost reply');
    },
  };
  service = createAgentConversations(f.ctx, f.adapters);
  const request = { op: 'create', requestId: randomUUID(), agent: 'codex', cwd: f.cwd, prompt };
  await assert.rejects(service.mutate(request), { code: 'terminal-start-failed' });
  await service.dispose();
  service = createAgentConversations(f.ctx, createAgentAdapters(f.ctx));
  const { conversation } = await service.mutate(request);
  assert.equal(terminals.length, 1);
  assert.equal(conversation.terminalId, terminals[0].id);
  assert.equal(conversation.ownerSessionId, terminals[0].owner);
});

test('relative or malformed host profile fails without disclosing its contents or using the default home', async t => {
  const f = await fixture(t);
  await writeFile(f.profiles, JSON.stringify({ agents: { codex: { env: { CODEX_HOME: f.codex } } } }));
  assert.deepEqual((await f.adapters.catalog()).map(row => row.id), ['codex']);
  await assert.rejects(f.adapters.start(f.launch('claude')), { code: 'agent-unavailable' });
  for (const json of ['{' + secret, JSON.stringify({ agents: { codex: { env: { CODEX_HOME: './' + secret } } } }),
    JSON.stringify({ agents: { codex: { env: { FIXTURE_API_KEY: secret }, model: secret } } })]) {
    await writeFile(f.profiles, json);
    await assert.rejects(f.adapters.catalog(), e => e.code === 'agent-profile-invalid' && !e.message.includes(secret));
  }
  process.env.DSH_GO_AGENT_PROFILES = 'relative.json';
  await assert.rejects(f.adapters.start(f.launch('codex')), { code: 'agent-profile-invalid' });
  assert.equal(f.calls.length, 0);
});

test('Claude resolves punctuation collisions against native session records and resumes only the exact workspace ID', async t => {
  const f = await fixture(t);
  const req = f.launch('claude');
  const { nativeId } = await f.adapters.start(req);
  const foreign = randomUUID();
  const projects = join(f.claude, 'projects');
  const dir = join(projects, f.cwd.replace(/[^a-zA-Z0-9]/g, '-'));
  function row(id, cwd, content) { return { sessionId: id, type: 'user', cwd, message: { content } }; }
  await jsonl(join(dir, nativeId + '.jsonl'), [row(nativeId, f.cwd, 'ask ' + secret), row(nativeId, f.other, 'foreign')]);
  await jsonl(join(dir, foreign + '.jsonl'), [row(foreign, f.other, 'foreign')]);
  // A store directory junction must not import arbitrary files into history.
  const target = join(f.dir, 'redirected');
  await jsonl(join(target, randomUUID() + '.jsonl'), [row(foreign, f.cwd, 'redirected')]);
  await symlink(target, join(projects, 'redirected'), 'junction');
  const q = { agent: 'claude', cwd: f.cwd, nativeId };
  assert.equal((await f.adapters.history(q)).length, 1);
  assert.deepEqual((await f.adapters.transcript(q)).map(i => i.text), ['ask [redacted]']);
  assert.equal(await createAgentAdapters(f.ctx).identity(req), nativeId);
  assert.deepEqual(await f.adapters.transcript({ ...q, nativeId: foreign }), []);
  await assert.rejects(f.adapters.start({ ...req, nativeId: foreign }), { code: 'resume-unavailable' });
  await f.adapters.start(f.launch('claude', { nativeId }));
  assert.deepEqual(f.calls.at(-1).spec.argv.slice(1), ['--resume', nativeId]);
});

test('Codex verifies the rollout, handles compressed history and binds identical prompts by launch originator', async t => {
  let db;
  t.after(() => db?.close());
  const f = await fixture(t);
  db = new DatabaseSync(join(f.sqlite, 'state_5.sqlite'));
  db.exec('CREATE TABLE threads(id, cwd, rollout_path, source, title, first_user_message, updated_at, model, originator)');
  const req = f.launch('codex', { prompt });
  assert.equal((await f.adapters.start(req)).nativeId, undefined);
  const marker = f.calls.at(-1).spec.env.CODEX_INTERNAL_ORIGINATOR_OVERRIDE;
  async function add(originator, overrides = {}, directory = f.codex) {
    const id = randomUUID(), path = join(directory, 'sessions', 'rollout-' + id + '.jsonl');
    db.prepare('INSERT INTO threads VALUES(?,?,?,?,?,?,?,?,?)').run(id, f.cwd, path, 'cli', prompt, prompt, 1700000000, 'codex-model', originator);
    await jsonl(path, [{ type: 'session_meta', payload: { id, cwd: f.cwd, source: 'cli', originator, ...overrides } },
      { type: 'event_msg', payload: { type: 'agent_message', thread_id: id, message: 'answer ' + secret } }], true);
    return id;
  }
  const samePrompt = await add('other');
  await add(marker, { parent_thread_id: samePrompt });
  await add(marker, { cwd: f.other });
  await add(marker, { originator: 'another-launch' });
  await add(marker, {}, f.dir);
  const redirected = await add(marker, {}, f.dir);
  const link = join(f.codex, 'sessions', 'redirected');
  await symlink(join(f.dir, 'sessions'), link, 'junction');
  db.prepare('UPDATE threads SET rollout_path = ? WHERE id = ?').run(join(link, 'rollout-' + redirected + '.jsonl'), redirected);
  assert.equal(await f.adapters.identity(req), undefined);
  const nativeId = await add(marker);
  assert.equal(await f.adapters.identity(req), nativeId);
  await add(marker);
  assert.equal(await createAgentAdapters(f.ctx).identity(req), nativeId);
  const q = { agent: 'codex', nativeId, cwd: f.cwd };
  assert.deepEqual((await f.adapters.transcript(q)).map(i => i.text), ['answer [redacted]']);
  assert.deepEqual(await f.adapters.transcript({ ...q, cwd: f.other }), []);
  await f.adapters.start(f.launch('codex', { nativeId }));
  assert.deepEqual(f.calls.at(-1).spec.argv.slice(-2), ['resume', nativeId]);
  assert.equal(f.calls.at(-1).spec.env.CODEX_INTERNAL_ORIGINATOR_OVERRIDE, undefined);
});

test('a compressed header scan releases an active decoder before the rollout is closed or read again', async t => {
  const f = await fixture(t);
  const id = randomUUID(), path = join(f.codex, 'sessions', 'rollout-' + id + '.jsonl');
  const thread = { id, source: 'cli', rollout_path: path };
  await jsonl(path, [{ type: 'session_meta', payload: { id, cwd: f.cwd, source: 'cli' } },
    { type: 'ignored', data: randomBytes(256 * 1024).toString('base64') },
    { type: 'event_msg', payload: { type: 'agent_message', message: 'end' } }], true);
  await Promise.all(Array.from({ length: 16 }, async (_, i) => {
    const root = await openCodexRoot(f.codex, thread, f.cwd);
    try {
      assert.equal(root.id, id);
      if (i === 0) assert.equal((await readCodexRoot(root, f.sqlite)).at(-1).text, 'end');
    } finally { await root.handle.close(); }
  }));
});

test('Codex provider delete removes the index and exact verified plain or compressed rollout', async t => {
  let db;
  t.after(() => db?.close());
  const f = await fixture(t);
  db = new DatabaseSync(join(f.sqlite, 'state_5.sqlite'));
  db.exec('CREATE TABLE threads(id TEXT PRIMARY KEY, cwd, rollout_path, source)');
  const index = db.prepare('INSERT INTO threads VALUES(?,?,?,?)');
  const profile = { root: f.codex, dbDir: f.sqlite };
  for (const [compressed, source] of [[false, 'cli'], [true, 'vscode']]) {
    await t.test(compressed ? 'compressed' : 'plain', async () => {
      const id = randomUUID(), path = join(f.codex, 'sessions', 'rollout-' + id + '.jsonl');
      const file = compressed ? path + '.zst' : path;
      index.run(id, f.cwd, path, source);
      await jsonl(path, [{ type: 'session_meta', payload: { id, cwd: f.cwd, source } }], compressed);
      await deleteProviderSession('codex', profile, { cwd: f.cwd, nativeId: id });
      assert.equal(db.prepare('SELECT id FROM threads WHERE id = ?').get(id), undefined);
      await assert.rejects(readFile(file), { code: 'ENOENT' });
      await deleteProviderSession('codex', profile, { cwd: f.cwd, nativeId: id });
    });
  }
});

test('Codex provider delete preserves foreign, forked, and mismatched rollout files', async t => {
  let db;
  t.after(() => db?.close());
  const f = await fixture(t);
  db = new DatabaseSync(join(f.sqlite, 'state_5.sqlite'));
  db.exec('CREATE TABLE threads(id TEXT PRIMARY KEY, cwd, rollout_path, source)');
  const index = db.prepare('INSERT INTO threads VALUES(?,?,?,?)');
  const profile = { root: f.codex, dbDir: f.sqlite };
  const foreignRoot = join(f.dir, 'foreign');
  await mkdir(join(foreignRoot, 'sessions'), { recursive: true });
  await mkdir(join(f.codex, 'sessions'), { recursive: true });
  const linked = join(f.codex, 'sessions', 'redirected');
  await symlink(join(foreignRoot, 'sessions'), linked, 'junction');
  for (const [directory, overrides] of [
    [join(foreignRoot, 'sessions'), {}], [linked, {}],
    [join(f.codex, 'sessions'), { parent_thread_id: randomUUID() }],
    [join(f.codex, 'sessions'), { cwd: f.other }],
    [join(f.codex, 'sessions'), { id: randomUUID() }],
    [join(f.codex, 'sessions'), { source: 'vscode' }],
  ]) {
    const id = randomUUID(), path = join(directory, 'rollout-' + id + '.jsonl');
    index.run(id, f.cwd, path, 'cli');
    await jsonl(path, [{ type: 'session_meta', payload: { id, cwd: f.cwd, source: 'cli', ...overrides } }]);
    const before = await readFile(path);
    await deleteProviderSession('codex', profile, { cwd: f.cwd, nativeId: id });
    assert.deepEqual(await readFile(path), before);
    assert.equal(db.prepare('SELECT id FROM threads WHERE id = ?').get(id)?.id, id);
  }
});

test('Antigravity requires a single native workspace and its actual CLI trajectory; callback identity survives restart', async t => {
  let db;
  t.after(() => db?.close());
  const f = await fixture(t);
  db = new DatabaseSync(join(f.agy, 'conversation_summaries.db'));
  db.exec('CREATE TABLE conversation_summaries(conversation_id, workspace_uris, title, last_modified_time, app_data_dir, parent_conversation_id, nesting_depth)');
  await mkdir(join(f.agy, 'conversations'));
  async function add(paths, app = 'antigravity-cli', trajectory = true) {
    const id = randomUUID();
    db.prepare('INSERT INTO conversation_summaries VALUES(?,?,?,?,?,?,?)').run(id, JSON.stringify(paths.map(p => pathToFileURL(p).href)),
      'ask ' + secret, '2026-11-01 23:04:05.123456+00', app, '', 0);
    if (trajectory) {
      const store = new DatabaseSync(join(f.agy, 'conversations', id + '.db'));
      store.exec('CREATE TABLE trajectory_meta(cascade_id)');
      store.prepare('INSERT INTO trajectory_meta VALUES(?)').run(id);
      store.close();
    }
    return id;
  }
  const nativeId = await add([f.cwd]), other = await add([f.other]);
  await add([f.other, f.cwd]); await add([f.cwd], 'antigravity'); await add([f.cwd], undefined, false);
  const req = f.launch('antigravity');
  await f.adapters.start(req);
  const env = f.calls.at(-1).spec.env;
  await writeFile(env.DSH_GO_TASK_IDENTITY, nativeId);
  const path = join(f.agy, 'brain', nativeId, '.system_generated/logs/transcript.jsonl');
  await jsonl(path, [{ step_index: 0, type: 'USER_INPUT', source: 'USER_EXPLICIT', content: '<USER_REQUEST>ask</USER_REQUEST>private context' },
    { step_index: 1, type: 'PLANNER_RESPONSE', source: 'MODEL', content: 'answer ' + secret }]);
  const q = { agent: 'antigravity', cwd: f.cwd, nativeId };
  assert.deepEqual((await f.adapters.history(q)).map(r => [r.nativeId, r.title]), [[nativeId, 'ask [redacted]']]);
  assert.equal(await createAgentAdapters(f.ctx).identity(req), nativeId);
  assert.deepEqual((await f.adapters.transcript(q)).map(i => i.text), ['ask', 'answer [redacted]']);
  await assert.rejects(f.adapters.start({ ...req, nativeId: other }), { code: 'resume-unavailable' });
  await f.adapters.start(f.launch('antigravity', { nativeId }));
  assert.deepEqual(f.calls.at(-1).spec.argv.slice(1), ['--conversation', nativeId]);
});
