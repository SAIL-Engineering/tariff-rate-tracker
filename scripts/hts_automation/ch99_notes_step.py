#!/usr/bin/env python3
"""The notes step's chapter 99 part (US): the revision's Chapter 99 U.S. notes as SAIL GTX reads them.

Downloads the release's Chapter 99 PDF from USITC reststop into data/us_notes/chapter99_<revision>.pdf (the path
src/chapter99_inventory.R reads), checks its header names the revision, splits it into outer notes with
src/chapter99_inventory.py's own note_index (the census's parse), and writes `<notes_dir>/<jur>_<revision>.ch99_notes.json`
with build_ch99_notes.py. The ship step commits it to server/data/hts/ beside the revision's other files, so SAIL's
post-entry audit reads U.S. note 52 (and every other chapter 99 note) of each revision with no step in SAIL.
Fails (exit 2) on a download, header or parse failure, or a note count that falls by more than --max-removed-pct
against the previous revision's file; nothing is written then.
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(ROOT / "src"))

from build_hts_notes import download_pdf, release_for_revision, source_url  # noqa: E402
from chapter99_inventory import note_index  # noqa: E402
from section301_sources import sha, verify_revision_header  # noqa: E402


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--revision", required=True)
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--previous", type=Path, help="the previous revision's ch99_notes.json, for the drift gate")
    p.add_argument("--max-removed-pct", type=float, default=10.0)
    a = p.parse_args()
    release = release_for_revision(a.revision)
    url = source_url(release, "Chapter 99")
    pdf = ROOT / "data" / "us_notes" / f"chapter99_{a.revision}.pdf"
    if not pdf.is_file():
        download_pdf(url, pdf)
    text = subprocess.check_output(["pdftotext", "-layout", str(pdf), "-"], text=True)
    verify_revision_header(text, a.revision)
    notes, _ = note_index(text)
    if not notes:
        print(f"ERROR: no chapter 99 U.S. notes parsed from {pdf}", file=sys.stderr)
        return 2
    if a.previous and a.previous.is_file():
        before = {(r["subchapter"], r["note_number"]) for r in json.loads(a.previous.read_text(encoding="utf-8"))["records"]}
        now = {(n["subchapter"], str(n["number"])) for n in notes}
        lost = before - now
        if before and 100.0 * len(lost) / len(before) > a.max_removed_pct:
            print(f"ERROR: {len(lost)} of {len(before)} chapter 99 notes of the previous revision are gone: {sorted(lost)[:10]}", file=sys.stderr)
            return 2
    inventory = a.out.with_name(a.out.name.replace(".ch99_notes.json", ".ch99_inventory_notes.json"))
    inventory.parent.mkdir(parents=True, exist_ok=True)
    inventory.write_text(json.dumps({"revision": a.revision, "notes": notes, "sources": [
        {"id": f"USITC-{a.revision}-inventory-pdf", "sha256": sha(pdf.read_bytes()), "url": url}]}), encoding="utf-8")
    status = subprocess.run([sys.executable, str(HERE / "build_ch99_notes.py"), "--inventory", str(inventory),
                             "--revision", a.revision, "--release", release, "--out", str(a.out)]).returncode
    return 0 if status == 0 else 2


if __name__ == "__main__":
    sys.exit(main())
