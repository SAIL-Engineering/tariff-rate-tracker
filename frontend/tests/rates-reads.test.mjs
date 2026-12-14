// The rates reads over a small in-memory database (server.js, serveFrom): what /api/rates answers for a read of one
// pair, and that the hash read hashes exactly those rows. Local development mode: nothing is signed in. Invented
// numbers and rates.
//
// The fixture: line 8471300150 has rows for Census 5700 in two revisions; line 8471410000 has rows for 1220 only (5700
// has rows elsewhere, so it is a known country there); 8471300100 has no row at all (its 8-digit number 84713001 has
// 8471300150's); 4280 has no row anywhere.
import test from 'node:test';
import assert from 'node:assert/strict';
import { DuckDBInstance } from '@duckdb/node-api';

process.env.TARIFF_API_NO_START = '1';
process.env.SUPABASE_JWT_SECRET = '';
process.env.SUPABASE_URL = '';
process.env.CORS_ALLOWED_ORIGINS = '';
process.env.RAILWAY_ENVIRONMENT = '';
process.env.RAILWAY_ENVIRONMENT_NAME = '';
process.env.DATABASE_TARGET = 'local';

const { app, serveFrom } = await import('../server.js');
const { productBaseRatesViewSql, ratesColumnSet } = await import('../server/db.js');

const REVISIONS = [
  { revision: '2025_rev_1', from: '2025-01-01', until: '2025-12-31' },
  { revision: '2026_rev_1', from: '2026-01-01', until: '2026-12-31' },
];
const LINES = [
  { hts10: '8471300150', country: '5700', rates: [0.25, 0.45] },
  { hts10: '8471410000', country: '1220', rates: [0.1, 0.3] },
];

const instance = await DuckDBInstance.create();
const conn = await instance.connect();
const values = LINES.flatMap((l) => REVISIONS.map((r, i) => `('${l.hts10}', '${l.country}', '${r.revision}', DATE '${r.from}',
  DATE '${r.from}', DATE '${r.until}', 0.02::DOUBLE, 0.02::DOUBLE, ${l.rates[i] - 0.02}::DOUBLE, ${l.rates[i]}::DOUBLE,
  NULL::DOUBLE, NULL, NULL, NULL, NULL, 'ad_valorem', NULL::DOUBLE, NULL, NULL, NULL, NULL, false, NULL, NULL, 'ok')`)).join(',\n');
await conn.run(`CREATE TABLE rates AS SELECT * FROM (VALUES ${values}) t(hts10, country, revision, effective_date,
  valid_from, valid_until, base_rate, statutory_base_rate, total_additional, total_rate, rate_column2, rate_column2_raw,
  rate_special, rate_special_raw, special_programs_json, rate_basis, specific_amount, specific_rate_unit,
  reported_unit_1, reported_unit_2, duty_basis_unit, is_qty_duty_relevant, quantity_source, rounding_rule, calc_status)`);
await conn.run(productBaseRatesViewSql(await ratesColumnSet(conn)));
await serveFrom([conn]);

const server = await new Promise((ok) => { const s = app.listen(0, '127.0.0.1', () => ok(s)); });
const base = `http://127.0.0.1:${server.address().port}`;
test.after(() => { server.close(); conn.closeSync?.(); instance.closeSync?.(); });

async function get(url) {
  const res = await fetch(`${base}${url}`);
  return { status: res.status, json: await res.json().catch(() => null), headers: res.headers };
}

test('a read refuses a revision that is not a revision\'s name: it was written into the query as given', async () => {
  const injected = encodeURIComponent("x' OR '1'='1");
  for (const route of ['/api/rates', '/api/rates/arrow']) {
    const r = await get(`${route}?hts10=8471300150&country=5700&revision=${injected}`);
    assert.equal(r.status, 400, route);
    assert.match(r.json.error, /revision/);
  }
  const ok = await get('/api/rates?hts10=8471300150&country=5700&revision=2026_rev_1');
  assert.equal(ok.status, 200);
  assert.deepEqual(ok.json.data.filter((row) => !row.__synthesized).map((row) => row.revision), ['2026_rev_1']);
});
