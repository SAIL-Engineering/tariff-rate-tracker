import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { DuckDBInstance } from '@duckdb/node-api';
import { replaceRevisions, swapInTable, TOGETHER_MAX } from '../server/rates-replace.js';

/** The live table with r23 open to year end, and the parquet that shortens it and adds r24. */
async function setup() {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'rates-replace-'));
  const db = await DuckDBInstance.create(':memory:');
  const writer = await db.connect();
  const reader = await db.connect();
  const rows = (r, from, until, rate) => `SELECT '0101210010' hts10, '${r}' revision, DATE '${from}' valid_from, DATE '${until}' valid_until, ${rate} rate`;
  await writer.run(`CREATE TABLE rates AS ${rows('r23', '2026-11-10', '2026-12-31', 0.1)}`);
  const files = { r23: rows('r23', '2026-11-10', '2026-12-03', 0.1), r24: rows('r24', '2026-12-04', '2027-12-31', 0.2) };
  const glob = (r) => path.join(dir, `revision=${r}`, 'data.parquet');
  for (const [r, sql] of Object.entries(files)) {
    await fs.mkdir(path.dirname(glob(r)));
    await writer.run(`COPY (SELECT * EXCLUDE (revision) FROM (${sql})) TO '${glob(r)}' (FORMAT PARQUET)`);
  }
  const on = async (day) => (await reader.runAndReadAll(
    `SELECT revision, rate FROM rates WHERE valid_from <= DATE '${day}' AND valid_until >= DATE '${day}'`)).getRowObjects();
  return { writer, reader, glob, on, close: async () => { writer.closeSync(); reader.closeSync(); db.closeSync(); await fs.rm(dir, { recursive: true }); } };
}

/** The connection, with a reader asking about December 28 after every statement the writer runs. */
function watched(writer, ask) {
  return { run: async (sql) => { const r = await writer.run(sql); await ask(sql.trim().split(/\s+/)[0]); return r; } };
}

test('a reader is never without a row, and sees both revisions change at once', async () => {
  const t = await setup();
  try {
    const seen = [];
    await replaceRevisions(watched(t.writer, async (verb) => { const r = await t.on('2026-12-28'); seen.push([verb, r.length, r[0]?.revision]); }), ['r23', 'r24'], t.glob);
    assert.ok(seen.length >= 6);
    assert.deepEqual(seen.filter(([, n]) => n !== 1), []);
    assert.deepEqual([...new Set(seen.filter(([verb]) => verb !== 'COMMIT').map(([, , r]) => r))], ['r23']);
    assert.deepEqual(seen.at(-1), ['COMMIT', 1, 'r24']);
    assert.equal((await t.on('2026-12-03')).length, 1);
    assert.equal((await t.on('2027-12-31')).length, 1);
  } finally { await t.close(); }
});

test('replacing them one after the other is what leaves days without a row', async () => {
  const t = await setup();
  try {
    await replaceRevisions(t.writer, ['r23'], t.glob);
    assert.equal((await t.on('2026-12-28')).length, 0);
  } finally { await t.close(); }
});

test('a failure part-way leaves the old rows', async () => {
  const t = await setup();
  try {
    await fs.rm(t.glob('r24'));
    await assert.rejects(replaceRevisions(t.writer, ['r23', 'r24'], t.glob));
    assert.deepEqual((await t.on('2026-12-28')).map((r) => r.revision), ['r23']);
  } finally { await t.close(); }
});

test('a withdrawn revision and the partition put back for it change together', async () => {
  const t = await setup();
  try {
    await replaceRevisions(t.writer, ['r23', 'r24'], t.glob);
    await t.writer.run(`COPY (SELECT '0101210010' hts10, DATE '2026-11-10' valid_from, DATE '2026-12-31' valid_until, 0.1 rate) TO '${t.glob('r23')}' (FORMAT PARQUET)`);
    const seen = [];
    await replaceRevisions(watched(t.writer, async () => seen.push((await t.on('2026-12-28')).length)), ['r23'], t.glob, { withdraw: ['r24'] });
    assert.deepEqual([...new Set(seen)], [1]);
    assert.equal((await t.on('2026-12-28'))[0].revision, 'r23');
    assert.equal((await t.on('2027-01-02')).length, 0);
  } finally { await t.close(); }
});

test('a long backfill stays one transaction per revision, and names are checked', async () => {
  const ran = [];
  const conn = { run: async (sql) => { ran.push(sql.trim().split(/\s+/)[0]); } };
  await replaceRevisions(conn, Array.from({ length: TOGETHER_MAX + 1 }, (_, i) => `r${i}`), (r) => r);
  assert.equal(ran.filter((v) => v === 'BEGIN').length, TOGETHER_MAX + 1);
  await assert.rejects(replaceRevisions(conn, ["r1' OR 1=1"], (r) => r), /invalid revision/);
});

test('the swapped table is never missing to a reader', async () => {
  const t = await setup();
  try {
    await t.writer.run('CREATE TABLE base AS SELECT 1 v'); await t.writer.run('CREATE TABLE base_new AS SELECT 2 v');
    const seen = [];
    const conn = watched(t.writer, async () => seen.push((await t.reader.runAndReadAll('SELECT v FROM base')).getRowObjects()[0].v));
    await swapInTable(conn, { from: 'base_new', to: 'base', drop: () => conn.run('DROP TABLE base') });
    assert.deepEqual(seen, [1, 1, 1, 2]);
  } finally { await t.close(); }
});

test('a swap that committed but lost its answer is not undone', async () => {
  const t = await setup();
  try {
    await t.writer.run('CREATE TABLE base AS SELECT 1 v'); await t.writer.run('CREATE TABLE base_new AS SELECT 2 v');
    const conn = {
      run: async (sql) => { await t.writer.run(sql); if (sql === 'COMMIT') throw new Error('connection lost'); },
      runAndReadAll: (sql) => t.writer.runAndReadAll(sql),
    };
    await swapInTable(conn, { from: 'base_new', to: 'base', drop: () => conn.run('DROP TABLE base') });
    assert.deepEqual((await t.reader.runAndReadAll('SELECT v FROM base')).getRowObjects(), [{ v: 2 }]);
  } finally { await t.close(); }
});

test('a server that refuses schema changes in a transaction gets the two-statement swap', async () => {
  const t = await setup();
  try {
    await t.writer.run('CREATE TABLE base AS SELECT 1 v'); await t.writer.run('CREATE TABLE base_new AS SELECT 2 v');
    let refused = false;
    const conn = {
      run: async (sql) => { if (!refused && sql.startsWith('ALTER')) { refused = true; throw new Error('not in a transaction'); } return t.writer.run(sql); },
      runAndReadAll: (sql) => t.writer.runAndReadAll(sql),
    };
    await swapInTable(conn, { from: 'base_new', to: 'base', drop: () => conn.run('DROP TABLE base') });
    assert.deepEqual((await t.reader.runAndReadAll('SELECT v FROM base')).getRowObjects(), [{ v: 2 }]);
  } finally { await t.close(); }
});
