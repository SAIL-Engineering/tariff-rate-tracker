"""EU acquisition: CIRCABC TARIC exports -> one canonical nomenclature CSV.

  resolve()  OFFLINE: newest data/eu_tariff_source/eu_tariff_*_rev_*.csv,
             effective date from the registry (like the CBSA adapter).
  fetch()    runs the vendored CIRCABC downloader (BFS for the release folder
             holding the required workbooks, ZIP-validated, sha256'd), then
             convert()s Nomenclature EN + Declarable codes into the canonical
             CSV committed under data/eu_tariff_source/.

REVISION MAPPING: CIRCABC releases are monthly folders (2026/08 - August).
release month N of year Y -> our revision Y_rev_N. A monthly snapshot fits
every existing constraint (int revision_number, {jur}__{year}_rev_{n}
namespaces) with no schema change. The release month is NOT a blanket legal
effective date - TARIC measures carry their own dates; we record the snapshot
month's first day and keep the nuance in the registry notes.

CANONICAL CSV (one file, one loader, like CA):
  GOODS_CODE  10 digits, zero-padded (TARIC stores codes this way)
  SUFFIX      producline: 80 = real nomenclature line; 10..70 = grouping rows
  INDENT      0 chapter / 1 heading / 1 + dash-count otherwise (verified: no
              end-dated rows, no dash-less rows below heading level in 2026-08)
  DESCRIPTION text, whitespace-collapsed
  IS_LEAF     from Declarable codes.xlsx (joined on code+suffix); the OFFICIAL
              leaf flag the builder cross-checks its own tree against
  START_DATE  as published
The builder treats SUFFIX != 80 as condition rows - the same construct as
USITC's uncoded rows - so ONE build_tree() serves the EU too.
"""
from __future__ import annotations

import csv
import datetime as _dt
import hashlib
import json
import re
import sys
from pathlib import Path

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from acquire import AcquireResult
    from acquire import manual as _manual
    from acquire._xlsx_lite import first_sheet
else:
    from . import AcquireResult
    from . import manual as _manual
    from ._xlsx_lite import first_sheet

_CODE_RE = re.compile(r"^(\d{10})\s+(\d{2})$")

CANONICAL_FIELDS = ("GOODS_CODE", "SUFFIX", "INDENT", "DESCRIPTION",
                    "IS_LEAF", "START_DATE")


def _sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for block in iter(lambda: fh.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def _read_rows(path: Path) -> list[dict[str, str]]:
    """XLSX via the stdlib reader; CSV directly (the vendored downloader's
    csv/ output) — both yield the same column-letter dicts we need."""
    if path.suffix.lower() == ".xlsx":
        return first_sheet(str(path))
    with path.open(newline="", encoding="utf-8-sig") as fh:
        return [{chr(ord("A") + i): v for i, v in enumerate(row)}
                for row in csv.reader(fh)]


def _parse_eu_date(value: str | None) -> _dt.date | None:
    """TARIC date -> date. The exports use two spellings for the same thing:
    'DD-MM-YYYY' (Nomenclature) and 'DDMMYYYY' (Declarable codes). Blank means
    open-ended. Anything else is a schema change we must not guess at."""
    raw = (value or "").strip()
    if not raw:
        return None
    for fmt in ("%d-%m-%Y", "%d%m%Y"):
        try:
            return _dt.datetime.strptime(raw, fmt).date()
        except ValueError:
            continue
    raise SystemExit(f"ERROR: unparseable TARIC date {raw!r} — the export's "
                     f"date format changed; the end-date filter cannot be "
                     f"trusted until this is understood.")


def _iso(value: str | None) -> str:
    d = _parse_eu_date(value)
    return d.isoformat() if d else "open"


def leaf_conflicts(nom_rows: list[dict], dec_rows: list[dict],
                   as_of: _dt.date) -> list[dict]:
    """Nomenclature lines (suffix 80) still open on ``as_of`` that have no
    Declarable codes row in force that day, with every row each sheet holds
    for the code -- so a failed join names the conflict instead of a count.

    2026-12 (both EU and XI): 2918220000, 7002100000 and 8504901300 were
    open in Nomenclature while their only Declarable rows were leaf rows that
    ended 22-30 September 2026. The 2026-10 export showed why: each was
    subdivided in September (e.g. 2918220020 / 2918220080 from 23-09-2026)
    and its parent row turned IS_LEAF 0. The 2026-12 export had lost both the
    children and the parents' IS_LEAF 0 rows. Never re-open the expired leaf
    rows to pass the join."""
    by_code: dict[str, list[dict]] = {}
    for r in dec_rows[1:]:
        m = _CODE_RE.match(r.get("A") or "")
        if m:
            by_code.setdefault(f"{m.group(1)} {m.group(2)}", []).append(r)
    live = {k for k, rows in by_code.items()
            if any(not ((e := _parse_eu_date(r.get("E"))) and e < as_of) for r in rows)}
    out = []
    for r in nom_rows[1:]:
        m = _CODE_RE.match(r.get("A") or "")
        if not m or m.group(2) != "80":
            continue
        end = _parse_eu_date(r.get("C"))
        if end and end < as_of:
            continue
        key = f"{m.group(1)} {m.group(2)}"
        if key in live:
            continue
        out.append({"code": m.group(1), "suffix": m.group(2),
                    "nomenclature": {"start": _iso(r.get("B")), "end": _iso(r.get("C"))},
                    "declarable": [{"start": _iso(d.get("B")),
                                    "declarable_from": _iso(d.get("C")),
                                    "is_leaf": (d.get("D") or "").strip(),
                                    "end": _iso(d.get("E"))}
                                   for d in by_code.get(key, [])]})
    return out


def describe_leaf_conflict(c: dict) -> str:
    rows = "; ".join(f"IS_LEAF {d['is_leaf']}, declarable {d['declarable_from']} to {d['end']}"
                     for d in c["declarable"]) or "no row at all"
    return (f"{c['code']} {c['suffix']}: Nomenclature valid {c['nomenclature']['start']} "
            f"to {c['nomenclature']['end']}; Declarable codes: {rows}")


def release_regression(nom_rows: list[dict], previous_csv: Path | None) -> dict | None:
    """A release older than the one already published.

    TARIC drops lines between good releases (15 open 2026-08 lines are not in
    2026-09), so a missing line proves nothing on its own. What a good release
    never does is go back in time: its newest nomenclature line cannot start
    before the newest line of the release published before it. The 2026-12
    export's newest line started in August 2026 while 2026_rev_11 (the
    November release) already carried 33 lines starting from September --
    the subdivisions the dated TARIC shows in force today (2918 22 00 20,
    checked 2026-12-03). Returns None when the release is not older."""
    if previous_csv is None or not previous_csv.is_file():
        return None
    prev = list(csv.DictReader(previous_csv.open(encoding="utf-8")))
    prev_dates = [(r, _parse_eu_date(r.get("START_DATE"))) for r in prev]
    prev_dates = [(r, d) for r, d in prev_dates if d]
    if not prev_dates:
        return None
    prev_newest = max(d for _, d in prev_dates)
    new_dates = [d for r in nom_rows[1:] if _CODE_RE.match(r.get("A") or "")
                 and (d := _parse_eu_date(r.get("B")))]
    new_newest = max(new_dates) if new_dates else None
    if new_newest is None or new_newest >= prev_newest:
        return None
    lost = sorted((f"{r['GOODS_CODE']} {r['SUFFIX']}", d.isoformat())
                  for r, d in prev_dates if d > new_newest)
    return {"newest_start": new_newest.isoformat(), "previous": previous_csv.name,
            "previous_newest_start": prev_newest.isoformat(), "lost": lost}


def describe_regression(reg: dict) -> str:
    sample = ", ".join(f"{c} (from {d})" for c, d in reg["lost"][:12])
    more = f" and {len(reg['lost']) - 12} more" if len(reg["lost"]) > 12 else ""
    return (f"the export's newest nomenclature line starts {reg['newest_start']}, before "
            f"{reg['previous']}'s newest ({reg['previous_newest_start']}): it lacks "
            f"{len(reg['lost'])} lines the published release carries: {sample}{more}")


def previous_canonical_csv(dest_template: str, year: int, number: int) -> Path | None:
    """The newest committed canonical CSV older than (year, number)."""
    target = Path(dest_template.format(year=year, number=number))
    stem_prefix = target.name.split(f"_{year}_rev_")[0]
    best = None
    for p in target.parent.glob(f"{stem_prefix}_*_rev_*.csv"):
        m = re.fullmatch(rf"{re.escape(stem_prefix)}_(\d{{4}})_rev_(\d+)", p.stem)
        if not m:
            continue                       # language variants (.de.csv) excluded
        key = (int(m.group(1)), int(m.group(2)))
        if key < (year, number) and (best is None or key > best[0]):
            best = (key, p)
    return best[1] if best else None


def convert(nomenclature: Path, declarable: Path, out_csv: Path,
            check_lang: Path | None = None, lang: str = "en",
            as_of: _dt.date | None = None) -> dict:
    """Join the nomenclature and the official leaf flags into the canonical CSV.

    A row is dropped only once its end date has PASSED (`as_of`, default the
    run date; fetch() passes the release month). TARIC publishes codes with a
    future end date — the 2026-10 release carried 80 such nomenclature lines
    and 83 declarable rows, all ending 31-12-2026 — and those codes are still
    declarable until then. Treating any end date as dead dropped 71 live
    10-digit codes and broke the join for 3 of them, which is what failed every
    EU and XI run from 2026-10-02.

    Returns summary stats. Fails loudly on: unparseable codes or dates,
    duplicate active suffix-80 codes, or nomenclature codes missing from the
    declarable file (the leaf flag is load-bearing — a partial join would
    silently disable the IS_LEAF completeness check downstream)."""
    nom = _read_rows(nomenclature)
    dec = _read_rows(declarable)
    as_of = as_of or _dt.date.today()

    # Declarable codes: A=Goods code, D=IS_LEAF, E=End date
    leaf: dict[str, str] = {}
    for r in dec[1:]:
        m = _CODE_RE.match(r.get("A", ""))
        if not m:
            continue
        end = _parse_eu_date(r.get("E"))
        if end and end < as_of:
            continue
        leaf[m.group(1) + m.group(2)] = (r.get("D") or "").strip()

    rows_out = []
    seen80: dict[str, int] = {}
    stats = {"rows": 0, "coded": 0, "conditions": 0, "leaves": 0,
             "end_dated_dropped": 0, "unjoined": 0}
    for r in nom[1:]:
        gc = r.get("A", "")
        m = _CODE_RE.match(gc)
        if not m:
            if gc.strip():
                raise SystemExit(f"ERROR: unparseable Goods code {gc!r} in "
                                 f"{nomenclature.name}")
            continue
        digits, suffix = m.groups()
        end = _parse_eu_date(r.get("C"))
        if end and end < as_of:
            stats["end_dated_dropped"] += 1
            continue
        dashes = (r.get("F") or "").count("-")
        is_chapter = digits[2:] == "00000000"
        is_heading = not is_chapter and digits[4:] == "000000"
        indent = 0 if is_chapter else (1 if is_heading else 1 + dashes)
        # TARIC exports encode a non-breaking space as "|" ("80|kg"); it is
        # never meaningful text, and "|" is display_text's separator downstream.
        desc = " ".join((r.get("G") or "").replace("|", " ").split())
        if desc.isupper() and lang == "en":
            # Chapter titles are shouted in the export; sentence-case them so
            # chunk_text reads as prose (embedding quality, prompt rendering).
            # English only — German would lose its noun capitalization, so
            # other languages keep the published casing.
            desc = desc.capitalize()
        is_leaf = ""
        if suffix == "80":
            seen80[digits] = seen80.get(digits, 0) + 1
            stats["coded"] += 1
            is_leaf = leaf.get(digits + suffix, "")
            if is_leaf == "":
                stats["unjoined"] += 1
            elif is_leaf == "1":
                stats["leaves"] += 1
        else:
            stats["conditions"] += 1
        rows_out.append({"GOODS_CODE": digits, "SUFFIX": suffix,
                         "INDENT": indent, "DESCRIPTION": desc,
                         "IS_LEAF": is_leaf,
                         "START_DATE": (r.get("B") or "").strip()})
        stats["rows"] += 1

    dupes = {d: n for d, n in seen80.items() if n > 1}
    if dupes:
        raise SystemExit(f"ERROR: {len(dupes)} duplicate active suffix-80 "
                         f"codes, first 10: {sorted(dupes)[:10]}")
    if stats["unjoined"]:
        lines = "\n  ".join(describe_leaf_conflict(c) for c in leaf_conflicts(nom, dec, as_of))
        raise SystemExit(f"ERROR: {stats['unjoined']} nomenclature lines have "
                         f"no entry in {declarable.name} in force on {as_of} — the "
                         f"official leaf flag would be incomplete. Each line, with "
                         f"both sheets' validity dates:\n  {lines}\n"
                         f"Do not re-open expired leaf rows to pass this join: check "
                         f"the code's declarability in the dated TARIC "
                         f"(https://ec.europa.eu/taxation_customs/dds2/taric/) and wait "
                         f"for a corrected export.")

    if check_lang and check_lang.exists():
        # Same end-date rule as the main loop, or the canary cries every month
        # a code carries a future end date (2026-10: 71 EN-only "differences").
        other = {m.group(1) for r in _read_rows(check_lang)[1:]
                 if (m := _CODE_RE.match(r.get("A", "")))
                 and m.group(2) == "80"
                 and not ((e := _parse_eu_date(r.get("C"))) and e < as_of)}
        ours = set(seen80)
        if other and ours != other:
            print(f"WARNING: EN vs {check_lang.name} code sets differ "
                  f"(EN-only: {len(ours - other)}, other-only: {len(other - ours)}) "
                  f"— free cross-language completeness canary; investigate.",
                  file=sys.stderr)

    out_csv.parent.mkdir(parents=True, exist_ok=True)
    with out_csv.open("w", newline="", encoding="utf-8") as fh:
        w = csv.DictWriter(fh, fieldnames=list(CANONICAL_FIELDS))
        w.writeheader()
        w.writerows(rows_out)
    print(f"[eu_taric] {out_csv}: {stats['rows']:,} rows "
          f"({stats['coded']:,} coded, {stats['conditions']:,} grouping, "
          f"{stats['leaves']:,} official leaves)")
    return stats


def resolve(spec: dict, args) -> AcquireResult:
    opts = (spec.get("acquire") or {})
    directory = Path(opts.get("manual_dir", "data/eu_tariff_source"))
    prefix = opts.get("manual_prefix", "eu_tariff")

    class _A:
        source = getattr(args, "source", None)
        revision = getattr(args, "revision", None)
        effective_date = getattr(args, "effective_date", None)

    if not _A.effective_date and not _A.source:
        candidates = sorted(
            (c for c in directory.glob(f"{prefix}_*_rev_*.csv")
             if re.fullmatch(rf"{re.escape(prefix)}_\d{{4}}_rev_\d+", c.stem)),
            key=lambda p: p.stat().st_mtime, reverse=True)
        if candidates:
            rev_id = candidates[0].stem.replace(f"{prefix}_", "")
            registry = spec.get("registry")
            if registry and Path(registry).is_file():
                for r in csv.DictReader(open(registry, encoding="utf-8")):
                    if r.get("revision") == rev_id:
                        _A.effective_date = r["effective_date"]
                        break

    spec_manual = dict(spec)
    spec_manual["acquire"] = {"options": {"dir": str(directory), "prefix": prefix}}
    res = _manual.resolve(spec_manual, _A)
    # Best-effort: a resumed run can still build duty rates when the download
    # cache from the original acquire is on disk.
    try:
        out_dir = Path("data/eu_tariff_source/.circabc_download")
        pointer = json.loads((out_dir / "latest.json").read_text(encoding="utf-8"))
        manifest = json.loads(Path(pointer["metadata_file"]).read_text(encoding="utf-8"))
        files = {f["logical_name"]: f["local_file"] for f in manifest.get("files", [])}
        mapping = {"duties_import": "eu_duties_xlsx",
                   "geo_composition": "eu_geo_xlsx",
                   "measure_exclusions": "eu_exclusions_xlsx",
                   "measure_conditions": "eu_conditions_xlsx",
                   "addcodes_descriptions": "eu_addcodes_xlsx"}
        for logical, key in mapping.items():
            path = files.get(logical)
            if path and Path(path).is_file():
                res.extras[key] = path
    except (OSError, KeyError, ValueError):
        pass
    return res


def fetch(spec: dict, args) -> AcquireResult:
    from .vendor import eu_taric_downloader as vendor

    opts = (spec.get("acquire") or {}).get("options") or {}
    dest_template = opts.get("dest", "data/eu_tariff_source/eu_tariff_{year}_rev_{number}.csv")
    out_dir = Path("data/eu_tariff_source/.circabc_download")

    print("[acquire:eu_taric] discovering + downloading the latest CIRCABC release")
    rc = vendor.main(["--output-dir", str(out_dir), "--skip-csv"])
    if rc != 0:
        raise SystemExit(f"ERROR: CIRCABC downloader exited {rc}")

    # latest.json is a POINTER ({release_month, metadata_file, ...}); the file
    # list lives in the metadata manifest it names. (The first version of this
    # adapter read a schema that did not exist and KeyError'd on line one.)
    pointer = json.loads((out_dir / "latest.json").read_text(encoding="utf-8"))
    release = pointer["release_month"]                    # e.g. 2026-08
    manifest = json.loads(Path(pointer["metadata_file"]).read_text(encoding="utf-8"))
    year, month = (int(x) for x in release.split("-"))
    effective = f"{release}-01"

    files = {f["logical_name"]: Path(f["local_file"])
             for f in manifest.get("files", [])}
    nom = files.get("nomenclature_en")
    dec = files.get("declarable_codes")
    if not nom:
        raise SystemExit("ERROR: release metadata lacks nomenclature_en")
    if not dec:
        raise SystemExit(
            "ERROR: release metadata lacks declarable_codes — the official "
            "IS_LEAF flag is required, not optional.")
    for req, label in (("duties_import", "Duties Import 01-99.xlsx"),
                       ("geo_composition", "Geographical areas composition.xlsx"),
                       ("measure_exclusions", "Measure exclusions.xlsx")):
        if not files.get(req):
            raise SystemExit(
                f"ERROR: release lacks {label} — required for a correct "
                f"per-origin duty answer (exclusions change which origins a "
                f"measure applies to).")

    dest = Path(dest_template.format(year=year, number=month))
    d = _dt.date.fromisoformat(effective)
    # A release older than the one already published must never replace it
    # (2026-12: the export had lost every line that started after August).
    previous = previous_canonical_csv(dest_template, year, month)
    reg = release_regression(_read_rows(nom), previous) if previous else None
    if reg:
        raise SystemExit(f"ERROR: release {release} is older than the published "
                         f"release: {describe_regression(reg)}. Holding at the "
                         f"published revision until CIRCABC republishes {release}.")
    convert(nom, dec, dest, check_lang=files.get("nomenclature_fr"), as_of=d)
    # Language-variant canonical CSVs (same structure, native descriptions):
    # they feed the per-language corpus + Explorer datasets. Missing language
    # workbooks fail loudly — a jurisdiction that declares languages must
    # ship them.
    for _lang in (spec.get("languages") or []):
        lang_nom = files.get(f"nomenclature_{_lang}")
        if not lang_nom:
            raise SystemExit(f"ERROR: release lacks Nomenclature "
                             f"{_lang.upper()} but spec declares language "
                             f"{_lang!r}")
        convert(lang_nom, dec, Path(f"{dest.with_suffix('')}.{_lang}.csv"),
                lang=_lang, as_of=d)
    extras = {
        "eu_duties_xlsx": str(files["duties_import"]),
        "eu_geo_xlsx": str(files["geo_composition"]),
        "eu_exclusions_xlsx": str(files["measure_exclusions"]),
    }
    if files.get("measure_conditions"):
        extras["eu_conditions_xlsx"] = str(files["measure_conditions"])
    else:
        print("[acquire:eu_taric] WARNING: Measure conditions absent — "
              "conditional duties will show raw 'Cond:' strings", file=sys.stderr)
    if files.get("addcodes_descriptions"):
        extras["eu_addcodes_xlsx"] = str(files["addcodes_descriptions"])
    else:
        print("[acquire:eu_taric] WARNING: Additional codes descriptions "
              "absent — AD/CVD rows will show bare add codes", file=sys.stderr)

    return AcquireResult(
        rev_id=f"{year}_rev_{month}", year=year, rev_num=month,
        effective_date=effective,
        effective_date_label=f"{d.strftime('%B')} {d.year} TARIC snapshot",
        source_csv=str(dest),
        source_url=pointer.get("release_folder_url", ""),
        source_sha256=_sha256(dest),
        acquired_at=_dt.datetime.now(_dt.timezone.utc).isoformat(),
        extras=extras,
    )


def _cli(argv=None) -> int:
    import argparse
    p = argparse.ArgumentParser(description="EU TARIC canonical-CSV converter")
    sub = p.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("convert")
    c.add_argument("--nomenclature", required=True, type=Path)
    c.add_argument("--declarable", required=True, type=Path)
    c.add_argument("--check-lang", type=Path)
    c.add_argument("--out", required=True, type=Path)
    args = p.parse_args(argv)
    convert(args.nomenclature, args.declarable, args.out, args.check_lang)
    return 0


if __name__ == "__main__":
    sys.exit(_cli())


def check_latest(spec: dict, args):
    """Cheap upstream check for the nightly gate: BFS the CIRCABC folder
    metadata (no workbook downloads) and report the newest COMPLETE release,
    or in_progress when a newer month folder exists but is still missing
    required workbooks (EU uploads a release over several days — that window
    must be a clean skip, not a red build).

    Calls the vendor's discovery functions directly: main(--check-only)
    raises TaricError on newer-but-incomplete before honoring the flag."""
    from check_upstream import UpstreamCheck
    from .vendor import eu_taric_downloader as vendor

    session = vendor.make_session()
    candidates, incomplete = vendor.discover_release_candidates(
        session, vendor.DEFAULT_ROOT_ID,
        timeout=90, max_depth=4, max_folders=1000, year=None)
    candidate = vendor.select_release(candidates, None)
    release = candidate.release_month              # e.g. "2026-08"
    if not release:
        raise SystemExit("ERROR: EU check: selected release has no "
                         "release_month — CIRCABC layout changed?")
    newer_incomplete = [(rm, miss) for rm, miss in incomplete if rm > release]
    if newer_incomplete:
        rm, miss = max(newer_incomplete)
        return UpstreamCheck(
            status="in_progress", rev_id=None,
            detail=f"release {rm} is uploading (missing: {', '.join(miss)}); "
                   f"newest complete release is {release}")
    year, month = (int(x) for x in release.split("-"))
    return UpstreamCheck(
        status="available",
        rev_id=f"{year}_rev_{month}", year=year, rev_num=month,
        effective_date=f"{release}-01",
        detail=f"CIRCABC release {release}",
        # the two workbooks vet_release() reads, so it needs no second BFS
        extras={"eu_release": release,
                "eu_nodes": {k: v for k, v in (getattr(candidate, "files", None) or {}).items()
                             if k in ("nomenclature_en", "declarable_codes")}})


def vet_release(spec: dict, args, check, registered) -> str | None:
    """Gate hook, run only when upstream is newer than the published revision:
    can this release be built at all? Downloads just Nomenclature EN and
    Declarable codes (about 2 MB, always fresh, so a republished file is seen)
    and returns a one-line reason to HOLD, or None to proceed.

    Holds (nothing is built, the published revision keeps serving) when
      * the release is older than the published one (release_regression), or
      * an open nomenclature line has no Declarable codes row in force
        (leaf_conflicts) -- the join convert() refuses.
    Every line involved is printed with both sheets' dates for the log."""
    from .vendor import eu_taric_downloader as vendor

    extras = (check.extras or {})
    nodes = extras.get("eu_nodes") or {}
    release = extras.get("eu_release") or ""
    if not {"nomenclature_en", "declarable_codes"} <= set(nodes):
        return None                          # fetch() fails loudly on a missing workbook
    session = vendor.make_session()
    work = Path("data/eu_tariff_source/.circabc_download/vet") / release
    paths = {}
    for key, node in nodes.items():
        dest = work / f"{key}{Path(str(node.get('name') or '')).suffix or '.xlsx'}"
        vendor.download_file(session, node, dest, timeout=180, force=True)
        paths[key] = dest
    nom_rows = _read_rows(paths["nomenclature_en"])
    dec_rows = _read_rows(paths["declarable_codes"])
    as_of = _dt.date.fromisoformat(check.effective_date)
    dest_template = ((spec.get("acquire") or {}).get("options") or {}).get(
        "dest", "data/eu_tariff_source/eu_tariff_{year}_rev_{number}.csv")
    previous = (Path(dest_template.format(year=registered[0], number=registered[1]))
                if registered else None)
    reg = release_regression(nom_rows, previous)
    conflicts = leaf_conflicts(nom_rows, dec_rows, as_of)
    if not reg and not conflicts:
        return None
    reasons = []
    if reg:
        reasons.append(f"older than the published release ({len(reg['lost'])} lines lost)")
        print(f"[vet:{spec['code']}] release {release}: {describe_regression(reg)}")
        for code, start in reg["lost"]:
            print(f"  lost: {code} (published from {start})")
    if conflicts:
        reasons.append(f"{len(conflicts)} nomenclature lines with no Declarable codes row in force "
                       f"({', '.join(c['code'] for c in conflicts[:5])})")
        print(f"[vet:{spec['code']}] release {release}: open nomenclature lines with no "
              f"Declarable codes row in force on {as_of}:")
        for c in conflicts:
            print(f"  {describe_leaf_conflict(c)}")
    return (f"CIRCABC release {release} is held: " + "; ".join(reasons)
            + f". {registered[0]}_rev_{registered[1]} stays published; the release is "
              f"rebuilt automatically once CIRCABC republishes corrected files.")
