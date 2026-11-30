import { mkdirSync } from 'node:fs';
import { join } from 'node:path';

// Use the host's built-in SQLite, like the engine session query service. Older
// Node installations without SQLite can still load the rest of the bridge.
export const sqlite = () => process.getBuiltinModule?.('node:sqlite');

export function openBoardStore(directory) {
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  const db = new (sqlite().DatabaseSync)(join(directory, 'board.sqlite'));
  try {
    db.exec(`
      PRAGMA busy_timeout = 3000;
      BEGIN IMMEDIATE;
      CREATE TABLE IF NOT EXISTS tasks (
        id TEXT PRIMARY KEY, owner TEXT NOT NULL, workspace TEXT NOT NULL,
        body TEXT NOT NULL, authority TEXT NOT NULL, writer TEXT UNIQUE, notice INTEGER NOT NULL DEFAULT 0,
        updated_at INTEGER
      );
      CREATE INDEX IF NOT EXISTS by_owner ON tasks(owner);
      CREATE TABLE IF NOT EXISTS requests (
        owner TEXT NOT NULL, id TEXT NOT NULL, signature TEXT NOT NULL, task TEXT NOT NULL,
        PRIMARY KEY (owner, id)
      );
      CREATE TABLE IF NOT EXISTS cleanup_requests (
        owner TEXT NOT NULL, id TEXT NOT NULL, signature TEXT NOT NULL,
        PRIMARY KEY (owner, id)
      );
    `);
    if (!db.prepare('PRAGMA table_info(tasks)').all().some(column => column.name === 'updated_at')) {
      db.exec('ALTER TABLE tasks ADD COLUMN updated_at INTEGER');
    }
    if (!db.prepare('PRAGMA table_info(tasks)').all().some(column => column.name === 'checkout')) {
      db.exec('ALTER TABLE tasks ADD COLUMN checkout TEXT');
    }
    db.exec('COMMIT');
    return {
      close: () => db.close(),
      transaction(fn) {
        db.exec('BEGIN IMMEDIATE');
        try {
          const value = fn();
          db.exec('COMMIT');
          return value;
        } catch (error) {
          db.exec('ROLLBACK');
          throw error;
        }
      },
      tasks: owner => db.prepare('SELECT body FROM tasks WHERE owner = ? ORDER BY rowid')
        .all(owner).map(row => JSON.parse(row.body)),
      conversations: () => db.prepare("SELECT owner, workspace, body, updated_at FROM tasks WHERE json_extract(body, '$.cwd') IS NOT NULL").all(),
      get(owner, id) {
        const row = db.prepare('SELECT body FROM tasks WHERE owner = ? AND id = ?').get(owner, id);
        return row && JSON.parse(row.body);
      },
      receipt: (owner, id) => db.prepare('SELECT signature, task FROM requests WHERE owner = ? AND id = ?').get(owner, id),
      record: (owner, id, signature, task) => db.prepare('INSERT INTO requests VALUES (?, ?, ?, ?)').run(owner, id, signature, task),
      add: (owner, workspace, task, authority) => db.prepare('INSERT INTO tasks (id, owner, workspace, body, authority) VALUES (?, ?, ?, ?, ?)')
        .run(task.id, owner, workspace, JSON.stringify(task), authority),
      location(id) {
        const row = db.prepare('SELECT workspace, writer, authority, checkout FROM tasks WHERE id = ?').get(id);
        return row && { ...row, checkout: row.checkout ? JSON.parse(row.checkout) : undefined };
      },
      checkout: (id, checkout) => db.prepare('UPDATE tasks SET checkout = ? WHERE id = ?').run(JSON.stringify(checkout), id),
      cleanupReceipt: (owner, id) => db.prepare('SELECT signature FROM cleanup_requests WHERE owner = ? AND id = ?').get(owner, id),
      recordCleanup: (owner, id, signature) => db.prepare('INSERT INTO cleanup_requests VALUES (?, ?, ?)').run(owner, id, signature),
      writers: () => db.prepare('SELECT writer FROM tasks WHERE writer IS NOT NULL').all().map(row => row.writer),
      waiting: () => db.prepare("SELECT DISTINCT owner, workspace FROM tasks WHERE json_extract(body, '$.status') = 'pending'").all(),
      notices: owner => db.prepare('SELECT body FROM tasks WHERE owner = ? AND notice = 1 ORDER BY rowid').all(owner).map(row => JSON.parse(row.body)),
      notice: (id, pending) => db.prepare('UPDATE tasks SET notice = ? WHERE id = ?').run(Number(pending), id),
      save(task, writer) {
        if (writer === undefined) db.prepare('UPDATE tasks SET body = ?, updated_at = ? WHERE id = ?').run(JSON.stringify(task), Date.now(), task.id);
        else db.prepare('UPDATE tasks SET body = ?, updated_at = ?, writer = ? WHERE id = ?').run(JSON.stringify(task), Date.now(), writer, task.id);
      },
      remove(owner, id) {
        db.prepare('DELETE FROM tasks WHERE owner = ? AND id = ?').run(owner, id);
      },
    };
  } catch (error) {
    db.close();
    throw error;
  }
}
