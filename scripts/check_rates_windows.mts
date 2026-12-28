// Do lookups answer across the new year, with the law of each day?
//
// Reads the 2026_rev_22 to 2026_rev_24 rows and asks SAIL's own row picker
// (findRateForDate) for each day. Read only: it runs SELECT statements and
// nothing else. Run it from SAIL's server folder, which has tsx and the
// production reader:
//
//   npx tsx <tracker>/scripts/check_rates_windows.mts                     production
//   npx tsx <tracker>/scripts/check_rates_windows.mts --parquet <folder>  built rows, before a push
//
// The folder holds revision=<name>/*.parquet. Exits 1 if any check fails.
import { createRequire } from 'node:module';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const server = process.cwd();
if (path.basename(server) !== 'server') throw new Error("Run this from SAIL's server folder.");
const load = (p: string) => import(pathToFileURL(path.join(server, 'src', p)).href);
const { findRateForDate } = await load('shared/duty/tariffCalculator.ts');

const args = process.argv.slice(2);
const parquet = args[0] === '--parquet' ? path.resolve(args[1] ?? '') : null;
if (args.length && !parquet) throw new Error('Usage: check_rates_windows.mts [--parquet <folder>]');

type Row = Record<string, any>;
let read: (sql: string) => Promise<Row[]>;
if (parquet) {
  const tracker = path.resolve(import.meta.dirname, '..', 'frontend', 'package.json');
  const main = '/home/wijreid/Desktop/SAIL/SAIL_Engineering/GitHub_tariff-rate-tracker/tariff-rate-tracker/frontend/package.json';
  let duckdb: any;
  try { duckdb = createRequire(tracker)('@duckdb/node-api'); } catch { duckdb = createRequire(main)('@duckdb/node-api'); }
  const db = await (await duckdb.DuckDBInstance.create(':memory:', { memory_limit: '4GB', threads: '4' })).connect();
  const files = ['2026_rev_22', '2026_rev_23', '2026_rev_24'].map((r) => `'${parquet}/revision=${r}/*.parquet'`);
  const present = (await import('node:fs')).readdirSync(parquet);
  const list = files.filter((f) => present.some((p) => f.includes(`/${p}/`))).join(',');
  await db.run(`CREATE VIEW rates AS SELECT * FROM read_parquet([${list}], hive_partitioning = true, union_by_name = true)`);
  read = async (sql) => (await db.runAndReadAll(sql)).getRowObjectsJson();
} else {
  const { config } = createRequire(path.join(server, 'package.json'))('dotenv');
  config({ path: path.join(server, '.env'), override: false, quiet: true });
  const { liteReaderFromEnv } = await load('services/postEntryAudit/audit/peaRates.ts');
  const reader = liteReaderFromEnv();
  if (!reader) throw new Error('No read-only production reader is configured in server/.env.');
  read = async (sql) => (await reader.sql.query(sql)).rows;
}

let failed = 0;
const check = (ok: boolean, what: string) => { if (!ok) failed++; console.log(`${ok ? 'PASS' : 'FAIL'}  ${what}`); };
const next = (day: string) => new Date(Date.parse(`${day}T00:00:00Z`) + 86400000).toISOString().slice(0, 10);

// 1. Every window opens on its own effective_date, and together they cover each
//    day from 2026-10-30 to 2027-12-31 once.
const windows = await read(`SELECT revision, effective_date::VARCHAR AS effective, valid_from::VARCHAR AS opens,
  valid_until::VARCHAR AS closes, count(*)::INTEGER AS n FROM rates
  WHERE revision IN ('2026_rev_22','2026_rev_23','2026_rev_24') GROUP BY ALL ORDER BY 3`);
console.table(windows);
check(windows.length > 0 && windows.every((w) => w.effective === w.opens), 'every window has effective_date = valid_from');
check(windows.every((w, i) => i === 0 || w.opens === next(windows[i - 1].closes)), 'no day is covered twice and none is skipped');
check(windows.at(-1)?.closes === '2027-12-31', 'the last covered day is 2027-12-31');
check(windows.some((w) => w.opens === '2027-01-01'), 'a window opens on 2027-01-01');

// 2. SAIL's picker, on real goods.
const DAYS = ['2026-12-03', '2026-12-04', '2026-12-31', '2027-01-01', '2027-01-09', '2027-01-10', '2027-06-22', '2027-06-23', '2027-12-31', '2028-01-01'];
const COVERED = DAYS.slice(0, -1);
const goods: Array<[string, string, string]> = [
  ['9403409060', '5520', 'wooden kitchen cabinets, Vietnam'],
  ['9401616011', '5520', 'upholstered wooden furniture, Vietnam'],
  ['9403409060', '4280', 'wooden kitchen cabinets, Germany'],
  ['9401616011', '5700', 'upholstered wooden furniture, China (9903.88.69)'],
  ['6109100012', '2190', 'cotton T-shirts, Nicaragua'],
  ['8716390090', '5700', 'trailer chassis, China (9903.91.12)'],
  ['8426190000', '5700', 'gantry cranes, China (9903.91.14)'],
  ['8542310040', '5700', 'processors, China (9903.91.05)'],
  ['8541430010', '5800', 'solar modules, South Korea (polysilicon)'],
  ['8471300100', '5880', 'laptops, Japan (nothing dated)'],
];
const pairs = goods.map(([h, c]) => `('${h}','${c}')`).join(',');
const rows = await read(`SELECT hts10, country, effective_date::VARCHAR AS effective_date, valid_from::VARCHAR AS valid_from,
  valid_until::VARCHAR AS valid_until, revision, rate_232, statutory_rate_301, rate_301, rate_s301fl, rate_s301_maritime,
  total_rate, ch99_code_232, ch99_code_301, ch99_code_s301_maritime, calc_status, ch99_rules_json
  FROM rates WHERE revision IN ('2026_rev_22','2026_rev_23','2026_rev_24') AND (hts10, country) IN (${pairs})`);
const on = (h: string, c: string, day: string): Row | null => findRateForDate(rows.filter((r) => r.hts10 === h && r.country === c), day);
const near = (a: unknown, b: number) => typeof a === 'number' && Math.abs(a - b) < 1e-9;

for (const [h, c, name] of goods) {
  const answers = DAYS.map((d) => on(h, c, d));
  check(COVERED.every((d, i) => answers[i] && answers[i]!.valid_from <= d && answers[i]!.valid_until >= d) && answers.at(-1) === null,
    `${name}: a rate on every day to 2027-12-31, none on 2028-01-01`);
}
const r = (h: string, c: string, d: string) => on(h, c, d) ?? {};
check(near(r('9403409060', '5520', '2026-12-31').rate_232, 0.25) && near(r('9403409060', '5520', '2027-01-01').rate_232, 0.5), 'kitchen cabinets, Vietnam: 25% on Dec 31, 50% on Jan 1');
check(near(r('9401616011', '5520', '2026-12-31').rate_232, 0.25) && near(r('9401616011', '5520', '2027-01-01').rate_232, 0.3), 'upholstered furniture, Vietnam: 25% on Dec 31, 30% on Jan 1');
check(near(r('9403409060', '4280', '2026-12-31').rate_232, 0.15) && near(r('9403409060', '4280', '2027-01-01').rate_232, 0.15), 'kitchen cabinets, Germany: 15% on both days (9903.76.22)');
check(near(r('6109100012', '2190', '2026-12-31').statutory_rate_301, 0) && near(r('6109100012', '2190', '2027-01-01').statutory_rate_301, 0.1)
  && r('6109100012', '2190', '2027-01-01').ch99_code_301 === '9903.89.01', 'Nicaragua: 0% on Dec 31, 10% on Jan 1 (9903.89.01)');
const excluded = (d: string) => String(r('9401616011', '5700', d).ch99_rules_json).includes('9903.88.69');
check(excluded('2027-01-09') && !excluded('2027-01-10'), 'exclusion 9903.88.69: offered on Jan 9, gone on Jan 10');
for (const [h, code] of [['8716390090', '9903.91.12'], ['8426190000', '9903.91.14']])
  check(near(r(h, '5700', '2027-01-09').rate_s301_maritime, 0) && near(r(h, '5700', '2027-01-10').rate_s301_maritime, 1)
    && r(h, '5700', '2027-01-10').ch99_code_s301_maritime === code, `maritime duty ${code}: none on Jan 9, +100% on Jan 10`);
check(r('8542310040', '5700', '2027-06-22').total_rate != null && r('8542310040', '5700', '2027-06-23').total_rate == null, 'processors, China: a total to Jun 22, none stated from Jun 23 (increase not yet announced)');
check(!r('8541430010', '5800', '2026-12-03').ch99_code_232 && r('8541430010', '5800', '2026-12-04').ch99_code_232 === '9903.45.41'
  && r('8541430010', '5800', '2027-01-01').total_rate == null, 'solar modules, South Korea: 9903.45.41 from Dec 4, no total without the watts');

console.log(failed ? `\n${failed} check(s) failed` : '\nAll checks passed');
process.exit(failed ? 1 : 0);
