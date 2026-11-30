import { createHash } from 'node:crypto';
import { mkdir } from 'node:fs/promises';
import { dirname, isAbsolute, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { BoardError, ownerOf } from './engine.js';
import { executable, findNode } from './pty-command.js';
import { readIdentity, saveIdentity } from './pty-transcript.js';
import { agentProfiles } from '../agent-conversations/profiles.js';
import { providerSessions } from '../agent-conversations/provider-stores.js';
import { providerIdentity } from './provider-identity.js';

const agents = ['codex', 'antigravity', 'claude'];
const capture = fileURLToPath(new URL('./pty-identity.js', import.meta.url));
const sha256 = value => createHash('sha256').update(value).digest('hex');
const mismatch = () => new BoardError(403, 'task-mismatch', 'The terminal or conversation belongs to another task');
const unavailable = () => new BoardError(409, 'agent-unavailable', 'The selected CLI is unavailable on this host');

export const supportsTaskTerminal = (controller, subprocess) =>
  typeof controller?.dshGoCreateTaskTerminal === 'function'
  && typeof subprocess?.spawnTerminal === 'function' && subprocess.capabilities?.pty !== false;

export const sessionUuid = key =>
  `${key.slice(0, 8)}-${key.slice(8, 12)}-4${key.slice(13, 16)}-a${key.slice(17, 20)}-${key.slice(20, 32)}`;

function binding(ctx, lead, task) {
  const profile = ctx.get('profileContext').dir;
  const key = sha256(JSON.stringify([profile, ownerOf(lead), task.agent, task.id]));
  const terminalId = 'dsh-go-task-' + key;
  if (task.terminalId != null && task.terminalId !== terminalId) throw mismatch();
  // A stable UUID lets two attempts to allocate this task refer to the same Claude session.
  return { terminalId, uuid: sessionUuid(key), originator: 'dsh_go_task_' + key,
    file: join(profile, 'dsh-go-collaboration', 'identities', key) };
}

function promptFor(task) {
  if (task.language === 'zh') {
    return [`协作任务 ${task.id}`, task.title, task.description,
      task.write === true ? '请在分配的工作树中完成修改。' : '仅做只读审查，不要修改工作区文件。'].join('\n\n');
  }
  // A fixed first word also keeps an option, slash command or bang in the title in prose.
  return [`Collaboration task ${task.id}`, task.title, task.description,
    task.write === true ? 'Work in the assigned checkout.' : 'Review only. Leave workspace files unchanged.'].join('\n\n');
}

async function launchOptions(subprocess, platform, task, grant, cwd, signal) {
  const review = task.write !== true;
  const prompt = promptFor(task);
  if (task.agent === 'claude') {
    return { args: ['--session-id', grant.uuid, ...(review ? ['--permission-mode', 'plan'] : []), '--', prompt] };
  }
  if (task.agent === 'codex') {
    return { args: ['--no-daemon', ...(review ? ['--sandbox', 'read-only'] : []), '--', prompt],
      env: { CODEX_INTERNAL_ORIGINATOR_OVERRIDE: grant.originator } };
  }
  const { args: options, env } = await agyIdentityOptions(subprocess, platform, grant.file, cwd, signal);
  if (!env) throw unavailable();
  const args = [...options, ...(review ? ['--mode', 'plan', '--sandbox'] : []), '--prompt-interactive', prompt];
  return { args, env };
}

export async function agyIdentityOptions(subprocess, platform, file, cwd, signal) {
  const node = await findNode(subprocess, platform, signal);
  if (!node) return { args: [] };
  await mkdir(dirname(file), { recursive: true, mode: 0o700 });
  const env = { DSH_GO_TASK_IDENTITY: file, DSH_GO_TASK_CWD: cwd };
  let command;
  if (platform === 'windows') {
    // agy passes the command as one argv element to cmd /c. Expand the
    // quoted host paths inside cmd so argv encoding cannot escape the quotes.
    env.DSH_GO_TASK_TITLE_COMMAND = `"${node}" "${capture}"`;
    command = '%DSH_GO_TASK_TITLE_COMMAND%';
  } else {
    env.DSH_GO_TASK_NODE = node;
    env.DSH_GO_TASK_CAPTURE = capture;
    command = 'exec "$DSH_GO_TASK_NODE" "$DSH_GO_TASK_CAPTURE"';
  }
  return { args: ['--settings', JSON.stringify({ title: { type: 'command', command } })],
    env };
}

export function createCollaborationExecution(ctx, cliManager) {
  const controller = () => ctx.get('terminalController');
  const supports = subprocess => supportsTaskTerminal(controller(), subprocess);
  async function profileFor(task) {
    const profile = (await agentProfiles())[task.agent];
    if (!profile) throw unavailable();
    const identity = providerIdentity(ctx, task.agent, profile);
    if ((task.profileId && task.profileId !== identity.profileId) || (task.hostId && task.hostId !== identity.hostId)) throw mismatch();
    return { profile, ...identity };
  }
  async function identity({ lead, task }) {
    const grant = binding(ctx, lead, task);
    const { profile, ...scope } = await profileFor(task);
    const captured = task.agent === 'claude' ? grant.uuid : await readIdentity(grant.file);
    if (task.sessionId && captured && task.sessionId !== captured) throw mismatch();
    const nativeId = task.sessionId ?? captured;
    if (task.agent === 'antigravity' && !nativeId) return scope;
    const rows = await providerSessions(task.agent, profile, { cwd: task.cwd, nativeId,
      originator: task.agent === 'codex' ? grant.originator : undefined });
    if (rows.length !== 1) return scope;
    if (!nativeId) {
      await mkdir(dirname(grant.file), { recursive: true, mode: 0o700 });
      if (await saveIdentity(grant.file, rows[0].nativeId) !== rows[0].nativeId) throw mismatch();
    }
    return { ...scope, sessionId: rows[0].nativeId };
  }
  return {
    identity,
    async agents() {
      const subprocess = ctx.get('subprocess');
      if (!supports(subprocess)) return [];
      const signal = new AbortController().signal;
      const { platform } = await subprocess.terminalEnvironment(signal);
      const installed = await Promise.all(agents.map(async id => cliManager
        ? (await cliManager.catalog(subprocess, platform, id, signal)).installed
        : !!await executable(subprocess, platform, id, signal)));
      return agents.filter((_, index) => installed[index]);
    },
    async start({ lead, task, cwd }) {
      const subprocess = lead.ctx.get('subprocess');
      if (!agents.includes(task.agent) || !supports(subprocess)) throw unavailable();
      if (promptFor(task).includes('\0')) throw new BoardError(400, 'invalid-request', 'A CLI prompt cannot contain a NUL character');
      if (!isAbsolute(cwd) || (task.cwd && task.cwd !== cwd)) throw new BoardError(409, 'workspace-mismatch', 'Task checkout does not match its allocation');
      const grant = binding(ctx, lead, task);
      const { profile, ...scope } = await profileFor(task);
      if (task.terminalId && !controller().list(lead.id).some(t => t.id === grant.terminalId)) {
        throw new BoardError(409, 'terminal-unavailable', 'This task terminal has ended on the host');
      }
      const signal = new AbortController().signal;
      const { platform } = await subprocess.terminalEnvironment(signal);
      const { args, env } = await launchOptions(subprocess, platform, task, grant, cwd, signal);
      const terminal = controller();
      const start = program => {
        if (!program) throw unavailable();
        return terminal.dshGoCreateTaskTerminal(lead, grant.terminalId, {
          name: program.name, argv: [...program.argv, ...args], cwd, env: { ...profile.env, ...env },
        }, signal);
      };
      if (cliManager) await cliManager.withProgram(subprocess, platform, task.agent, signal, terminal, lead.id, grant.terminalId, start);
      else await start(await executable(subprocess, platform, task.agent, signal));
      return { terminalId: grant.terminalId, ...scope, ...(task.agent === 'claude' && { sessionId: grant.uuid }) };
    },
    async cancel({ lead, task }) {
      const { terminalId } = binding(ctx, lead, task);
      if (!controller()?.dshGoCreateTaskTerminal) throw unavailable();
      try {
        await controller().close(lead, terminalId);
      } catch (cause) {
        const error = new BoardError(503, 'terminal-close-failed', 'The host could not close the task terminal. Retry cancellation');
        error.cause = cause;
        throw error;
      }
    },
    async transcript({ lead, task }) {
      if (!task.terminalId) return [];
      const resolved = await identity({ lead, task });
      if (!resolved.sessionId) return [];
      const { profile } = await profileFor(task);
      const rows = await providerSessions(task.agent, profile, { cwd: task.cwd, nativeId: resolved.sessionId, transcript: true });
      return rows.length === 1 ? rows[0].items : [];
    },
  };
}
