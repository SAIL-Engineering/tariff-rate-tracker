import { encodeRateRows } from './server/rate-arrow.js';
// =============================================================================
// Tariff Rate API Server
// =============================================================================
//
// Lightweight Express server backed by DuckDB for querying the Parquet dataset.
// DuckDB ingests the partitioned Parquet files at startup and maintains an
// in-memory catalog for sub-millisecond query execution.
//
// Endpoints:
//   GET /api/rates?hts10=...&country=...        — product-level rate lookup (JSON)
//   GET /api/rates/arrow?hts10=...&country=... — rate lookup (Arrow IPC stream)
//   POST /api/rates/batch { keys: [{hts10,country,date}] } — bulk rate lookup (Arrow)
//   GET /api/products?q=...                     — HTS code search/autocomplete
//   GET /api/rankings, GET /api/product-info, GET /api/shipment-dataset,
//   POST /api/shipments/resolve
//   GET /api/health                             — health check
//
// Every endpoint but /api/health requires a Supabase sign-in once
// verification is configured (see "Supabase sign-in" below).
//
// Usage:
//   node server.js
// =============================================================================

import path from 'path';
import fs from 'fs';
import { fileURLToPath } from 'url';
import dotenv from 'dotenv';
import express from 'express';
import cors from 'cors';
import {
  initDatabase,
  PARQUET_PATH,
  RATES_PROJECTION,
  loadKnownRatesCountries,
  resolveRatesProjection,
} from './server/db.js';
import { getConfig } from './server/config.js';
import { createGuardedPool } from './server/db-pool.js';
import { compressResponses, gzipBuffer, sendGzipped } from './server/compress.js';
import { createRatesCache } from './server/rates-cache.js';
import { registerShipmentRoutes } from './server/shipment-routes.js';
import { createRequireSupabaseAuth, createSupabaseVerifier } from './server/supabase-auth.js';
import { createRequireSignInForData, refuseUnconfigured, signInMode } from './server/data-auth.js';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
// Load .env from repo root (one level up from frontend/). No-op in Railway
// where env vars are injected directly.
dotenv.config({ path: path.resolve(__dirname, '..', '.env') });

const HTS_ARCHIVES_PATH = path.resolve(__dirname, '..', 'data', 'hts_archives');
// Railway injects PORT; fall back to API_PORT for local dev.
const PORT = process.env.PORT || process.env.API_PORT || 3001;

// Round-robin connection pool. A single DuckDB/MotherDuck connection runs
// queries serially, so one slow scan blocks every request behind it. The pool
// (built in start() from initDatabase) lets independent lookups run on
// different connections concurrently. pickConn() hands out the next connection;
// read-only queries carry no per-connection session state, so round-robin is
// safe even within a single request that fires several queries.
// Each query handed out has a deadline (server/db-pool.js): a session that stops answering fails the request fast,
// is replaced, and the process restarts when sessions cannot be replaced (2026-11-23).
let pool = null;
function pickConn() {
  return pool.pick();
}
// A product's rates for every country over every revision (about 40,000 rows, close to 90 s on MotherDuck) run on
// their own session, so they never hold the sessions every other lookup uses (2026-11-23). Without one (a database
// that cannot open another session) they share the pool.
let heavyPool = null;
function pickHeavyConn() {
  return (heavyPool ?? pool).pick();
}
// Identical all-country requests in flight share one query: the first computes and caches, the others wait for it.
const arrowInFlight = new Map(); // cache key → Promise that settles when the first request is done
// An all-country answer is kept an hour: rate data changes only when the MotherDuck push runs.
const HEAVY_ANSWER_TTL_MS = 60 * 60 * 1000;
// Census codes of countries that have at least one row in the `rates` table.
// Populated once at startup from `SELECT DISTINCT country FROM rates`. Used
// to short-circuit the two rates queries for countries (e.g. CZ, most of the
// world in early-2025 revisions) whose duty lookup always lands in the
// product_base_rates synthesis path anyway. Null until init completes.
let knownRatesCountries = null;

// The answer cache (server/rates-cache.js): least recently used, by entries, bytes and age. Rate data changes only
// when the MotherDuck push script runs (daily/weekly), so a 10-minute TTL gives cache-warm performance with bounded
// staleness; a byte budget keeps large all-country answers from filling memory (2026-11-23).
const ratesCache = createRatesCache({
  maxEntries: 500,
  maxBytes: Number(process.env.RATES_CACHE_MAX_BYTES) || 256 * 1024 * 1024,
  ttlMs: 10 * 60 * 1000,
});

function ratesCacheKey(parts) {
  return JSON.stringify(parts);
}

function ratesCacheGet(key) {
  return ratesCache.get(key);
}

function ratesCacheSet(key, value, ttlMs) {
  ratesCache.set(key, value, ttlMs);
}

// DuckDB DATE type comes back as { days: N } (epoch days since 1970-01-01).
// Convert to ISO date strings for JSON serialization.
const EPOCH = new Date('1970-01-01T00:00:00Z');
function duckdbDateToString(val) {
  if (val && typeof val === 'object' && 'days' in val) {
    const ms = Number(val.days) * 86400000;
    return new Date(EPOCH.getTime() + ms).toISOString().slice(0, 10);
  }
  return val;
}

function cleanRow(row) {
  const out = {};
  for (const [k, v] of Object.entries(row)) {
    if (typeof v === 'bigint') {
      out[k] = Number(v);
    } else if (v instanceof Date) {
      out[k] = v.toISOString().slice(0, 10);
    } else if (v && typeof v === 'object' && 'days' in v) {
      out[k] = duckdbDateToString(v);
    } else {
      out[k] = v;
    }
  }
  return out;
}

// Column 2 Census codes (Cuba, North Korea, Belarus, Russia). Mirrors
// COLUMN2_COUNTRY_CODES in frontend/src/types/tariff.ts. For these countries,
// base-MFN synthesis uses rate_column2 instead of base_rate.
const COLUMN2_CENSUS_CODES = new Set(['2390', '4622', '4621', '5790']);

// =============================================================================
// Phase 2.5c — Phase 3 scaffolding (feature-flagged OFF by default)
// =============================================================================
//
// These three knobs exist so Phase 3 can land behind a flag without needing
// a second deployment. Until both flags are flipped on explicitly, the
// scaffolding has zero runtime effect — `gapfillFromNormalized()` returns
// `null`, the shadow logger short-circuits, and every endpoint still uses
// the Phase 1 synthesis path.
//
// See docs/adrs/001-denorm-state-pattern.md for why the normalized layers
// can cleanly answer "no row in rates" queries without any heuristic
// once Phase 3 is green.
//
// Flags:
//   USE_NORMALIZED_GAPFILL   — when 'true', route the Phase 1 synthesis
//                              fallback through gapfillFromNormalized()
//                              first, falling back to the existing
//                              synthesizeBaseMfnRow() on null. Default off.
//   SHADOW_LOG_NORMALIZED    — when '1', run BOTH the normalized path and
//                              the Phase 1 synthesis path for every
//                              gapfill, and log any diff to
//                              output/shadow-normalized.ndjson. Used in
//                              staging to prove zero-diff before flipping
//                              USE_NORMALIZED_GAPFILL in production.
//                              Has no effect when USE_NORMALIZED_GAPFILL
//                              is already 'true' (no diff to check).
const USE_NORMALIZED_GAPFILL = String(process.env.USE_NORMALIZED_GAPFILL || '').toLowerCase() === 'true';
const SHADOW_LOG_NORMALIZED = process.env.SHADOW_LOG_NORMALIZED === '1';
const NORMALIZED_DIR = path.resolve(__dirname, '..', 'output', 'normalized');
const SHADOW_LOG_PATH = path.resolve(__dirname, '..', 'output', 'shadow-normalized.ndjson');

/**
 * Stub for the Phase 3 normalized-layer gapfill path.
 *
 * When Phase 3 lands, this reads:
 *   - output/normalized/{revision}/products_base.parquet  → base_rate / Column 2 fields
 *   - output/normalized/{revision}/authority_exemptions.parquet → USMCA shares for CA/MX
 *   - output/normalized/mfn_exemption_shares.parquet       → FTA/GSP shares for non-CA/MX
 * and constructs a ProductRate row with every rate_* = 0 (there's no layer-2/3
 * content for this (product, country, revision), so no authority applies).
 *
 * Until Phase 3 wires it up this function returns `null`, signalling "no
 * normalized answer — fall through to the Phase 1 synthesis path." That
 * keeps the shadow logger inert and the feature flag a no-op.
 *
 * @param {string} hts10
 * @param {string} country
 * @param {string} revision
 * @returns {Promise<object|null>}
 */
async function gapfillFromNormalized(hts10, country, revision) {
  // Placeholder. Phase 3b implements the three parquet reads + the
  // MFN/USMCA share application. For now: fail open, letting the
  // Phase 1 synthesis path answer.
  return null;
}

/**
 * Shadow logger — compares the normalized path against the Phase 1
 * synthesis path and writes a diff record to
 * output/shadow-normalized.ndjson whenever they disagree. Called from
 * every gapfill site when SHADOW_LOG_NORMALIZED is on.
 *
 * Does not throw — logging failures are silenced so shadow comparison
 * can never affect the main response path.
 *
 * @param {object} ctx         Context for the log line (endpoint, keys)
 * @param {object|null} synthesized  Row from Phase 1 synthesis
 * @param {object|null} normalized   Row from normalized gapfill
 */
function logShadowDiff(ctx, synthesized, normalized) {
  if (!SHADOW_LOG_NORMALIZED) return;
  // A null normalized result means "no normalized answer available" —
  // during Phase 2.5c the stub always returns null, so we skip the
  // comparison entirely. Phase 3b wires a real implementation and this
  // guard stops firing. Never treat null-normalized as a diff against
  // a synthesized row, or we'd log a diff on every request.
  if (normalized == null) return;
  try {
    // Compare the fields we actually care about for duty calculation.
    // Everything else is metadata / provenance and doesn't affect the
    // user-visible duty total.
    const COMPARE_FIELDS = [
      'base_rate',
      'statutory_base_rate',
      'rate_232',
      'rate_301',
      'rate_ieepa_recip',
      'rate_ieepa_fent',
      'rate_s122',
      'rate_section_201',
      'rate_other',
      'total_additional',
      'total_rate',
    ];
    const diffs = [];
    if (synthesized == null) {
      diffs.push({ field: '__presence__', synthesized: null, normalized: 'row' });
    } else {
      for (const f of COMPARE_FIELDS) {
        const a = synthesized[f];
        const b = normalized[f];
        if (a !== b && !(a == null && b == null)) {
          diffs.push({ field: f, synthesized: a, normalized: b });
        }
      }
    }
    if (diffs.length === 0) return; // clean, nothing to log
    const line = JSON.stringify({
      ts: new Date().toISOString(),
      ctx,
      diffs,
    }) + '\n';
    fs.appendFileSync(SHADOW_LOG_PATH, line);
  } catch {
    // silent — shadow logging is best-effort observability, never a
    // reason to fail an API request
  }
}

// =============================================================================
// End Phase 2.5c scaffolding
// =============================================================================

// Phase 1 stopgap — Synthesize base-MFN-only ProductRate rows for (hts10,
// country, revision) tuples that have no row in the rates parquet. This
// exists because src/06_calculate_rates.R only seeds (hts10, country) pairs
// that attract an additional duty; non-IEEPA-listed countries (CZ, most of
// the world) have no rows in early-2025 revisions even though base MFN
// legally applies.
//
// REMOVE after Phase 2 schema normalization cutover — at that point absence
// of an authority_product_applicability row is itself the legal answer and
// this heuristic becomes unnecessary.
function buildSynthesizedRow(base, country) {
  const isCol2 = COLUMN2_CENSUS_CODES.has(String(country));
  // Use statutory_base_rate as the MFN source — it's the HTSUS Column 1
  // General rate and is genuinely per-product (unlike base_rate, which the
  // pipeline adjusts per HS2 × country via FTA/GSP preference shares). For
  // a country with no preference claim, statutory_base_rate is exactly what
  // CBP would assess, which matches broker-variance expectations.
  const mfn = isCol2
    ? (base.rate_column2 ?? base.statutory_base_rate ?? base.base_rate ?? 0)
    : (base.statutory_base_rate ?? base.base_rate ?? 0);
  return {
    ...base,
    country: String(country),
    base_rate: mfn,
    statutory_base_rate: base.statutory_base_rate ?? mfn,
    rate_232: 0, rate_301: 0, rate_ieepa_recip: 0, rate_ieepa_fent: 0,
    rate_s122: 0, rate_section_201: 0, rate_other: 0,
    statutory_rate_232: 0, statutory_rate_301: 0,
    statutory_rate_ieepa_recip: 0, statutory_rate_ieepa_fent: 0,
    statutory_rate_s122: 0, statutory_rate_section_201: 0, statutory_rate_other: 0,
    ch99_code_232: null, ch99_code_301: null, ch99_code_ieepa_recip: null,
    ch99_code_ieepa_fent: null, ch99_code_s122: null, ch99_code_s201: null,
    metal_share: 1.0, steel_share: 0, aluminum_share: 0,
    copper_share: 0, other_metal_share: 0,
    is_copper_heading: false, deriv_type: null, s232_annex: null,
    total_additional: 0, total_rate: mfn,
    usmca_eligible: false,
    // Mark every synthesized row explicitly so the frontend can show the
    // "MFN only" caption even when mixed with real rows in the history.
    __synthesized: true,
  };
}

// Returns a single synthesized row covering the revision active on `date`
// (used for the point-lookup synthesis path).
async function synthesizeBaseMfnRow(hts10, country, date) {
  if (!date || !/^\d{4}-\d{2}-\d{2}$/.test(String(date))) return null;
  if (!country || !/^\d{1,6}$/.test(String(country))) return null;
  const sql = `
    SELECT * FROM product_base_rates
    WHERE hts10 = '${hts10}'
      AND valid_from <= '${date}' AND valid_until >= '${date}'
    LIMIT 1
  `;
  const reader = await pickConn().runAndReadAll(sql);
  const rows = reader.getRowObjects().map(cleanRow);
  if (rows.length === 0) return null;
  return buildSynthesizedRow(rows[0], country);
}

// Fills gaps in a history-style response: for every revision where the
// (hts10, country) has no row but product_base_rates does, emit a synthetic
// base-MFN row. Returns a new array containing the original rows plus any
// synthetic fillers, sorted by effective_date.
async function fillHistoryGaps(existingRows, hts10, country, preloadedBase = null) {
  if (!country || !/^\d{1,6}$/.test(String(country))) return existingRows;
  if (!hts10 || !/^\d{10}$/.test(String(hts10))) return existingRows;
  // product_base_rates is country-INDEPENDENT (keyed on hts10 only), so a
  // caller filling gaps for many countries of the same hts10 can fetch the
  // base rows ONCE and pass them in via preloadedBase — avoiding one
  // MotherDuck round-trip per country (the arrow multi-country path does this).
  let allBase = preloadedBase;
  if (allBase == null) {
    const sql = `
      SELECT * FROM product_base_rates
      WHERE hts10 = '${hts10}'
      ORDER BY valid_from ASC
    `;
    const reader = await pickConn().runAndReadAll(sql);
    allBase = reader.getRowObjects().map(cleanRow);
  }
  if (allBase.length === 0) return existingRows;
  const coveredRevisions = new Set(existingRows.map((r) => r.revision));
  const fillers = [];
  for (const base of allBase) {
    if (coveredRevisions.has(base.revision)) continue;
    fillers.push(buildSynthesizedRow(base, country));
  }
  if (fillers.length === 0) return existingRows;
  return [...existingRows, ...fillers].sort((a, b) =>
    String(a.effective_date).localeCompare(String(b.effective_date)),
  );
}

// Multi-hts10 gap-fill: groups `existingRows` by hts10 and applies
// fillHistoryGaps() per group. Any hts10 not represented in existingRows
// at all is NOT synthesized — we only gap-fill revisions of products that
// the caller's query has already surfaced. For 4-9 digit prefix queries
// this is the correct behavior: the caller is asking about products matching
// the prefix, not about every possible 10-digit code under the prefix.
// Returns a new array sorted by (hts10, effective_date).
async function fillHistoryGapsMulti(existingRows, country) {
  if (!country || !/^\d{1,6}$/.test(String(country))) return existingRows;
  const byHts = new Map();
  for (const r of existingRows) {
    if (!r.hts10 || !/^\d{10}$/.test(String(r.hts10))) continue;
    if (!byHts.has(r.hts10)) byHts.set(r.hts10, []);
    byHts.get(r.hts10).push(r);
  }
  const out = [];
  for (const [hts, rs] of byHts.entries()) {
    const filled = await fillHistoryGaps(rs, hts, country);
    out.push(...filled);
  }
  out.sort((a, b) =>
    String(a.hts10).localeCompare(String(b.hts10)) ||
    String(a.effective_date).localeCompare(String(b.effective_date)),
  );
  return out;
}

const app = express();

// CORS — env-driven allowlist. In local dev with no CORS_ALLOWED_ORIGINS set
// the middleware reflects any origin back (permissive); in deploy envs only
// the listed origins (e.g. sail-gtx-prerelease Vercel URLs) are allowed.
{
  const { corsAllowedOrigins } = getConfig();
  if (corsAllowedOrigins.length === 0) {
    app.use(cors());
  } else {
    app.use(
      cors({
        origin: (origin, cb) => {
          if (!origin) return cb(null, true); // curl, same-origin
          for (const pattern of corsAllowedOrigins) {
            if (pattern.includes('*')) {
              const re = new RegExp(
                '^' + pattern.replace(/[.+?^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*') + '$',
              );
              if (re.test(origin)) return cb(null, true);
            } else if (pattern === origin) {
              return cb(null, true);
            }
          }
          return cb(new Error(`CORS: origin ${origin} not in allowlist`));
        },
      }),
    );
  }
}

// --- Supabase sign-in (every data endpoint) --------------------------------
// Every endpoint but /api/health answers only a request with a valid Supabase
// access token once verification is configured (WJR 2026-11-23); the SAIL site
// sends the signed-in person's token on every call. Two schemes, each enabled
// by its own variable:
//
//   SUPABASE_JWT_SECRET  HS256 tokens signed with the project's legacy secret.
//   SUPABASE_URL         ES256 / RS256 tokens signed with the project's
//                        asymmetric key, checked against its JWKS
//                        (<SUPABASE_URL>/auth/v1/.well-known/jwks.json). Once a
//                        project rotates to an asymmetric signing key, every
//                        signed-in user's token is ES256.
//
// With neither set nothing can be verified. On Railway every data request is
// then refused (503, a service fault); off Railway nothing is enforced: local
// development runs from the repository's .env, which names neither, and this
// repo's own dev frontend has no sign-in. Production sets both. /api/health
// reports which ('enforced' | 'refusing' | 'open').
const supabaseVerifier = createSupabaseVerifier({
  secret: process.env.SUPABASE_JWT_SECRET || '',
  supabaseUrl: process.env.SUPABASE_URL || '',
  onRefreshError: (error) => console.warn(`[auth] ${error.message}`),
});
if (supabaseVerifier.urlUnusable) {
  console.error('[auth] SUPABASE_URL is set but is not an https project address: ES256 / RS256 tokens are refused.');
}
if (supabaseVerifier.asymmetric) {
  supabaseVerifier.refresh();
  setInterval(() => supabaseVerifier.refresh(), 10 * 60 * 1000).unref();
} else if (supabaseVerifier.enforced && !supabaseVerifier.urlUnusable) {
  console.warn('[auth] SUPABASE_URL is unset: only HS256 tokens are accepted, so ES256 user tokens are refused.');
}
const authMode = signInMode(supabaseVerifier);
if (authMode === 'enforced') {
  console.log('[auth] Every endpoint but /api/health requires a Supabase sign-in.');
} else if (authMode === 'refusing') {
  console.error('[auth] On Railway with neither SUPABASE_JWT_SECRET nor SUPABASE_URL set: every endpoint but /api/health answers 503 until one is set.');
} else {
  console.warn('[auth] Neither SUPABASE_JWT_SECRET nor SUPABASE_URL is set: every endpoint answers without a sign-in (local development only).');
}

// The one check every data route uses: the gate below and each route's own line.
const requireSupabaseAuth = authMode === 'refusing' ? refuseUnconfigured : createRequireSupabaseAuth(supabaseVerifier);

// Ahead of the body parser and every route: a request without a sign-in is
// refused before its body is read, and no route can be added open by mistake.
app.use(createRequireSignInForData(requireSupabaseAuth));

app.use(express.json({ limit: '8mb' }));
// Every answer of 1 KB or more goes gzipped to a client that accepts it (server/compress.js).
app.use(compressResponses());

// Each data route also names the check on its own line (requireSupabaseAuth /
// requireAuth), so a route moved ahead of the gate stays signed in.
registerShipmentRoutes(app, { connection: pickConn, requireAuth: requireSupabaseAuth });

// A revision as the data names one ("2026_rev_24", "2025_basic"): it is written into the query, so nothing else is.
const REVISION_NAME = /^[A-Za-z0-9_]{1,40}$/;
const REVISION_REFUSED = 'revision must be a revision name (letters, digits and underscores)';

// --- Rate lookup endpoint ---
// Returns all revision periods for an HTS code + country pair.
// Supports exact match and 8-digit prefix fallback.
app.get('/api/rates', requireSupabaseAuth, async (req, res) => {
  try {
    const { hts10, country, revision, date } = req.query;

    if (!hts10 || String(hts10).replace(/\./g, '').length < 4) {
      return res.status(400).json({ error: 'hts10 parameter required (min 4 digits)' });
    }

    const cleanCode = String(hts10).replace(/\./g, '');

    // Build query with string interpolation (DuckDB parameterized queries
    // use $name syntax; we sanitize inputs to digits-only for safety)
    if (!/^\d{4,10}$/.test(cleanCode)) {
      return res.status(400).json({ error: 'hts10 must contain only digits (4-10)' });
    }
    if (country && !/^\d{1,6}$/.test(String(country))) {
      return res.status(400).json({ error: 'country must be a Census code (digits only)' });
    }
    if (revision && !REVISION_NAME.test(String(revision))) {
      return res.status(400).json({ error: REVISION_REFUSED });
    }

    const cacheKey = ratesCacheKey({
      h: cleanCode,
      c: country ? String(country) : '',
      r: revision ? String(revision) : '',
      d: date ? String(date) : '',
    });
    const cached = ratesCacheGet(cacheKey);
    if (cached) {
      res.setHeader('X-SAIL-Cache', 'hit');
      return res.json(cached);
    }

    // Short-circuit: when the caller supplies a country that has zero rows
    // in the rates table (most non-IEEPA-listed countries in early-2025),
    // skip the two rates scans entirely and go straight to the
    // product_base_rates synthesis path. The DISTINCT-country set is
    // loaded at startup so this check is O(1).
    if (
      country &&
      cleanCode.length === 10 &&
      knownRatesCountries != null &&
      !knownRatesCountries.has(String(country))
    ) {
      const synthesized = await fillHistoryGaps([], cleanCode, String(country));
      const payload = synthesized.length > 0
        ? { data: synthesized, match: 'base_mfn_synthesized', query: { hts10: cleanCode, country } }
        : { data: [], match: 'exact', query: { hts10: cleanCode, country } };
      ratesCacheSet(cacheKey, payload);
      res.setHeader('X-SAIL-Cache', 'miss-shortcircuit');
      return res.json(payload);
    }

    let whereParts = [];

    // HTS code: exact match for 10-digit, prefix for shorter
    if (cleanCode.length === 10) {
      whereParts.push(`hts10 = '${cleanCode}'`);
    } else {
      whereParts.push(`hts10 LIKE '${cleanCode}%'`);
    }

    if (country) {
      whereParts.push(`country = '${String(country)}'`);
    }
    if (revision) {
      whereParts.push(`revision = '${String(revision)}'`);
    }
    if (date && /^\d{4}-\d{2}-\d{2}$/.test(String(date))) {
      whereParts.push(`valid_from <= '${date}' AND valid_until >= '${date}'`);
    }

    const sql = `
      SELECT ${RATES_PROJECTION}
      FROM rates
      WHERE ${whereParts.join(' AND ')}
      ORDER BY effective_date ASC
      LIMIT 10000
    `;

    const reader = await pickConn().runAndReadAll(sql);
    let rows = reader.getRowObjects();

    // Convert DuckDB types for JSON serialization
    rows = rows.map(cleanRow);

    // If exact 10-digit match returned nothing, try 8-digit prefix fallback
    if (rows.length === 0 && cleanCode.length === 10) {
      const prefix8 = cleanCode.substring(0, 8);
      const fallbackSql = `
        SELECT ${RATES_PROJECTION}
        FROM rates
        WHERE hts10 LIKE '${prefix8}%'
          ${country ? `AND country = '${String(country)}'` : ''}
        ORDER BY effective_date ASC
        LIMIT 10000
      `;
      const fbReader = await pickConn().runAndReadAll(fallbackSql);
      let fbRows = fbReader.getRowObjects().map(cleanRow);
      if (fbRows.length > 0) {
        // Phase 1: gap-fill per distinct hts10 in the prefix result set.
        if (country) {
          fbRows = await fillHistoryGapsMulti(fbRows, String(country));
        }
        const payload = {
          data: fbRows,
          match: 'prefix',
          query: { hts10: cleanCode, country },
        };
        ratesCacheSet(cacheKey, payload);
        return res.json(payload);
      }
      // Phase 1 stopgap — fall through to base-MFN synthesis below
    }

    // Phase 1 stopgap: if we have real rows but missed revisions for this
    // country, fill the gaps with synthesized base-MFN rows so the
    // frontend's findRateForDate() can answer any date. Applies to both
    // exact 10-digit queries (single hts10) and short-prefix queries that
    // matched multiple 10-digit products.
    let synthesized = 0;
    if (rows.length > 0 && country) {
      const before = rows.length;
      if (cleanCode.length === 10) {
        rows = await fillHistoryGaps(rows, cleanCode, String(country));
      } else {
        rows = await fillHistoryGapsMulti(rows, String(country));
      }
      synthesized = rows.length - before;
    }

    // Phase 1 stopgap: if still zero rows and we have a country, synthesize
    // full history from product_base_rates (one row per revision that has
    // this product). For a 10-digit query, synthesize the specific hts10.
    // For a short-prefix query with zero results, look up all hts10s
    // matching the prefix in product_base_rates and synthesize each.
    if (rows.length === 0 && country) {
      if (cleanCode.length === 10) {
        rows = await fillHistoryGaps([], cleanCode, String(country));
      } else {
        // Short-prefix path: enumerate distinct hts10s under the prefix
        // in product_base_rates, synthesize each.
        const prefixSql = `
          SELECT DISTINCT hts10 FROM product_base_rates
          WHERE hts10 LIKE '${cleanCode}%'
          LIMIT 500
        `;
        const pReader = await pickConn().runAndReadAll(prefixSql);
        const hts10s = pReader.getRowObjects().map((r) => String(r.hts10));
        const collected = [];
        for (const h of hts10s) {
          const filled = await fillHistoryGaps([], h, String(country));
          collected.push(...filled);
        }
        collected.sort((a, b) =>
          String(a.hts10).localeCompare(String(b.hts10)) ||
          String(a.effective_date).localeCompare(String(b.effective_date)),
        );
        rows = collected;
      }
      if (rows.length > 0) {
        const payload = {
          data: rows,
          match: 'base_mfn_synthesized',
          query: { hts10: cleanCode, country },
        };
        ratesCacheSet(cacheKey, payload);
        return res.json(payload);
      }
      // Last resort: single-date synthesis when product_base_rates itself
      // has no revision covering the requested date (very rare).
      if (date && cleanCode.length === 10) {
        const row = await synthesizeBaseMfnRow(cleanCode, String(country), String(date));
        if (row) {
          const payload = {
            data: [row],
            match: 'base_mfn_synthesized',
            query: { hts10: cleanCode, country },
          };
          ratesCacheSet(cacheKey, payload);
          return res.json(payload);
        }
      }
    }

    const payload = {
      data: rows,
      match: synthesized > 0 ? 'base_mfn_synthesized' : 'exact',
      query: { hts10: cleanCode, country },
    };
    ratesCacheSet(cacheKey, payload);
    res.json(payload);
  } catch (err) {
    console.error('Rate lookup error:', err);
    res.status(500).json({ error: 'Internal server error', detail: err.message });
  }
});

// --- Arrow IPC streaming endpoint ---
// Returns query results as Arrow IPC stream for zero-copy deserialization.
// Ideal for large result sets (multi-country comparisons, chart data).
// Uses apache-arrow JS to serialize DuckDB rows into Arrow IPC format.
app.get('/api/rates/arrow', requireSupabaseAuth, async (req, res) => {
  try {
    const { hts10, country, revision, date } = req.query;

    if (!hts10 || String(hts10).replace(/\./g, '').length < 4) {
      return res.status(400).json({ error: 'hts10 parameter required (min 4 digits)' });
    }

    const cleanCode = String(hts10).replace(/\./g, '');
    if (!/^\d{4,10}$/.test(cleanCode)) {
      return res.status(400).json({ error: 'hts10 must contain only digits (4-10)' });
    }

    if (revision && !REVISION_NAME.test(String(revision))) {
      return res.status(400).json({ error: REVISION_REFUSED });
    }

    // country can be a comma-separated list for multi-country queries
    const countryCodes = country
      ? String(country).split(',').map(c => c.trim()).filter(c => /^\d{1,6}$/.test(c))
      : [];

    // Cache the serialized Arrow buffer. The all-country variant (empty
    // country) is the single most expensive query in the app — a full-corpus
    // scan — and the UI re-requests the same hts10 across tabs, so a 10-min
    // TTL turns repeats into instant hits. Key on the sorted country set +
    // revision/date so distinct requests don't collide.
    const arrowCacheKey = ratesCacheKey({
      t: 'arrow',
      h: cleanCode,
      c: [...countryCodes].sort().join(','),
      r: revision ? String(revision) : '',
      d: date && /^\d{4}-\d{2}-\d{2}$/.test(String(date)) ? String(date) : '',
    });
    // Every country over every revision (or an HTS prefix): the heavy answer, on its own session, kept an hour.
    const heavy = (countryCodes.length === 0 && !revision && !date) || cleanCode.length < 10;
    let cached = ratesCacheGet(arrowCacheKey);
    if (!cached && arrowInFlight.has(arrowCacheKey)) {
      await arrowInFlight.get(arrowCacheKey);
      cached = ratesCacheGet(arrowCacheKey);
    }
    if (cached) {
      res.setHeader('Content-Type', 'application/vnd.apache.arrow.stream');
      res.setHeader('Access-Control-Expose-Headers', 'Content-Length');
      res.setHeader('X-SAIL-Cache', 'hit');
      // Kept gzipped ({ gz }); an empty answer is kept as an empty Buffer.
      return Buffer.isBuffer(cached) ? res.send(cached) : sendGzipped(req, res, cached.gz);
    }

    let whereParts = [];
    if (cleanCode.length === 10) {
      whereParts.push(`hts10 = '${cleanCode}'`);
    } else {
      whereParts.push(`hts10 LIKE '${cleanCode}%'`);
    }
    if (countryCodes.length === 1) {
      whereParts.push(`country = '${countryCodes[0]}'`);
    } else if (countryCodes.length > 1) {
      whereParts.push(`country IN (${countryCodes.map(c => `'${c}'`).join(',')})`);
    }
    if (revision) {
      whereParts.push(`revision = '${String(revision)}'`);
    }
    if (date && /^\d{4}-\d{2}-\d{2}$/.test(String(date))) {
      whereParts.push(`valid_from <= '${date}' AND valid_until >= '${date}'`);
    }

    const sql = `
      SELECT ${RATES_PROJECTION}
      FROM rates
      WHERE ${whereParts.join(' AND ')}
      ORDER BY country, effective_date ASC
    `;

    let settleFlight = () => {};
    if (!arrowInFlight.has(arrowCacheKey)) {
      const flight = new Promise((resolve) => { settleFlight = resolve; });
      arrowInFlight.set(arrowCacheKey, flight);
      res.on('close', () => { if (arrowInFlight.get(arrowCacheKey) === flight) arrowInFlight.delete(arrowCacheKey); settleFlight(); });
    }

    const reader = await (heavy ? pickHeavyConn() : pickConn()).runAndReadAll(sql);
    let rows = reader.getRowObjects().map(cleanRow);

    // Phase 1 stopgap: for each requested country, fill revision gaps with
    // synthesized base-MFN rows so multi-country comparison charts have
    // complete historical coverage.
    if (countryCodes.length > 0 && cleanCode.length === 10) {
      // Fetch the country-independent base revisions for this hts10 ONCE, then
      // reuse for every requested country — previously this fired one
      // product_base_rates query per country (N MotherDuck round-trips).
      const baseReader = await pickConn().runAndReadAll(`
        SELECT * FROM product_base_rates
        WHERE hts10 = '${cleanCode}'
        ORDER BY valid_from ASC
      `);
      const preloadedBase = baseReader.getRowObjects().map(cleanRow);
      const byCountry = new Map();
      for (const cc of countryCodes) byCountry.set(cc, []);
      for (const r of rows) {
        if (!byCountry.has(r.country)) byCountry.set(r.country, []);
        byCountry.get(r.country).push(r);
      }
      const filledAll = [];
      for (const [cc, rs] of byCountry.entries()) {
        const filled = await fillHistoryGaps(rs, cleanCode, cc, preloadedBase);
        filledAll.push(...filled);
      }
      filledAll.sort((a, b) =>
        String(a.country).localeCompare(String(b.country)) ||
        String(a.effective_date).localeCompare(String(b.effective_date)),
      );
      // Normalize __synthesized to a boolean on every row so the Arrow
      // column schema is consistent regardless of which row is rows[0].
      for (const r of filledAll) r.__synthesized = r.__synthesized === true;
      rows = filledAll;
    }

    if (rows.length === 0) {
      const empty = Buffer.alloc(0);
      ratesCacheSet(arrowCacheKey, empty);
      res.setHeader('Content-Type', 'application/vnd.apache.arrow.stream');
      res.setHeader('X-SAIL-Cache', 'miss');
      res.send(empty);
      return;
    }

    // JSON and Arrow must agree on absence. Never convert unknown duty to zero
    // or drop fields present only on later rows.
    const ipcBytes = encodeRateRows(rows);

    const outBuf = Buffer.from(ipcBytes);
    // Kept and sent gzipped: an all-country answer is about 39 MB raw and 1.2 MB gzipped (server/compress.js).
    const gz = await gzipBuffer(outBuf);
    ratesCacheSet(arrowCacheKey, { gz, rawBytes: outBuf.byteLength }, heavy ? HEAVY_ANSWER_TTL_MS : undefined);
    settleFlight();
    res.setHeader('Content-Type', 'application/vnd.apache.arrow.stream');
    res.setHeader('Access-Control-Expose-Headers', 'Content-Length');
    res.setHeader('X-SAIL-Cache', 'miss');
    await sendGzipped(req, res, gz);
  } catch (err) {
    console.error('Arrow endpoint error:', err);
    if (!res.headersSent) {
      res.status(500).json({ error: 'Internal server error', detail: err.message });
    }
  }
});

// --- Batch rate lookup endpoint ---
// Accepts an array of {hts10, country, date} keys and returns all matching
// ProductRate rows whose valid_from..valid_until contains the requested date.
// Used by the Bulk Duty Analysis workflow to resolve many (hts, country, date)
// combinations in one round-trip after client-side deduplication.
//
// Response is Arrow IPC stream with an additional 'request_key' column so the
// client can join rows back to the originating request key.
app.post('/api/rates/batch', requireSupabaseAuth, async (req, res) => {
  try {
    const body = req.body ?? {};
    const rawKeys = Array.isArray(body.keys) ? body.keys : null;
    if (!rawKeys || rawKeys.length === 0) {
      return res.status(400).json({ error: 'keys array required' });
    }
    if (rawKeys.length > 2000) {
      return res.status(400).json({
        error: `Too many keys (${rawKeys.length}); cap is 2000 per request`,
      });
    }

    // Sanitize every key to digits-only / ISO date. Reject malformed.
    const keys = [];
    const seen = new Set();
    for (const k of rawKeys) {
      if (!k || typeof k !== 'object') continue;
      const hts10 = String(k.hts10 ?? '').replace(/\./g, '');
      const country = String(k.country ?? '');
      const date = String(k.date ?? '');
      if (!/^\d{4,10}$/.test(hts10)) continue;
      if (!/^\d{1,6}$/.test(country)) continue;
      if (!/^\d{4}-\d{2}-\d{2}$/.test(date)) continue;
      const dedupe = `${hts10}|${country}|${date}`;
      if (seen.has(dedupe)) continue;
      seen.add(dedupe);
      keys.push({ hts10, country, date });
    }

    if (keys.length === 0) {
      return res.status(400).json({ error: 'no valid keys after sanitization' });
    }

    // Build the SQL. We construct a CTE of (hts10, country, date) tuples,
    // join it to rates on hts10/country, and filter by date range. For a
    // 10-digit key with no match, we fall back to the 8-digit prefix by
    // doing a second scan (union) on rows where the tuple's hts10 prefix
    // matches the rates row.
    //
    // SECURITY: every field has been regex-validated above, so interpolation
    // is safe. DuckDB does not support parameterized queries in the node
    // bindings in the same way as pg, so interpolation with sanitized
    // inputs is the standard approach used elsewhere in this file.
    const valuesClause = keys
      .map(
        (k) =>
          `('${k.hts10}', '${k.country}', DATE '${k.date}')`,
      )
      .join(',');

    const qualifiedRatesProjection = RATES_PROJECTION
      .split(', ')
      .map((c) => `r.${c}`)
      .join(', ');

    const sql = `
      WITH req(req_hts10, req_country, req_date) AS (
        VALUES ${valuesClause}
      )
      SELECT req.req_hts10 AS request_hts10,
             req.req_country AS request_country,
             CAST(req.req_date AS VARCHAR) AS request_date,
             ${qualifiedRatesProjection}
      FROM req
      JOIN rates r
        ON r.hts10 = req.req_hts10
       AND r.country = req.req_country
       AND r.valid_from <= req.req_date
       AND r.valid_until >= req.req_date
      ORDER BY req.req_hts10, req.req_country, req.req_date, r.effective_date
    `;

    const reader = await pickConn().runAndReadAll(sql);
    const rows = reader.getRowObjects().map(cleanRow);

    // Phase 1 stopgap: figure out which requested keys got zero rows and
    // synthesize base-MFN rows for them so the bulk calculator can compute
    // MFN + fees without "no rate found" gaps.
    const matched = new Set(
      rows.map((r) => `${r.request_hts10}|${r.request_country}|${r.request_date}`),
    );
    let syntheticsAdded = 0;
    for (const k of keys) {
      const dedupe = `${k.hts10}|${k.country}|${k.date}`;
      if (matched.has(dedupe)) continue;
      const synthesized = await synthesizeBaseMfnRow(k.hts10, k.country, k.date);
      if (!synthesized) continue;
      rows.push({
        request_hts10: k.hts10,
        request_country: k.country,
        request_date: k.date,
        ...synthesized,
      });
      syntheticsAdded += 1;
    }

    if (rows.length === 0) {
      res.setHeader('Content-Type', 'application/vnd.apache.arrow.stream');
      res.setHeader('X-SAIL-Found', '0');
      res.setHeader('Access-Control-Expose-Headers', 'X-SAIL-Found');
      return res.send(Buffer.alloc(0));
    }

    const ipcBytes = encodeRateRows(rows);

    res.setHeader('Content-Type', 'application/vnd.apache.arrow.stream');
    res.setHeader('Content-Length', ipcBytes.byteLength);
    res.setHeader('X-SAIL-Found', String(rows.length));
    res.setHeader('X-SAIL-Keys', String(keys.length));
    res.setHeader('X-SAIL-Synthesized', String(syntheticsAdded));
    res.setHeader(
      'Access-Control-Expose-Headers',
      'Content-Length, X-SAIL-Found, X-SAIL-Keys, X-SAIL-Synthesized',
    );
    res.send(Buffer.from(ipcBytes));
  } catch (err) {
    console.error('Batch rate endpoint error:', err);
    if (!res.headersSent) {
      res.status(500).json({ error: 'Internal server error', detail: err.message });
    }
  }
});

// --- Product search/autocomplete endpoint ---
app.get('/api/products', requireSupabaseAuth, async (req, res) => {
  try {
    const { q } = req.query;
    if (!q || String(q).length < 2) {
      return res.status(400).json({ error: 'q parameter required (min 2 chars)' });
    }

    const prefix = String(q).replace(/\./g, '');
    if (!/^\d{2,10}$/.test(prefix)) {
      return res.status(400).json({ error: 'q must contain only digits' });
    }

    const sql = `
      SELECT DISTINCT hts10
      FROM rates
      WHERE hts10 LIKE '${prefix}%'
      ORDER BY hts10
      LIMIT 50
    `;
    const reader = await pickConn().runAndReadAll(sql);
    const rows = reader.getRowObjects();
    res.json({ data: rows.map(r => r.hts10) });
  } catch (err) {
    console.error('Product search error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

// --- Country rankings by HTS prefix ---
// Ranks every trading partner by mean total duty across all HTS-10 codes under
// a chapter (2-digit) / heading (4) / subheading (6) / 8-digit prefix, at a
// point-in-time (the revision in force on `date`, default today).
//
// Live GROUP BY over the `rates` table — no materialization. Bounded by the
// prefix + single-date validity window, a chapter scan is ~tens of thousands of
// rows; DuckDB's columnar/predicate-pushdown (and the (hts10, country) cluster
// the push script applies in prod, which makes `hts10 LIKE 'prefix%'` a
// contiguous zone-map-prunable range) keep this fast. Cached for repeats.
// Works identically in local (parquet view) and MotherDuck (pushed table)
// modes — same SQL, same `rates`.
//
//   GET /api/rankings?level=chapter|heading|subheading|hts8|hts10&code=<digits>&date=<iso>
app.get('/api/rankings', requireSupabaseAuth, async (req, res) => {
  try {
    const { level, code, date } = req.query;
    const LEVEL_LEN = { chapter: 2, heading: 4, subheading: 6, hts8: 8, hts10: 10 };
    const lvl = String(level || '').toLowerCase();
    if (!Object.prototype.hasOwnProperty.call(LEVEL_LEN, lvl)) {
      return res.status(400).json({ error: 'level required: chapter|heading|subheading|hts8|hts10' });
    }

    const cleanCode = String(code || '').replace(/\./g, '');
    const expectedLen = LEVEL_LEN[lvl];
    // Same digits-only, fixed-length validation as /api/products + /api/rates,
    // so the prefix is safe to interpolate (no injection surface).
    if (!new RegExp(`^\\d{${expectedLen}}$`).test(cleanCode)) {
      return res.status(400).json({ error: `code must be exactly ${expectedLen} digits for level=${lvl}` });
    }

    // As-of date — strict ISO; defaults to today when absent/invalid.
    const asOf = (date && /^\d{4}-\d{2}-\d{2}$/.test(String(date)))
      ? String(date)
      : new Date().toISOString().slice(0, 10);

    // This is a live GROUP BY aggregation over a prefix scan — relatively
    // expensive — and the rankings view re-requests the same (level, code,
    // date) as the user toggles the panel. Cache the JSON payload (10-min TTL).
    const rankCacheKey = ratesCacheKey({ t: 'rank', l: lvl, h: cleanCode, d: asOf });
    const rankCached = ratesCacheGet(rankCacheKey);
    if (rankCached) {
      res.setHeader('X-SAIL-Cache', 'hit');
      return res.json(rankCached);
    }

    const sql = `
      SELECT
        country,
        COUNT(DISTINCT hts10)  AS product_count,
        AVG(total_rate)        AS mean_total_rate,
        MEDIAN(total_rate)     AS median_total_rate,
        MIN(total_rate)        AS min_total_rate,
        MAX(total_rate)        AS max_total_rate,
        AVG(base_rate)         AS mean_base_rate,
        AVG(total_additional)  AS mean_additional
      FROM rates
      WHERE hts10 LIKE '${cleanCode}%'
        AND valid_from <= '${asOf}' AND valid_until >= '${asOf}'
      GROUP BY country
      ORDER BY mean_total_rate ASC
      LIMIT 500
    `;
    const reader = await pickConn().runAndReadAll(sql);
    const rows = reader.getRowObjects().map(cleanRow);
    const payload = { data: rows, query: { level: lvl, code: cleanCode, date: asOf } };
    ratesCacheSet(rankCacheKey, payload);
    res.setHeader('X-SAIL-Cache', 'miss');
    res.json(payload);
  } catch (err) {
    console.error('Rankings endpoint error:', err);
    res.status(500).json({ error: 'Internal server error' });
  }
});

// --- HTS product description index ---
// Loaded once at startup from the latest HTS JSON archive.
// Maps each 10-digit htsno (digits only) to its hierarchical description chain.
let htsDescriptionIndex = new Map(); // hts10 → { hts10, descriptions: [{level, htsno, description}], fullDescription }

function buildHtsDescriptionIndex() {
  // The HTS archive directory is dev-only (data/hts_archives/ is gitignored).
  // On Railway the directory won't be present — degrade gracefully so the
  // API still serves rate queries; /api/product-info just returns null matches.
  if (!fs.existsSync(HTS_ARCHIVES_PATH)) {
    console.warn(`HTS archive dir not found at ${HTS_ARCHIVES_PATH} — product descriptions unavailable`);
    return;
  }

  // Pick the newest archive by (year, revision) NUMERICALLY. A lexical sort puts
  // hts_2026_rev_9 *after* hts_2026_rev_10 ("9" > "1"), which loads the wrong file.
  const revRank = (f) => {
    const m = /^hts_(\d{4})_rev_(\d+)\.json$/.exec(f);
    return m ? Number(m[1]) * 1000 + Number(m[2]) : -1;
  };
  const files = fs.readdirSync(HTS_ARCHIVES_PATH)
    .filter(f => f.startsWith('hts_') && f.endsWith('.json') && revRank(f) >= 0)
    .sort((a, b) => revRank(b) - revRank(a));

  if (files.length === 0) {
    console.warn('No HTS archive files found — product descriptions unavailable');
    return;
  }

  const latestFile = files[0];
  console.log(`Loading HTS descriptions from ${latestFile}...`);
  const data = JSON.parse(fs.readFileSync(path.join(HTS_ARCHIVES_PATH, latestFile), 'utf-8'));

  // Build index: for each item with a non-empty htsno, walk backwards to collect
  // ancestor descriptions at each indent level (chapter → heading → subheading → suffix)
  const LEVEL_NAMES = ['Chapter', 'Heading', 'Subheading', 'Stat. Suffix', 'Stat. Suffix', 'Stat. Suffix'];

  for (let i = 0; i < data.length; i++) {
    const item = data[i];
    const rawCode = (item.htsno || '').replace(/\./g, '');
    if (!rawCode || rawCode.length < 4) continue;

    // Collect this item's description
    const descriptions = [];
    const thisIndent = Number(item.indent) || 0;

    // Walk backwards to find ancestor at each indent level
    const seenIndents = new Set();
    for (let j = i; j >= 0; j--) {
      const ancestor = data[j];
      const aIndent = Number(ancestor.indent) || 0;

      // Only collect each indent level once (the nearest ancestor)
      if (aIndent <= thisIndent && !seenIndents.has(aIndent)) {
        seenIndents.add(aIndent);
        if (ancestor.description) {
          descriptions.unshift({
            level: LEVEL_NAMES[aIndent] || `Level ${aIndent}`,
            htsno: ancestor.htsno || '',
            description: ancestor.description.replace(/:$/, '').trim(),
          });
        }
      }

      // Stop once we've found indent 0 (chapter level)
      if (aIndent === 0) break;
    }

    // Build the full concatenated description
    const fullDescription = descriptions.map(d => d.description).join(' > ');

    htsDescriptionIndex.set(rawCode, {
      hts10: rawCode,
      descriptions,
      fullDescription,
    });
  }

  console.log(`  Indexed ${htsDescriptionIndex.size} HTS descriptions`);
}

// --- Product info endpoint ---
// Returns hierarchical description for an HTS code.
app.get('/api/product-info', requireSupabaseAuth, (req, res) => {
  const { hts10 } = req.query;
  if (!hts10) {
    return res.status(400).json({ error: 'hts10 parameter required' });
  }

  const cleanCode = String(hts10).replace(/\./g, '');
  if (!/^\d{4,10}$/.test(cleanCode)) {
    return res.status(400).json({ error: 'hts10 must contain only digits (4-10)' });
  }

  // Exact match
  let info = htsDescriptionIndex.get(cleanCode);

  // Prefix fallback — try progressively shorter codes
  if (!info) {
    for (let len = cleanCode.length - 1; len >= 4; len--) {
      const prefix = cleanCode.substring(0, len);
      info = htsDescriptionIndex.get(prefix);
      if (info) break;
    }
  }

  if (info) {
    res.json({ data: info, match: cleanCode.length === info.hts10.length ? 'exact' : 'prefix' });
  } else {
    res.json({ data: null, match: 'none' });
  }
});

// --- Health check ---
app.get('/api/health', async (_req, res) => {
  try {
    const reader = await pickConn().runAndReadAll('SELECT count(*) as n FROM rates');
    const result = reader.getRowObjects()[0];
    res.json({ status: 'ok', rows: Number(result.n), auth: authMode });
  } catch (err) {
    res.status(500).json({ status: 'error', message: err.message, auth: authMode });
  }
});

// --- Start ---
async function start() {
  const { target } = getConfig();
  console.log(`Initializing database (DATABASE_TARGET=${target})...`);
  if (target === 'local') console.log('Parquet path:', PARQUET_PATH);
  const { connections: conns, stats, openConnection } = await initDatabase();
  const timeoutMs = Number(process.env.DB_QUERY_TIMEOUT_MS) || 90_000;
  pool = createGuardedPool({ connections: conns, openConnection: openConnection ?? null, timeoutMs });
  if (openConnection) {
    const heavyTimeoutMs = Number(process.env.DB_HEAVY_QUERY_TIMEOUT_MS) || 240_000;
    try {
      heavyPool = createGuardedPool({ connections: [await openConnection()], openConnection, timeoutMs: heavyTimeoutMs });
      console.log(`  All-country answers on their own session (each answers within ${Math.round(heavyTimeoutMs / 1000)} s or fails)`);
    } catch (err) {
      console.warn('Could not open a session for all-country answers; they share the pool:', err.message);
    }
  }
  console.log(`  Connection pool size: ${pool.size} (each query answers within ${Math.round(timeoutMs / 1000)} s or fails)`);
  try {
    knownRatesCountries = await loadKnownRatesCountries(conns[0]);
    console.log(`  Loaded ${knownRatesCountries.size} countries with rates rows`);
  } catch (err) {
    // Non-fatal — if the startup probe fails, we just don't short-circuit.
    console.warn('Could not load known-rates countries set:', err.message);
    knownRatesCountries = null;
  }
  buildHtsDescriptionIndex();
  app.listen(PORT, () => {
    console.log(`API server listening on http://localhost:${PORT}`);
    console.log(`  ${stats.n_products} products, ${stats.n_countries} countries, ${stats.n_revisions} revisions`);
  });
}

// The tests drive `app` without a database (TARIFF_API_NO_START=1), or over database sessions they open (serveFrom);
// everywhere else, importing this file starts the server, as before.
export { app };

/** For the tests: answer from these opened sessions (each with `rates` and `product_base_rates`), as start() does. */
export async function serveFrom(connections) {
  await resolveRatesProjection(connections[0]);
  pool = createGuardedPool({ connections, openConnection: null });
  knownRatesCountries = await loadKnownRatesCountries(connections[0]);
}

if (process.env.TARIFF_API_NO_START !== '1') {
  start().catch(err => {
    console.error('Failed to start API server:', err);
    process.exit(1);
  });
}
