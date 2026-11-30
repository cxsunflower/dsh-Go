import { createHash } from 'node:crypto';
import { mkdir } from 'node:fs/promises';
import { dirname, isAbsolute, join } from 'node:path';
import { BoardError, identifier, invalid, ownerOf } from '../collaboration/engine.js';
import { agyIdentityOptions, sessionUuid, supportsTaskTerminal } from '../collaboration/execution.js';
import { providerIdentity } from '../collaboration/provider-identity.js';
import { readIdentity, samePath, saveIdentity, validId } from '../collaboration/pty-transcript.js';
import { agentTheme } from '../collaboration/themes.js';
import { agentIds, agentProfiles } from './profiles.js';
import { deleteProviderSession, providerSessions } from './provider-stores.js';
import { permissionArgs, vendorExecutable, vendorMetadata, vendors } from './vendors.js';

const unavailable = () => new BoardError(409, 'agent-unavailable', 'The selected CLI is unavailable on this host');
const noSession = () => new BoardError(409, 'resume-unavailable', 'This native session is unavailable in the selected workspace');

function grantFor(ctx, { lead, id, agent, cwd }) {
  if (!Object.hasOwn(vendors, agent)) throw unavailable();
  if (!identifier(id) || !isAbsolute(cwd ?? '')) throw invalid('A launch ID and absolute workspace are required');
  if (!samePath(cwd, lead.session.header.cwd)) throw new BoardError(409, 'workspace-mismatch', 'The terminal owner belongs to another workspace');
  const dir = ctx.get('profileContext').dir;
  const key = createHash('sha256').update(JSON.stringify([dir, ownerOf(lead), id, agent, cwd])).digest('hex');
  // The patched controller rejects public terminal/create for the entire dsh-go-task- prefix.
  return { terminalId: 'dsh-go-task-agent-' + key, uuid: sessionUuid(key), originator: 'dsh_go_' + key,
    file: join(dir, 'dsh-go-agent-conversations', 'identities', key) };
}

export function createAgentAdapters(ctx, cliManager) {
  return {
    terminalId: launch => grantFor(ctx, launch).terminalId,
    async catalog() {
      const subprocess = ctx.get('subprocess');
      if (!supportsTaskTerminal(ctx.get('terminalController'), subprocess)) return [];
      const signal = new AbortController().signal;
      const { platform } = await subprocess.terminalEnvironment(signal);
      const profiles = await agentProfiles({ includeCliOnly: true });
      return Promise.all(Object.entries(profiles).map(async ([id, profile]) => {
        const status = cliManager ? await cliManager.catalog(subprocess, platform, id, signal)
          : { installed: !!await vendorExecutable(subprocess, platform, id, signal) };
        return { id, ...status, models: profile.models, model: profile.model, ...vendorMetadata(id),
          theme: status.installed && vendors[id].chat ? await agentTheme(id, profile.home, { ...process.env, ...profile.env }) : undefined };
      }));
    },
    async profileIdentity(agent) {
      if (!agentIds.includes(agent)) return;
      const profile = (await agentProfiles())[agent];
      if (!profile) throw unavailable();
      return providerIdentity(ctx, agent, profile);
    },
    async history({ agent, cwd, nativeId } = {}) {
      if (agent !== undefined && !agentIds.includes(agent)) return [];
      if (cwd !== undefined && !isAbsolute(cwd)) throw invalid('An absolute workspace is required');
      const profiles = await agentProfiles();
      const ids = Object.keys(profiles).filter(id => agent === undefined || id === agent);
      return (await Promise.all(ids.map(async id => {
        const identity = providerIdentity(ctx, id, profiles[id]);
        return (await providerSessions(id, profiles[id], { cwd, nativeId })).map(row => ({ ...row, ...identity }));
      }))).flat();
    },
    async start({ lead, id, agent, cwd, model, prompt, nativeId, permissionMode = 'default', profileId, hostId, restart = false }) {
      const grant = grantFor(ctx, { lead, id, agent, cwd });
      const vendor = vendors[agent];
      const modeArgs = permissionArgs(agent, permissionMode);
      const sub = lead.ctx.get('subprocess');
      const terminal = ctx.get('terminalController');
      if (!supportsTaskTerminal(terminal, sub)) throw unavailable();
      if (prompt !== undefined && (typeof prompt !== 'string' || prompt.includes('\0'))) throw invalid('Invalid CLI prompt');
      const profile = (await agentProfiles({ includeCliOnly: true }))[agent];
      if (!profile) throw unavailable();
      if (profileId !== undefined) {
        const current = providerIdentity(ctx, agent, profile);
        if (current.profileId !== profileId || current.hostId !== hostId) throw noSession();
      }
      if (nativeId !== undefined) {
        const matches = vendor.chat && validId(nativeId) ? await providerSessions(agent, profile, { cwd, nativeId }) : [];
        if (matches.length !== 1) {
          if (!restart) throw noSession();
          nativeId = undefined;
        }
      }
      if (nativeId === undefined) {
        model ??= profile.model;
        if (model !== undefined && !profile.models.includes(model)) throw invalid('Unknown model for this agent');
      }
      const signal = new AbortController().signal;
      let platform, spec;
      try {
        ({ platform } = await sub.terminalEnvironment(signal));
        // An imported session keeps its own native model selection on resume.
        const args = [...modeArgs, ...(model && !nativeId ? ['--model', model] : [])];
        const env = { ...profile.env };
        if (agent === 'claude') args.push(...(nativeId ? ['--resume', nativeId] : ['--session-id', grant.uuid]));
        if (agent === 'codex') {
          // A shared daemon can inherit another launch's environment. The embedded
          // server records this process's originator in the root rollout header.
          args.push('--no-daemon');
          if (nativeId) args.push('resume', nativeId);
          else env.CODEX_INTERNAL_ORIGINATOR_OVERRIDE = grant.originator;
        }
        if (agent === 'antigravity') {
          if (nativeId) args.push('--conversation', nativeId);
          else {
            const capture = await agyIdentityOptions(sub, platform, grant.file, cwd, signal);
            if (!capture.env) throw unavailable();
            args.push(...capture.args);
            Object.assign(env, capture.env);
          }
        }
        if (prompt !== undefined) args.push(...(vendor.prompt ? [`${vendor.prompt}=${prompt}`]
          : [agent === 'antigravity' ? '--prompt-interactive' : '--', prompt]));
        spec = { args, cwd, env };
      } catch (error) {
        if (error instanceof BoardError) throw error;
        throw unavailable();
      }
      const start = async program => {
        if (!program) throw unavailable();
        try {
          await terminal.dshGoCreateTaskTerminal(lead, grant.terminalId, {
            name: program.name, argv: [...program.argv, ...spec.args], cwd: spec.cwd, env: spec.env,
          }, signal);
        } catch {
          throw new BoardError(503, 'terminal-start-failed', 'The host could not start the selected CLI');
        }
      };
      if (cliManager) await cliManager.withProgram(sub, platform, agent, signal, terminal, lead.id, grant.terminalId, start);
      else await start(await vendorExecutable(sub, platform, agent, signal));
      const known = nativeId ?? (agent === 'claude' ? grant.uuid : undefined);
      return { terminalId: grant.terminalId, ...(known && { nativeId: known }) };
    },
    async identity({ lead, id, agent, cwd, profileId, hostId }) {
      if (!agentIds.includes(agent)) return;
      const grant = grantFor(ctx, { lead, id, agent, cwd });
      const nativeId = agent === 'claude' ? grant.uuid : await readIdentity(grant.file);
      if (agent === 'antigravity' && !nativeId) return;
      const profile = (await agentProfiles())[agent];
      if (!profile) return;
      if (profileId !== undefined) {
        const current = providerIdentity(ctx, agent, profile);
        if (current.profileId !== profileId || current.hostId !== hostId) return;
      }
      const rows = await providerSessions(agent, profile, { cwd, nativeId,
        originator: agent === 'codex' ? grant.originator : undefined });
      if (rows.length !== 1) return;
      if (nativeId) return nativeId;
      await mkdir(dirname(grant.file), { recursive: true, mode: 0o700 });
      const bound = await saveIdentity(grant.file, rows[0].nativeId);
      if (bound === rows[0].nativeId) return bound;
    },
    async transcript({ agent, nativeId, cwd, profileId, hostId }) {
      if (Object.hasOwn(vendors, agent) && !vendors[agent].chat) {
        throw new BoardError(409, 'transcript-unavailable', 'Native chat is unavailable for this CLI');
      }
      if (!agentIds.includes(agent) || !validId(nativeId) || !isAbsolute(cwd ?? '')) throw noSession();
      const profile = (await agentProfiles())[agent];
      if (!profile) throw unavailable();
      if (profileId !== undefined) {
        const current = providerIdentity(ctx, agent, profile);
        if (current.profileId !== profileId || current.hostId !== hostId) throw noSession();
      }
      const rows = await providerSessions(agent, profile, { cwd, nativeId, transcript: true });
      // A live CLI may not have flushed its first native record yet.
      return rows.length === 1 ? rows[0].items : [];
    },
    async deleteHistory({ agent, nativeId, cwd, profileId, hostId }) {
      if (!agentIds.includes(agent) || !validId(nativeId) || !isAbsolute(cwd ?? '')) return;
      const profile = (await agentProfiles())[agent];
      if (!profile) return;
      if (profileId !== undefined) {
        const current = providerIdentity(ctx, agent, profile);
        if (current.profileId !== profileId || current.hostId !== hostId) return;
      }
      await deleteProviderSession(agent, profile, { cwd, nativeId });
    },
  };
}
