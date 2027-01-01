"""Shared helpers for the hts_automation test suite.

Everything here runs the real builder functions in-process on small fixture
slices cut from actual revision files — no network, no secrets.
"""
import os
import subprocess
from pathlib import Path
from types import SimpleNamespace

import pytest

import build_hts_corpus as bhc

FIXTURES = Path(__file__).parent / "fixtures"
ROOT = Path(__file__).resolve().parents[2]
AUTOMATION = ROOT / "scripts" / "hts_automation"


def file_git_does_not_store(error):
    """The file under data/ that `error` says is missing, when .gitignore keeps it out of the repository: the official
    PDFs and exports (about 3 GB) and the notes built from them. None for any other error."""
    while error is not None:
        named = [error.filename] if isinstance(error, FileNotFoundError) else \
            error.cmd if isinstance(error, subprocess.CalledProcessError) and isinstance(error.cmd, list) else []
        for name in named:
            path = ROOT / str(name)
            if ROOT / "data" in path.parents and not path.exists() and subprocess.run(
                    ["git", "check-ignore", "-q", str(path)], cwd=ROOT).returncode == 0:
                return path.relative_to(ROOT).as_posix()
        error = error.__cause__ or error.__context__
    return None


@pytest.hookimpl(hookwrapper=True)
def pytest_runtest_makereport(item, call):
    """On GitHub a test of a file git does not store is skipped, naming the file. On a computer that holds the files a
    missing one is still an error, so run the whole suite there before a push."""
    report = (yield).get_result()
    if call.excinfo is None or not report.failed or os.environ.get("GITHUB_ACTIONS") != "true":
        return
    missing = file_git_does_not_store(call.excinfo.value)
    if missing:
        report.outcome = "skipped"
        report.longrepr = (str(item.path), 0, f"Skipped: {missing} is not stored in the repository")


@pytest.fixture(autouse=True)
def reads_kept_apart(tmp_path, monkeypatch):
    """A gate records the day it read its source. Under test that never lands in config/upstream_last_read.json, the
    record the nightly's alarm quotes."""
    import upstream_reads
    monkeypatch.setattr(upstream_reads, "BASELINE", tmp_path / "upstream_last_read.json")
    monkeypatch.setattr(upstream_reads, "NIGHTLY_DIR", tmp_path / ".upstream-reads")


@pytest.fixture
def fixtures() -> Path:
    return FIXTURES


@pytest.fixture
def us_chapters() -> Path:
    return AUTOMATION / "chapters.json"


@pytest.fixture
def ca_chapters() -> Path:
    return AUTOMATION / "chapters_ca.json"


def build(csv_path: Path, chapters_path: Path, *, source_format="usitc",
          jurisdiction="US", revision="test_rev"):
    """Run the full in-process pipeline the way main() does."""
    loaders = {"usitc": bhc.load_rows, "cbsa": bhc.load_rows_cbsa,
               "taric": bhc.load_rows_taric, "dga": bhc.load_rows_dga,
               "sg": bhc.load_rows_sg, "my": bhc.load_rows_my,
               "vn": bhc.load_rows_vn}
    rows, stats = loaders[source_format](csv_path)
    chapters = bhc.load_chapters(chapters_path)
    roots = bhc.build_tree(rows)
    records, depth_hist, truncated = bhc.flatten_tree_to_records(
        roots, chapters, jurisdiction, revision)
    nodes = bhc.collect_node_index(roots)
    by_code = {r["code"]: r for r in records}
    return SimpleNamespace(rows=rows, stats=stats, roots=roots, nodes=nodes,
                           records=records, by_code=by_code,
                           depth_hist=depth_hist, truncated=truncated)
