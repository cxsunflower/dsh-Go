import { win32 } from 'node:path';
import { BoardError } from '../collaboration/engine.js';
import { executable, findNode } from '../collaboration/pty-command.js';

export const vendors = {
  codex: { binary: 'codex', chat: true, modes: { default: [], 'read-only': ['--sandbox', 'read-only'], 'workspace-write': ['--sandbox', 'workspace-write'] }, args: ['--no-daemon'] },
  antigravity: { binary: 'agy', chat: true, modes: { default: [], plan: ['--mode', 'plan', '--sandbox'] }, args: [] },
  claude: { binary: 'claude', chat: true, modes: { default: [], plan: ['--permission-mode', 'plan'], acceptEdits: ['--permission-mode', 'acceptEdits'] }, args: ['--session-id', '<session-id>'] },
  gemini: { binary: 'gemini', chat: false, modes: { default: [], plan: ['--approval-mode', 'plan'] }, args: [], prompt: '--prompt-interactive' },
  opencode: { binary: 'opencode', chat: false, modes: { default: [] }, args: [], prompt: '--prompt' },
};

export function permissionArgs(agent, mode) {
  if (!Object.hasOwn(vendors[agent]?.modes ?? {}, mode)) {
    throw new BoardError(400, 'permission-mode-unsupported', 'The selected CLI does not support this permission mode');
  }
  return vendors[agent].modes[mode];
}

export function vendorMetadata(id) {
  const { binary, chat, modes, args } = vendors[id];
  return { binary, chat, cli: true, permissionModes: Object.keys(modes),
    commandPreviews: Object.fromEntries(Object.entries(modes).map(([mode, flags]) => [mode, [binary, ...flags, ...args].join(' ')])) };
}

async function lookup(subprocess, name, signal) {
  try { return await subprocess.resolveExecutable(name, undefined, signal); }
  catch (error) { if (error?.name !== 'SubprocessExecutableNotFoundError') throw error; }
}

export async function vendorExecutable(subprocess, platform, id, signal) {
  const vendor = vendors[id];
  if (vendor.chat) {
    const program = await executable(subprocess, platform, id, signal);
    if (id !== 'antigravity' || !program || await findNode(subprocess, platform, signal)) return program;
    return;
  }
  const name = vendor.binary;
  const native = await lookup(subprocess, platform === 'windows' ? name + '.exe' : name, signal);
  if (native) return { name, argv: [native] };
  if (platform !== 'windows' || id !== 'gemini') return;
  const shim = await lookup(subprocess, 'gemini.cmd', signal);
  if (!shim) return;
  const bin = win32.dirname(shim);
  const modules = win32.basename(bin).toLowerCase() === '.bin' ? win32.dirname(bin) : win32.join(bin, 'node_modules');
  const js = await lookup(subprocess, win32.join(modules, '@google', 'gemini-cli', 'dist', 'index.js'), signal);
  const node = js && await findNode(subprocess, platform, signal);
  if (node) return { name, argv: [node, js] };
}
