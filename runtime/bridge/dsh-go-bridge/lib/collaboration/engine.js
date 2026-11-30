// The bridge also loads by absolute path on mobile. Use host-owned services
// here so child creation, cancellation and cold reads use the *same* engine.
export class BoardError extends Error {
  constructor(status, code, message) {
    super(message);
    this.status = status;
    this.code = code;
  }
}

export const invalid = message => new BoardError(400, 'invalid-request', message);
export const identifier = s => typeof s === 'string' && !!s.trim() && s.length <= 256 && !/[\u0000-\u001f\u007f]/.test(s);
export const ownerOf = lead => JSON.stringify([lead.id, lead.session.header.createdAt]);

export async function resolveLead(ctx, id, caller) {
  if (!identifier(id)) throw invalid('An existing Lead session ID is required');
  const { agent, error } = await ctx.get('sessionController').resolveAgent(id);
  if (error && error.code !== 'session/not-found') {
    throw new BoardError(409, 'lead-unavailable', 'The engine could not open this Lead');
  }
  if (!agent || agent.id !== id || agent.session.header.origin === 'subagent' || agent.session.header.delegationDepth > 0) {
    throw new BoardError(404, 'lead-not-found', 'Lead session not found');
  }
  if (ctx.get('agents').get(id) !== agent || agent.dshGoDeleting || (caller && caller !== agent)) {
    throw new BoardError(403, 'lead-mismatch', 'This caller does not own the Lead session');
  }
  return agent;
}

export function nativeAvailable(ctx) {
  const subagents = ctx.get('subagents');
  return typeof subagents?.getProvider?.('spawn')?.prepareContinuable === 'function'
    && typeof subagents.startActivation === 'function' && !!ctx.get('sessionPersistence');
}

export function startNative(ctx, lead, task, cwd) {
  const subagents = ctx.get('subagents');
  const zh = task.language === 'zh';
  return subagents.startActivation({
    provider: 'spawn', delivery: 'parent', childId: task.id, label: task.title,
    request: { parent: lead, cwd, maxDepth: subagents.resolveMaxDepth(),
      prompt: [{ type: 'text', text: (zh ? [
        `协作任务 ${task.id}：${task.title}`, task.description,
        task.write ? '请在分配的工作树中完成修改。' : '仅做只读审查，不要修改工作区文件。',
        '完成后请将结果汇报给 Lead。',
      ] : [
        `Collaboration task ${task.id}: ${task.title}`, task.description,
        task.write ? 'Work in your assigned checkout.' : 'Review only. Leave workspace files unchanged.',
        'Send your findings back to the Lead.',
      ]).join('\n\n') }] },
    signal: new AbortController().signal,
  });
}

export const sanitizedText = text => text
  .replace(/\b(?:proxy-authorization|authorization|set-cookie|cookie|x-api-key|x-dsh-auth-token)\s*:[^\r\n]*/gi, '[redacted]')
  .replace(/\bBearer\s+[^\s,;"'<>]+|\bsk-[\w-]{8,}/gi, '[redacted]')
  .replace(/(["']?(?:api[_-]?key|access[_-]?token|refresh[_-]?token|cookie)["']?\s*[=:]\s*)(?:"[^"]*"|'[^']*'|[^\s,;}]+)/gi, '$1[redacted]');
export const visibleText = text => sanitizedText(text).slice(0, 32768);
const plainText = blocks => visibleText((blocks ?? []).filter(b => b.type === 'text').map(b => b.text).join('\n'));

export async function nativeTranscript(ctx, lead, task) {
  if (!task.sessionId) return [];
  const view = await ctx.get('sessionQuery').observeSession(task.sessionId, { projectionMode: 'none' });
  try {
    if (view.header.parentSession !== lead.id || view.header.id !== task.sessionId) {
      throw new BoardError(403, 'child-mismatch', 'The child session belongs to another Lead');
    }
    return sessionItems(view);
  } finally {
    view[Symbol.dispose]();
  }
}

export function sessionItems(view) {
  const items = [];
  for (const event of view.events.slice(view.inheritedEventCount)) {
    const { type, data } = event;
    const id = String(event.seq);
    if (type === 'user/message' || type === 'assistant/message') {
      const text = plainText((data.message ?? data).content);
      if (text) items.push({ id, kind: type.split('/')[0], title: '', text });
    } else if (type === 'tool/call') {
      items.push({ id, kind: 'tool', title: data.name, text: '' });
    } else if (type === 'tool/result') {
      items.push({ id, kind: 'tool-result', title: data.message.source.toolName ?? '', text: data.message.isError ? 'Failed' : 'Completed' });
    }
  }
  return items.slice(-256);
}

// An engine inbox occurrence carries host provenance. Its stable ID also
// covers an interrupted completion between inbox admission and board commit.
export async function deliverResult(ctx, lead, task, update) {
  const id = `collaboration-${task.id}-${update ?? task.status}`;
  const seen = message => message.id === id;
  if (![...lead.inbox.nextStep, ...lead.inbox.nextTurn, ...lead.inbox.claimed].some(seen)
    && !lead.session.snapshotEvents().some(e => e.type === 'user/message' && seen(e.data))) {
    const zh = task.language === 'zh';
    const zhStatus = { running: '运行中', completed: '已完成', failed: '失败', cancelled: '已取消', pending: '等待中' }[task.status] ?? task.status;
    const summary = zh
      ? `${task.agent} ${update ? '汇报了任务进展' : `任务${zhStatus}`}：${task.title}`
      : `${task.agent} ${update ? 'reported on' : task.status} task: ${task.title}`;
    const idLine = zh ? `任务 ID：${task.id}` : `Task ID: ${task.id}`;
    lead.steer({ id, role: 'user', source: { kind: 'dsh-go-collaboration', form: 'notice', leadId: lead.id,
      taskId: task.id, agent: task.agent, status: task.status, summary: visibleText(summary).slice(0, 120) },
      content: [{ type: 'text', text: [summary, idLine, task.result, task.error].filter(Boolean).map(sanitizedText).join('\n') }] });
  }
  if (!await ctx.get('sessions').flush(lead.session)) throw new Error('Lead inbox could not be persisted');
}
