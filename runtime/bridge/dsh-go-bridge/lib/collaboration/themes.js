import { readFile, stat } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';

// Export only recognized palette names. Provider configuration may also hold
// credentials and paths; none of its other contents belong in a board reply.
const palettes = new Set([
  'terminal', 'light', 'dark', 'light-ansi', 'dark-ansi', 'light-daltonized', 'dark-daltonized',
  'solarized light', 'solarized dark', 'solarized-light', 'solarized-dark',
  'colorblind-friendly light', 'colorblind-friendly dark', 'tokyo night', 'tokyo-night', 'tokyonight-night',
  'base16-ocean.light', 'base16-ocean.dark', 'catppuccin-mocha', 'dracula',
]);
const cache = new Map();

function codexTheme(text) {
  let inTui = false;
  for (const line of text.split(/\r?\n/)) {
    if (/^\s*\[/.test(line)) inTui = /^\s*\[tui\]\s*(?:#.*)?$/.test(line);
    else if (inTui) {
      const match = /^\s*theme\s*=\s*["']([^"']+)["']\s*(?:#.*)?$/.exec(line);
      if (match) return match[1];
    }
  }
}

async function readPalette(path, select) {
  try {
    const file = await stat(path);
    if (!file.isFile()) return undefined;
    const { mtimeMs, size } = file;
    const previous = cache.get(path);
    if (previous?.mtimeMs === mtimeMs && previous.size === size) return previous.palette;
    const name = select(await readFile(path, 'utf8'));
    const palette = typeof name === 'string' && palettes.has(name.toLowerCase()) ? name.toLowerCase() : undefined;
    cache.set(path, { mtimeMs, size, palette });
    return palette;
  } catch (error) {
    // The CLI may have no preference, or may be replacing its settings file.
    if (['ENOENT', 'ENOTDIR', 'EACCES', 'EPERM'].includes(error.code) || error instanceof SyntaxError) return undefined;
    throw error;
  }
}

export async function agentTheme(agent, home = homedir(), env = process.env) {
  if (agent === 'claude') {
    const config = env.CLAUDE_CONFIG_DIR || join(home, '.claude');
    const theme = text => JSON.parse(text).theme;
    return await readPalette(join(config, 'settings.json'), theme) ?? readPalette(join(home, '.claude.json'), theme);
  }
  if (agent === 'codex') return readPalette(join(env.CODEX_HOME || join(home, '.codex'), 'config.toml'), codexTheme);
  return readPalette(join(env.GEMINI_HOME || join(home, '.gemini'), 'antigravity-cli', 'settings.json'),
    text => JSON.parse(text).colorScheme);
}

export async function collaborationThemes(home = homedir(), env = process.env) {
  const entries = await Promise.all(['claude', 'codex', 'antigravity'].map(async id => [id, await agentTheme(id, home, env)]));
  return Object.fromEntries(entries.filter(([, value]) => value));
}
