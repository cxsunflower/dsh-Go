import assert from 'node:assert/strict';
import { join } from 'node:path';
import test from 'node:test';
import { createCollaborationBoard } from '../bridge/dsh-go-bridge/lib/collaboration/board.js';
import { registerCollaborationTools } from '../bridge/dsh-go-bridge/lib/collaboration/routes.js';
import { createFixture } from './fixtures/companion-recall-engine.mjs';

test('pinned engine creates a continuable direct child, persists its transcript and delivers its result to its Lead', {
  skip: !process.env.DSH_PREFIX && 'Set DSH_PREFIX to the pinned runtime', timeout: 45000,
}, async t => {
  const f = await createFixture({ withRecall: false });
  let board, toolSet;
  t.after(async () => { toolSet?.dispose(); await board?.dispose(); await f.dispose(); });
  const { ctx } = f;
  const mount = async (name, config) => {
    const plugin = await f.engine.load(name);
    await ctx.plugin(plugin.default ?? plugin, config).await();
  };
  await mount('dsh-fs-local', { cwd: f.home });
  await mount('dsh-working-directory', { defaultDirectory: f.home });
  await mount('dsh-session-persistence-jsonl', { root: join(f.home, 'sessions'), compression: 'none' });
  const { SessionQueryEngine } = await f.engine.load('dsh-session-query');
  await ctx.plugin(SessionQueryEngine).await();
  await mount('dsh-subagent', { maxDepth: 1, maxActiveSubagents: 2 });
  await mount('dsh-subagent-spawn-in-process', { providerName: 'spawn' });
  await mount('dsh-tool-subagent', { provider: 'spawn', toolName: 'subagent' });
  const externalReply = 'External worker verified the assigned change';
  board = createCollaborationBoard(ctx, {
    agents: async () => ['codex'],
    start: async () => ({ terminalId: 'fixture-terminal', sessionId: 'fixture-native-thread' }),
    cancel: async () => {},
    transcript: async () => [{ id: 'reply', kind: 'assistant', title: '', text: externalReply }],
  });
  registerCollaborationTools(ctx, board);
  const { agent: lead } = await f.createAgent('native-test-lead', { preset: 'ordinary' });
  const signal = new AbortController().signal;
  toolSet = await ctx.tools.resolve({ agent: lead, signal });
  const taskTool = ctx.tools.executable('collaboration_task', lead, toolSet);
  assert.ok(taskTool, 'delegating Lead sees the registered collaboration tool in the actual model step');
  const { task } = await taskTool.execute({ action: 'create', agent: 'dsh', title: 'inspect', description: 'Reply with findings' },
    { agent: lead, signal, callId: 'native-create', toolSet });
  assert.equal(task.status, 'running', task.error);
  assert.equal(task.sessionId, task.id);
  await ctx.subagents.waitForChildren(lead);
  await lead.whenIdle();
  const query = await ctx.sessionQuery.observeSession(task.sessionId, { projectionMode: 'none' });
  try {
    assert.equal(query.header.parentSession, lead.id);
    assert.ok(query.events.some(e => e.type === 'subagent/descriptor' && e.data.mode === 'continuable'));
  } finally { query[Symbol.dispose](); }
  const items = (await board.transcript(lead.id, task.id)).items;
  assert.ok(items.some(i => i.kind === 'assistant' && i.text === 'Synthetic fixture reply'));
  assert.ok(lead.session.snapshotEvents().some(e => e.type === 'user/message' && e.data.source.kind === 'subagent-settled'
    && e.data.source.senderSessionId === task.sessionId));
  const waiting = await board.mutate({ leadId: lead.id, action: 'create', requestId: 'wait', title: 'next', agent: 'dsh',
    description: 'Wait for approval', blockedBy: [task.id] });
  assert.equal(waiting.task.status, 'pending');
  await board.mutate({ leadId: lead.id, action: 'cancel', taskId: waiting.task.id, requestId: 'cancel-wait' });
  const done = await board.mutate({ leadId: lead.id, action: 'complete', taskId: task.id, requestId: 'accept' });
  assert.equal(done.task.status, 'completed');
  assert.equal(done.task.result, 'Synthetic fixture reply');

  const { task: external } = await board.mutate({ leadId: lead.id, action: 'create', requestId: 'external',
    title: 'Verify changes', description: 'Check the result', agent: 'codex' });
  const completed = { leadId: lead.id, action: 'complete', taskId: external.id, requestId: 'external-done' };
  await board.mutate(completed);
  await board.mutate(completed);
  await lead.whenIdle();
  await ctx.sessions.flush(lead.session);
  const reader = await ctx.sessionPersistence.open(lead.id, 'read');
  try {
    const { events } = await reader.read();
    const reports = events.filter(e => e.type === 'user/message' && e.data.source.kind === 'dsh-go-collaboration');
    assert.equal(reports.length, 1);
    assert.deepEqual(reports[0].data.source, {
      kind: 'dsh-go-collaboration', form: 'notice', leadId: lead.id, taskId: external.id, agent: 'codex',
      status: 'completed', summary: 'codex completed task: Verify changes',
    });
    assert.ok(reports[0].data.content.some(part => part.type === 'text' && part.text.includes(externalReply)));
  } finally { await reader.close(); }
});
