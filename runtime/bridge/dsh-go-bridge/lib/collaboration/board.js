import { createHash, randomUUID } from 'node:crypto';
import { realpath } from 'node:fs/promises';
import { isAbsolute, join, relative, sep } from 'node:path';
import { BoardError, deliverResult, identifier, invalid, nativeAvailable, nativeTranscript, ownerOf, resolveLead, sanitizedText, startNative, visibleText } from './engine.js';
import { openBoardStore, sqlite } from './store.js';
import { authorizeModel, modelPolicy } from './permissions.js';
import { collaborationThemes } from './themes.js';
import { createCollaborationExecution } from './execution.js';
import { addWorktree, evaluateWorktree, gitRoot, removeWorktree, workspaceOf } from './workspace.js';

const externalAgents = ['codex', 'antigravity', 'claude'];
const agents = ['dsh', ...externalAgents];
const missing = () => new BoardError(404, 'task-not-found', 'Task not found on this Lead');
const conflict = () => new BoardError(409, 'request-conflict', 'This request ID already identifies a different operation');
const safeCode = error => /^[\w/-]{1,80}$/.test(error?.code ?? '') ? ` (${error.code})` : '';
const inside = (parent, child) => {
  const path = relative(parent, child);
  return path !== '..' && !path.startsWith('..' + sep) && !isAbsolute(path);
};
const overlaps = (a, b) => inside(a, b) || inside(b, a);

function command(input) {
  if (!input || typeof input !== 'object' || !identifier(input.requestId)) throw invalid('A request ID is required');
  const { action, title, description, agent, write = false, blockedBy = [], sourceTaskId, taskId, language } = input;
  const keys = action === 'create' ? ['title', 'description', 'agent', 'write', 'blockedBy', 'sourceTaskId', 'language'] : ['taskId'];
  if (Object.keys(input).some(k => !['leadId', 'requestId', 'action', ...keys].includes(k))) throw invalid('Unexpected task field');
  if (action === 'complete' || action === 'cancel') {
    if (!identifier(taskId)) throw invalid('A task ID is required');
    return { action, taskId };
  }
  if (action !== 'create' || !identifier(title) || typeof description !== 'string' || description.includes('\0') || description.length > 32768
    || !agents.includes(agent) || typeof write !== 'boolean' || !Array.isArray(blockedBy) || !blockedBy.every(identifier)
    || (language !== undefined && !['zh', 'en'].includes(language))) {
    throw invalid('Invalid task action, title, description, agent, write flag or dependencies');
  }
  if (visibleText(title) !== title || visibleText(description) !== description) throw invalid('Remove credentials from the task before submitting it');
  if (sourceTaskId !== undefined && (!identifier(sourceTaskId) || write)) throw invalid('Only a review can bind a source task');
  const dependencies = new Set(blockedBy);
  if (sourceTaskId !== undefined) dependencies.add(sourceTaskId);
  return { action, title, description, agent, write, blockedBy: [...dependencies].sort(), ...(sourceTaskId && { sourceTaskId }),
    ...(language && { language }) };
}

export function createCollaborationBoard(ctx, execution = createCollaborationExecution(ctx), vendorEnabled = () => true) {
  let store;
  let closed = false;
  let tail = Promise.resolve();
  const observed = new Map();
  let timer;
  const directory = () => join(ctx.get('profileContext').dir, 'dsh-go-collaboration');
  const supported = () => !closed && !!ctx.get('sessionController')?.resolveAgent && !!ctx.get('agents')?.get
    && !!ctx.get('workingDirectory')?.ensure && isAbsolute(ctx.get('profileContext')?.dir ?? '') && !!sqlite();
  function enqueue(fn) {
    if (!supported()) return Promise.reject(new BoardError(503, 'host-unavailable', 'Collaboration is unavailable on this host'));
    const result = tail.then(fn);
    tail = result.catch(() => {});
    return result;
  }
  function withLead(id, caller, fn) {
    return enqueue(async () => {
      const lead = await resolveLead(ctx, id, caller);
      store ??= openBoardStore(directory());
      return fn(lead, ownerOf(lead));
    });
  }
  async function available() {
    const external = await execution.agents();
    return [...(nativeAvailable(ctx) ? ['dsh'] : []), ...externalAgents.filter(a => external.includes(a) && vendorEnabled(a))];
  }
  function taskFor(owner, id) {
    if (!identifier(id)) throw invalid('A task ID is required');
    const task = store.get(owner, id);
    if (!task) throw missing();
    return task;
  }
  async function items(lead, task) {
    if (task.agent === 'dsh') return nativeTranscript(ctx, lead, task);
    if (!task.terminalId) return [];
    await capture(lead, task);
    return execution.transcript({ lead, task });
  }
  async function capture(lead, task) {
    if (task.agent === 'dsh' || !task.cwd || !execution.identity) return;
    const identity = await execution.identity({ lead, task });
    if (!identity) return;
    if (identity.sessionId && task.sessionId && task.sessionId !== identity.sessionId) {
      throw new BoardError(403, 'task-mismatch', 'The conversation belongs to another task');
    }
    if (Object.entries(identity).some(([key, value]) => value !== undefined && task[key] !== value)) {
      Object.assign(task, identity);
      store.save(task);
    }
  }
  async function stop(lead, task) {
    if (task.agent === 'dsh') return ctx.get('subagents').drainChildren(lead, [task.id]);
    // The external adapter derives its terminal identity from the owner and
    // task even if the process died before the returned handle was stored.
    return execution.cancel({ lead, task });
  }
  async function deliver(lead, owner) {
    for (const task of store.notices(owner)) {
      const update = task.status === 'running' ? createHash('sha256').update(task.result).digest('hex') : undefined;
      try { await deliverResult(ctx, lead, task, update); } catch {
        throw new BoardError(503, 'lead-delivery-failed', 'Task saved. Retry to deliver the result to the Lead');
      }
      store.notice(task.id, false);
    }
  }
  async function latestReply(lead, task) {
    const transcript = await items(lead, task);
    const text = transcript.findLast(item => ['assistant', 'result'].includes(item.kind) && item.text)?.text;
    return text && sanitizedText(text);
  }
  // External CLI transcripts have no engine settlement event. While a task is
  // running, wake its Lead on a new visible reply. A reply never completes it.
  function observe(lead, task) {
    if (task.agent === 'dsh' || task.status !== 'running' || !task.terminalId) return;
    observed.set(task.id, lead);
    if (!timer) timer = setTimeout(poll, 3000).unref();
  }
  async function poll() {
    try {
      await enqueue(async () => {
        for (const [id, lead] of observed) {
          const owner = ownerOf(lead);
          const task = store.get(owner, id);
          if (task?.status !== 'running' || ctx.get('agents').get(lead.id) !== lead) { observed.delete(id); continue; }
          try {
            const reply = await latestReply(lead, task);
            if (reply && reply !== task.result) {
              task.result = reply;
              store.transaction(() => { store.save(task); store.notice(id, true); });
            }
            await deliver(lead, owner);
            const terminals = ctx.get('terminalController')?.list(lead.id);
            if (terminals && !terminals.some(t => t.id === task.terminalId)) observed.delete(id);
          } catch {
            observed.delete(id);
            ctx.logger?.warn?.('Collaboration transcript relay paused. Open the board to resume');
          }
        }
      });
    } catch {
      observed.clear();
      if (!closed) ctx.logger?.warn?.('Collaboration relay is unavailable on this host');
    } finally {
      timer = !closed && observed.size ? setTimeout(poll, 3000).unref() : undefined;
    }
  }
  function fail(task, message) {
    store.transaction(() => {
      task.status = 'failed';
      task.error = message;
      store.save(task, null);
      store.notice(task.id, true);
    });
  }
  function watchNative(lead, owner, id, result) {
    // startActivation already delivers the authoritative settlement to the Lead.
    // A finished turn supplies a result; only a complete action releases dependencies.
    const settled = async outcome => {
      if (closed) return;
      await enqueue(async () => {
        const task = store.get(owner, id);
        if (task?.status !== 'running') return;
        task.result = visibleText((outcome.output ?? []).filter(b => b.type === 'text').map(b => b.text).join('\n')) || undefined;
        if (outcome.stopReason === 'completed') store.save(task);
        else {
          task.status = 'failed';
          task.error = `DSH worker stopped (${outcome.stopReason})`;
          const { writer } = store.location(id);
          store.save(task, null);
          if (writer) await wakeWriters(writer, owner);
          await dispatchReady(lead, owner);
        }
      });
    };
    void result.then(settled, () => settled({ stopReason: 'error' })).catch(() => ctx.logger?.warn?.('Could not record DSH worker settlement'));
  }

  async function start(lead, owner, task) {
    const { workspace, authority } = store.location(task.id);
    let writer = null;
    let launching = false;
    try {
      if (await workspaceOf(ctx, lead) !== workspace) throw new BoardError(409, 'workspace-changed', 'The Lead working directory changed before dispatch');
      const checkAuthority = () => {
        if (task.agent !== 'dsh' && !vendorEnabled(task.agent)) {
          throw new BoardError(409, 'agent-unavailable', 'The selected vendor agent was disabled before dispatch');
        }
        if (authority !== 'owner' && modelPolicy(lead, { ...task, action: 'create' }) === 'approval' && authority !== 'approved') {
          throw new BoardError(403, 'permission-changed', 'The Lead no longer has permission to launch this worker');
        }
      };
      checkAuthority();
      const root = task.write && await gitRoot(workspace);
      writer = task.write && !root ? workspace : null;
      const claimed = store.transaction(() => {
        if (taskFor(owner, task.id).status !== 'pending' || (writer && store.writers().some(other => overlaps(writer, other)))) return false;
        // Persist the claim before Git or either execution backend can have effects.
        task.status = 'running';
        if (task.agent === 'dsh') task.sessionId = task.id;
        store.save(task, writer);
        return true;
      });
      if (!claimed) return;
      if (task.sourceTaskId) {
        const source = taskFor(owner, task.sourceTaskId);
        if (store.location(source.id).workspace !== workspace || !source.cwd || await realpath(source.cwd) !== source.cwd) {
          throw new BoardError(409, 'source-unavailable', 'The source task checkout is unavailable in this workspace');
        }
        task.cwd = source.cwd;
      } else {
        // DSH workspace-write confines the child to its parent's creation
        // workspace. Keep that child's separate checkout inside the grant.
        const confined = root && task.agent === 'dsh' && lead.ctx.get('sandboxPolicy')?.resolve({ session: lead.session }).mode === 'workspace-write';
        const base = confined ? join(workspace, '.dsh-go-worktrees') : join(directory(), 'worktrees');
        if (root) store.checkout(task.id, { repository: root, base, path: join(base, task.id) });
        task.cwd = root ? await addWorktree(root, workspace, join(base, task.id)) : workspace;
      }
      store.save(task);
      if (ctx.get('agents').get(lead.id) !== lead || lead.dshGoDeleting) throw new BoardError(409, 'lead-unavailable', 'The Lead changed before dispatch');
      checkAuthority();
      launching = true;
      if (task.agent === 'dsh') {
        const child = await startNative(ctx, lead, task, task.cwd);
        watchNative(lead, owner, task.id, child.result);
      } else {
        await capture(lead, task);
        const binding = await execution.start({ lead, task, cwd: task.cwd });
        if (!identifier(binding?.terminalId)) throw new Error('Worker returned no terminal ID');
        task.terminalId = binding.terminalId;
        if (binding.sessionId) task.sessionId = binding.sessionId;
        if (binding.profileId) task.profileId = binding.profileId;
        if (binding.hostId) task.hostId = binding.hostId;
        store.save(task);
        observe(lead, task);
      }
    } catch (error) {
      if (launching) {
        try { await stop(lead, task); } catch {
          task.error = 'Worker launch could not be confirmed. Cancel the task to retry cleanup';
          store.save(task); // A partially started writer still owns its directory.
          return;
        }
      }
      fail(task, error instanceof BoardError ? error.message : `Could not start ${task.agent} worker${safeCode(error)}`);
    }
  }
  async function dispatchReady(lead, owner) {
    const tasks = store.tasks(owner);
    const completed = new Set(tasks.filter(t => t.status === 'completed').map(t => t.id));
    for (const task of tasks) {
      if (task.status === 'pending' && task.blockedBy.every(id => completed.has(id))) await start(lead, owner, task);
    }
  }
  async function wakeWriters(workspace, own) {
    for (const row of store.waiting()) {
      if (row.owner === own || !overlaps(workspace, row.workspace)) continue;
      const [id] = JSON.parse(row.owner);
      let lead;
      try { lead = await resolveLead(ctx, id); } catch (error) {
        if (error instanceof BoardError) continue; // A cold/unavailable Lead can pick up its queue on its next request.
        throw error;
      }
      if (ownerOf(lead) === row.owner) await dispatchReady(lead, row.owner);
    }
  }
  async function finish(lead, owner, task, action) {
    if (task.status !== 'running' && !(task.status === 'pending' && action === 'cancel')) {
      throw new BoardError(409, 'task-state-conflict', `Cannot ${action} a ${task.status} task`);
    }
    const { writer } = store.location(task.id);
    if (task.status === 'running') {
      if (action === 'complete') {
        const reply = await latestReply(lead, task);
        if (reply) task.result = reply;
        store.save(task); // Keep the result even if stopping a shared writer requires a retry.
      }
      await stop(lead, task);
    }
    task.status = action === 'complete' ? 'completed' : 'cancelled';
    return writer;
  }
  function replay(owner, requestId, signature) {
    const receipt = store.receipt(owner, requestId);
    if (!receipt) return;
    if (receipt.signature !== signature) throw conflict();
    return taskFor(owner, receipt.task);
  }
  async function cleanupItem(lead, task, tasks) {
    const item = { taskId: task.id, title: task.title, agent: task.agent, status: task.status, cwd: task.cwd ?? null, dirty: false };
    const kept = (evaluation, reason) => ({ ...item, evaluation, reason });
    if (['pending', 'running'].includes(task.status)) return kept('kept-running', 'task-active');
    const terminals = ctx.get('terminalController');
    const live = candidate => candidate.terminalId && (!terminals?.list
      || terminals.list(lead.id).some(row => row.id === candidate.terminalId && !['exited', 'closed'].includes(row.state)));
    if (live(task)) return kept('kept-running', 'terminal-active');
    for (const dependent of tasks) {
      if (dependent.id === task.id || (dependent.sourceTaskId !== task.id && !dependent.blockedBy.includes(task.id))) continue;
      if (['pending', 'running'].includes(dependent.status) || live(dependent)) return kept('kept-dependent-review', 'dependent-active');
    }
    if (task.sourceTaskId) return kept('kept-primary', 'shared-review-worktree');
    if (task.agent === 'dsh' && task.sessionId) {
      const controller = ctx.get('sessionController');
      if (!controller.list) return kept('kept-running', 'worker-state-unavailable');
      const { items } = await controller.list({}, new AbortController().signal);
      if (items.some(row => row.sessionId === task.sessionId && row.running)) return kept('kept-running', 'worker-active');
    }
    const { workspace, checkout } = store.location(task.id);
    const leadWorkspace = await workspaceOf(ctx, lead);
    return { ...item, ...await evaluateWorktree({ checkout, workspace, cwd: task.cwd, leadWorkspace, taskId: task.id,
      bases: [join(directory(), 'worktrees'), join(workspace, '.dsh-go-worktrees')] }) };
  }
  return {
    supported,
    workers: () => enqueue(async () => ({ version: 1, agents: await available() })),
    // Discovery must not activate a cold Lead, dispatch pending tasks or deliver notices.
    conversations() {
      return enqueue(async () => {
        store ??= openBoardStore(directory());
        const records = store.conversations();
        if (!records.length) return [];
        const sessions = await ctx.get('sessionQuery').listSessions();
        const owners = new Map(sessions.map(({ header }) => [JSON.stringify([header.id, header.createdAt]), header]));
        const result = [];
        for (const { owner, workspace, body, updated_at } of records) {
          const header = owners.get(owner);
          if (!header) continue;
          const task = JSON.parse(body);
          await capture({ id: header.id, session: { header } }, task);
          result.push({ leadId: header.id, updatedAt: updated_at ?? header.createdAt, workspace, task });
        }
        return result;
      });
    },
    read(id, caller) {
      return withLead(id, caller, async (lead, owner) => {
        await dispatchReady(lead, owner);
        await deliver(lead, owner);
        const tasks = store.tasks(owner);
        for (const task of tasks) { await capture(lead, task); observe(lead, task); }
        return { version: 1, agents: await available(), themes: await collaborationThemes(), tasks };
      });
    },
    transcript(id, taskId, caller) {
      return withLead(id, caller, async (lead, owner) => ({ version: 1, items: await items(lead, taskFor(owner, taskId)) }));
    },
    deleteTask(id, taskId) {
      return withLead(id, undefined, async (lead, owner) => {
        const task = store.get(owner, taskId);
        if (!task) return;
        observed.delete(task.id);
        if (task.status === 'running') await stop(lead, task).catch(() => {});
        store.remove?.(owner, task.id);
      });
    },
    cleanupPreview(id, caller) {
      return withLead(id, caller, async (lead, owner) => {
        const tasks = store.tasks(owner);
        return { version: 1, items: await Promise.all(tasks.map(task => cleanupItem(lead, task, tasks))) };
      });
    },
    cleanup(input, caller) {
      if (!input || Object.keys(input).some(key => !['leadId', 'requestId', 'taskIds'].includes(key))
        || !identifier(input.requestId) || !Array.isArray(input.taskIds) || !input.taskIds.length
        || input.taskIds.length > 256 || !input.taskIds.every(identifier) || new Set(input.taskIds).size !== input.taskIds.length) {
        throw invalid('Cleanup requires a request ID and explicit unique task IDs');
      }
      return withLead(input.leadId, caller, async (lead, owner) => {
        const signature = createHash('sha256').update(JSON.stringify([...input.taskIds].sort())).digest('hex');
        const receipt = store.cleanupReceipt(owner, input.requestId);
        if (receipt && receipt.signature !== signature) throw conflict();
        const tasks = store.tasks(owner);
        for (const id of input.taskIds) taskFor(owner, id);
        if (!receipt) store.recordCleanup(owner, input.requestId, signature);
        const items = [];
        for (const id of input.taskIds) {
          const task = taskFor(owner, id);
          const item = await cleanupItem(lead, task, tasks);
          const checkout = store.location(id).checkout;
          if (item.evaluation !== 'removable') {
            const removed = checkout?.state === 'removed' && item.evaluation === 'kept-missing';
            items.push({ ...item, outcome: removed ? 'removed' : 'skipped' });
            continue;
          }
          try {
            store.checkout(id, { ...checkout, state: 'removing' });
            await removeWorktree(checkout);
            store.checkout(id, { ...checkout, state: 'removed' });
            items.push({ ...item, outcome: 'removed', reason: 'workspace-removed' });
          } catch {
            items.push({ ...item, outcome: 'skipped', reason: 'worktree-remove-failed' });
          }
        }
        return { version: 1, items };
      });
    },
    async mutate(input, exec) {
      const op = command(input);
      const { leadId, requestId } = input;
      const signature = createHash('sha256').update(JSON.stringify(op)).digest('hex');
      const caller = exec?.agent;
      let authority = 'owner';
      if (exec) {
        const prior = await withLead(leadId, caller, (_lead, owner) => replay(owner, requestId, signature));
        if (!prior) authority = await authorizeModel(exec, op);
        exec.signal.throwIfAborted();
      }
      return withLead(leadId, caller, async (lead, owner) => {
        exec?.signal.throwIfAborted();
        let task = replay(owner, requestId, signature);
        let writer;
        if (!task && op.action === 'create') {
          if (!(await available()).includes(op.agent)) throw new BoardError(409, 'agent-unavailable', 'The selected agent is unavailable on this host');
          const workspace = await workspaceOf(ctx, lead);
          task = store.transaction(() => {
            const prior = replay(owner, requestId, signature);
            if (prior) return prior;
            for (const id of op.blockedBy) taskFor(owner, id);
            if (op.sourceTaskId && store.location(op.sourceTaskId).workspace !== workspace) {
              throw new BoardError(409, 'workspace-mismatch', 'The source task belongs to another workspace');
            }
            const { action, ...fields } = op;
            const created = { id: randomUUID(), ...fields, status: 'pending' };
            store.add(owner, workspace, created, authority);
            store.record(owner, requestId, signature, created.id);
            return created;
          });
        } else if (!task) {
          task = taskFor(owner, op.taskId);
          writer = await finish(lead, owner, task, op.action);
          store.transaction(() => {
            store.save(task, null);
            store.notice(task.id, task.agent !== 'dsh');
            store.record(owner, requestId, signature, task.id);
          });
        }
        await dispatchReady(lead, owner);
        if (writer) await wakeWriters(writer, owner);
        await deliver(lead, owner);
        return { version: 1, task: taskFor(owner, task.id) };
      });
    },
    async dispose() {
      closed = true;
      clearTimeout(timer);
      observed.clear();
      await tail;
      store?.close();
    },
  };
}
