import { randomUUID } from 'node:crypto';
import { access, lstat, mkdir, readFile, readlink, rename, rm, symlink, writeFile } from 'node:fs/promises';
import { constants } from 'node:fs';
import { dirname, isAbsolute, join, relative } from 'node:path';
import { BoardError, invalid } from '../collaboration/engine.js';
import { supportsTaskTerminal } from '../collaboration/execution.js';
import { cliInstaller, installedProgram } from './cli-installers.js';
import { agentProfiles } from './profiles.js';
import { vendorExecutable, vendors } from './vendors.js';

const busy = () => new BoardError(409, 'agent-cli-busy', 'This CLI has an active terminal or operation');
const unavailable = () => new BoardError(409, 'agent-cli-action-unavailable', 'This CLI action is unavailable on this host');
const operations = ['install', 'update', 'uninstall'];
const releasePattern = /^release-[a-f0-9-]{36}$/;
const posixCommands = process.platform !== 'win32';
const commandPath = (folder, id) => join(dirname(folder), 'bin', vendors[id].binary);

// Publish only into the profile's own bin directory; leave system installs alone.
async function publish(folder, id, program) {
  if (!posixCommands) return;
  const command = commandPath(folder, id);
  await ensureDirectory(dirname(command));
  const previous = await readlink(command).catch(error => {
    if (error.code !== 'ENOENT') throw error;
  });
  if (!program) {
    if (previous !== undefined) await rm(command);
    return;
  }
  const entry = program.argv.at(-1);
  await access(entry, constants.X_OK);
  const target = relative(dirname(command), entry);
  if (previous === target) return;
  const staged = command + '.' + randomUUID();
  await symlink(target, staged);
  try { await rename(staged, command); }
  finally { await rm(staged, { force: true }); }
}

async function ensureDirectory(path) {
  await mkdir(path, { mode: 0o700 }).catch(error => {
    if (error.code !== 'EEXIST') throw error;
  });
  if (!(await lstat(path)).isDirectory()) throw new Error('Invalid CLI directory');
}

export function createAgentCliManager(ctx, installerFor = cliInstaller) {
  const changing = new Map();
  const launching = new Map();
  const terminals = new Map();
  const folderFor = id => join(ctx.get('profileContext').dir, 'dsh-go-agent-clis', id);

  async function managed(folder, id) {
    // Do not follow a redirected lifecycle directory on removal.
    for (const path of [dirname(folder), folder]) {
      const info = await lstat(path).catch(error => {
        if (error.code !== 'ENOENT') throw error;
      });
      if (!info) return;
      if (!info.isDirectory()) throw new Error('Invalid CLI directory');
    }
    const content = await readFile(join(folder, 'current.json'), 'utf8').catch(error => {
      if (error.code !== 'ENOENT') throw error;
    });
    if (content === undefined) return;
    const layout = JSON.parse(content);
    if (typeof layout.release !== 'string' || !releasePattern.test(layout.release)) throw new Error('Invalid CLI release');
    const directory = join(folder, layout.release);
    const info = await lstat(directory).catch(error => {
      if (error.code !== 'ENOENT') throw error;
    });
    if (info && !info.isDirectory()) throw new Error('Invalid CLI release directory');
    const program = await installedProgram(directory, id, layout).catch(error => {
      if (error.code !== 'ENOENT' && error.code !== 'EACCES') throw error;
    });
    return { layout, directory, program };
  }

  async function inspect(folder, subprocess, platform, id, signal) {
    const current = await managed(folder, id);
    const native = current?.program ?? await vendorExecutable(subprocess, platform, id, signal);
    const install = await installerFor(subprocess, id, signal);
    const actions = current
      ? [...(install ? ['update'] : []), 'uninstall']
      : install && !native ? ['install'] : [];
    return {
      current, install, actions, installed: !!native,
      cliManagement: { managed: !!current, version: current?.program && current.layout.version, actions },
    };
  }

  function hasActiveTerminal(id) {
    const current = terminals.get(id);
    if (!current) return false;
    for (const [key, { terminal, owner, terminalId }] of current) {
      if (!terminal.list(owner).some(item => item.id === terminalId && item.state === 'running')) current.delete(key);
    }
    if (current.size === 0) terminals.delete(id);
    return current.size > 0;
  }

  return {
    async restoreCommands() {
      if (!posixCommands) return;
      for (const id of Object.keys(vendors)) {
        if (changing.has(id)) continue;
        changing.set(id, { action: 'restore', progress: 0 });
        try {
          const folder = folderFor(id);
          const current = await managed(folder, id);
          if (current?.program) await publish(folder, id, current.program);
        } catch (error) {
          ctx.logger?.warn?.(`Could not restore ${vendors[id].binary} command (${error.code ?? 'invalid installation'})`);
        } finally {
          changing.delete(id);
        }
      }
    },
    status(agent) {
      if (typeof agent !== 'string' || !Object.hasOwn(vendors, agent)) throw invalid('Invalid CLI management request');
      const current = changing.get(agent);
      const active = !!current && operations.includes(current.action);
      return {
        version: 1,
        agent,
        active,
        ...(active && { action: current.action, progress: current.progress }),
      };
    },
    async catalog(subprocess, platform, id, signal) {
      const { installed, cliManagement } = await inspect(folderFor(id), subprocess, platform, id, signal);
      return { installed, cliManagement };
    },
    async withProgram(subprocess, platform, id, signal, terminal, owner, terminalId, start) {
      if (changing.has(id)) throw busy();
      launching.set(id, (launching.get(id) ?? 0) + 1);
      try {
        const current = await managed(folderFor(id), id);
        const program = current?.program ?? await vendorExecutable(subprocess, platform, id, signal);
        if (current?.program) {
          hasActiveTerminal(id);
          if (!terminals.has(id)) terminals.set(id, new Map());
          terminals.get(id).set(terminalId, { terminal, owner, terminalId });
        }
        return await start(program);
      } finally {
        const count = launching.get(id) - 1;
        if (count) launching.set(id, count);
        else launching.delete(id);
      }
    },
    async mutate(input) {
      const { agent, action } = input ?? {};
      if (typeof agent !== 'string' || !Object.hasOwn(vendors, agent)
        || !operations.includes(action) || Object.keys(input).length !== 2) {
        throw invalid('Invalid CLI management request');
      }
      if (changing.has(agent) || launching.has(agent) || hasActiveTerminal(agent)) throw busy();
      const progressState = { action, progress: 0 };
      const updateProgress = value => {
        if (typeof value === 'number' && Number.isFinite(value)) {
          progressState.progress = Math.max(progressState.progress, Math.min(100, Math.round(value)));
        }
      };
      changing.set(agent, progressState);
      try {
        const subprocess = ctx.get('subprocess');
        const profile = ctx.get('profileContext')?.dir;
        if (!supportsTaskTerminal(ctx.get('terminalController'), subprocess)
          || !isAbsolute(profile ?? '')
          || !Object.hasOwn(await agentProfiles({ includeCliOnly: true }), agent)) throw unavailable();
        const folder = join(profile, 'dsh-go-agent-clis', agent);
        const signal = new AbortController().signal;
        const { platform } = await subprocess.terminalEnvironment(signal);
        const { current, install, actions } = await inspect(folder, subprocess, platform, agent, signal);
        if (!actions.includes(action)) throw unavailable();
        updateProgress(5);
        const marker = join(folder, 'current.json');
        if (action === 'uninstall') {
          updateProgress(35);
          await publish(folder, agent, null);
          updateProgress(70);
          await rm(current.directory, { recursive: true, force: true });
          await rm(marker);
          updateProgress(100);
        } else {
          await ensureDirectory(dirname(folder));
          await ensureDirectory(folder);
          const release = 'release-' + randomUUID();
          const directory = join(folder, release);
          const staged = join(folder, release + '.json');
          await mkdir(directory, { mode: 0o700 });
          try {
            const layout = { ...await install(directory, updateProgress), release };
            updateProgress(95);
            const program = await installedProgram(directory, agent, layout);
            await writeFile(staged, JSON.stringify(layout), { mode: 0o600, flag: 'wx' });
            await publish(folder, agent, program);
            try { await rename(staged, marker); }
            catch (error) { await publish(folder, agent, current?.program); throw error; }
            updateProgress(100);
          } catch (error) {
            await rm(staged, { force: true }).catch(() => {});
            await rm(directory, { recursive: true, force: true }).catch(() => {});
            throw error;
          }
          if (current) await rm(current.directory, { recursive: true, force: true });
        }
        const { installed, cliManagement } = await inspect(folder, subprocess, platform, agent, signal);
        return { version: 1, agent, installed, cliManagement };
      } catch (error) {
        if (error instanceof BoardError) throw error;
        throw new BoardError(503, 'agent-cli-operation-failed', 'The host could not complete the CLI operation');
      } finally {
        changing.delete(agent);
      }
    },
  };
}
