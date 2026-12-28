"""An edition placed by hand while USITC refuses (docs/hts-revision-rollout.md, section 13)."""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "hts_automation"))

import build_hts_notes as notes                          # noqa: E402
import usitc_native as u                                 # noqa: E402
from acquire import usitc                                # noqa: E402

BIG = b" " * 1_100_000


@pytest.fixture
def repo(tmp_path, monkeypatch):
    monkeypatch.setattr(u, "REPO_ROOT", tmp_path)
    monkeypatch.setattr(u, "CSV_PATH", tmp_path / "revision_dates.csv")
    monkeypatch.setattr(u, "FILE_URLS_PATH", tmp_path / "none.csv")
    monkeypatch.chdir(tmp_path)
    (tmp_path / "revision_dates.csv").write_text(
        "revision,effective_date,needs_review\n2026_rev_24,2026-12-07,FALSE\n2027_basic,2027-01-01,FALSE\n")

    def no_network(*a, **k):
        raise AssertionError("USITC must not be asked for a file that is already there")
    monkeypatch.setattr(u.urllib.request, "urlopen", no_network)
    for fmt, body in (("json", b'[{"htsno": "0101"}]'), ("csv", b"HTS Number,Indent,Description\n0101,0,Horses\n")):
        path = u.build_local_path("2027_basic", fmt)
        path.parent.mkdir(parents=True)
        path.write_bytes(body + BIG)
    return tmp_path


def _fetch():
    return usitc.fetch({}, argparse.Namespace(skip_scrape=True, revision="2027_basic"))


def test_the_placed_files_are_used_and_usitc_is_not_asked(repo):
    res = _fetch()
    assert (res.rev_id, res.rev_num, res.effective_date) == ("2027_basic", "basic", "2027-01-01")
    assert (res.source_json, res.source_csv) == ("data/hts_archives/hts_2027_basic.json", "data/hts_archives_csv/hts_2027_basic.csv")


@pytest.mark.parametrize("fmt,body,why", [
    ("json", b"<html>Access denied</html>" + BIG, "not a JSON export"),
    ("json", b"[]", "too small"),
    ("csv", b"<html>Access denied</html>" + BIG, "not a CSV export"),
])
def test_a_page_saved_in_place_of_an_export_stops_the_rollout_and_stays_on_disk(repo, fmt, body, why):
    path = u.build_local_path("2027_basic", fmt)
    path.write_bytes(body)
    with pytest.raises(SystemExit) as exc:
        _fetch()
    assert path.name in str(exc.value.code) and why in str(exc.value.code)
    assert path.is_file(), "a file a person placed is theirs to replace"


def test_the_notes_builder_lists_every_file_with_its_address(repo, capsys):
    out = repo / "data" / "hts_notes" / "2027_basic"
    out.mkdir(parents=True)
    (out / "chapter_01.pdf").write_bytes(b"%PDF-1.7 ...")
    (out / "chapter_02.pdf").write_bytes(b"<html>")
    assert notes.main(["--revision", "2027_basic", "--out-dir", str(out), "--list-sources"]) == 0
    lines = capsys.readouterr().out.strip().splitlines()
    files = [line for line in lines if "https://" in line]
    assert len(files) == 99                              # the GRIs, chapters 1-98 without 77, and Chapter 99
    assert not any("chapter_77" in line for line in files)
    assert sum(line.startswith("placed ") for line in files) == 1
    assert next(l for l in files if "chapter_02.pdf" in l).startswith("not a PDF ")
    assert any(line.startswith("missing ") and "gri.pdf" in line and "release=2027HTSBasic&filename=General+Rules+of+Interpretation" in line
               for line in files)
    assert any("chapter99_2027_basic.pdf" in line and line.endswith("filename=Chapter+99") for line in files)
    assert "98 of 99 still to place" in lines[-1]
