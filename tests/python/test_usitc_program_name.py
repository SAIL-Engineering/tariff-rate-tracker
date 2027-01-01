"""USITC answers a program that gives its tool's own name, and refuses any other.

On 2027-01-01 the same addresses, asked seconds apart from one computer, answered 200 to Python's standard User-Agent
and 403 to "tariff-rate-tracker hts-automation (python)" and to an invented name. The nightly had sent the first of
those two since August, and USITC had refused it since 2026-12-14. No network: every answer is mocked."""
from __future__ import annotations

import io
import json
import sys
import urllib.request
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "hts_automation"))

import build_hts_notes as notes                          # noqa: E402
import usitc_native as u                                 # noqa: E402

LISTED = json.dumps([{"name": "2027HTSBasic", "releaseStartDate": "12/31/2026", "target": "01/01/2027", "status": "current"}]).encode()


@pytest.fixture
def asked(monkeypatch):
    """Every request made, as (address, the headers the caller set)."""
    made = []

    def urlopen(request, timeout=None):
        named = isinstance(request, urllib.request.Request)
        url = request.full_url if named else request
        made.append((url, dict(request.header_items()) if named else {}))
        return io.BytesIO(LISTED if url == u.API_URL else b"%PDF-1.7" if "/reststop/file" in url else b"[" + b" " * 1_100_000)
    monkeypatch.setattr(urllib.request, "urlopen", urlopen)
    return made


def test_no_request_to_usitc_carries_a_name_of_our_own(asked, tmp_path):
    assert u.fetch_usitc_releases()[0]["revision"] == "2027_basic"
    assert u.release_is_current("2027_basic")
    assert u.download_hts_file(u.convention_download_url("2027_basic"), tmp_path / "hts.json", "json")
    notes.download_pdf(notes.source_url("2027HTSBasic", "Chapter 1"), tmp_path / "1.pdf")
    assert len(asked) == 4 and all("usitc.gov" in url for url, _ in asked)
    assert [headers for _, headers in asked] == [{}] * 4
