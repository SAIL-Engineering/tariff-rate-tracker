/** Guard date-addressed lookups before any partition is replaced. */
import { revisionIssues } from './shipment-audit.js';
export function validateProjectedIntervals(existing, replacements, {full=false,withdrawn=[]}={}) {
  if (!replacements.length) throw new Error('No replacement revision intervals');
  const selected=new Set([...replacements.map(r=>r.revision),...withdrawn]);
  if (new Set(replacements.map(r=>`${r.revision}|${r.valid_from}|${r.valid_until}`)).size !== replacements.length)
    throw new Error('Duplicate replacement revision intervals');
  const projected=[...(full ? [] : existing.filter(r=>!selected.has(r.revision))),...replacements];
  if (projected.some(r=>![r.valid_from,r.valid_from_max,r.valid_until,r.valid_until_min].every(v=>
    typeof v==='string' && /^\d{4}-\d{2}-\d{2}$/.test(v)))) throw new Error('Missing revision interval');
  // A revision left out of the push shows as a series that ends sooner, which is
  // neither a gap nor an overlap: every day after the new end would lose its rate.
  const last=rows=>rows.map(r=>r.valid_until).sort().at(-1);
  if (!withdrawn.length && existing.length && !full && last(projected)<last(existing))
    throw new Error(`This push would end the series on ${last(projected)}; it now runs to ${last(existing)}. Name the revision that covers the days after it, or use --withdraw to undo one.`);
  const issues=revisionIssues(projected);
  if (issues.length) throw new Error(`Revision interval preflight failed; rebuild and include every changed neighboring partition: ${JSON.stringify(issues)}`);
  return projected;
}
const literal=s=>`'${String(s).replaceAll("'","''")}'`;
const selection=`revision, min(valid_from)::VARCHAR valid_from, max(valid_from)::VARCHAR valid_from_max,
 min(valid_until)::VARCHAR valid_until_min, max(valid_until)::VARCHAR valid_until`;
export async function preflightPartitionIntervals(conn, revisions, globForRevision, {full=false,withdrawn=[]}={}) {
  const current=full ? [] : (await conn.runAndReadAll(`SELECT ${selection} FROM rates GROUP BY revision,valid_from,valid_until`)).getRowObjects();
  const replacement=[];
  for (const revision of revisions) {
    if (!/^[a-zA-Z0-9_]+$/.test(revision)) throw new Error('Invalid revision identifier');
    const rows=(await conn.runAndReadAll(`SELECT ${selection} FROM read_parquet(${literal(globForRevision(revision))},
      hive_partitioning=true,union_by_name=true) GROUP BY revision,valid_from,valid_until`)).getRowObjects();
    if (!rows.length || rows.some(r=>r.revision!==revision)) throw new Error(`Mixed or missing partition: ${revision}`);
    replacement.push(...rows);
  }
  return validateProjectedIntervals(current,replacement,{full,withdrawn});
}
// Expand comma-separated tokens to the matching local revision partitions.
// Each token matches an exact rev_id ("2019_basic") OR a year prefix ("2019"
// = all 2019_* partitions). Mirrors the build's --only-revisions semantics.
// A token that matches nothing stops the push: dropped silently, its days would
// be pushed as if nothing were missing.
export function matchRevisions(allRevisions, tokens) {
  const matches=(name,t)=>name===t || name.startsWith(`${t}_`);
  const absent=tokens.filter(t=>!allRevisions.some(name=>matches(name,t)));
  if (absent.length) throw new Error(`No built rows for ${absent.join(', ')}`);
  return allRevisions.filter(name=>tokens.some(t=>matches(name,t)));
}
