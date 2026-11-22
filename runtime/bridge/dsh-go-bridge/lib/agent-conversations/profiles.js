import { readFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { isAbsolute, join } from 'node:path';
import { BoardError, visibleText } from '../collaboration/engine.js';
import { vendors } from './vendors.js';

const roots = {
  claude: ['CLAUDE_CONFIG_DIR'],
  codex: ['CODEX_HOME', 'CODEX_SQLITE_HOME'],
  antigravity: ['GEMINI_HOME', 'HOME', 'USERPROFILE'],
};
export const agentIds = Object.keys(roots);
const object = v => v !== null && typeof v === 'object' && !Array.isArray(v);
const invalid = () => new BoardError(503, 'agent-profile-invalid', 'The host agent profile is invalid');

export async function agentProfiles({ includeCliOnly = false } = {}) {
  let agents = {};
  const path = process.env.DSH_GO_AGENT_PROFILES;
  if (path !== undefined) {
    if (!isAbsolute(path)) throw invalid();
    try { agents = JSON.parse(await readFile(path, 'utf8')).agents; }
    catch { throw invalid(); } // Parser and filesystem errors may include profile contents or locations.
    if (!object(agents)) throw invalid();
  }
  const ids = includeCliOnly ? Object.keys(vendors) : agentIds;
  const configured = path === undefined ? ids : ids.filter(id => Object.hasOwn(agents, id));
  return Object.fromEntries(configured.map(id => {
    const config = agents[id] === undefined ? {} : agents[id];
    if (!object(config)) throw invalid();
    const env = config.env ?? {};
    const models = config.models ?? [];
    const model = config.model;
    if (!object(env) || Object.entries(env).some(([k, v]) =>
      !/^[A-Za-z_][A-Za-z_0-9]*$/.test(k) || typeof v !== 'string' || v.includes('\0'))) throw invalid();
    const effective = { ...process.env, ...env };
    for (const k of roots[id] ?? []) {
      if (effective[k] !== undefined && !isAbsolute(effective[k])) throw invalid();
    }
    const home = (process.platform === 'win32' ? effective.USERPROFILE : effective.HOME) || homedir();
    if (!isAbsolute(home)) throw invalid();
    const root = id === 'claude' ? effective.CLAUDE_CONFIG_DIR || join(home, '.claude')
      : id === 'codex' ? effective.CODEX_HOME || join(home, '.codex')
      : id === 'antigravity' ? join(effective.GEMINI_HOME || join(home, '.gemini'), 'antigravity-cli') : undefined;
    const secrets = Object.entries(effective).filter(([k, v]) => v && /token|secret|password|api_?key|cookie|authorization/i.test(k)).map(([, v]) => v);
    const clean = text => {
      if (typeof text !== 'string') return undefined;
      for (const secret of secrets) text = text.replaceAll(secret, '[redacted]');
      return visibleText(text);
    };
    const safeModel = m => typeof m === 'string' && !!m.trim() && m.length <= 256
      && !/[\x00-\x1f\x7f]/.test(m) && clean(m) === m;
    if (!Array.isArray(models) || !models.every(safeModel) || (model !== undefined && !safeModel(model))) throw invalid();
    return [id, { env, home, root, dbDir: effective.CODEX_SQLITE_HOME || root, project: effective.CLAUDE_CODE_PROJECT_DIR_NAME,
      models: [...new Set(model ? [...models, model] : models)], model, clean }];
  }));
}
