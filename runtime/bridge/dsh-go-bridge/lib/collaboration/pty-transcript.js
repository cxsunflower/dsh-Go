import { mkdir, open, readFile, readdir, realpath, stat, writeFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { basename, dirname, isAbsolute, join, relative, resolve, sep, toNamespacedPath } from 'node:path';
import { Writable } from 'node:stream';
import { pipeline } from 'node:stream/promises';
import * as zlib from 'node:zlib';
import { BoardError, visibleText } from './engine.js';

export const validId = id => typeof id === 'string' && /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(id);
export const missing = error => error?.code === 'ENOENT' || error?.code === 'ENOTDIR';
const unavailable = () => new BoardError(503, 'transcript-unavailable', 'The CLI transcript could not be read');
const maxBytes = 2 * 1024 * 1024;
const maxItems = 256;

export const samePath = (a, b) => typeof a === 'string' && typeof b === 'string' && isAbsolute(a) && isAbsolute(b)
  && relative(toNamespacedPath(a), toNamespacedPath(b)) === '';

export async function saveIdentity(file, id) {
  try {
    await writeFile(file, id, { flag: 'wx', mode: 0o600 });
    return id;
  } catch (error) {
    if (error.code !== 'EEXIST') throw error;
    return readIdentity(file);
  }
}

export async function readIdentity(file) {
  try {
    const id = await readFile(file, 'utf8');
    return validId(id) ? id : undefined;
  } catch (error) {
    if (!missing(error)) throw unavailable();
  }
}

// Expose visible conversation text, tool names, and explicitly documented
// user-facing reasoning summaries only. Never serialize a provider message
// wholesale or expose raw thinking, encrypted reasoning, auth, or tool output.
const display = value => typeof value === 'string' ? visibleText(value) : '';

function item(id, kind, text = '', title = '') {
  return { id: String(id), kind, title: display(title), text: display(text) };
}

function reasoningSummary(entries, structured = false) {
  if (!Array.isArray(entries)) return '';
  const parts = [];
  for (const entry of entries) {
    const raw = structured
      ? (entry?.type === 'summary_text' && typeof entry.text === 'string' ? entry.text : '')
      : (typeof entry === 'string' ? entry : '');
    const trimmed = raw.trim();
    if (trimmed) parts.push(trimmed);
  }
  return parts.join('\n\n');
}

export async function nativePath(root, parts) {
  // Validate the native path, including intermediate links, before opening it.
  const expected = join(await realpath(root), ...parts);
  if (samePath(expected, await realpath(expected))) return expected;
}

export async function openNative(root, parts) {
  const path = await nativePath(root, parts);
  if (path && (await stat(path)).isFile()) return open(path, 'r');
}

async function* fileChunks(handle) {
  for (let pos = 0; ;) {
    const buffer = Buffer.allocUnsafe(16384);
    const { bytesRead } = await handle.read(buffer, 0, buffer.length, pos);
    if (!bytesRead) return;
    pos += bytesRead;
    yield buffer.subarray(0, bytesRead);
  }
}

async function scanChunks(handle, compressed, consume) {
  if (!compressed) {
    for await (const chunk of fileChunks(handle)) if (consume(chunk) === false) break;
    return;
  }
  // Header reads end before EOF. Join the entire decoder pipeline before
  // returning the handle to its caller, including intentional cancellation.
  const stop = new AbortController();
  const sink = new Writable({
    write(chunk, _, done) {
      try { if (consume(chunk) === false) stop.abort(); }
      catch (error) { done(error); return; }
      done();
    },
  });
  try { await pipeline(fileChunks(handle), zlib.createZstdDecompress(), sink, { signal: stop.signal }); }
  catch (error) { if (!stop.signal.aborted || error.code !== 'ABORT_ERR') throw error; }
}

// Read just enough of the prefix to find a complete native metadata row.
export async function firstNativeRow(handle, select, compressed = false) {
  let pending = [], size = 0, result;
  await scanChunks(handle, compressed, chunk => {
    size += chunk.length;
    let end;
    while ((end = chunk.indexOf(10)) >= 0) {
      pending.push(chunk.subarray(0, end));
      const line = Buffer.concat(pending).toString('utf8').trimEnd();
      result = line && select(JSON.parse(line));
      if (result) return false;
      pending = [];
      chunk = chunk.subarray(end + 1);
    }
    if (size >= maxBytes) return false;
    pending.push(chunk);
  });
  return result;
}

export async function recentRows(handle, size, project) {
  const start = Math.max(0, size - maxBytes);
  const buffer = Buffer.allocUnsafe(size - start);
  let length = 0;
  while (length < buffer.length) {
    const { bytesRead } = await handle.read(buffer, length, buffer.length - length, start + length);
    if (!bytesRead) break;
    length += bytesRead;
  }
  return projectRows(buffer.subarray(0, length), start, project);
}

function projectRows(buffer, start, project) {
  const length = buffer.length, items = [];
  let at = 0;
  while (at < length) {
    const lf = buffer.subarray(at, length).indexOf(10);
    if (lf < 0) break; // A native writer may be halfway through the final record.
    if (!start || at > 0) {
      const raw = buffer.toString('utf8', at, at + lf).trimEnd();
      if (raw) items.push(...project(JSON.parse(raw), start + at));
    }
    at += lf + 1;
  }
  return items.slice(-maxItems);
}

async function jsonLines(root, parts, project) {
  const handle = await openNative(root, parts);
  if (!handle) return [];
  try {
    return await recentRows(handle, (await handle.stat()).size, project);
  } finally {
    await handle.close();
  }
}

export function claudeRow(row, offset, id) {
  if (row.sessionId !== id || row.isSidechain || row.isMeta || !['user', 'assistant'].includes(row.type)) return [];
  const key = row.uuid ?? offset;
  const content = row.message?.content;
  if (typeof content === 'string') return [item(key, row.type, content)];
  if (!Array.isArray(content)) return [];
  return content.flatMap((block, index) => {
    const keyPart = key + '-' + index;
    if (block.type === 'text') return [item(keyPart, row.type, block.text)];
    if (block.type === 'tool_use') return [item(keyPart, 'tool', '', block.name)];
    if (block.type === 'tool_result') return [item(keyPart, 'tool-result', block.is_error ? 'Failed' : 'Completed')];
    return [];
  });
}

async function claudeItems(id, cwd) {
  const root = join(process.env.CLAUDE_CONFIG_DIR || join(homedir(), '.claude'), 'projects');
  const encoded = cwd.replace(/[^a-zA-Z0-9]/g, '-');
  const custom = process.env.CLAUDE_CONFIG_DIR && process.env.CLAUDE_CODE_PROJECT_DIR_NAME;
  const projects = custom && /^[\w-]{1,64}$/.test(custom) ? [custom, encoded] : [encoded];
  if (encoded.length > 200) {
    const entries = await readdir(root, { withFileTypes: true });
    projects.push(...entries.filter(e => e.isDirectory() && e.name.startsWith(encoded.slice(0, 200) + '-')).map(e => e.name));
  }
  for (const project of projects) {
    try { return await jsonLines(root, [project, id + '.jsonl'], (row, offset) => claudeRow(row, offset, id)); }
    catch (error) { if (!missing(error)) throw error; }
  }
  return [];
}

export function agyRow(row) {
  if (!Number.isSafeInteger(row.step_index)) return [];
  const key = row.step_index;
  if (row.type === 'USER_INPUT' && row.source === 'USER_EXPLICIT' && typeof row.content === 'string') {
    const request = /<USER_REQUEST>([\s\S]*?)<\/USER_REQUEST>/.exec(row.content);
    return [item(key, 'user', request ? request[1].trim() : row.content)];
  }
  if (row.type !== 'PLANNER_RESPONSE' || row.source !== 'MODEL') return [];
  const items = row.content ? [item(key, 'assistant', row.content)] : [];
  for (const [index, call] of (row.tool_calls ?? []).entries()) {
    if (typeof call.name === 'string') items.push(item(key + '-tool-' + index, 'tool', '', call.name));
  }
  return items;
}

function codexRollout(threadId) {
  const completed = new Set();
  const unpaired = new Map();
  let turn;

  // Some CLI versions emit both representations. Pair equal messages once per
  // occurrence within a turn, preserving repeated replies and the native item ID.
  function message(kind, text, offset, nativeId) {
    if (typeof text !== 'string' || !text) return [];
    const modern = typeof nativeId === 'string' && nativeId.trim().length > 0;
    const completedKey = kind + '\0' + nativeId;
    if (modern && completed.has(completedKey)) return [];
    if (modern) completed.add(completedKey);
    const key = kind + '\0' + text;
    const prior = unpaired.get(key);
    if (prior && prior.modern !== modern) {
      const copy = prior.items.shift();
      if (modern) copy.id = nativeId;
      if (!prior.items.length) unpaired.delete(key);
      return [];
    }
    const entry = item(modern ? nativeId : offset, kind, text);
    if (prior) prior.items.push(entry);
    else unpaired.set(key, { modern, items: [entry] });
    return [entry];
  }

  return (row, offset) => {
    const data = row.payload;
    if (!data || (data.thread_id != null && data.thread_id !== threadId)) return [];
    if (data.turn_id != null) {
      if (turn != null && data.turn_id !== turn) unpaired.clear();
      turn = data.turn_id;
    }
    if (row.type === 'event_msg') {
      if (data.type === 'task_started' || data.type === 'task_complete') unpaired.clear();
      if (data.type === 'user_message') return message('user', data.message, offset);
      if (data.type === 'agent_message') return message('assistant', data.message, offset);
      if (data.type === 'item_completed') {
        const value = data.item;
        if (value?.type === 'Reasoning') {
          return message('reasoning', reasoningSummary(value.summary_text), offset, value.id);
        }
        if (!['UserMessage', 'AgentMessage'].includes(value?.type) || !Array.isArray(value.content)) return [];
        const text = value.content.filter(b => ['text', 'Text'].includes(b?.type) && typeof b.text === 'string').map(b => b.text).join('\n');
        return message(value.type === 'UserMessage' ? 'user' : 'assistant', text, offset, value.id);
      }
    } else if (row.type === 'response_item') {
      if (data.type === 'reasoning') {
        return message('reasoning', reasoningSummary(data.summary, true), offset, data.id);
      }
      if (['function_call', 'custom_tool_call'].includes(data.type)) return [item(offset, 'tool', '', data.name)];
      if (['function_call_output', 'custom_tool_call_output'].includes(data.type)) return [item(offset, 'tool-result')];
    }
    return [];
  };
}

function projectedItem(row) {
  const value = JSON.parse(row.body);
  if (value.type === 'userMessage') return [item(row.id, 'user', value.content.filter(b => b.type === 'text').map(b => b.text).join('\n'))];
  if (value.type === 'agentMessage') return [item(row.id, 'assistant', value.text)];
  if (value.type === 'reasoning') {
    const text = reasoningSummary(value.summary);
    return text ? [item(row.id, 'reasoning', text)] : [];
  }
  if (['commandExecution', 'fileChange', 'mcpToolCall', 'dynamicToolCall', 'webSearch'].includes(value.type)) {
    return [item(row.id, 'tool', '', value.tool ?? value.type)];
  }
  return [];
}

export async function queryFile(path, query) {
  try { await stat(path); } catch (error) { if (missing(error)) return; throw error; }
  const db = new (process.getBuiltinModule('node:sqlite').DatabaseSync)(path, { readOnly: true });
  try { return query(db); } finally { db.close(); }
}

export async function openCodexRoot(home, thread, cwd) {
  if (!thread.rollout_path || !isAbsolute(thread.rollout_path) || !basename(thread.rollout_path).endsWith('-' + thread.id + '.jsonl')) return;
  const path = relative(toNamespacedPath(home), toNamespacedPath(thread.rollout_path));
  const parts = path.split(sep);
  if (!['sessions', 'archived_sessions'].includes(parts[0]) || isAbsolute(path) || parts.includes('..')) return;
  let handle;
  let accepted = false;
  try {
    let compressed = false;
    try { handle = await openNative(home, parts); }
    catch (error) {
      if (!missing(error) || !zlib.createZstdDecompress) throw error;
      const compressedParts = [...parts.slice(0, -1), parts.at(-1) + '.zst'];
      handle = await openNative(home, compressedParts);
      compressed = true;
    }
    if (!handle) return;
    const { size } = await handle.stat();
    const header = await firstNativeRow(handle, row => row, compressed);
    if (!header) return;
    const meta = header.payload;
    if (header.type !== 'session_meta' || meta?.id !== thread.id || !samePath(cwd, meta.cwd)) return;
    // Forks can inherit the complete first prompt and cwd. Only a verified
    // non-root header can remove a candidate from the uniqueness check.
    if (meta.forked_from_id != null || meta.parent_thread_id != null
      || (meta.thread_source != null && meta.thread_source !== 'user') || meta.source?.subagent != null) return null;
    if (meta.source != null && meta.source !== thread.source) return;
    accepted = true;
    return { handle, size, compressed, id: thread.id, originator: meta.originator };
  } catch (error) {
    if (!missing(error)) throw error;
  } finally {
    if (!accepted) await handle?.close();
  }
}

export async function readCodexRoot(root, dbDir) {
  const project = codexRollout(root.id);
  let items;
  if (root.compressed) {
    let length = 0, start = 0;
    const tail = [];
    await scanChunks(root.handle, true, chunk => {
      length += chunk.length;
      tail.push(chunk);
      while (length - tail[0].length >= maxBytes) {
        const removed = tail.shift().length;
        start += removed;
        length -= removed;
      }
    });
    items = projectRows(Buffer.concat(tail, length), start, project);
  } else items = await recentRows(root.handle, root.size, project);
  if (items.length) return items;
  // Paginated hosts may have only the root header in the rollout.
  let path;
  try { path = await nativePath(dbDir, ['thread_history_1.sqlite']); }
  catch (error) { if (missing(error)) return []; throw error; }
  const rows = path && await queryFile(path, db => db.prepare(
    'SELECT item_id AS id, CAST(item_json AS TEXT) AS body FROM thread_items WHERE thread_id = ? AND length(item_json) <= ? ORDER BY rollout_ordinal DESC LIMIT ?'
  ).all(root.id, maxBytes, maxItems));
  return rows?.reverse().flatMap(projectedItem) ?? [];
}

async function codexItems(file, cwd, prompt, sessionId) {
  const home = resolve(process.env.CODEX_HOME || join(homedir(), '.codex'));
  const dbDir = process.env.CODEX_SQLITE_HOME || home;
  const known = await readIdentity(file);
  const threads = await queryFile(join(dbDir, 'state_5.sqlite'), db => {
    const sql = "SELECT id, cwd, rollout_path, source FROM threads WHERE source IN ('cli','vscode') AND first_user_message = ?";
    return known ? db.prepare(sql + ' AND id = ?').all(prompt, known) : db.prepare(sql).all(prompt);
  });
  const matches = threads?.filter(t => validId(t.id) && samePath(cwd, t.cwd));
  let root;
  try {
    for (const thread of matches ?? []) {
      const candidate = await openCodexRoot(home, thread, cwd);
      if (candidate === null) continue; // A proven fork is never a root, even when it was indexed first.
      if (!candidate) return [];
      if (root) { await candidate.handle.close(); return []; }
      root = candidate;
    }
    if (!root) return [];
    if (sessionId != null && sessionId !== root.id) throw new BoardError(403, 'task-mismatch', 'The conversation belongs to another task');
    if (!known) {
      await mkdir(dirname(file), { recursive: true, mode: 0o700 });
      if (await saveIdentity(file, root.id) !== root.id) return [];
    }
    return await readCodexRoot(root, dbDir);
  } finally {
    await root?.handle.close();
  }
}

export async function codexTranscript(file, cwd, prompt, sessionId) {
  try { return await codexItems(file, cwd, prompt, sessionId); }
  catch (error) { if (error instanceof BoardError) throw error; throw unavailable(); }
}

export async function nativeItems(agent, id, cwd) {
  if (!validId(id) || !isAbsolute(cwd ?? '')) return [];
  try {
    if (agent === 'claude') return await claudeItems(id, cwd);
    if (agent === 'antigravity') return await jsonLines(join(process.env.GEMINI_HOME || join(homedir(), '.gemini'), 'antigravity-cli'),
      ['brain', id, '.system_generated', 'logs', 'transcript.jsonl'], agyRow);
    return [];
  } catch (error) {
    if (missing(error)) return [];
    throw unavailable();
  }
}
