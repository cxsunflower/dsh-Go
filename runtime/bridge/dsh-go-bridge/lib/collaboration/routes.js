import { BoardError, invalid } from './engine.js';
import { delegatingLead } from './permissions.js';

const path = '/dsh-go/v1/collaboration';
const string = { type: 'string' };
const shape = (properties, required) => ({ type: 'object', properties, required, additionalProperties: false });

export function registerCollaborationTools(ctx, board) {
  const tools = ctx.get('tools');
  if (!tools) return;
  const when = ({ agent, toolSet }) => board.supported() && delegatingLead(agent, toolSet);
  function register(name, description, parameters, run) {
    ctx.effect(() => tools.register({
      name, description, parameters,
      output: { schema: { type: 'object' }, render: (_args, value) => [{ type: 'text', text: JSON.stringify(value) }] },
      async execute(args, exec) {
        exec.signal.throwIfAborted();
        if (!when(exec)) throw new BoardError(403, 'lead-required', 'This tool requires a delegating Lead');
        return run(args, exec);
      },
    }, { when }), name);
  }
  register('collaboration_list',
    'List this Lead’s mixed-agent tasks and available worker IDs. Use this board to decompose work across DSH and installed external agents.',
    shape({}, []), (_args, { agent }) => board.read(agent.id, agent));
  register('collaboration_task',
    'Create, complete or cancel a task on this Lead’s board. For create supply title, description and an available agent. Set write for edits. ' +
    'Use blockedBy for prerequisite task IDs and sourceTaskId for a read-only review in an upstream checkout. ' +
    'When a worker reports back, inspect its result and explicitly complete its taskId to release dependents. Reuse requestId when retrying the same operation.',
    shape({ action: { type: 'string', enum: ['create', 'complete', 'cancel'] }, requestId: string,
      taskId: string, title: string, description: string, agent: { type: 'string', enum: ['dsh', 'codex', 'antigravity', 'claude'] },
      write: { type: 'boolean' }, blockedBy: { type: 'array', items: string }, sourceTaskId: string,
      language: { type: 'string', enum: ['zh', 'en'] } }, ['action']),
    (args, exec) => board.mutate({ ...args, requestId: args.requestId ?? exec.callId, leadId: exec.agent.id }, exec));
  register('collaboration_transcript',
    'Read the ordered conversation and tool activity of one worker task on this Lead’s board. Use it to review the worker’s actual output before completion.',
    shape({ taskId: string }, ['taskId']), ({ taskId }, { agent }) => board.transcript(agent.id, taskId, agent));
}

// lib/index.js runs Connection.requestRejection before this dispatcher.
export function createCollaborationRoutes(board, { readBody, send }) {
  return async (req, res, url) => {
    if (![path, path + '/transcript', path + '/cleanup', path + '/workers'].includes(url.pathname)) return false;
    if (!board.supported()) return false;
    try {
      let value;
      if (req.method === 'GET' && url.pathname === path + '/workers') {
        value = await board.workers();
      } else if (req.method === 'GET') {
        const lead = url.searchParams.get('leadId');
        value = url.pathname === path ? await board.read(lead) : url.pathname === path + '/cleanup'
          ? await board.cleanupPreview(lead) : await board.transcript(lead, url.searchParams.get('taskId'));
      } else if (req.method === 'POST' && [path, path + '/cleanup'].includes(url.pathname)) {
        if (String(req.headers['content-type']).split(';', 1)[0].trim().toLowerCase() !== 'application/json') {
          req.resume();
          throw new BoardError(415, 'unsupported-media-type', 'Use application/json');
        }
        let input;
        try { input = JSON.parse((await readBody(req, 256 * 1024)).toString('utf8')); } catch (error) {
          if (error.status === 413) throw new BoardError(413, 'too-large', 'Task request is too large');
          throw invalid('Invalid JSON task request');
        }
        value = url.pathname === path + '/cleanup' ? await board.cleanup(input) : await board.mutate(input);
      } else {
        throw new BoardError(405, 'method-not-allowed', 'Method not allowed');
      }
      send(res, 200, value);
    } catch (error) {
      const known = error instanceof BoardError;
      send(res, known ? error.status : 503, { error: known ? { code: error.code, message: error.message }
        : { code: 'collaboration-unavailable', message: 'The host could not complete this collaboration operation' } });
    }
    return true;
  };
}
