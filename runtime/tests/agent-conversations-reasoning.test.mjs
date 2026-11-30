import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { test } from 'node:test';
import { pathToFileURL } from 'node:url';
import { zstdCompressSync } from 'node:zlib';
import { createAgentAdapters } from '../bridge/dsh-go-bridge/lib/agent-conversations/adapters.js';
import { createCollaborationBoard } from '../bridge/dsh-go-bridge/lib/collaboration/board.js';
import { createCollaborationExecution } from '../bridge/dsh-go-bridge/lib/collaboration/execution.js';

const profileSecret = 'fixture-profile-reasoning-secret';

async function jsonl(path, rows, compressed = false) {
  await mkdir(dirname(path), { recursive: true });
  const data = Buffer.from(rows.map(row => JSON.stringify(row) + '\n').join(''));
  await writeFile(path + (compressed ? '.zst' : ''), compressed ? zstdCompressSync(data) : data);
}

async function setupHost(t) {
  const dir = await mkdtemp(join(tmpdir(), 'agent-reasoning-'));
  const cleanups = [];
  t.after(async () => {
    for (const fn of cleanups.reverse()) await fn();
    await rm(dir, { recursive: true, force: true });
  });
  const cwd = join(dir, 'workspace');
  const claude = join(dir, 'claude');
  const codex = join(dir, 'codex');
  const sqlite = join(dir, 'sqlite');
  const gemini = join(dir, 'gemini');
  const agy = join(gemini, 'antigravity-cli');
  for (const d of [cwd, claude, codex, sqlite, agy]) await mkdir(d, { recursive: true });

  const agents = {
    claude: { env: { CLAUDE_CONFIG_DIR: claude, FIXTURE_API_KEY: profileSecret }, model: 'default', models: ['default'] },
    codex: { env: { CODEX_HOME: codex, CODEX_SQLITE_HOME: sqlite, FIXTURE_API_KEY: profileSecret }, model: 'default', models: ['default'] },
    antigravity: { env: { GEMINI_HOME: gemini, HOME: dir, USERPROFILE: dir, FIXTURE_API_KEY: profileSecret }, model: 'default', models: ['default'] },
  };
  const profiles = join(dir, 'profiles.json');
  await writeFile(profiles, JSON.stringify({ agents }));
  const previous = process.env.DSH_GO_AGENT_PROFILES;
  process.env.DSH_GO_AGENT_PROFILES = profiles;
  cleanups.push(() => {
    if (previous === undefined) delete process.env.DSH_GO_AGENT_PROFILES;
    else process.env.DSH_GO_AGENT_PROFILES = previous;
  });

  const terminals = new Map();
  const lead = { id: 'lead-1', session: { header: { id: 'lead-1', cwd, createdAt: 1000 }, snapshotEvents: () => [] },
    inbox: { nextStep: [], nextTurn: [], claimed: [] }, steer() {} };
  const services = {
    profileContext: { dir },
    agents: new Map([[lead.id, lead]]),
    workingDirectory: { ensure: async () => cwd },
    sessions: { flush: async () => true },
    sessionController: { resolveAgent: async id => id === lead.id ? { agent: lead } : { error: { code: 'session/not-found' } } },
    terminalController: {
      async dshGoCreateTaskTerminal(owner, id, spec) { terminals.set(id, { id, owner: owner.id, spec, state: 'running' }); },
      async close(_owner, id) { terminals.delete(id); },
      list(id) { return [...terminals.values()].filter(row => row.owner === id); },
    },
    subprocess: {
      spawnTerminal() {},
      terminalEnvironment: async () => ({ platform: 'posix' }),
      resolveExecutable: async name => '/bin/' + name,
    },
  };
  const ctx = { get: key => services[key] };
  lead.ctx = ctx;

  const stateDb = new DatabaseSync(join(sqlite, 'state_5.sqlite'));
  cleanups.push(() => stateDb.close());
  stateDb.exec('CREATE TABLE threads(id, cwd, rollout_path, source, title, first_user_message, updated_at, model, originator)');

  async function addCodexThread(rows, { originator = 'codex-cli', compressed = false, threadItems = null } = {}) {
    const nativeId = randomUUID();
    const rolloutPath = join(codex, 'sessions', 'rollout-' + nativeId + '.jsonl');
    stateDb.prepare('INSERT INTO threads VALUES(?,?,?,?,?,?,?,?,?)')
      .run(nativeId, cwd, rolloutPath, 'cli', 'Codex task', 'Audit parser', 1700000100, 'default', originator);
    await jsonl(rolloutPath, [
      { type: 'session_meta', payload: { id: nativeId, cwd, source: 'cli', originator } },
      ...rows,
    ], compressed);
    if (threadItems) {
      const historyDb = new DatabaseSync(join(sqlite, 'thread_history_1.sqlite'));
      try {
        historyDb.exec('CREATE TABLE IF NOT EXISTS thread_items(thread_id TEXT, item_id TEXT, rollout_ordinal INTEGER, item_json TEXT)');
        const insert = historyDb.prepare('INSERT INTO thread_items VALUES(?,?,?,?)');
        for (const [index, entry] of threadItems.entries()) {
          insert.run(nativeId, entry.id, index + 1, JSON.stringify(entry.body));
        }
      } finally {
        historyDb.close();
      }
    }
    return nativeId;
  }

  return {
    dir, cwd, claude, codex, sqlite, agy, lead, ctx, terminals, cleanups,
    adapters: createAgentAdapters(ctx),
    execution: createCollaborationExecution(ctx),
    addCodexThread,
  };
}

test('Codex parses only documented summary_text/summary fields, preserves order, deduplicates dual records, and redacts secrets', async t => {
  const h = await setupHost(t);
  const nativeId = await h.addCodexThread([
    { type: 'event_msg', payload: { type: 'task_started', turn_id: 'turn-1' } },
    { type: 'event_msg', payload: { type: 'user_message', turn_id: 'turn-1', message: 'Check auth' } },
    // Dual representation with identical native ID (event_msg first, then response_item).
    {
      type: 'event_msg',
      payload: {
        type: 'item_completed',
        turn_id: 'turn-1',
        item: {
          type: 'Reasoning',
          id: 'rs-1',
          summary_text: [
            '**Inspecting redaction**\nFound Bearer tok_secret_abc and ' + profileSecret,
            '   ',
            '**Checking tests**\nVerifying parser coverage.',
          ],
          raw_content: ['PRIVATE RAW THINKING MUST NEVER APPEAR'],
        },
      },
    },
    {
      type: 'response_item',
      payload: {
        type: 'reasoning',
        id: 'rs-1',
        summary: [
          { type: 'summary_text', text: '**Inspecting redaction**\nFound Bearer tok_secret_abc and ' + profileSecret },
          { type: 'other_block', text: 'UNSUPPORTED SUMMARY BLOCK MUST NOT APPEAR' },
          { type: 'summary_text', text: '**Checking tests**\nVerifying parser coverage.' },
        ],
        content: [{ type: 'reasoning_text', text: 'PRIVATE RESPONSE CONTENT MUST NEVER APPEAR' }],
        encrypted_content: 'gAAAAAB_ENCRYPTED_BLOB_MUST_NEVER_APPEAR',
      },
    },
    // Tool call between reasoning steps.
    { type: 'response_item', payload: { type: 'function_call', name: 'exec_command' } },
    { type: 'response_item', payload: { type: 'function_call_output' } },
    // Legacy response_item without id paired with item_completed carrying id.
    {
      type: 'response_item',
      payload: {
        type: 'reasoning',
        summary: [
          { type: 'summary_text', text: '**Reviewing results**\nToken sk-abcdef123456 scrubbed.' },
          { type: 'text', text: 'NON SUMMARY_TEXT ENTRY IGNORED' },
        ],
        content: [{ type: 'text', text: 'GENERIC REASONING CONTENT IGNORED' }],
        encrypted_content: 'ENCRYPTED_2',
      },
    },
    {
      type: 'event_msg',
      payload: {
        type: 'item_completed',
        turn_id: 'turn-1',
        item: {
          type: 'Reasoning',
          id: 'rs-2',
          summary_text: ['**Reviewing results**\nToken sk-abcdef123456 scrubbed.'],
          raw_content: ['RAW_CONTENT_2'],
        },
      },
    },
    // Reasoning items with missing/empty summary or undocumented type produce nothing.
    {
      type: 'response_item',
      payload: {
        type: 'reasoning',
        id: 'rs-empty',
        summary: [{ type: 'summary_text', text: '   ' }],
        content: [{ type: 'reasoning_text', text: 'RAW ONLY MUST NOT EMIT PLACEHOLDER' }],
        encrypted_content: 'ENCRYPTED_ONLY',
      },
    },
    {
      type: 'response_item',
      payload: {
        type: 'magpie_reasoning',
        summary: [{ type: 'summary_text', text: 'UNDOCUMENTED PAYLOAD TYPE IGNORED' }],
      },
    },
    { type: 'event_msg', payload: { type: 'agent_message', turn_id: 'turn-1', message: 'Final verified answer.' } },
    { type: 'event_msg', payload: { type: 'task_complete', turn_id: 'turn-1' } },
  ]);

  const items = await h.adapters.transcript({ agent: 'codex', nativeId, cwd: h.cwd });
  assert.deepEqual(items, [
    { id: items[0].id, kind: 'user', title: '', text: 'Check auth' },
    {
      id: 'rs-1',
      kind: 'reasoning',
      title: '',
      text: '**Inspecting redaction**\nFound [redacted] and [redacted]\n\n**Checking tests**\nVerifying parser coverage.',
    },
    { id: items[2].id, kind: 'tool', title: 'exec_command', text: '' },
    { id: items[3].id, kind: 'tool-result', title: '', text: '' },
    {
      id: 'rs-2',
      kind: 'reasoning',
      title: '',
      text: '**Reviewing results**\nToken [redacted] scrubbed.',
    },
    { id: items[5].id, kind: 'assistant', title: '', text: 'Final verified answer.' },
  ]);

  const serialized = JSON.stringify(items);
  for (const forbidden of [
    'PRIVATE RAW',
    'PRIVATE RESPONSE',
    'ENCRYPTED',
    'UNSUPPORTED SUMMARY',
    'NON SUMMARY_TEXT',
    'GENERIC REASONING',
    'RAW_CONTENT_2',
    'RAW ONLY',
    'UNDOCUMENTED PAYLOAD',
    'tok_secret_abc',
    'sk-abcdef123456',
    profileSecret,
  ]) {
    assert.equal(serialized.includes(forbidden), false, `must not expose: ${forbidden}`);
  }
});

test('Codex supports compressed rollouts and thread_history_1.sqlite projected reasoning summaries without exposing raw content', async t => {
  const h = await setupHost(t);
  const compressedId = await h.addCodexThread([
    {
      type: 'response_item',
      payload: {
        type: 'reasoning',
        id: 'rs-zst',
        summary: [{ type: 'summary_text', text: 'Compressed summary api_key=topsecret99' }],
        content: [{ type: 'reasoning_text', text: 'RAW ZST THINKING' }],
        encrypted_content: 'ENC_ZST',
      },
    },
    { type: 'event_msg', payload: { type: 'agent_message', message: 'Done compressed.' } },
  ], { compressed: true });

  const compressedItems = await h.adapters.transcript({ agent: 'codex', nativeId: compressedId, cwd: h.cwd });
  assert.deepEqual(compressedItems.map(i => [i.id, i.kind, i.text]), [
    ['rs-zst', 'reasoning', 'Compressed summary api_key=[redacted]'],
    [compressedItems[1].id, 'assistant', 'Done compressed.'],
  ]);

  // Rollout containing only session_meta falls back to thread_history_1.sqlite thread_items.
  const sqliteId = await h.addCodexThread([], {
    threadItems: [
      { id: 'u-1', body: { type: 'userMessage', content: [{ type: 'text', text: 'Explain bug' }] } },
      { id: 'r-empty', body: { type: 'reasoning', summary: ['  '], content: ['SQLITE RAW ONLY'] } },
      { id: 'r-1', body: { type: 'reasoning', summary: ['Step 1', 'Step 2 ' + profileSecret], content: ['SQLITE RAW COT'] } },
      { id: 'a-1', body: { type: 'agentMessage', text: 'Root cause fixed.' } },
    ],
  });

  const sqliteItems = await h.adapters.transcript({ agent: 'codex', nativeId: sqliteId, cwd: h.cwd });
  assert.deepEqual(sqliteItems, [
    { id: 'u-1', kind: 'user', title: '', text: 'Explain bug' },
    { id: 'r-1', kind: 'reasoning', title: '', text: 'Step 1\n\nStep 2 [redacted]' },
    { id: 'a-1', kind: 'assistant', title: '', text: 'Root cause fixed.' },
  ]);
  assert.equal(JSON.stringify(sqliteItems).includes('SQLITE RAW'), false);
});

test('Claude Code and Antigravity never expose raw thinking, signatures, or redacted_thinking blocks', async t => {
  const h = await setupHost(t);

  // Claude Code session with thinking, redacted_thinking, text, and tool_use.
  const claudeId = randomUUID();
  const project = h.cwd.replace(/[^a-zA-Z0-9]/g, '-');
  await jsonl(join(h.claude, 'projects', project, claudeId + '.jsonl'), [
    { sessionId: claudeId, cwd: h.cwd, type: 'user', uuid: 'u1', message: { role: 'user', content: 'Inspect' } },
    {
      sessionId: claudeId,
      cwd: h.cwd,
      type: 'assistant',
      uuid: 'a1',
      message: {
        role: 'assistant',
        content: [
          { type: 'thinking', thinking: 'CLAUDE PRIVATE THINKING', signature: 'sig_private_123' },
          { type: 'redacted_thinking', data: 'ENCRYPTED_CLAUDE_DATA' },
          { type: 'tool_use', name: 'Read', input: { path: 'secret' } },
          { type: 'text', text: 'Claude visible answer' },
        ],
      },
    },
  ]);

  const claudeItems = await h.adapters.transcript({ agent: 'claude', nativeId: claudeId, cwd: h.cwd });
  assert.deepEqual(claudeItems.map(i => [i.kind, i.title, i.text]), [
    ['user', '', 'Inspect'],
    ['tool', 'Read', ''],
    ['assistant', '', 'Claude visible answer'],
  ]);
  assert.equal(claudeItems.some(i => i.kind === 'reasoning'), false);
  assert.doesNotMatch(JSON.stringify(claudeItems), /CLAUDE PRIVATE|sig_private|ENCRYPTED_CLAUDE/);

  // Antigravity session with PLANNER_RESPONSE.thinking.
  const agyId = randomUUID();
  const summaries = new DatabaseSync(join(h.agy, 'conversation_summaries.db'));
  try {
    summaries.exec('CREATE TABLE conversation_summaries(conversation_id, workspace_uris, title, last_modified_time, app_data_dir, parent_conversation_id, nesting_depth)');
    summaries.prepare('INSERT INTO conversation_summaries VALUES(?,?,?,?,?,?,?)')
      .run(agyId, JSON.stringify([pathToFileURL(h.cwd).href]), 'AGY task', '2026-11-22 10:00:00+00', 'antigravity-cli', '', 0);
  } finally {
    summaries.close();
  }
  await mkdir(join(h.agy, 'conversations'), { recursive: true });
  const trajectory = new DatabaseSync(join(h.agy, 'conversations', agyId + '.db'));
  try {
    trajectory.exec('CREATE TABLE trajectory_meta(cascade_id)');
    trajectory.prepare('INSERT INTO trajectory_meta VALUES(?)').run(agyId);
  } finally {
    trajectory.close();
  }
  await jsonl(join(h.agy, 'brain', agyId, '.system_generated', 'logs', 'transcript.jsonl'), [
    { step_index: 0, type: 'USER_INPUT', source: 'USER_EXPLICIT', status: 'DONE', content: '<USER_REQUEST>Check</USER_REQUEST>' },
    {
      step_index: 1,
      type: 'PLANNER_RESPONSE',
      source: 'MODEL',
      status: 'DONE',
      thinking: 'AGY PRIVATE RAW THOUGHT',
      content: 'AGY visible answer',
      tool_calls: [{ name: 'read_file', args: {} }],
    },
  ]);

  const agyItems = await h.adapters.transcript({ agent: 'antigravity', nativeId: agyId, cwd: h.cwd });
  assert.deepEqual(agyItems.map(i => [i.kind, i.title, i.text]), [
    ['user', '', 'Check'],
    ['assistant', '', 'AGY visible answer'],
    ['tool', 'read_file', ''],
  ]);
  assert.equal(agyItems.some(i => i.kind === 'reasoning'), false);
  assert.doesNotMatch(JSON.stringify(agyItems), /AGY PRIVATE RAW/);
});

test('collaborative Codex transcript shares reasoning summary parsing while board task result selects only assistant answers', async t => {
  const h = await setupHost(t);
  const board = createCollaborationBoard(h.ctx, h.execution);
  h.cleanups.push(() => board.dispose());

  const { task } = await board.mutate({
    leadId: h.lead.id,
    requestId: 'req-create-codex',
    action: 'create',
    title: 'Audit auth',
    description: 'Check token redaction',
    agent: 'codex',
    write: false,
  });

  const spec = h.terminals.get(task.terminalId).spec;
  const originator = spec.env.CODEX_INTERNAL_ORIGINATOR_OVERRIDE;
  assert.ok(originator);

  // Write rollout with a reasoning summary, an assistant reply, and a trailing reasoning summary.
  await h.addCodexThread([
    {
      type: 'response_item',
      payload: {
        type: 'reasoning',
        id: 'rs-before',
        summary: [{ type: 'summary_text', text: 'Planning verification steps.' }],
        encrypted_content: 'ENC_BEFORE',
      },
    },
    { type: 'event_msg', payload: { type: 'agent_message', message: 'Authoritative final answer.' } },
    {
      type: 'response_item',
      payload: {
        type: 'reasoning',
        id: 'rs-after',
        summary: [{ type: 'summary_text', text: 'Trailing summary after reply.' }],
      },
    },
  ], { originator });

  const { items } = await board.transcript(h.lead.id, task.id);
  assert.deepEqual(items.map(i => [i.id, i.kind, i.text]), [
    ['rs-before', 'reasoning', 'Planning verification steps.'],
    [items[1].id, 'assistant', 'Authoritative final answer.'],
    ['rs-after', 'reasoning', 'Trailing summary after reply.'],
  ]);

  const completed = await board.mutate({
    leadId: h.lead.id,
    requestId: 'req-complete-codex',
    action: 'complete',
    taskId: task.id,
  });
  // Task result must strictly select the assistant answer, never a reasoning summary.
  assert.equal(completed.task.result, 'Authoritative final answer.');
});
