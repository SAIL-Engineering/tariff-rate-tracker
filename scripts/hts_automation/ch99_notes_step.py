#!/usr/bin/env python3
"""The notes step's Chapter 99 part (US): the revision's Chapter 99 U.S. notes as SAIL GTX reads them.

Downloads the release's Chapter 99 PDF from USITC reststop into data/us_notes/chapter99_<revision>.pdf (the path
src/chapter99_inventory.R reads; a copy already there is reused), checks its header names the revision, splits it into
outer notes with src/chapter99_inventory.py's note_index (the census's parse), and builds the file with
build_ch99_notes.py (format: schemas/ch99_notes.v1.schema.json). Only once every check has passed, it writes:

  <out>                              us_<revision>.ch99_notes.json; the ship step commits it to SAIL GTX's server/data/hts
  <out without .json>.manifest.json  its note list; the workflow commits it to this repo, so the next revision's drift
                                     gate has a previous revision even on a fresh CI checkout

Fails (exit 2, nothing written, a PDF it downloaded removed again) on a download, header or parse failure, or when
more than --max-removed-pct of the notes of the immediately previous revision are gone: the newest manifest under
--notes-root of an older revision, ordered by year and revision number. Notes of a subchapter with no headings left in
the revision's own export (--edition-json) were deleted by USITC with it, and are not counted. refresh.py runs this as its own process and
isolates its failure: the alarm is raised and the rest of the rollout ships everything else.

Never published to Pinecone: the classification search reads the notes step's own corpus, which stops at chapter 98.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(ROOT / "src"))

import build_ch99_notes  # noqa: E402
from build_hts_notes import download_pdf, release_for_revision, source_url  # noqa: E402
from chapter99_inventory import note_index  # noqa: E402
from section301_sources import sha, verify_revision_header  # noqa: E402

JURISDICTION = "us"
PDF_DIR = ROOT / "data" / "us_notes"
# A US revision id: 2026_rev_24, or a year's Basic edition, 2027_basic (revision 0 of its year, as SAIL GTX's
# hts_revisions numbers it).
REVISION = re.compile(r"^(\d{4})_(?:rev_(\d+)|basic)$")
MANIFEST_NAME = re.compile(r"^[a-z]{2}_(\d{4}_(?:rev_\d+|basic))\.ch99_notes\.manifest\.json$")


class StepError(Exception):
    """A check that failed, reported in one line."""


def revision_key(revision: str) -> tuple[int, int] | None:
    """(year, revision number): 2026_rev_9 -> (2026, 9), before (2026, 10) and (2026, 24); a Basic edition is
    revision 0 of its year, 2027_basic -> (2027, 0), after (2026, 24) and before (2027, 1)."""
    m = REVISION.match(revision)
    return (int(m[1]), int(m[2] or 0)) if m else None


def manifest_path(out: Path) -> Path:
    return out.with_name(out.name.removesuffix(".json") + ".manifest.json")


def previous_manifest(notes_root: Path, revision: str) -> Path | None:
    """The manifest of the newest revision older than `revision` under notes_root/*/, by (year, revision number).

    Never by file name: as text, rev_9 sorts after rev_24, and a later revision is never the previous one."""
    current = revision_key(revision)
    if current is None or not notes_root.is_dir():
        return None
    older = []
    for path in notes_root.glob(f"*/{JURISDICTION}_*.ch99_notes.manifest.json"):
        m = MANIFEST_NAME.match(path.name)
        key = revision_key(m[1]) if m else None
        if key is not None and key < current:
            older.append((key, path))
    return max(older)[1] if older else None


def note_key(note: dict) -> str:
    return f"{note['subchapter']}-{note['number']}"


def pdf_text(pdf: Path) -> str:
    """The PDF as `pdftotext -layout` reads it, the way build_hts_notes.py reads every other chapter."""
    proc = subprocess.run(["pdftotext", "-layout", str(pdf), "-"], capture_output=True, text=True)
    if proc.returncode != 0:
        raise StepError(f"pdftotext failed on {pdf.name}: {(proc.stderr or proc.stdout).strip()[:200]}")
    return proc.stdout


def chapter99_notes(text: str, revision: str) -> list[dict]:
    """The PDF's outer notes, after checking its header names the revision."""
    if not text.strip():
        raise StepError("pdftotext read no text from the Chapter 99 PDF")
    try:
        verify_revision_header(text, revision)
    except ValueError as error:
        raise StepError(str(error)) from error
    notes, _ = note_index(text)
    if not notes:
        raise StepError("no chapter 99 U.S. notes parsed")
    return [{"subchapter": n["subchapter"], "number": str(n["number"]), "text": n["text"]} for n in notes]


def subchapter_heading(key: str) -> str:
    """The heading a note's subchapter holds: XV-3 -> 9915."""
    values = [{"I": 1, "V": 5, "X": 10, "L": 50}[c] for c in key.partition("-")[0]]
    return f"99{sum(-v if v < max(values[i:]) else v for i, v in enumerate(values)):02d}"


def chapter99_headings(export: Path) -> set[str]:
    """The four-digit headings of Chapter 99 in a revision's JSON export."""
    rows = json.loads(export.read_text(encoding="utf-8"))
    return {number[:4] for row in rows if (number := str(row.get("htsno") or "")).startswith("99")}


def lost_notes(previous: Path, notes: list[dict], max_removed_pct: float, headings: set[str] = frozenset()) -> str | None:
    """Why the parse is refused, when it lost too many of the previous revision's notes; None when it did not."""
    before = set(json.loads(previous.read_text(encoding="utf-8"))["notes"])
    lost = before - {note_key(n) for n in notes}
    deleted = {key for key in lost if headings and subchapter_heading(key) not in headings}
    if deleted:
        print(f"deleted by USITC with their subchapters: {', '.join(sorted(deleted))}", flush=True)
    lost -= deleted
    if before and 100.0 * len(lost) / len(before) > max_removed_pct:
        return f"{len(lost)} of the {len(before)} chapter 99 notes of {previous.name} are gone: {sorted(lost)[:10]}"
    return None


def build_outputs(revision: str, pdf: Path, notes_root: Path | None, max_removed_pct: float,
                  edition_json: Path | None = None) -> tuple[str, dict]:
    """The notes file's text and its manifest; raises StepError (or an I/O error) on any failure."""
    release = release_for_revision(revision)
    url = source_url(release, "Chapter 99")
    notes = chapter99_notes(pdf_text(pdf), revision)
    previous = previous_manifest(notes_root, revision) if notes_root else None
    if previous:
        problem = lost_notes(previous, notes, max_removed_pct, chapter99_headings(edition_json) if edition_json else set())
        if problem:
            raise StepError(problem)
        print(f"drift gate passed against {previous.name}", flush=True)
    doc = build_ch99_notes.build(notes, {"url": url, "sha256": sha(pdf.read_bytes())}, revision, release, None)
    text = build_ch99_notes.render(doc)
    manifest = {"revision": revision, "source_sha256": doc["source_sha256"],
                "ch99_notes_sha256": hashlib.sha256(text.encode("utf-8")).hexdigest(),
                "records": len(doc["records"]), "notes": [note_key(n) for n in notes]}
    return text, manifest


def write_outputs(out: Path, text: str, manifest: dict) -> None:
    """The notes file, then its manifest, each whole or not at all; when either fails, neither is left."""
    written: list[Path] = []
    try:
        for path, body in ((out, text), (manifest_path(out), json.dumps(manifest, indent=1) + "\n")):
            build_ch99_notes.write_atomic(path, body)
            written.append(path)
    except BaseException:
        for path in written:
            path.unlink(missing_ok=True)
        raise


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--revision", required=True, help="2026_rev_24, or 2027_basic")
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--notes-root", type=Path,
                   help="the directory of per-revision notes directories (data/hts_notes), for the drift gate")
    p.add_argument("--edition-json", type=Path,
                   help="the revision's JSON export, to tell notes USITC deleted from notes the parse lost")
    p.add_argument("--max-removed-pct", type=float, default=10.0)
    a = p.parse_args(argv)
    if revision_key(a.revision) is None:
        print(f"ERROR: revision {a.revision!r} is not <year>_rev_<n> or <year>_basic", file=sys.stderr)
        return 2
    pdf = PDF_DIR / f"chapter99_{a.revision}.pdf"
    downloaded = False
    try:
        if not pdf.is_file():
            download_pdf(source_url(release_for_revision(a.revision), "Chapter 99"), pdf)
            downloaded = True
        text, manifest = build_outputs(a.revision, pdf, a.notes_root, a.max_removed_pct, a.edition_json)
        write_outputs(a.out, text, manifest)
    except (StepError, ValueError, KeyError, OSError, RuntimeError) as error:
        if downloaded:
            pdf.unlink(missing_ok=True)
        detail = str(error) if isinstance(error, StepError) else f"{type(error).__name__}: {error}"
        print(f"ERROR: chapter 99 notes of {a.revision}: {detail}", file=sys.stderr)
        return 2
    print(f"{a.out}: {manifest['records']} records from {len(manifest['notes'])} notes of {a.revision}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
