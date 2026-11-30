import assert from 'node:assert/strict';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { createAgentCliManager } from '../bridge/dsh-go-bridge/lib/agent-conversations/cli-manager.js';

test('CLI lifecycle is isolated, transactional, and fenced against launches', async t => {
  const profile = await mkdtemp(join(tmpdir(), 'dsh-agent-cli-'));
  t.after(() => rm(profile, { recursive: true, force: true }));
  const history = join(profile, 'native-history');
  const manual = join(profile, 'manual-codex');
  await writeFile(history, 'history');
  let manualInstalled = false;
  let running = false;
  let version = '1.0.0';
  let installError = false;
  let pause;
  let entered;
  const platform = process.platform === 'win32' ? 'windows' : 'posix';
  const terminal = {
    dshGoCreateTaskTerminal() {},
    list: owner => running && owner === 'owner' ? [{ id: 'pty', state: 'running' }] : [],
  };
  const subprocess = {
    spawnTerminal() {},
    terminalEnvironment: async () => ({ platform }),
    resolveExecutable: async name => manualInstalled && ['codex', 'codex.exe'].includes(name) ? manual : undefined,
  };
  const ctx = { get: id => ({ profileContext: { dir: profile }, terminalController: terminal, subprocess })[id] };
  const installer = async () => async (directory, onProgress) => {
    onProgress?.(25);
    entered?.();
    await pause;
    if (installError) throw new Error('private package manager log');
    onProgress?.(85);
    await writeFile(join(directory, 'codex.js'), `#!/usr/bin/env node\nconsole.log('${version}')\n`, { mode: 0o755 });
    return { entry: 'codex.js', version };
  };
  let manager = createAgentCliManager(ctx, installer);
  const change = action => manager.mutate({ agent: 'codex', action });
  const launch = start => manager.withProgram(subprocess, platform, 'codex', new AbortController().signal,
    terminal, 'owner', 'pty', start);
  assert.deepEqual((await manager.catalog(subprocess, platform, 'codex')).cliManagement.actions, ['install']);
  await assert.rejects(manager.mutate({ agent: 'dsh', action: 'install' }), { code: 'invalid-request' });
  await assert.rejects(manager.mutate({ agent: 'codex', action: 'install', command: 'custom' }), { code: 'invalid-request' });
  manualInstalled = true;
  await writeFile(manual, 'external');
  await assert.rejects(change('uninstall'), { code: 'agent-cli-action-unavailable' });
  await assert.rejects(change('install'), { code: 'agent-cli-action-unavailable' });
  manualInstalled = false;

  const installation = await change('install');
  const bin = join(profile, 'dsh-go-agent-clis', 'bin');
  const versionFromPath = () => execFileSync('codex', ['--version'], {
    env: { ...process.env, PATH: `${bin}:${process.env.PATH}` }, encoding: 'utf8',
  }).trim();
  if (process.platform !== 'win32') {
    assert.equal(versionFromPath(), '1.0.0');
    await rm(join(bin, 'codex'));
    await manager.restoreCommands(); // Simulate an installation from before PATH publication.
    assert.equal(versionFromPath(), '1.0.0');
  }
  assert.deepEqual(installation.cliManagement, { managed: true, version: '1.0.0', actions: ['update', 'uninstall'] });
  manager = createAgentCliManager(ctx, installer);
  let original;
  await launch(program => { original = program; running = true; });
  assert.equal(original.argv[0], process.execPath);
  await assert.rejects(change('update'), { code: 'agent-cli-busy' });
  await assert.rejects(change('uninstall'), { code: 'agent-cli-busy' });
  running = false;

  installError = true;
  await assert.rejects(change('update'), {
    code: 'agent-cli-operation-failed', message: 'The host could not complete the CLI operation',
  });
  await launch(program => assert.deepEqual(program, original));
  assert.match(await readFile(original.argv[1], 'utf8'), /1\.0\.0/);

  installError = false;
  version = '1.1.0';
  const staging = new Promise(resolve => { entered = resolve; });
  const finish = Promise.withResolvers();
  pause = finish.promise;
  const updating = change('update');
  await staging;
  try {
    assert.deepEqual(manager.status('codex'), { version: 1, agent: 'codex', active: true, action: 'update', progress: 25 });
    await assert.rejects(launch(() => assert.fail('a launch must wait for the update')), { code: 'agent-cli-busy' });
    await assert.rejects(change('uninstall'), { code: 'agent-cli-busy' });
  } finally {
    finish.resolve();
  }
  assert.equal((await updating).cliManagement.version, '1.1.0');
  assert.deepEqual(manager.status('codex'), { version: 1, agent: 'codex', active: false });
  if (process.platform !== 'win32') assert.equal(versionFromPath(), '1.1.0');
  await assert.rejects(readFile(original.argv[1]), { code: 'ENOENT' });
  let updated;
  await launch(program => { updated = program; });
  manualInstalled = true;
  assert.equal((await change('uninstall')).installed, true, 'the external installation is still detected');
  if (process.platform !== 'win32') await assert.rejects(readFile(join(bin, 'codex')), { code: 'ENOENT' });
  await assert.rejects(readFile(updated.argv[1]), { code: 'ENOENT' });
  await launch(program => assert.deepEqual(program.argv, [manual]));
  assert.equal(await readFile(manual, 'utf8'), 'external');
  assert.equal(await readFile(history, 'utf8'), 'history');
});
