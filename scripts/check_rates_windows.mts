// Do lookups answer across the new year, with the law of each day?
//
// Reads the 2026_rev_22 to 2027_basic rows and asks SAIL's own row picker
// (findRateForDate) for each day. Read only: it runs SELECT statements and
// nothing else. Run it from SAIL's server folder, which has tsx and the
// production reader:
//
//   npx tsx <tracker>/scripts/check_rates_windows.mts                     production
//   npx tsx <tracker>/scripts/check_rates_windows.mts --parquet <folder> [--saved <folder>]  built rows, before a push
//
// Each folder holds revision=<name>/*.parquet. --saved is the Revision 23 the push
// replaces: every total that moves against it must be one this build means to move.
// Exits 1 if any check fails.
import { createRequire } from 'node:module';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const server = process.cwd();
if (path.basename(server) !== 'server') throw new Error("Run this from SAIL's server folder.");
const load = (p: string) => import(pathToFileURL(path.join(server, 'src', p)).href);
const { findRateForDate } = await load('shared/duty/tariffCalculator.ts');

const args = process.argv.slice(2);
const parquet = args[0] === '--parquet' && args[1] ? path.resolve(args[1]) : null;
const saved = parquet && args[2] === '--saved' && args[3] ? path.resolve(args[3]) : null;
if (args.length !== (saved ? 4 : parquet ? 2 : 0)) throw new Error('Usage: check_rates_windows.mts [--parquet <folder> [--saved <folder>]]');

type Row = Record<string, any>;
let read: (sql: string) => Promise<Row[]>;
if (parquet) {
  const tracker = path.resolve(import.meta.dirname, '..', 'frontend', 'package.json');
  const main = '/home/wijreid/Desktop/SAIL/SAIL_Engineering/GitHub_tariff-rate-tracker/tariff-rate-tracker/frontend/package.json';
  let duckdb: any;
  try { duckdb = createRequire(tracker)('@duckdb/node-api'); } catch { duckdb = createRequire(main)('@duckdb/node-api'); }
  const db = await (await duckdb.DuckDBInstance.create(':memory:', { memory_limit: '4GB', threads: '4' })).connect();
  const files = ['2026_rev_22', '2026_rev_23', '2026_rev_24', '2027_basic'].map((r) => `'${parquet}/revision=${r}/*.parquet'`);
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
  WHERE revision IN ('2026_rev_22','2026_rev_23','2026_rev_24','2027_basic') GROUP BY ALL ORDER BY 3`);
console.table(windows);
check(windows.length > 0 && windows.every((w) => w.effective === w.opens), 'every window has effective_date = valid_from');
check(windows.every((w, i) => i === 0 || w.opens === next(windows[i - 1].closes)), 'no day is covered twice and none is skipped');
check(windows.at(-1)?.closes === '2027-12-31', 'the last covered day is 2027-12-31');
check(windows.filter((w) => w.revision === '2027_basic').map((w) => w.opens).join() === '2027-01-01,2027-01-10,2027-01-11,2027-06-23',
  '2027 Basic opens on Jan 1, Jan 10, Jan 11 and Jun 23');
check(windows.every((w) => w.opens < '2027-01-01' ? w.revision !== '2027_basic' : w.revision === '2027_basic'), 'no other revision answers a 2027 date');

// 2. SAIL's picker, on real goods.
const DAYS = ['2026-12-03', '2026-12-04', '2026-12-31', '2027-01-01', '2027-01-09', '2027-01-10', '2027-01-11', '2027-06-22', '2027-06-23', '2027-12-31', '2028-01-01'];
const COVERED = DAYS.slice(0, -1);
const goods: Array<[string, string, string]> = [
  ['9403409060', '5520', 'wooden kitchen cabinets, Vietnam'],
  ['9401616011', '5520', 'upholstered wooden furniture, Vietnam'],
  ['9403409060', '4280', 'wooden kitchen cabinets, Germany'],
  ['9401616011', '5700', 'upholstered wooden furniture, China (9903.88.69)'],
  ['6109100012', '2190', 'cotton T-shirts, Nicaragua'],
  ['8716390090', '5700', 'trailer chassis, China (9903.91.12)'],
  ['8716905060', '5700', 'trailer parts, China (9903.91.12)'],
  ['8426190000', '5700', 'gantry cranes, China (9903.91.14)'],
  ['8426190000', '5520', 'gantry cranes, Vietnam (9903.91.14)'],
  ['9403608093', '5520', 'other wooden furniture, Vietnam (9903.76.03 or .04)'],
  ['8542310040', '5700', 'processors, China (9903.91.05)'],
  ['8541430010', '5800', 'solar modules, South Korea (polysilicon)'],
  ['2804610000', '5880', 'high-purity silicon, Japan (9903.45.41 or .43)'],
  ['8471300100', '5880', 'laptops, Japan (nothing dated)'],
  ['8427104010', '5880', 'electric forklifts, Japan (9903.82.22)'],
  ['8427104010', '5700', 'electric forklifts, China (9903.82.09)'],
  ['7403110000', '3370', 'copper cathodes, Chile (9903.82.27)'],
  ['7403110000', '1220', 'copper cathodes, Canada (9903.82.27)'],
  ['7403110000', '4120', 'copper cathodes, United Kingdom (9903.82.27)'],
  ['2701110000', '5650', 'anthracite, Philippines (9903.82.65)'],
  ['2701110000', '4120', 'anthracite, United Kingdom (9903.82.66)'],
  ['2701110000', '5880', 'anthracite, Japan (9903.82.67)'],
  ['7407103000', '2010', 'copper bars, Mexico (9903.82.02)'],
];
const pairs = goods.map(([h, c]) => `('${h}','${c}')`).join(',');
const rows = await read(`SELECT hts10, country, effective_date::VARCHAR AS effective_date, valid_from::VARCHAR AS valid_from,
  valid_until::VARCHAR AS valid_until, revision, rate_232, statutory_rate_301, rate_301, rate_s301fl, rate_s301_maritime,
  total_rate, ch99_code_232, ch99_code_301, ch99_code_s301_maritime, calc_status, ch99_rules_json
  FROM rates WHERE revision IN ('2026_rev_22','2026_rev_23','2026_rev_24','2027_basic') AND (hts10, country) IN (${pairs})`);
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
// Neither the number nor the origin says whether a crane is ship-to-shore or a part is for a chassis: the duty must
// be a rule that needs facts, in no rate, on a row without a total.
const rules = (row: Row): any[] => JSON.parse(String(row.ch99_rules_json ?? '[]'));
const asks = (row: Row, code: string) => rules(row).filter((x) => x.ch99_code === code).map((x) => x.status).join() === 'potentially_applicable_requires_more_facts';
for (const [h, c, code] of [['8716390090', '5700', '9903.91.12'], ['8716905060', '5700', '9903.91.12'], ['8426190000', '5700', '9903.91.14'], ['8426190000', '5520', '9903.91.14']]) {
  const before = r(h, c, '2027-01-09'), after = r(h, c, '2027-01-10');
  check(before.total_rate != null && !rules(before).some((x) => x.ch99_code === code) && near(after.rate_s301_maritime, 0) && after.total_rate == null && asks(after, code),
    `maritime ${code} on ${h} from ${c}: a total to Jan 9; from Jan 10 it asks, states no total and adds nothing`);
}
const silicon = r('2804610000', '5880', '2027-01-01');
check(near(silicon.rate_232, 0) && silicon.total_rate == null && asks(silicon, '9903.45.41'), 'high-purity silicon, Japan: asks its form and whether it is polysilicon, no total, no 15%');
const table = r('9403608093', '5520', '2027-01-01');
const applied = near(table.rate_232, 0.5) && table.total_rate != null, asked = near(table.rate_232, 0) && table.total_rate == null && asks(table, '9903.76.03');
check(applied !== asked, `other wooden furniture, Vietnam, Jan 1: ${asked ? 'asks if it is a cabinet, no total' : 'the cabinet duty applies to the whole number, 50%'}`);
check(r('8542310040', '5700', '2027-06-22').total_rate != null && r('8542310040', '5700', '2027-06-23').total_rate == null, 'processors, China: a total to Jun 22, none stated from Jun 23 (increase not yet announced)');
check(!r('8541430010', '5800', '2026-12-03').ch99_code_232 && r('8541430010', '5800', '2026-12-04').ch99_code_232 === '9903.45.41'
  && r('8541430010', '5800', '2027-01-01').total_rate == null, 'solar modules, South Korea: 9903.45.41 from Dec 4, no total without the watts');
const metal = (c: string, d: string) => rules(r('8427104010', c, d)).filter((x) => x.authority === 'section_232');
for (const d of ['2026-12-31', '2027-01-01']) {
  const [japan] = metal('5880', d), [china] = metal('5700', d);
  check(near(japan?.floor_rate, 0.15) && near(r('8427104010', '5880', d).total_rate, 0.15) && near(china?.statutory_rate, 0.25) && china?.floor_rate === undefined,
    `electric forklifts, ${d}: 15% in total from Japan, + 25% from China`);
}
for (const c of ['3370', '1220', '4120']) check(near(r('7403110000', c, '2026-12-31').rate_232, 0) && near(r('7403110000', c, '2027-01-01').rate_232, 0.15)
  && r('7403110000', c, '2027-01-01').ch99_code_232 === '9903.82.27', `copper cathodes, ${c}: no duty on Dec 31, 15% on Jan 1`);
for (const [c, rate, code] of [['5650', 1, '9903.82.65'], ['4120', 0.1, '9903.82.66'], ['5880', 0.15, '9903.82.67']] as const)
  check(near(r('2701110000', c, '2027-01-10').rate_232, 0) && near(r('2701110000', c, '2027-01-11').rate_232, rate)
    && r('2701110000', c, '2027-01-11').ch99_code_232 === code, `anthracite, ${c}: no duty on Jan 10, ${rate * 100}% on Jan 11`);
check(near(r('7407103000', '2010', '2026-12-31').rate_232, 0.5), 'copper bars, Mexico: 50%, with no relief for USMCA goods (note 16(b))');
const split = await read(`SELECT hts10, rate_232 FROM rates WHERE revision = '2027_basic' AND valid_from = '2027-01-01' AND country = '5700'
  AND hts10 IN ('7616995155','7616995191','8536908540','8536908590')`);
check(split.length === 4 && split.every((x) => near(x.rate_232, x.hts10.startsWith('7616') ? 0.5 : 0.25)), 'numbers split on Jan 1 keep the metals duty');

// January 1, over every product both editions have: nothing moves but what the law moves.
const [jan] = await read(`WITH o AS (SELECT hts10, country, total_rate FROM rates WHERE revision = '2026_rev_24' AND valid_from = '2026-12-04'),
    n AS (SELECT hts10, country, total_rate FROM rates WHERE revision = '2027_basic' AND valid_from = '2027-01-01'),
    j AS (SELECT hts10, country, (o.total_rate IS NULL) <> (n.total_rate IS NULL) OR coalesce(abs(o.total_rate - n.total_rate) > 1e-9, false) AS moved,
        country = '2190' OR regexp_matches(hts10, '^(7403(11|12|13|19|21|22|29)|94016140(11|31)|94016160(11|31)|9403409060)') OR (country = '5880' AND regexp_matches(hts10, '^(17041000|17049010)')) AS meant
      FROM o JOIN n USING (hts10, country))
  SELECT (count(*) FILTER (moved))::INTEGER AS moved, (count(*) FILTER (moved AND NOT meant))::INTEGER AS surprises,
    (list(hts10 || ' ' || country) FILTER (moved AND NOT meant))[1:5]::VARCHAR AS examples FROM j`);
check(jan.moved > 0 && jan.surprises === 0, `Jan 1: ${jan.moved} totals move${jan.surprises ? `, ${jan.surprises} of them not meant to: ${jan.examples}` : ', each one meant to (Nicaragua, refined copper, wood, Japan confectionery)'}`);

// 3. The whole table against the rows it replaces, through the first Revision 24 window.
if (saved) {
  // Note 16(c)(xi), as this build read it: the origins of 9903.82.22 go from + 25% to 15% in total.
  const note16 = JSON.parse(readFileSync(path.resolve(import.meta.dirname, '../data/processed/s232_note16_sources/2026_rev_24.json'), 'utf8'));
  const xi = note16.lists.find((l: any) => l.id === 'xi').includes.join('|');
  // Numbers that replaced one note 16 still names, and USMCA goods of the metals lists, whose duty the saved rows lowered.
  const named = new Set(note16.lists.flatMap((l: any) => l.includes).filter((c: string) => c.length === 10));
  const carried = readFileSync(path.resolve(import.meta.dirname, '../resources/hts_statistical_transfers.csv'), 'utf8').trim().split('\n').slice(1)
    .map((l) => l.split(',')).filter(([, old]) => named.has(old)).map(([, , now]) => `'${now}'`).join(',');
  for (const [day, was] of [['2026-11-10', '2026-11-10'], ['2026-11-12', '2026-11-12'], ['2026-12-04', '2026-11-12']]) {
    const [t] = await read(`WITH o AS (SELECT hts10, country, total_rate, ch99_code_232, rate_232, floor_rate_232 FROM read_parquet('${saved}/revision=2026_rev_23/*.parquet') WHERE valid_from = '${was}'),
        n AS (SELECT hts10, country, total_rate, ch99_code_232, floor_rate_232, s232_annex FROM rates WHERE valid_from = '${day}' AND revision <> '2026_rev_22'),
        j AS (SELECT hts10, country, o.hts10 IS NULL AS added, n.hts10 IS NULL AS gone,
            (o.total_rate IS NULL) <> (n.total_rate IS NULL) OR coalesce(abs(o.total_rate - n.total_rate) > 1e-9, false) AS moved,
            coalesce(regexp_matches(hts10, '^(${xi})') AND o.rate_232 = 0.25 AND o.floor_rate_232 IS NULL AND n.floor_rate_232 = 0.15, false) AS partner,
            (o.ch99_code_232 = n.ch99_code_232 AND n.ch99_code_232 BETWEEN '9903.76.20' AND '9903.76.24')
              OR hts10 IN (${carried})
              OR (country IN ('1220', '2010') AND n.s232_annex IN ('annex_1a', 'annex_1b', 'annex_3') AND n.total_rate > o.total_rate)
              OR (hts10 IN ('9403608093', '9403910080') AND n.total_rate IS NULL)
              OR ('${day}' >= '2026-12-04' AND regexp_matches(hts10, '^(28046100|3818000020|3818000040|3818000045|3818000050|3818000091|85414200|85414300)')) AS meant
          FROM o FULL JOIN n USING (hts10, country))
      SELECT count(*)::INTEGER AS n, (count(*) FILTER (added OR gone))::INTEGER AS unpaired, (count(*) FILTER (moved))::INTEGER AS moved,
        (count(*) FILTER (moved AND partner))::INTEGER AS partners,
        (count(*) FILTER (moved AND NOT partner AND NOT coalesce(meant, false)))::INTEGER AS surprises,
        (list(hts10 || ' ' || country) FILTER (moved AND NOT partner AND NOT coalesce(meant, false)))[1:5]::VARCHAR AS examples FROM j`);
    check(t.n > 0 && t.unpaired === 0, `${day}: the same products and origins as the saved rows (${t.n}, ${t.unpaired} unpaired)`);
    check(t.surprises === 0, `${day}: ${t.moved} totals move, ${t.surprises ? `${t.surprises} of them not meant to: ${t.examples}` : `each one meant to (${t.partners} by 9903.82.22; wood, polysilicon, split numbers, USMCA metals)`}`);
  }
}

console.log(failed ? `\n${failed} check(s) failed` : '\nAll checks passed');
process.exit(failed ? 1 : 0);
