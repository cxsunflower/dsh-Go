// Exit the owner process at two different sides of the real PTY adapter's
// return. The fixture controller records the native allocation identity.
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createCollaborationBoard } from '../bridge/dsh-go-bridge/lib/collaboration/board.js';

const [dir, cwd, phase] = process.argv.slice(2);
const lead = { id: 'lead', session: { header: { id: 'lead', createdAt: 100, cwd } } };
const services = {
  profileContext: { dir }, agents: new Map([[lead.id, lead]]),
  sessionController: { resolveAgent: async () => ({ agent: lead }) }, workingDirectory: { ensure: async () => cwd },
  subprocess: { capabilities: { pty: true }, terminalEnvironment: async () => ({ platform: 'linux' }),
    resolveExecutable: async name => '/test/' + name, spawnTerminal() {} },
  terminalController: { async dshGoCreateTaskTerminal(_agent, terminalId) {
    writeFileSync(join(dir, 'allocation'), terminalId);
    if (phase === 'allocated') process.exit(71);
  } },
};
lead.ctx = { get: k => services[k] };
const board = createCollaborationBoard(lead.ctx);
await board.mutate({ leadId: 'lead', action: 'create', requestId: 'one', agent: 'claude',
  title: 'writer', description: 'Fixture writer', write: true, blockedBy: [] });
process.exit(72);
