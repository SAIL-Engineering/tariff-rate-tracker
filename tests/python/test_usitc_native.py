"""usitc_native: pure-logic tests (network mocked); parity semantics that were
also verified live against the R originals (byte-identical outputs)."""
from __future__ import annotations

import datetime as dt
import io
import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parents[2] / "scripts" / "hts_automation"
sys.path.insert(0, str(HERE))

import usitc_native as u                                  # noqa: E402


# ─── id parsing / naming ─────────────────────────────────────────────

@pytest.mark.parametrize("rev,expected", [
    ("2026_rev_3", (2026, "rev_3")),
    ("2026_basic", (2026, "basic")),
    ("rev_32", (2025, "rev_32")),
    ("basic", (2025, "basic")),
])
def test_parse_revision_id(rev, expected):
    assert u.parse_revision_id(rev) == expected


@pytest.mark.parametrize("name,expected", [
    ("2026HTSRev4", "2026_rev_4"),
    ("2025HTSBasic", "2025_basic"),
    ("2026HTSRev17", "2026_rev_17"),
    ("garbage", None),
    ("2026HTSRevX", None),
])
def test_api_name_to_revision(name, expected):
    assert u.api_name_to_revision(name) == expected


@pytest.mark.parametrize("rev,fmt,url", [
    ("2026_rev_17", "json", f"{u.BASE_URL}/hts_2026_revision_17_json.json"),
    ("2026_rev_17", "csv", f"{u.BASE_URL}/hts_2026_revision_17_csv.csv"),
    ("2026_basic", "json", f"{u.BASE_URL}/hts_2026_basic_edition_json.json"),
    ("2022_basic", "json", f"{u.BASE_URL}/hts_2022_basic_json.json"),   # pre-2023: no _edition
    ("rev_3", "csv", f"{u.BASE_URL}/hts_2025_revision_3_csv.csv"),
])
def test_build_download_url(rev, fmt, url):
    assert u.build_download_url(rev, fmt, overrides={}) == url
    assert u.convention_download_url(rev, fmt) == url


def test_build_download_url_prefers_archive_override(tmp_path):
    p = tmp_path / "hts_archive_file_urls.csv"
    p.write_text(
        "revision,format,url,note\n"
        "2021_rev_1,csv,https://www.usitc.gov/sites/default/files/tata/hts/"
        "hts_2021_revision_basic_1_csv.csv,NA\n")
    overrides = u.load_file_url_overrides(p)
    assert u.build_download_url("2021_rev_1", "csv", overrides).endswith(
        "/hts_2021_revision_basic_1_csv.csv")
    # Other formats and revisions keep the convention.
    assert (u.build_download_url("2021_rev_1", "json", overrides)
            == f"{u.BASE_URL}/hts_2021_revision_1_json.json")
    assert (u.build_download_url("2026_rev_19", "csv", overrides)
            == f"{u.BASE_URL}/hts_2026_revision_19_csv.csv")


def test_load_file_url_overrides_missing_file_is_empty(tmp_path):
    assert u.load_file_url_overrides(tmp_path / "absent.csv") == {}


class _FakeResponse(io.BytesIO):
    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()


def _serve(monkeypatch, body: bytes) -> None:
    monkeypatch.setattr(u.urllib.request, "urlopen",
                        lambda url, timeout=300: _FakeResponse(body))


def test_download_deletes_a_file_that_fails_validation(tmp_path, monkeypatch):
    # Left on disk, download_missing() would count it as present forever.
    dest = tmp_path / "hts_2026_rev_99.csv"
    _serve(monkeypatch, b"<html>not a csv</html>")
    assert u.download_hts_file("https://example.invalid/x.csv", dest, "csv",
                               min_size_mb=0) is False
    assert not dest.exists()


def test_download_deletes_a_suspiciously_small_file(tmp_path, monkeypatch):
    dest = tmp_path / "hts_2026_rev_99.json"
    _serve(monkeypatch, b"{}")
    assert u.download_hts_file("https://example.invalid/x.json", dest, "json",
                               min_size_mb=1) is False
    assert not dest.exists()


def test_download_accepts_quoted_header_with_bom(tmp_path, monkeypatch):
    # 2019-2022 editions: UTF-8 BOM and every header cell quoted.
    dest = tmp_path / "hts_2019_rev_3.csv"
    _serve(monkeypatch, b'\xef\xbb\xbf"HTS Number","Indent","Description"\n'
                        b'"0101",0,"Live horses"\n')
    assert u.download_hts_file("https://example.invalid/x.csv", dest, "csv",
                               min_size_mb=0) is True
    assert dest.exists()


# ─── retrieval records (SAIL GTX's offline HTS history keeps them) ───

def _record(dest: Path) -> dict:
    import json
    return json.loads(u.source_record_path(dest).read_text(encoding="utf-8"))


def test_a_download_writes_its_retrieval_record_beside_the_file(tmp_path, monkeypatch):
    import hashlib
    import re
    dest = tmp_path / "hts_2026_rev_99.json"
    body = b'[{"htsno": "0101", "description": "invented"}]'
    _serve(monkeypatch, body)
    url = "https://www.usitc.gov/sites/default/files/tata/hts/hts_2026_revision_99_json.json"
    assert u.download_hts_file(url, dest, "json", min_size_mb=0) is True
    assert u.source_record_path(dest).name == "hts_2026_rev_99.json.source.json"
    record = _record(dest)
    assert record == {"url": url, "retrieved_at": record["retrieved_at"],
                      "sha256": hashlib.sha256(body).hexdigest(), "bytes": len(body)}
    assert re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z", record["retrieved_at"])


def test_a_rejected_download_leaves_no_record_and_drops_an_earlier_one(tmp_path, monkeypatch):
    dest = tmp_path / "hts_2026_rev_99.json"
    u.source_record_path(dest).write_text('{"url": "left by an earlier download"}')
    _serve(monkeypatch, b"<html>error page</html>")
    assert u.download_hts_file("https://example.invalid/x.json", dest, "json", min_size_mb=0) is False
    assert not dest.exists() and not u.source_record_path(dest).exists()


def test_the_reststop_fallback_records_the_address_it_used(tmp_path, monkeypatch):
    """Before USITC posts the archive file, download_missing falls back to the live export of the current release;
    the record names that address, not the archive file that failed."""
    csv_path = tmp_path / "revision_dates.csv"
    csv_path.write_text(",".join(u.FIELDS) + "\n2026_rev_99,2026-12-21" + ",NA" * (len(u.FIELDS) - 2) + "\n")
    monkeypatch.setattr(u, "CSV_PATH", csv_path)
    monkeypatch.setattr(u, "REPO_ROOT", tmp_path)
    monkeypatch.setattr(u, "FILE_URLS_PATH", tmp_path / "no-overrides.csv")
    monkeypatch.setattr(u, "release_is_current", lambda revision, releases=None: True)
    monkeypatch.setattr(u.time, "sleep", lambda s: None)
    body = b"[" + b" " * (1 << 20) + b"]"   # past the 1 MB floor

    def urlopen(url, timeout=300):
        if url != u.CURRENT_EXPORT_URL:
            raise OSError("HTTP Error 404: Not Found")
        return _FakeResponse(body)

    monkeypatch.setattr(u.urllib.request, "urlopen", urlopen)
    results = u.download_missing(("json",), year=2026)
    assert results == [("2026_rev_99", "json", "downloaded")]
    dest = u.build_local_path("2026_rev_99", "json")
    assert dest.read_bytes() == body
    assert _record(dest)["url"] == u.CURRENT_EXPORT_URL and _record(dest)["bytes"] == len(body)


# ─── CSV merge + rewrite fidelity ────────────────────────────────────

HEADER = ",".join(u.FIELDS)


def _seed(tmp_path, rows):
    p = tmp_path / "revision_dates.csv"
    body = "\n".join(",".join(r.get(f, "NA") for f in u.FIELDS) for r in rows)
    p.write_text(HEADER + "\n" + body + "\n")
    return p


def test_update_appends_only_new_sorted_and_na_filled(tmp_path):
    p = _seed(tmp_path, [
        {"revision": "2026_rev_17", "effective_date": "2026-08-24",
         "needs_review": "FALSE"},
    ])
    changed = u.update_revision_dates(p, [
        {"revision": "2026_rev_17", "effective_date": dt.date(2026, 8, 24),
         "name": "2026HTSRev17"},                          # known → ignored
        {"revision": "2026_rev_18", "effective_date": dt.date(2026, 9, 15),
         "name": "2026HTSRev18"},                          # new → appended
    ])
    assert changed
    lines = p.read_text().splitlines()
    assert lines[0] == HEADER
    assert lines[1].startswith("2026_rev_17,")             # date-sorted
    # policy_event contains commas → minimally quoted, like readr's write_csv
    assert lines[2].startswith('2026_rev_18,2026-09-15,NA,NA,"[REVIEW] added ')
    assert lines[2].endswith('",NA,TRUE,NA,NA,NA,NA,NA,NA')
    assert p.read_text().endswith("\n")
    # readr fidelity: LF only, no CRLF
    assert "\r" not in p.read_text()


def test_update_no_new_is_a_no_op(tmp_path):
    p = _seed(tmp_path, [{"revision": "2026_rev_17",
                          "effective_date": "2026-08-24"}])
    before = p.read_bytes()
    assert not u.update_revision_dates(p, [
        {"revision": "2026_rev_17", "effective_date": dt.date(2026, 8, 24),
         "name": "2026HTSRev17"}])
    assert p.read_bytes() == before


def test_existing_cells_pass_through_verbatim(tmp_path):
    p = _seed(tmp_path, [
        {"revision": "2026_rev_16", "effective_date": "2026-07-30",
         "policy_event": "some curated text", "needs_review": "FALSE"},
    ])
    u.update_revision_dates(p, [
        {"revision": "2026_rev_18", "effective_date": dt.date(2026, 9, 1),
         "name": "2026HTSRev18"}])
    assert "some curated text" in p.read_text()


# ─── auto-clear ──────────────────────────────────────────────────────

def test_auto_clear_decision_table(tmp_path):
    today = dt.date.today()
    good = (today + dt.timedelta(days=10))
    stale = (today - dt.timedelta(days=90))
    p = _seed(tmp_path, [
        {"revision": f"{good.year}_rev_50", "effective_date": good.isoformat(),
         "needs_review": "TRUE"},                          # clears
        {"revision": f"{stale.year}_rev_51", "effective_date": stale.isoformat(),
         "needs_review": "TRUE"},                          # too old — kept
        {"revision": "1999_rev_52", "effective_date": good.isoformat(),
         "needs_review": "TRUE"},                          # year mismatch — kept
        {"revision": "2026_rev_53", "effective_date": "not-a-date",
         "needs_review": "TRUE"},                          # unparseable — kept
    ])
    assert u.auto_clear_needs_review(p) == 1
    rows = {r["revision"]: r for r in u._read_rows(p)}
    assert rows[f"{good.year}_rev_50"]["needs_review"] == "FALSE"
    assert rows[f"{stale.year}_rev_51"]["needs_review"] == "TRUE"
    assert rows["1999_rev_52"]["needs_review"] == "TRUE"
    assert rows["2026_rev_53"]["needs_review"] == "TRUE"


# ─── latest ──────────────────────────────────────────────────────────

def test_latest_picks_max_eligible_and_formats_label(tmp_path):
    p = _seed(tmp_path, [
        {"revision": "2026_rev_17", "effective_date": "2026-08-24",
         "needs_review": "FALSE"},
        {"revision": "2026_rev_18", "effective_date": "2026-09-05",
         "needs_review": "TRUE"},                          # ineligible
        {"revision": "2026_rev_16", "effective_date": "2026-07-30",
         "needs_review": "NA"},
    ])
    kv = u.latest_revision(p)
    assert kv["REV_ID"] == "2026_rev_17"
    assert kv["EFFECTIVE_DATE_LABEL"] == "August 24, 2026"   # non-padded day
    assert kv["JSON_PATH"] == "data/hts_archives/hts_2026_rev_17.json"
    assert kv["CSV_PATH"] == "data/hts_archives_csv/hts_2026_rev_17.csv"


def test_latest_label_single_digit_day(tmp_path):
    p = _seed(tmp_path, [{"revision": "2026_rev_1",
                          "effective_date": "2026-03-04"}])
    assert u.latest_revision(p)["EFFECTIVE_DATE_LABEL"] == "March 4, 2026"


def test_latest_override_needs_review_fails(tmp_path):
    p = _seed(tmp_path, [{"revision": "2026_rev_18",
                          "effective_date": "2026-09-05",
                          "needs_review": "TRUE"}])
    with pytest.raises(SystemExit):
        u.latest_revision(p, "2026_rev_18")
    with pytest.raises(SystemExit):
        u.latest_revision(p)                               # nothing eligible


def test_latest_basic_revision_paths(tmp_path):
    p = _seed(tmp_path, [{"revision": "2026_basic",
                          "effective_date": "2026-01-01"}])
    kv = u.latest_revision(p)
    assert kv["REV_NUM"] == "basic"
    assert kv["JSON_PATH"].endswith("hts_2026_basic.json")


@pytest.mark.parametrize("rev,name", [
    ("2026_rev_20", "2026HTSRev20"),
    ("2026_basic", "2026HTSBasic"),
    ("rev_32", "2025HTSRev32"),
])
def test_release_name(rev, name):
    assert u.release_name(rev) == name


def test_release_is_current_matches_only_the_current_release():
    releases = [{"name": "2026HTSRev20", "status": "current"},
                {"name": "2026HTSRev19", "status": "archive"}]
    assert u.release_is_current("2026_rev_20", releases)
    assert not u.release_is_current("2026_rev_19", releases)
    assert not u.release_is_current("2026_rev_20", [])


def test_current_export_url_is_the_whole_schedule_as_json():
    assert u.CURRENT_EXPORT_URL.startswith("https://hts.usitc.gov/reststop/exportList")
    assert "format=JSON" in u.CURRENT_EXPORT_URL
