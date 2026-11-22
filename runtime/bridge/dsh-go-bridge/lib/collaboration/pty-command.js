import { win32 } from 'node:path';

async function lookup(subprocess, name, signal) {
  try {
    return await subprocess.resolveExecutable(name, undefined, signal);
  } catch (error) {
    if (error?.name !== 'SubprocessExecutableNotFoundError') throw error;
  }
}

export function findNode(subprocess, platform, signal) {
  return lookup(subprocess, platform === 'windows' ? 'node.exe' : 'node', signal);
}

// Always resolve in the execution provider that will own the PTY.
export async function executable(subprocess, platform, id, signal) {
  const name = id === 'antigravity' ? 'agy' : id;
  if (!['agy', 'codex', 'claude'].includes(name)) return;
  const native = await lookup(subprocess, platform === 'windows' ? name + '.exe' : name, signal);
  if (native) return { name, argv: [native] };
  if (platform !== 'windows' || name === 'agy') return;

  // CreateProcess cannot run npm's .cmd files directly. Launch the known package entry
  // with literal arguments. Never run or interpret the shim, including its %* expansion.
  const shim = await lookup(subprocess, name + '.cmd', signal);
  if (!shim) return;
  const bin = win32.dirname(shim);
  const modules = win32.basename(bin).toLowerCase() === '.bin' ? win32.dirname(bin) : win32.join(bin, 'node_modules');
  const pkg = win32.join(modules, ...(id === 'codex' ? ['@openai', 'codex'] : ['@anthropic-ai', 'claude-code']));
  if (id === 'claude') {
    const binary = await lookup(subprocess, win32.join(pkg, 'bin', 'claude.exe'), signal);
    if (binary) return { name, argv: [binary] };
  }
  const js = await lookup(subprocess, win32.join(pkg, id === 'codex' ? 'bin/codex.js' : 'cli.js'), signal);
  if (!js) return;
  const node = await findNode(subprocess, platform, signal);
  if (node) return { name, argv: [node, js] };
}
