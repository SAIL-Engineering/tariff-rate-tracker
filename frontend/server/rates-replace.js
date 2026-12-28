/**
 * Put revisions live in the cloud `rates` table.
 *
 * Registering a revision shortens the one before it, so the two only make sense
 * together: replaced one after the other, the days the earlier one gives up have
 * no rows until the later one is loaded, and a lookup in between is answered "no
 * rate". Revisions named together are therefore replaced in ONE transaction:
 * every reader sees the old rows until COMMIT and the new ones after it, and a
 * failure leaves the old ones.
 *
 * A long backfill keeps one transaction per revision (its size in a single
 * transaction is untested). Its revisions must then keep their own windows.
 */
export const TOGETHER_MAX = 4;

const REVISION_RE = /^[a-zA-Z0-9_]+$/;

export async function replaceRevisions(conn, revisions, globForRevision, { withdraw = [], log = () => {} } = {}) {
  for (const name of [...revisions, ...withdraw])
    if (!REVISION_RE.test(name)) throw new Error(`invalid revision value "${name}" (must match [a-zA-Z0-9_]+)`);
  const together = revisions.length <= TOGETHER_MAX;
  const groups = together ? [revisions] : revisions.map((revision) => [revision]);
  log('exec.replace.start', { transactions: groups.length, revisions: revisions.length });
  let done = 0;
  for (const [g, group] of groups.entries()) {
    await conn.run('BEGIN');
    try {
      if (g === 0) for (const gone of withdraw) {
        await conn.run(`DELETE FROM rates WHERE revision = '${gone}'`);
        log('exec.replace.withdrawn', { revision: gone, committed: false });
      }
      for (const revision of group) {
        await conn.run(`DELETE FROM rates WHERE revision = '${revision}'`);
        await conn.run(`INSERT INTO rates BY NAME
          SELECT * FROM read_parquet('${globForRevision(revision)}', hive_partitioning = true, union_by_name = true)`);
        log('exec.replace.loaded', { revision, index: ++done, of: revisions.length, committed: false });
      }
      await conn.run('COMMIT');
    } catch (err) {
      // The first error is the one that matters; a dropped connection has
      // already rolled back.
      await conn.run('ROLLBACK').catch(() => {});
      throw err;
    }
    log('exec.replace.committed', { revisions: group });
  }
}

/**
 * Swap a rebuilt table into the live name so that no reader finds it missing.
 * `drop` removes whatever holds the live name. If the server refuses schema
 * changes inside a transaction, fall back to two statements (a sub-second gap).
 */
export async function swapInTable(conn, { from, to, drop, log = () => {} }) {
  try {
    await conn.run('BEGIN');
    await drop();
    await conn.run(`ALTER TABLE ${from} RENAME TO ${to}`);
    await conn.run('COMMIT');
    log('exec.swap.done', { table: to, atomic: true });
  } catch (err) {
    await conn.run('ROLLBACK').catch(() => {});
    // The swap may have committed and only its answer been lost: then the new
    // table already holds the live name, and dropping again would delete it.
    const left = await conn.runAndReadAll(`SELECT 1 FROM information_schema.tables
      WHERE table_catalog = current_database() AND table_schema = current_schema() AND table_name = '${from}'`);
    if (left.getRowObjects().length === 0) {
      log('exec.swap.done', { table: to, atomic: true, answer_lost: true });
      return;
    }
    log('exec.swap.fallback', { table: to, reason: err?.message ?? String(err) });
    await drop();
    await conn.run(`ALTER TABLE ${from} RENAME TO ${to}`);
    log('exec.swap.done', { table: to, atomic: false });
  }
}
