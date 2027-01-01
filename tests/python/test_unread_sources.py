"""A country's source that could not be read is never "up to date".

From 2026-12-14 USITC answered the nightly 403. The US leg printed that, compared the registry with itself, said "up to
date" and ended green; Taiwan had gone unread since 2026-11-19 and the United Kingdom for four weeks the same way. No
network: every answer is mocked."""
from __future__ import annotations

import argparse
import datetime as dt
import io
import json
import re
import shutil
import subprocess
import sys
import urllib.error
from pathlib import Path
from types import SimpleNamespace

import pytest
import requests
import yaml

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "hts_automation"))

import check_upstream                                    # noqa: E402
import refresh                                           # noqa: E402
import upstream_reads                                    # noqa: E402
import usitc_native                                      # noqa: E402
from check_upstream import UpstreamCheck                 # noqa: E402
from spec import load_spec, spec_path_for                # noqa: E402

TODAY = dt.date(2026, 12, 28)
GREEN_WORDS = re.compile(r"up to date|nothing to do|nothing new", re.I)


@pytest.fixture(autouse=True)
def store(tmp_path, monkeypatch):
    """Today's date fixed, Supabase never asked (conftest keeps the record of reads in tmp_path)."""
    monkeypatch.setattr(refresh, "_today", lambda: TODAY)
    monkeypatch.setenv("GITHUB_OUTPUT", str(tmp_path / "out"))
    monkeypatch.setenv("GITHUB_STEP_SUMMARY", str(tmp_path / "summary.md"))
    monkeypatch.delenv("GITHUB_ACTIONS", raising=False)
    monkeypatch.setattr(check_upstream, "supabase_latest", lambda c: (2026, 24))
    return tmp_path


def _args(**kw):
    return argparse.Namespace(**{**dict(if_new=True, plan_only=False, revision=None, skip_scrape=False), **kw})


def _baseline(**dates):
    upstream_reads.BASELINE.write_text(json.dumps(dates))


def _gate(code, adapter):
    """(exit code, message) of a country's gate; exit code None when it proceeds."""
    spec = load_spec(ROOT / spec_path_for(code))
    try:
        refresh.gate_if_new(spec, adapter, _args())
    except SystemExit as exc:
        return (0, "") if exc.code in (0, None) else (1, str(exc.code))
    return None, ""


def _saying(status, **kw):
    return SimpleNamespace(check_latest=lambda spec, args: UpstreamCheck(status=status, **kw))


def _out(store):
    return (store / "out").read_text() if (store / "out").is_file() else ""


# ─── the US: any unread night is red ─────────────────────────────────

def _usitc_answers(monkeypatch, tmp_path, answer):
    """USITC answers `answer` (an exception, or bytes); the registry's newest row is Revision 24, as published."""
    csv = tmp_path / "revision_dates.csv"
    csv.write_text("revision,effective_date,needs_review\n2026_rev_23,2026-11-10,FALSE\n2026_rev_24,2026-12-07,FALSE\n")
    monkeypatch.setattr(usitc_native, "CSV_PATH", csv)

    def urlopen(request, timeout=60):
        if isinstance(answer, Exception):
            raise answer
        return io.BytesIO(answer)
    monkeypatch.setattr(usitc_native.urllib.request, "urlopen", urlopen)
    from acquire import usitc
    return usitc, csv


REFUSED = urllib.error.HTTPError(usitc_native.API_URL, 403, "Forbidden", None, None)
UNREADABLE = {
    "refused": REFUSED,
    "no answer": urllib.error.URLError("timed out"),
    "an error page": b"<html>Access denied</html>",
    "an empty list": b"[]",
    "no release it can name": json.dumps([{"name": "2027HTSNew", "releaseStartDate": "01/01/2027", "status": "current"}]).encode(),
}


@pytest.mark.parametrize("answer", UNREADABLE.values(), ids=UNREADABLE.keys())
def test_the_us_gate_is_red_when_usitc_could_not_be_read(store, monkeypatch, capsys, answer):
    _baseline(US="2026-12-11")
    adapter, csv = _usitc_answers(monkeypatch, store, answer)
    before = csv.read_text()
    code, message = _gate("US", adapter)
    said = capsys.readouterr().out
    assert code == 1
    assert "USITC" in message and usitc_native.API_URL in message
    assert "Last read 2026-12-11 (17 days ago)" in message
    assert not GREEN_WORDS.search(said + message), said
    assert "gate=unread" in _out(store) and "unread_overdue=" in _out(store)
    assert "::error title=HTS US source not read::" in said
    assert csv.read_text() == before


def test_the_us_gate_is_up_to_date_only_after_reading_usitc(store, monkeypatch, capsys):
    listed = [{"name": n, "releaseStartDate": d, "status": "x"} for n, d in (("2026HTSRev23", "11/10/2026"), ("2026HTSRev24", "12/07/2026"))]
    adapter, _ = _usitc_answers(monkeypatch, store, json.dumps(listed).encode())
    assert _gate("US", adapter) == (0, "")
    assert "up to date" in capsys.readouterr().out
    assert "upstream_read=2026-12-28" in _out(store)
    assert upstream_reads.last_read("US") == TODAY


def test_a_basic_edition_released_in_december_is_never_hidden_by_the_old_one(store, monkeypatch, capsys):
    """USITC released the Basic editions of 2023 to 2026 in the last days of the year before. Such a row waits for a
    person (its year is not its date's), and the gate went on to compare the old edition with itself."""
    listed = [{"name": n, "releaseStartDate": d, "status": "x"} for n, d in (("2026HTSRev24", "12/07/2026"), ("2027HTSBasic", "12/31/2026"))]
    adapter, _ = _usitc_answers(monkeypatch, store, json.dumps(listed).encode())
    code, message = _gate("US", adapter)
    assert code == 1
    assert "2027_basic (released 2026-12-31)" in message and "config/revision_dates.csv" in message
    assert not GREEN_WORDS.search(message + _out(store))
    assert "gate=review" in _out(store) and upstream_reads.last_read("US") == TODAY
    capsys.readouterr()
    # Dated and cleared by a person, it is rolled out on that day and not before.
    csv = usitc_native.CSV_PATH
    csv.write_text(re.sub(r"2027_basic,.*", "2027_basic,2027-01-01,NA,NA,NA,NA,FALSE,NA,NA,NA,NA,NA,NA", csv.read_text()))
    monkeypatch.setattr(adapter, "_today", lambda: TODAY)
    assert _gate("US", adapter) == (0, "")
    assert "in effect from 2027-01-01" in capsys.readouterr().out and "gate=in_progress" in _out(store)
    monkeypatch.setattr(adapter, "_today", lambda: dt.date(2027, 1, 1))
    assert _gate("US", adapter)[0] is None
    assert "NEW revision 2027_basic" in capsys.readouterr().out


def test_a_basic_edition_usitc_dates_itself_needs_no_person(store, monkeypatch, capsys):
    """USITC's list gives the 2027 edition a target of 01/01/2027. The 2026 edition's target was 12/31/2025, a day of
    the year before, and such a date is still a person's to settle."""
    listed = [{"name": "2026HTSRev24", "releaseStartDate": "12/07/2026", "target": "12/07/2026", "status": "archive"},
              {"name": "2027HTSBasic", "releaseStartDate": "12/31/2026", "target": "01/01/2027", "status": "current"}]
    adapter, csv = _usitc_answers(monkeypatch, store, json.dumps(listed).encode())
    monkeypatch.setattr(adapter, "_today", lambda: dt.date(2027, 1, 1))
    assert _gate("US", adapter)[0] is None
    assert "NEW revision 2027_basic" in capsys.readouterr().out
    assert "2027_basic,2027-01-01," in csv.read_text()
    listed[1]["target"] = "12/31/2026"
    adapter, csv = _usitc_answers(monkeypatch, store, json.dumps(listed).encode())
    code, message = _gate("US", adapter)
    assert code == 1 and "2027_basic (released 2026-12-31)" in message


def test_a_rollout_that_was_to_ask_usitc_stops_and_names_the_way_round(store, monkeypatch):
    adapter, _ = _usitc_answers(monkeypatch, store, REFUSED)
    with pytest.raises(SystemExit) as exc:
        adapter.fetch({}, _args(if_new=False))
    assert "--skip-scrape" in str(exc.value.code) and "403" in str(exc.value.code)


def test_the_scrape_command_fails_when_usitc_refuses(monkeypatch, store, capsys):
    _usitc_answers(monkeypatch, store, REFUSED)
    monkeypatch.setattr(sys, "argv", ["usitc_native.py", "scrape", "--auto-clear-review"])
    with pytest.raises(SystemExit) as exc:
        usitc_native.main()
    assert exc.value.code not in (0, None)
    assert "up to date" not in capsys.readouterr().out


@pytest.mark.skipif(not shutil.which("Rscript"), reason="needs R")
def test_the_r_script_ends_red_when_usitc_does_not_answer(tmp_path):
    """The script as it is run, with USITC's address replaced by one nothing listens on."""
    source = (ROOT / "src" / "01_scrape_revision_dates.R").read_text()
    assert "https://hts.usitc.gov" in source
    script = tmp_path / "scrape.R"
    script.write_text(source.replace("https://hts.usitc.gov", "http://127.0.0.1:9"))
    dates = ROOT / "config" / "revision_dates.csv"
    before = dates.read_bytes()
    done = subprocess.run(["Rscript", str(script)], cwd=ROOT, capture_output=True, text=True, timeout=120)
    if "there is no package called" in done.stderr:
        pytest.skip("needs the pipeline's R packages")
    assert done.returncode == 1, done.stderr
    assert "ERROR: USITC's release list was not read" in done.stderr
    assert not GREEN_WORDS.search(done.stdout + done.stderr)
    assert dates.read_bytes() == before


# ─── the countries whose short outages stay quiet ────────────────────

@pytest.mark.parametrize("code", ["GB", "KR", "TW"])
@pytest.mark.parametrize("last,red", [("2026-12-25", False), ("2026-12-23", False), ("2026-12-22", True), ("2026-11-19", True)])
def test_a_short_outage_is_quiet_and_a_long_one_is_red(store, capsys, code, last, red):
    _baseline(**{code: last})
    exit_code, message = _gate(code, _saying("unread", detail="500 Server Error\nfor url: https://source.example"))
    said = capsys.readouterr().out
    days = (TODAY - dt.date.fromisoformat(last)).days
    assert exit_code == (1 if red else 0)
    assert not GREEN_WORDS.search(said + message), said
    assert f"Last read {last} ({days} days ago)" in said
    assert ("::error" in said) is red and ("::warning" in said) is not red
    assert ("unread_overdue=" in _out(store)) is red
    assert all("=" in line for line in _out(store).splitlines()), "one line per output"


def test_a_source_nobody_recorded_reading_is_red(store):
    code, message = _gate("TW", _saying("unread", detail="refused"))
    assert code == 1 and "No read is on record" in message


def test_an_upload_in_progress_was_read_and_stays_quiet(store):
    _baseline(EU="2026-12-01")
    assert _gate("EU", _saying("in_progress", detail="release 2027-01 is uploading"))[0] == 0
    assert upstream_reads.last_read("EU") == TODAY


@pytest.mark.parametrize("code", ["CA", "EU", "XI", "CH", "GB", "KR", "TW"])
def test_a_check_that_breaks_is_red_at_once_and_says_so(store, capsys, code):
    _baseline(**{code: "2026-12-25"})

    def broken(spec, args):
        raise requests.ConnectionError("connection reset")
    exit_code, message = _gate(code, SimpleNamespace(check_latest=broken))
    assert exit_code == 1 and "ConnectionError: connection reset" in message and "Last read 2026-12-25" in message
    assert not GREEN_WORDS.search(capsys.readouterr().out)


# ─── what each adapter calls unread ──────────────────────────────────

def test_ca_never_answers_with_last_years_page_when_this_years_was_refused(monkeypatch):
    from acquire import cbsa
    from acquire.vendor import cbsa_canadian_tariff as vendor
    this_year = dt.date.today().year

    def discover(status):
        def page(session, year, language, timeout):
            if year == this_year:
                raise requests.HTTPError(f"{status} for T{year}", response=SimpleNamespace(status_code=status))
            return [SimpleNamespace(revision=f"T{year}-9", revision_number=9, effective_date=f"{year}-12-01")]
        return page
    monkeypatch.setattr(vendor, "make_session", lambda: None)
    monkeypatch.setattr(vendor, "choose_latest_revision", lambda revs, lang: (revs[lang][0], revs))
    monkeypatch.setattr(vendor, "discover_language", discover(503))
    assert cbsa.check_latest({"acquire": {}}, _args()).status == "unread"
    # Early January: the new year's page is not there yet, and last year's is the current tariff.
    monkeypatch.setattr(vendor, "discover_language", discover(404))
    assert cbsa.check_latest({"acquire": {}}, _args()).rev_id == f"{this_year - 1}_rev_10"


def test_kr_metadata_without_its_file_date_is_unread(monkeypatch):
    from acquire import kr_kcs
    monkeypatch.setattr(kr_kcs, "_session", lambda: None)
    monkeypatch.setattr(kr_kcs, "fetch_metadata", lambda s, i: {"alternateName": "", "dateModified": "", "file_date": ""})
    check = kr_kcs.check_latest({}, _args())
    assert check.status == "unread" and "file date" in check.detail


def test_gb_without_version_metadata_is_unread(monkeypatch):
    import time
    from acquire import uk_tariff
    monkeypatch.setattr(uk_tariff, "_session", lambda: None)
    monkeypatch.setattr(time, "sleep", lambda s: None)
    monkeypatch.setattr(uk_tariff, "resolve_latest_version", lambda s: (_ for _ in ()).throw(requests.HTTPError("500 Server Error")))
    check = uk_tariff.check_latest({}, _args())
    assert check.status == "unread" and "500 Server Error" in check.detail


# ─── since when, from run to run ─────────────────────────────────────

def test_the_nightly_keeps_its_reads_apart_from_the_committed_ones(store, monkeypatch):
    _baseline(US="2026-12-11")
    monkeypatch.setenv("GITHUB_ACTIONS", "true")
    upstream_reads.record_read("US", TODAY)
    assert json.loads(upstream_reads.BASELINE.read_text()) == {"US": "2026-12-11"}
    assert upstream_reads.last_read("US") == TODAY
    _baseline(US="2027-01-04")          # a later read somebody made and committed
    assert upstream_reads.last_read("US") == dt.date(2027, 1, 4)


def test_a_read_from_another_computer_is_recorded_where_it_can_be_committed(store):
    _baseline(TW="2026-11-19", US="2026-12-11")
    upstream_reads.record_read("TW", TODAY)
    assert json.loads(upstream_reads.BASELINE.read_text()) == {"TW": "2026-12-28", "US": "2026-12-11"}


def test_the_committed_reads_cover_every_nightly_country():
    dates = json.loads((ROOT / "config" / "upstream_last_read.json").read_text())
    workflow = (ROOT / ".github" / "workflows" / "hts-revision-update.yml").read_text()
    assert set(dates) == set(re.findall(r'"jurisdiction":"([A-Z]{2})"', workflow))
    assert all(dt.date.fromisoformat(d) for d in dates.values())


def test_the_workflow_keeps_the_reads_and_names_the_source_in_its_alarm():
    job = yaml.safe_load((ROOT / ".github" / "workflows" / "hts-revision-update.yml").read_text())["jobs"]["update"]
    assert job["strategy"]["fail-fast"] is False, "one country's red gate never cancels another's"
    steps = {s.get("name"): s for s in job["steps"]}
    order = [s.get("name") for s in job["steps"]]
    restore, save = steps["Restore when each source was last read"], steps["Keep when this source was last read"]
    assert order.index(restore["name"]) < order.index("Run rollout (refresh.py)") < order.index(save["name"])
    assert restore["with"]["path"] == save["with"]["path"] == ".upstream-reads"
    assert save["with"]["key"].startswith(restore["with"]["restore-keys"].strip())
    assert "always()" in save["if"] and "upstream_read" in save["if"]
    alarm = steps["Open failure issue"]
    assert "unread_overdue" in alarm["env"]["ROLLOUT_UNREAD"] and "ROLLOUT_UNREAD" in alarm["with"]["script"]
