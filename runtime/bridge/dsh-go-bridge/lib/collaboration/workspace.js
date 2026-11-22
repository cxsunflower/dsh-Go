import { execFile } from 'node:child_process';
import { lstat, mkdir, realpath } from 'node:fs/promises';
import { dirname, isAbsolute, join, relative, sep } from 'node:path';
import { promisify } from 'node:util';

const run = promisify(execFile);
function git(cwd, args) {
  const env = { ...process.env, LC_ALL: 'C', GIT_TERMINAL_PROMPT: '0' };
  // A host launched inside a Git hook may inherit a different repository.
  for (const key of ['GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR', 'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES']) delete env[key];
  return run('git', ['-C', cwd, ...args], { encoding: 'utf8', windowsHide: true, env });
}

export async function workspaceOf(ctx, lead) {
  const cwd = await ctx.get('workingDirectory').ensure(lead, new AbortController().signal);
  if (!isAbsolute(cwd)) throw new Error('Lead has no absolute working directory');
  return realpath(cwd);
}

export async function gitRoot(cwd) {
  try {
    return await realpath((await git(cwd, ['rev-parse', '--show-toplevel'])).stdout.trimEnd());
  } catch (error) {
    if (error.code !== 'ENOENT' && !error.stderr?.includes('not a git repository')) throw error;
    // A missing git executable or a broken worktree link cannot turn a Git
    // project into a shared write. Hosts without Git can still use plain folders.
    for (let dir = cwd; ; dir = dirname(dir)) {
      try { await lstat(join(dir, '.git')); } catch (statError) {
        if (statError.code !== 'ENOENT') throw statError;
        if (dir === dirname(dir)) return undefined;
        continue;
      }
      throw error;
    }
  }
}

export async function addWorktree(root, workspace, directory) {
  const subdir = relative(root, workspace);
  if (subdir === '..' || subdir.startsWith('..' + sep) || isAbsolute(subdir)) {
    throw new Error('Lead working directory is outside the Git checkout');
  }
  await mkdir(dirname(directory), { recursive: true, mode: 0o700 });
  if (await realpath(dirname(directory)) !== dirname(directory)) throw new Error('Worktree directory was redirected');
  // All path components in directory are host-owned. Keep the checkout even
  // after completion or cancellation so a reviewer can inspect uncommitted work.
  await git(root, ['-c', 'core.hooksPath=/dev/null', 'worktree', 'add', '--detach', directory, 'HEAD']);
  const path = join(directory, subdir);
  if (await realpath(path) !== path) throw new Error('Checkout redirected the task working directory');
  return path;
}

export async function evaluateWorktree({ checkout, workspace, cwd, leadWorkspace, bases, taskId }) {
  const kept = (evaluation, reason, dirty = false) => ({ evaluation, reason, dirty });
  if (!cwd || !checkout) return kept(cwd === workspace ? 'kept-primary' : 'kept-missing', 'no-task-worktree');
  const { repository, base, path } = checkout;
  if (!bases.includes(base) || path !== join(base, taskId) || !isAbsolute(repository ?? '')) {
    return kept('kept-primary', 'not-host-owned');
  }
  if (path === repository || path === workspace || path === leadWorkspace || cwd === leadWorkspace) {
    return kept('kept-primary', 'lead-workspace');
  }
  const subdir = relative(path, cwd);
  if (isAbsolute(subdir) || subdir === '..' || subdir.startsWith('..' + sep)) return kept('kept-primary', 'outside-task-worktree');
  try {
    if (await realpath(repository) !== repository || await realpath(base) !== base) return kept('kept-primary', 'redirected-path');
    const records = (await git(repository, ['worktree', 'list', '--porcelain', '-z'])).stdout.split('\0\0');
    const registration = records.find(row => row.split('\0').includes('worktree ' + path.replaceAll('\\', '/'))
      || row.split('\0').includes('worktree ' + path));
    let exists = true;
    try {
      if ((await lstat(path)).isSymbolicLink() || await realpath(path) !== path) return kept('kept-primary', 'redirected-path');
    } catch (error) {
      if (error.code !== 'ENOENT') throw error;
      exists = false;
    }
    if (!exists) {
      if (checkout.state === 'removing' && registration) return kept('removable', 'reconcile-missing-worktree');
      if (checkout.state === 'removing' && !registration) return kept('removable', 'reconcile-removed-worktree');
      return kept('kept-missing', 'worktree-missing');
    }
    if (!registration) return kept('kept-missing', 'worktree-unregistered');
    if (registration.split('\0').some(row => row === 'bare' || row.startsWith('locked'))) return kept('kept-primary', 'worktree-locked');
    if (await realpath(cwd) !== cwd || await gitRoot(path) !== path) return kept('kept-primary', 'redirected-path');
    const common = async directory => realpath((await git(directory, ['rev-parse', '--path-format=absolute', '--git-common-dir'])).stdout.trimEnd());
    if (await common(repository) !== await common(path)) return kept('kept-primary', 'repository-mismatch');
    const dirty = !!(await git(path, ['status', '--porcelain=v1', '-z', '--untracked-files=all', '--ignored=matching'])).stdout;
    return dirty ? kept('kept-dirty', 'uncommitted-or-untracked-files', true) : kept('removable', 'clean-task-worktree');
  } catch {
    return kept('kept-missing', 'worktree-inspection-failed');
  }
}

export async function removeWorktree(checkout) {
  if (checkout.state === 'removing') {
    const records = (await git(checkout.repository, ['worktree', 'list', '--porcelain', '-z'])).stdout;
    if (!records.split('\0').some(row => row === 'worktree ' + checkout.path || row === 'worktree ' + checkout.path.replaceAll('\\', '/'))) return;
  }
  await git(checkout.repository, ['-c', 'core.hooksPath=/dev/null', 'worktree', 'remove', '--', checkout.path]);
}
