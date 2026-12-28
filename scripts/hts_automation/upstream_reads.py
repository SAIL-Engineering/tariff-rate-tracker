#!/usr/bin/env python3
"""upstream_reads.py — the day each country's source was last read.

The nightly commits only when it publishes, so nothing remembered that a source had not been read for weeks. Two
records, the newer one counts:

  config/upstream_last_read.json   committed. A read made outside GitHub (`refresh.py -j TW --if-new` from a computer
                                   the source answers) is written here, to be committed with whatever it changed.
  .upstream-reads/<CODE>.json      the nightly's own, kept between runs by the workflow's cache and never committed.
"""
from __future__ import annotations

import datetime as _dt
import json
import os
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
BASELINE = REPO_ROOT / "config" / "upstream_last_read.json"
NIGHTLY_DIR = REPO_ROOT / ".upstream-reads"


def _dates(path: Path) -> dict[str, str]:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def last_read(code: str) -> _dt.date | None:
    """The newest recorded read, or None when there is none on record."""
    found = []
    for path in (BASELINE, NIGHTLY_DIR / f"{code}.json"):
        try:
            found.append(_dt.date.fromisoformat(str(_dates(path).get(code))))
        except ValueError:
            continue
    return max(found, default=None)


def record_read(code: str, day: _dt.date) -> None:
    nightly = os.environ.get("GITHUB_ACTIONS") == "true"
    path = NIGHTLY_DIR / f"{code}.json" if nightly else BASELINE
    dates = {**_dates(path), code: day.isoformat()}
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(dates, indent=2, sort_keys=True) + "\n", encoding="utf-8")
