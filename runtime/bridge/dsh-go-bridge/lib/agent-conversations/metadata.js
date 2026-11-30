export const metadataSchema = `
  CREATE TABLE IF NOT EXISTS conversation_ids (alias TEXT PRIMARY KEY, canonical TEXT NOT NULL);
  CREATE INDEX IF NOT EXISTS conversation_aliases ON conversation_ids (canonical);
  CREATE TABLE IF NOT EXISTS conversation_metadata (
    id TEXT NOT NULL, field TEXT NOT NULL, value NOT NULL, revision INTEGER NOT NULL,
    PRIMARY KEY (id, field)
  );`;

export function conversationMetadata(db) {
  const identity = db.prepare(`
    SELECT root.alias AS id, root.rowid AS ordinal
    FROM conversation_ids entry JOIN conversation_ids root ON root.alias = entry.canonical
    WHERE entry.alias = ?
  `);
  const remember = db.prepare('INSERT OR IGNORE INTO conversation_ids VALUES (?, ?)');
  const redirect = db.prepare('UPDATE conversation_ids SET canonical = ? WHERE canonical = ?');
  const read = db.prepare('SELECT field, value FROM conversation_metadata WHERE id = ?');
  const record = db.prepare(`
    INSERT INTO conversation_metadata VALUES (?, ?, ?, ?)
    ON CONFLICT(id, field) DO UPDATE SET value = excluded.value, revision = excluded.revision
  `);
  const merge = db.prepare(`
    INSERT INTO conversation_metadata
      SELECT ?, field, value, revision FROM conversation_metadata WHERE id = ?
    ON CONFLICT(id, field) DO UPDATE SET value = excluded.value, revision = excluded.revision
      WHERE excluded.revision > conversation_metadata.revision
  `);
  const clear = db.prepare('DELETE FROM conversation_metadata WHERE id = ?');

  function transaction(fn) {
    db.exec('BEGIN IMMEDIATE');
    try {
      const result = fn();
      db.exec('COMMIT');
      return result;
    } catch (error) {
      db.exec('ROLLBACK');
      throw error;
    }
  }

  const canonical = id => identity.get(id)?.id ?? id;

  function link(id, nativeId) {
    if (!nativeId || id === nativeId) return;
    const old = identity.get(id);
    const native = identity.get(nativeId);
    if (old && old.id === native?.id) return;
    transaction(() => {
      const known = [identity.get(id), identity.get(nativeId)].filter(Boolean)
        .sort((a, b) => a.ordinal - b.ordinal);
      const current = known[0]?.id ?? id;
      const alternate = known[1]?.id;
      // Once exposed, the first ID remains canonical. If both IDs were exposed
      // before the relationship was known, retain both handles and the latest
      // edit to each field.
      if (alternate && alternate !== current) {
        redirect.run(current, alternate);
        merge.run(current, alternate);
        clear.run(alternate);
      }
      remember.run(id, current);
      remember.run(nativeId, current);
    });
  }

  return {
    canonical, link, transaction,
    remember(...ids) {
      const unseen = ids.filter(id => !identity.get(id));
      if (unseen.length) transaction(() => {
        for (const id of unseen) remember.run(id, id);
      });
    },
    read: id => Object.fromEntries(read.all(id).map(({ field, value }) => [field, value])),
    write(id, { title, pinned, archived }, revision) {
      if (title !== undefined) record.run(id, 'title', title, revision);
      if (pinned !== undefined) record.run(id, 'pinned', Number(pinned), revision);
      if (archived !== undefined) record.run(id, 'archived', Number(archived), revision);
    },
    clear: id => clear.run(canonical(id)),
  };
}
