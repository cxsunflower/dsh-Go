import { execFile, spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { createWriteStream } from 'node:fs';
import { constants } from 'node:fs';
import { access, chmod, readFile, realpath, stat, unlink } from 'node:fs/promises';
import { dirname, isAbsolute, join, relative, sep } from 'node:path';
import { Readable, Transform } from 'node:stream';
import { pipeline } from 'node:stream/promises';
import { promisify } from 'node:util';
import { vendors } from './vendors.js';

const run = promisify(execFile);
const installTimeout = 10 * 60_000;
const archiveChunkBytes = 8 * 1024 * 1024;
const maxArchiveBytes = 512 * 1024 * 1024;
const releaseBase = 'https://antigravity-cli-auto-updater-974169037036.us-central1.run.app';
const packages = {
  claude: '@anthropic-ai/claude-code',
  codex: '@openai/codex',
  gemini: '@google/gemini-cli',
  opencode: '@opencode/cli',
};
const versionPattern = /^\d+\.\d+\.\d+(?:[-+][a-z\d.-]+)*$/i;

async function lookup(subprocess, name, signal) {
  const path = await subprocess.resolveExecutable(name, undefined, signal).catch(error => {
    if (error?.name !== 'SubprocessExecutableNotFoundError') throw error;
  });
  return isAbsolute(path ?? '') ? path : undefined;
}

async function isFile(path) {
  return (await stat(path).catch(() => null))?.isFile() === true;
}

export async function cliInstaller(subprocess, id, signal) {
  if (!['linux', 'darwin', 'win32'].includes(process.platform) || !['x64', 'arm64'].includes(process.arch)) return;
  if (id === 'antigravity') {
    const os = process.platform === 'win32' ? 'windows' : process.platform;
    const cpu = process.arch === 'x64' ? 'amd64' : process.arch;
    const musl = os === 'linux' && !process.report.getReport().header.glibcVersionRuntime;
    const tar = os === 'windows' ? null : await lookup(subprocess, 'tar', signal);
    if (os !== 'windows' && !tar) return;
    return (directory, onProgress) => installAntigravity(directory, `${os}_${cpu}${musl ? '_musl' : ''}`, tar, onProgress);
  }
  if (!Object.hasOwn(packages, id)) return;
  const name = packages[id];
  const npm = await lookup(subprocess, process.platform === 'win32' ? 'npm.cmd' : 'npm', signal);
  if (!npm) return;
  let command = [npm];
  if (process.platform === 'win32') {
    const entry = join(dirname(npm), 'node_modules', 'npm', 'bin', 'npm-cli.js');
    if (!await isFile(entry)) return;
    command = [process.execPath, entry];
  }
  return async (directory, onProgress) => {
    let pct = 10;
    onProgress?.(pct);
    const timer = setInterval(() => {
      pct = Math.min(90, pct + (pct < 60 ? 8 : 3));
      onProgress?.(pct);
    }, 500).unref();
    try {
      await run(command[0], [...command.slice(1), 'install', '--prefix', directory,
        '--no-audit', '--no-fund', '--no-save', '--no-package-lock', '--include=optional',
        '--logs-max=0', '--no-update-notifier', name + '@latest'], {
        cwd: directory, timeout: installTimeout, windowsHide: true,
      });
    } finally {
      clearInterval(timer);
    }
    onProgress?.(95);
    return packageLayout(directory, id);
  };
}

async function packageLayout(directory, id) {
  const root = join(directory, 'node_modules', packages[id]);
  const manifest = JSON.parse(await readFile(join(root, 'package.json'), 'utf8'));
  const bin = typeof manifest.bin === 'string' ? manifest.bin : manifest.bin?.[vendors[id].binary];
  if (manifest.name !== packages[id] || typeof manifest.version !== 'string' || !versionPattern.test(manifest.version)
    || typeof bin !== 'string' || isAbsolute(bin)) {
    throw new Error('Invalid CLI package');
  }
  return { entry: relative(directory, join(root, bin)), version: manifest.version };
}

export async function installedProgram(directory, id, { entry, version }) {
  if (typeof entry !== 'string' || !entry || isAbsolute(entry) || typeof version !== 'string' || !versionPattern.test(version)) {
    throw new Error('Invalid CLI installation');
  }
  const root = await realpath(directory);
  const file = await realpath(join(root, entry));
  const path = relative(root, file);
  if (!path || path === '..' || path.startsWith('..' + sep) || isAbsolute(path) || !await isFile(file)) {
    throw new Error('Invalid CLI executable');
  }
  const script = /\.[cm]?js$/i.test(file);
  if (!script && process.platform !== 'win32') await access(file, constants.X_OK);
  return { name: vendors[id].binary, argv: script ? [process.execPath, file] : [file] };
}

async function installAntigravity(directory, platform, tar, onProgress) {
  const signal = AbortSignal.timeout(installTimeout);
  onProgress?.(5);
  const manifest = await fetch(`${releaseBase}/manifests/${platform}.json`, { redirect: 'error', signal });
  if (!manifest.ok) throw new Error('Antigravity release unavailable');
  const { url, sha512, version } = await manifest.json();
  onProgress?.(10);
  const payload = new URL(url);
  if (payload.origin !== 'https://storage.googleapis.com'
    || !payload.pathname.startsWith('/antigravity-public/antigravity-cli/')
    || payload.username || payload.password || !/^[a-f\d]{128}$/i.test(sha512) || !versionPattern.test(version)) {
    throw new Error('Invalid Antigravity release');
  }
  const entry = tar ? 'agy' : 'agy.exe';
  const download = join(directory, tar ? 'release.tar.gz' : entry);
  await downloadAntigravity(payload, download, sha512.toLowerCase(), signal, onProgress);
  if (tar) {
    onProgress?.(88);
    // Extract only the publisher's executable to a path chosen by the bridge.
    const child = spawn(tar, ['-xOzf', download, 'antigravity'], { signal, stdio: ['ignore', 'pipe', 'ignore'] });
    try {
      await Promise.all([
        new Promise((resolve, reject) => {
          child.once('error', reject);
          child.once('close', status => status === 0 ? resolve() : reject(new Error('Antigravity extraction failed')));
        }),
        pipeline(child.stdout, createWriteStream(join(directory, entry), { flags: 'wx' }), { signal }),
      ]);
    } finally {
      if (child.exitCode === null && child.signalCode === null) child.kill();
    }
    await chmod(join(directory, entry), 0o755);
    await unlink(download);
  }
  onProgress?.(95);
  return { entry, version };
}

// Large responses can be truncated by a proxy. Use the release bucket's byte
// ranges and verify both their boundaries and the final publisher digest.
async function downloadAntigravity(url, destination, digest, signal, onProgress) {
  const hash = createHash('sha512');
  let bytes = 0;
  let size;
  do {
    const limit = bytes + archiveChunkBytes;
    const response = await fetch(url, { redirect: 'error', signal,
      headers: { range: `bytes=${bytes}-${limit - 1}`, 'accept-encoding': 'identity' } });
    const range = /^bytes (\d+)-(\d+)\/(\d+)$/.exec(response.headers.get('content-range') ?? '');
    const [start, end, total] = range?.slice(1).map(Number) ?? [];
    if (response.status !== 206 || !response.body || start !== bytes || total > maxArchiveBytes
      || (size !== undefined && total !== size) || end !== Math.min(limit, total) - 1 || end < start) {
      await response.body?.cancel();
      throw new Error('Invalid Antigravity download range');
    }
    size = total;
    const flags = bytes ? 'a' : 'wx';
    await pipeline(Readable.fromWeb(response.body), new Transform({
      transform(chunk, _encoding, next) {
        bytes += chunk.length;
        if (bytes > end + 1) return next(new Error('Invalid Antigravity download size'));
        hash.update(chunk);
        if (size > 0) onProgress?.(10 + Math.min(75, Math.floor((bytes / size) * 75)));
        next(null, chunk);
      },
    }), createWriteStream(destination, { flags }), { signal });
    if (bytes !== end + 1) throw new Error('Incomplete Antigravity download range');
  } while (bytes < size);
  if (hash.digest('hex') !== digest) throw new Error('Antigravity digest mismatch');
}
