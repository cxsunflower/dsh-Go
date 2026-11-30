import { readdir, rm } from 'node:fs/promises';
import { isAbsolute, join, relative, sep, toNamespacedPath, win32 } from 'node:path';
import { fileURLToPath } from 'node:url';
import { BoardError } from '../collaboration/engine.js';
import { sqlite } from '../collaboration/store.js';
import { agyRow, claudeRow, firstNativeRow, missing, nativePath, openCodexRoot, openNative,
  queryFile, readCodexRoot, recentRows, samePath, validId } from '../collaboration/pty-transcript.js';

// These paths come from host configuration. Native indexes supply identities,
// never arbitrary transcript paths outside the configured store.
async function children(root, parts) {
  try {
    const path = await nativePath(root, parts);
    return path ? await readdir(path, { withFileTypes: true }) : [];
  } catch (error) { if (missing(error)) return []; throw error; }
}

function workspacePath(path) {
  if (typeof path !== 'string' || !isAbsolute(path)) return;
  if (process.platform === 'win32') {
    if (path.startsWith('\\\\?\\UNC\\')) return '\\\\' + path.slice(8);
    if (path.startsWith('\\\\?\\')) return path.slice(4);
  }
  return path;
}

function projectMatches(project, cwd, custom) {
  const encoded = cwd.replace(/[^a-zA-Z0-9]/g, '-');
  if (process.platform === 'win32') { project = project.toLowerCase(); custom = custom?.toLowerCase(); }
  const name = process.platform === 'win32' ? encoded.toLowerCase() : encoded;
  return project === name || (custom && /^[\w-]{1,64}$/.test(custom) && project === custom)
    || (name.length > 200 && project.startsWith(name.slice(0, 200) + '-'));
}

async function claudeSessions(profile, { cwd, nativeId, transcript }) {
  const rows = [];
  for (const dir of await children(profile.root, ['projects'])) {
    if (!dir.isDirectory() || (cwd && !projectMatches(dir.name, cwd, profile.project))) continue;
    const parts = ['projects', dir.name];
    const ids = nativeId ? [nativeId] : (await children(profile.root, parts))
      .filter(e => e.isFile() && e.name.endsWith('.jsonl')).map(e => e.name.slice(0, -6)).filter(validId);
    for (const id of ids) {
      let handle;
      try {
        handle = await openNative(profile.root, [...parts, id + '.jsonl']);
        if (!handle) continue;
        const first = await firstNativeRow(handle, r => r.sessionId === id && !r.isSidechain && !r.isMeta
          && ['user', 'assistant'].includes(r.type) && workspacePath(r.cwd) && r);
        const project = workspacePath(first?.cwd);
        // Distinct directories can have the same punctuation-sanitized Claude project name.
        if (!project || !projectMatches(dir.name, project, profile.project) || (cwd && !samePath(cwd, project))) continue;
        const { size, mtimeMs } = await handle.stat();
        const title = claudeRow(first, 0, id).find(item => item.kind === 'user')?.text;
        const items = transcript && await recentRows(handle, size, (row, offset) =>
          samePath(project, row.cwd) ? claudeRow(row, offset, id) : []);
        rows.push({ agent: 'claude', nativeId: id, cwd: project, updatedAt: mtimeMs, title, items });
      } catch (error) { if (!missing(error)) throw error; }
      finally { await handle?.close(); }
    }
  }
  return rows;
}

async function database(root, parts, query) {
  try {
    const path = await nativePath(root, parts);
    if (path) return await queryFile(path, query);
  } catch (error) { if (!missing(error)) throw error; }
}

async function codexSessions(profile, { cwd, nativeId, originator, transcript }) {
  const threads = await database(profile.dbDir, ['state_5.sqlite'], db => {
    let sql = "SELECT id, cwd, rollout_path, source, title, first_user_message, updated_at, model FROM threads WHERE source IN ('cli','vscode')";
    const args = [];
    if (nativeId) { sql += ' AND id = ?'; args.push(nativeId); }
    if (cwd) {
      if (process.platform === 'win32') { sql += ' AND cwd COLLATE NOCASE IN (?, ?)'; args.push(cwd, win32.toNamespacedPath(cwd)); }
      else { sql += ' AND cwd = ?'; args.push(cwd); }
    }
    if (originator && db.prepare('PRAGMA table_info(threads)').all().some(col => col.name === 'originator')) {
      sql += ' AND originator = ?'; args.push(originator);
    }
    return db.prepare(sql).all(...args);
  });
  const rows = [];
  for (const thread of threads ?? []) {
    const project = workspacePath(thread.cwd);
    if (!validId(thread.id) || !project || (cwd && !samePath(cwd, project))) continue;
    const root = await openCodexRoot(profile.root, thread, project);
    if (!root) continue;
    try {
      if (originator && originator !== root.originator) continue;
      rows.push({ agent: 'codex', nativeId: thread.id, cwd: project, updatedAt: thread.updated_at * 1000,
        title: thread.title || thread.first_user_message, model: thread.model,
        items: transcript && await readCodexRoot(root, profile.dbDir) });
    } finally { await root.handle.close(); }
  }
  return rows;
}

function agyWorkspace(uris) {
  try {
    const list = JSON.parse(uris);
    if (Array.isArray(list) && list.length === 1 && typeof list[0] === 'string' && list[0].startsWith('file:')) {
      return workspacePath(fileURLToPath(list[0]));
    }
  } catch { /* Unscoped or non-local workspace. */ }
}

async function agySessions(profile, { cwd, nativeId, transcript }) {
  const summaries = await database(profile.root, ['conversation_summaries.db'], db => {
    const sql = `SELECT conversation_id, workspace_uris, title, last_modified_time
      FROM conversation_summaries WHERE app_data_dir = 'antigravity-cli'
      AND COALESCE(parent_conversation_id, '') = '' AND COALESCE(nesting_depth, 0) = 0`;
    return nativeId ? db.prepare(sql + ' AND conversation_id = ?').all(nativeId) : db.prepare(sql).all();
  });
  const rows = [];
  for (const s of summaries ?? []) {
    const id = s.conversation_id;
    const project = agyWorkspace(s.workspace_uris);
    if (!validId(id) || !project || (cwd && !samePath(cwd, project))) continue;
    const trajectory = await database(profile.root, ['conversations', id + '.db'], db =>
      db.prepare('SELECT 1 FROM trajectory_meta WHERE cascade_id = ? LIMIT 1').get(id));
    if (!trajectory) continue;
    const updatedAt = Date.parse(s.last_modified_time?.replace(' ', 'T').replace(/([+-]\d\d)$/, '$1:00'));
    if (!Number.isFinite(updatedAt)) continue;
    let items;
    if (transcript) {
      let handle;
      try {
        handle = await openNative(profile.root, ['brain', id, '.system_generated', 'logs', 'transcript.jsonl']);
        items = handle ? await recentRows(handle, (await handle.stat()).size, agyRow) : [];
      } catch (error) { if (!missing(error)) throw error; }
      finally { await handle?.close(); }
    }
    rows.push({ agent: 'antigravity', nativeId: id, cwd: project, updatedAt, title: s.title, items });
  }
  return rows;
}

const stores = { claude: claudeSessions, codex: codexSessions, antigravity: agySessions };

export async function providerSessions(agent, profile, options) {
  try {
    const rows = await stores[agent](profile, options);
    return rows.filter(row => profile.clean(row.cwd) === row.cwd).map(({ title, model, items, ...row }) => ({ ...row,
      title: profile.clean(title)?.slice(0, 256), model: profile.clean(model),
      ...(options.transcript && { items: (items || []).map(item =>
        ({ ...item, id: profile.clean(item.id), text: profile.clean(item.text), title: profile.clean(item.title) })) }),
    }));
  } catch {
    throw new BoardError(503, 'history-unavailable', 'The native conversation store could not be read');
  }
}

export async function deleteProviderSession(agent, profile, { cwd, nativeId }) {
  if (!validId(nativeId)) return;
  try {
    if (agent === 'claude') {
      for (const dir of await children(profile.root, ['projects'])) {
        if (!dir.isDirectory() || (cwd && !projectMatches(dir.name, cwd, profile.project))) continue;
        const parts = ['projects', dir.name];
        let matched = false;
        let handle;
        try {
          handle = await openNative(profile.root, [...parts, nativeId + '.jsonl']);
          if (!handle) continue;
          const first = await firstNativeRow(handle, r => r.sessionId === nativeId && !r.isSidechain && !r.isMeta
            && ['user', 'assistant'].includes(r.type) && workspacePath(r.cwd) && r);
          const project = workspacePath(first?.cwd);
          matched = !first || (!!project && projectMatches(dir.name, project, profile.project) && (!cwd || samePath(cwd, project)));
        } catch (error) {
          if (!missing(error)) throw error;
        } finally {
          await handle?.close();
        }
        if (matched) {
          const file = await nativePath(profile.root, [...parts, nativeId + '.jsonl']).catch(() => undefined);
          if (file) await rm(file, { force: true }).catch(() => {});
          const subdir = await nativePath(profile.root, [...parts, nativeId]).catch(() => undefined);
          if (subdir) await rm(subdir, { recursive: true, force: true }).catch(() => {});
        }
      }
      return;
    }
    if (agent === 'codex') {
      const dbPath = await nativePath(profile.dbDir, ['state_5.sqlite']).catch(() => undefined);
      if (!dbPath || !sqlite()) return;
      const db = new (sqlite().DatabaseSync)(dbPath);
      try {
        db.exec('PRAGMA busy_timeout = 3000;');
        const threads = db.prepare('SELECT id, cwd, rollout_path, source FROM threads WHERE id = ?').all(nativeId);
        const remove = db.prepare('DELETE FROM threads WHERE id = ? AND cwd = ? AND rollout_path = ? AND source IS ?');
        for (const thread of threads) {
          const project = workspacePath(thread.cwd);
          if (!project || (cwd && !samePath(cwd, project))) continue;
          const root = await openCodexRoot(profile.root, thread, project).catch(() => undefined);
          if (!root) continue;
          await root.handle.close();
          const rollout = thread.rollout_path + (root.compressed ? '.zst' : '');
          const parts = relative(toNamespacedPath(profile.root), toNamespacedPath(rollout)).split(sep);
          const path = await nativePath(profile.root, parts);
          if (!path) continue;
          await rm(path, { force: true });
          remove.run(thread.id, thread.cwd, thread.rollout_path, thread.source);
        }
      } finally {
        db.close();
      }
      return;
    }
    if (agent === 'antigravity') {
      const dbPath = await nativePath(profile.root, ['conversation_summaries.db']).catch(() => undefined);
      if (dbPath && sqlite()) {
        let db;
        try {
          db = new (sqlite().DatabaseSync)(dbPath);
          db.exec('PRAGMA busy_timeout = 3000;');
          const rows = db.prepare('SELECT conversation_id, workspace_uris FROM conversation_summaries WHERE conversation_id = ?').all(nativeId);
          for (const row of rows) {
            const project = agyWorkspace(row.workspace_uris);
            if (cwd && project && !samePath(cwd, project)) continue;
            db.prepare('DELETE FROM conversation_summaries WHERE conversation_id = ?').run(nativeId);
          }
        } finally {
          db?.close();
        }
      }
      const convDb = await nativePath(profile.root, ['conversations', nativeId + '.db']).catch(() => undefined);
      if (convDb) await rm(convDb, { force: true }).catch(() => {});
      const brainDir = await nativePath(profile.root, ['brain', nativeId]).catch(() => undefined);
      if (brainDir) await rm(brainDir, { recursive: true, force: true }).catch(() => {});
    }
  } catch {
    // Best-effort native file cleanup; SQLite tombstone in conversations.sqlite remains authoritative.
  }
}
