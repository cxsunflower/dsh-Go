// Invoked by this agy process's title callback. Keep only its first conversation ID.
import { samePath, saveIdentity, validId } from './pty-transcript.js';

async function capture() {
  let json = '';
  process.stdin.setEncoding('utf8');
  for await (const chunk of process.stdin) json += chunk;
  const state = JSON.parse(json);
  process.stdout.write('Antigravity');
  if (validId(state.conversation_id) && samePath(process.env.DSH_GO_TASK_CWD, state.cwd)) {
    await saveIdentity(process.env.DSH_GO_TASK_IDENTITY, state.conversation_id);
  }
}

// Neither a provider payload nor a JSON parser error belongs in a process log.
capture().catch(() => { process.exitCode = 1; });
