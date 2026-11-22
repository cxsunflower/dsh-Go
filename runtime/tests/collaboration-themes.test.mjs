import assert from 'node:assert/strict';
import { mkdtemp, mkdir, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { collaborationThemes } from '../bridge/dsh-go-bridge/lib/collaboration/themes.js';

test('only the palette names for the selected CLI homes cross the bridge', async t => {
  const home = await mkdtemp(join(tmpdir(), 'dsh-collab-theme-'));
  t.after(() => rm(home, {recursive: true, force: true}));
  const cli = join(home, 'profile');
  await mkdir(join(cli, 'antigravity-cli'), {recursive: true});
  const env = { CLAUDE_CONFIG_DIR: cli, CODEX_HOME: cli, GEMINI_HOME: cli };
  await writeFile(join(cli, 'settings.json'), JSON.stringify({theme: 'light', other: 'private fixture'}));
  await writeFile(join(cli, 'config.toml'), "[profile]\ntheme = 'dark'\n[tui] # CLI\ntheme = 'solarized-dark'\n");
  const settings = join(cli, 'antigravity-cli', 'settings.json');
  await writeFile(settings, JSON.stringify({colorScheme: 'tokyo night'}));
  assert.deepEqual(await collaborationThemes(home, env), {claude: 'light', codex: 'solarized-dark', antigravity: 'tokyo night'});
  await writeFile(settings, JSON.stringify({colorScheme: 'private custom name'}));
  assert.deepEqual(await collaborationThemes(home, env), {claude: 'light', codex: 'solarized-dark'});
  await rm(settings);
  await mkdir(settings);
  assert.deepEqual(await collaborationThemes(home, env), {claude: 'light', codex: 'solarized-dark'});
});
