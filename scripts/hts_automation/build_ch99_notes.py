#!/usr/bin/env python3
"""Build us_<year>_rev_<n>.ch99_notes.json: the Chapter 99 U.S. notes of one HTSUS revision, as SAIL GTX reads them.

This tracker produces the file and owns its format. The contract is schemas/ch99_notes.v1.schema.json (schema_version
1), which SAIL GTX's reader (server/src/services/postEntryAudit/evaluate/adapters/htsFiles.ts, parseChapter99Notes)
reads. A change to the format is a new schema version: here first, then in SAIL's reader.

The post-entry audit reads the chapter 99 U.S. notes of the HTS revision in force on an entry's date from this file.
The notes step's Chapter 99 part (ch99_notes_step.py) builds it for every new US revision with build() and render(),
and the ship step commits it to SAIL GTX's server/data/hts beside the revision's other files, so a new revision needs
no step in SAIL. Standard library only (the parquet input needs pyarrow).

Input on the command line (for a backfill; the notes step calls build() directly), either:
  --inventory FILE        the JSON `src/chapter99_inventory.py` writes (notes + sources), or
  --normalized-dir DIR    a normalized revision directory: chapter99_notes.parquet + chapter99_inventory_sources.json

Each outer note is split into its lettered paragraphs, (a), (b), ... in order, each starting a line no deeper than a few
spaces past the note's first "(a)" (the PDF's page margins shift it; a nested (i) sits far deeper); the text before (a),
past the note's number, is the note's own record. Fails loudly (exit 1, nothing written) on a
revision mismatch, no notes, an empty record, or a source without its hash.

  python3 -I scripts/hts_automation/build_ch99_notes.py --inventory build/ch99_inventory.json --revision 2026_rev_24 \
      --out us_2026_rev_24.ch99_notes.json
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sys
from pathlib import Path

REVISION = re.compile(r"^(\d{4})_(?:rev_(\d+)|basic)$")  # 2026_rev_24, or a Basic edition: 2027_basic
# The format version every file carries, and its JSON schema beside this script.
SCHEMA_VERSION = 1
SCHEMA = Path(__file__).resolve().parent / "schemas" / f"ch99_notes.v{SCHEMA_VERSION}.schema.json"
MARK = re.compile(r"^( *)\(([a-z])\)(?:\s|$)")


def paragraphs(text: str) -> list[tuple[str | None, str]]:
    """[(None, lead), ("(a)", text), ...]: the outer lettered paragraphs, in sequence, at about the first (a)'s indentation."""
    # "33. (a) Except ...": the first paragraph shares the note number's line; read it at its own column.
    lines = [re.sub(r"^(\s*\d+\.\s+)(?=\(a\)\s)", lambda m: " " * len(m[1]), line, count=1) for line in text.split("\n")]
    marks: list[tuple[int, str]] = []
    indent: int | None = None
    expect = "a"
    for i, line in enumerate(lines):
        m = MARK.match(line)
        if not m or m[2] != expect:
            continue
        if indent is None:
            indent = len(m[1])
        elif len(m[1]) > indent + 3:
            continue
        marks.append((i, f"({m[2]})"))
        expect = chr(ord(expect) + 1)
    if not marks:
        return [(None, text)]
    out: list[tuple[str | None, str]] = []
    lead = "\n".join(lines[: marks[0][0]])
    if not re.fullmatch(r"\d+\.?", squash(lead)) and lead.strip():
        out.append((None, lead))
    for k, (start, label) in enumerate(marks):
        end = marks[k + 1][0] if k + 1 < len(marks) else len(lines)
        out.append((label, "\n".join(lines[start:end])))
    return out


def squash(text: str) -> str:
    return re.sub(r"\s+", " ", text).strip()


def from_inventory(path: Path, revision: str) -> tuple[list[dict], dict]:
    data = json.loads(path.read_text(encoding="utf-8"))
    if data.get("revision") not in (None, revision):
        raise ValueError(f"the inventory is of revision {data.get('revision')}, not {revision}")
    notes = [{"subchapter": n["subchapter"], "number": str(n["number"]), "text": n["text"]} for n in data.get("notes", [])]
    pdf = next((s for s in data.get("sources", []) if "pdf" in str(s.get("id", "")).lower() or "Chapter%2099" in str(s.get("url", ""))), None)
    return notes, pdf or {}


def from_normalized(directory: Path, revision: str) -> tuple[list[dict], dict]:
    import pyarrow.parquet as pq  # only this input needs it

    table = pq.read_table(directory / "chapter99_notes.parquet").to_pylist()
    rows = [r for r in table if r.get("revision") == revision]
    if len(rows) != len(table):
        raise ValueError(f"chapter99_notes.parquet holds revisions other than {revision}")
    notes = [{"subchapter": r["subchapter"], "number": str(r["note_number"]), "text": r["source_text"]} for r in rows]
    sources = json.loads((directory / "chapter99_inventory_sources.json").read_text(encoding="utf-8")).get("sources", [])
    pdf = next((s for s in sources if "pdf" in str(s.get("id", "")).lower()), None)
    return notes, pdf or {}


def build(notes: list[dict], pdf: dict, revision: str, release: str, source_url: str | None) -> dict:
    if not notes:
        raise ValueError("no chapter 99 notes in the input")
    url = source_url or pdf.get("url")
    sha = pdf.get("sha256")
    if not url or not sha or not re.fullmatch(r"[0-9a-f]{64}", str(sha)):
        raise ValueError("the chapter 99 source has no URL or SHA-256")
    records = []
    for note in notes:
        for label, body in paragraphs(note["text"]):
            text = squash(body)
            if not text:
                raise ValueError(f"empty text in subchapter {note['subchapter']}, note {note['number']}{label or ''}")
            records.append({
                "subchapter": note["subchapter"], "note_number": note["number"], "paragraph": label,
                "cite_id": f"USN-99-{note['subchapter']}-{note['number']}{label or ''}", "chunk_text": text, "page": None,
            })
    ids = [r["cite_id"] for r in records]
    if len(set(ids)) != len(ids):
        raise ValueError("two records share a citation")
    return {"schema_version": SCHEMA_VERSION, "jurisdiction": "US", "revision": revision, "release": release,
            "source_url": url, "source_sha256": sha, "records": records}


def render(doc: dict) -> str:
    """One record per line, so a revision's change reads as a diff of the notes that changed."""
    head = {k: v for k, v in doc.items() if k != "records"}
    body = ",\n".join("  " + json.dumps(r, ensure_ascii=False, separators=(", ", ": ")) for r in doc["records"])
    text = json.dumps(head, ensure_ascii=False, indent=1)[:-2] + ',\n "records": [\n' + body + "\n ]\n}\n"
    json.loads(text)
    return text


def write_atomic(path: Path, text: str) -> None:
    """Write the whole text or nothing: a failed write leaves no partial file behind."""
    path.parent.mkdir(parents=True, exist_ok=True)
    part = path.with_name(path.name + ".part")
    try:
        part.write_text(text, encoding="utf-8")
        os.replace(part, path)
    finally:
        part.unlink(missing_ok=True)


def write(doc: dict, out: Path) -> None:
    write_atomic(out, render(doc))


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    src = p.add_mutually_exclusive_group(required=True)
    src.add_argument("--inventory", type=Path)
    src.add_argument("--normalized-dir", type=Path)
    p.add_argument("--revision", required=True, help="2026_rev_24, or 2027_basic")
    p.add_argument("--release", help="2026HTSRev24 or 2027HTSBasic (default: from the revision)")
    p.add_argument("--source-url", help="default: the source the input records")
    p.add_argument("--out", type=Path, required=True)
    a = p.parse_args()
    m = REVISION.match(a.revision)
    if not m:
        print(f"error: revision {a.revision!r} is not <year>_rev_<n> or <year>_basic", file=sys.stderr)
        return 1
    try:
        notes, pdf = from_inventory(a.inventory, a.revision) if a.inventory else from_normalized(a.normalized_dir, a.revision)
        release = a.release or (f"{m[1]}HTSRev{m[2]}" if m[2] else f"{m[1]}HTSBasic")
        doc = build(notes, pdf, a.revision, release, a.source_url)
    except (ValueError, KeyError, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    write(doc, a.out)
    print(f"{a.out}: {len(doc['records'])} records from {len(notes)} notes of {a.revision}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
