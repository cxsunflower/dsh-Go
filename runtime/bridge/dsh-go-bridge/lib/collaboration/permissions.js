import { BoardError } from './engine.js';

const denied = message => new BoardError(403, 'collaboration-permission-denied', message);
const tool = (agent, name, set) => agent.ctx.get('tools')?.executable(name, agent, set);

export function delegatingLead(agent, set) {
  return !!agent && agent.session.header.origin !== 'subagent' && !agent.session.header.delegationDepth
    && agent.ctx.get('agentPresets')?.presetForSession(agent.session) !== 'dsh-go-companion'
    && !!(tool(agent, 'subagent', set) || tool(agent, 'spawn_teammate', set));
}

// A native DSH child inherits engine policy. An external interactive CLI runs
// as the host user, including when its assignment is a non-writing review.
export function modelPolicy(agent, op, set) {
  if (!delegatingLead(agent, set)) throw denied('This Lead does not have a delegation tool');
  const { session, ctx } = agent;
  const plan = ctx.get('sessionProjections')?.snapshot(session, ['plan']).values.plan;
  if (plan?.active || plan?.pending) throw denied('Finish plan mode before changing collaboration tasks');
  if (op.action !== 'create') return 'model';
  const mode = ctx.get('sandboxPolicy')?.resolve({ session }).mode;
  if (op.write && mode === 'read-only') throw denied('The Lead has read-only access');
  if (op.agent === 'dsh') return 'model';
  const shell = tool(agent, 'bash', set) || tool(agent, 'pwsh', set);
  const pty = tool(agent, 'terminal_open', set) && tool(agent, 'terminal_send', set);
  if (!(shell || pty)) {
    throw denied('This Lead has no shell or interactive terminal tool');
  }
  if (mode !== 'workspace-write' && mode !== 'danger-full-access') throw denied('This Lead cannot run an external host terminal');
  if (mode === 'danger-full-access' && ctx.get('permissionPresets')?.current(session) !== 'auto') return 'model';
  if (!pty && !shell.parameters?.properties?.sandbox_permissions?.enum?.includes('danger-full-access')) {
    throw denied('This Lead has no tool authorized to request host terminal access');
  }
  return 'approval';
}

export async function authorizeModel(exec, op) {
  const access = modelPolicy(exec.agent, op, exec.toolSet);
  if (access !== 'approval') return access;
  const outcome = await exec.agent.ctx.get('approval')?.request({
    agent: exec.agent, callId: exec.callId, toolName: 'collaboration_task', signal: exec.signal,
    reason: `Run ${op.agent} as the host user for this task? It can access files outside the DSH sandbox.\n${op.title}\n${op.description}`,
  });
  if (outcome !== 'allowed-once') throw denied('The host terminal launch requires one-time approval');
  exec.signal.throwIfAborted();
  return 'approved';
}
