"""The Chapter 99 U.S. notes shipped to SAIL GTX: their format (schema v1), the notes step's Chapter 99 part
(ch99_notes_step.py), its isolation from the rest of the rollout, and what the ship commits.

The Chapter 99 text is invented and nothing touches the network; pdftotext and the download are stood in for.
"""
import contextlib
import hashlib
import io
import json
import subprocess
import sys
import textwrap
from pathlib import Path
from types import SimpleNamespace

import pytest
from jsonschema import Draft202012Validator

import build_ch99_notes
import ch99_notes_step as step
import refresh
import sail_gtx_commit as sgc
import spec as spec_mod
from steps import step_consumes

REPO = Path(__file__).resolve().parents[2]
SCHEMA = json.loads(build_ch99_notes.SCHEMA.read_text(encoding="utf-8"))
VALIDATOR = Draft202012Validator(SCHEMA)
NOTES_KEYS = ("notes_json", "notes_manifest", "notes_gri_jsonl", "notes_section_jsonl", "notes_chapter_jsonl")


def chapter99(revision: str, body: str | None = None) -> str:
    """pdftotext -layout of an invented Chapter 99 PDF of `revision`, under the header USITC prints on page 1."""
    year, _, number = revision.partition("_rev_")
    edition = f"Revision {number} ({year})" if number else f"({revision.removesuffix('_basic')})"
    return f"Harmonized Tariff Schedule of the United States {edition}\n" + (body if body is not None else """\
SUBCHAPTER I
U.S. Notes
 1. The invented duties of this subchapter are cumulative.
SUBCHAPTER III
U.S. Notes
 1. An invented note with no lettered paragraphs.
 2. (a) An invented first paragraph that runs
        onto a second line.
    (b) An invented second paragraph.
Heading/ Stat.
9903.01.01 An invented heading
""")


@pytest.fixture(autouse=True)
def no_actions_files(monkeypatch):
    """Under GitHub Actions, the alarm must not land in the test job's own outputs or summary."""
    monkeypatch.delenv("GITHUB_OUTPUT", raising=False)
    monkeypatch.delenv("GITHUB_STEP_SUMMARY", raising=False)


@pytest.fixture
def offline(tmp_path, monkeypatch):
    """ch99_notes_step with its PDF cache in tmp_path, a stand-in download, and pdftotext answering `texts[revision]`."""
    texts: dict[str, str] = {}
    monkeypatch.setattr(step, "PDF_DIR", tmp_path / "us_notes")

    def download(url, destination):
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(b"%PDF-1.7 invented")

    monkeypatch.setattr(step, "download_pdf", download)
    monkeypatch.setattr(step, "pdf_text", lambda pdf: texts[pdf.name.removeprefix("chapter99_").removesuffix(".pdf")])
    return texts


def run_step(tmp_path, revision, notes_root=None, edition_json=None):
    out = tmp_path / "hts_notes" / revision / f"us_{revision}.ch99_notes.json"
    argv = ["--revision", revision, "--out", str(out)] + (["--notes-root", str(notes_root)] if notes_root else [])
    argv += ["--edition-json", str(edition_json)] if edition_json else []
    err = io.StringIO()
    with contextlib.redirect_stderr(err):
        code = step.main(argv)
    return code, out, err.getvalue()


def write_manifest(root: Path, revision: str, notes: list[str]) -> None:
    path = root / revision / f"us_{revision}.ch99_notes.manifest.json"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({"revision": revision, "notes": notes}))


def us_spec(monkeypatch, cwd: Path) -> dict:
    monkeypatch.chdir(REPO)  # load_spec checks chapters_file against the repo
    spec = spec_mod.load_spec(REPO / "config" / "jurisdictions" / "us.json")
    monkeypatch.chdir(cwd)
    return spec


def us_ctx(spec: dict, revision: str = "2026_rev_25") -> refresh.RunCtx:
    """The run context the usitc adapter gives: a Basic edition's REV_NUM is "basic" (usitc_native.latest_revision)."""
    year, _, number = revision.partition("_rev_")
    year, number = (year, int(number)) if number else (revision.removesuffix("_basic"), "basic")
    return refresh.build_ctx(spec, SimpleNamespace(
        year=int(year), rev_num=number, rev_id=revision, effective_date="2026-12-21",
        effective_date_label="December 21, 2026", source_csv="hts.csv",
        source_json=f"hts_{year}_revision_{number}.json"))


# ─── The format ──────────────────────────────────────────────────────

def test_the_format_is_schema_version_1():
    Draft202012Validator.check_schema(SCHEMA)
    assert build_ch99_notes.SCHEMA_VERSION == SCHEMA["properties"]["schema_version"]["const"] == 1
    assert build_ch99_notes.SCHEMA.name == "ch99_notes.v1.schema.json"


def test_the_step_writes_a_schema_valid_file_and_its_manifest(tmp_path, offline):
    offline["2026_rev_24"] = chapter99("2026_rev_24")
    code, out, err = run_step(tmp_path, "2026_rev_24")
    assert code == 0, err
    doc = json.loads(out.read_text(encoding="utf-8"))
    assert list(VALIDATOR.iter_errors(doc)) == []
    assert [r["cite_id"] for r in doc["records"]] == ["USN-99-I-1", "USN-99-III-1", "USN-99-III-2(a)", "USN-99-III-2(b)"]
    assert doc["records"][2]["chunk_text"] == "(a) An invented first paragraph that runs onto a second line."
    assert doc["source_url"] == "https://hts.usitc.gov/reststop/file?release=2026HTSRev24&filename=Chapter+99"
    assert doc["source_sha256"] == hashlib.sha256(b"%PDF-1.7 invented").hexdigest()
    manifest = json.loads(step.manifest_path(out).read_text(encoding="utf-8"))
    assert manifest["notes"] == ["I-1", "III-1", "III-2"] and manifest["records"] == 4
    assert manifest["ch99_notes_sha256"] == hashlib.sha256(out.read_bytes()).hexdigest()


def test_a_basic_edition_builds_like_any_revision(tmp_path, offline):
    offline["2027_basic"] = chapter99("2027_basic")
    assert offline["2027_basic"].startswith("Harmonized Tariff Schedule of the United States (2027)\n")
    code, out, err = run_step(tmp_path, "2027_basic")
    assert code == 0, err
    assert out.name == "us_2027_basic.ch99_notes.json"
    doc = json.loads(out.read_text(encoding="utf-8"))
    assert list(VALIDATOR.iter_errors(doc)) == []
    assert (doc["revision"], doc["release"]) == ("2027_basic", "2027HTSBasic")
    assert doc["source_url"] == "https://hts.usitc.gov/reststop/file?release=2027HTSBasic&filename=Chapter+99"
    assert step.manifest_path(out).name == "us_2027_basic.ch99_notes.manifest.json"
    assert json.loads(step.manifest_path(out).read_text())["notes"] == ["I-1", "III-1", "III-2"]


def test_a_basic_edition_ships_to_sail_as_revision_0(tmp_path, monkeypatch):
    """SAIL GTX's hts_revisions and loaders number a Basic edition 0 (2027_rev_0); this repo's own names keep 'basic'."""
    spec = us_spec(monkeypatch, tmp_path)
    ctx = us_ctx(spec, "2027_basic")
    ctx.artifact("ch99_notes_json").parent.mkdir(parents=True)
    ctx.artifact("ch99_notes_json").write_text("{}")
    calls = []
    monkeypatch.setattr(refresh, "run", lambda cmd, exit_code: calls.append(cmd))
    refresh.do_ship(spec, ctx, SimpleNamespace(dry_run=True, rates_only=False))
    cmd = calls[0]
    pairs = [cmd[i + 1] for i, arg in enumerate(cmd) if arg == "--also"]
    assert cmd[cmd.index("--dest-path") + 1] == "server/data/hts/hts_2027_revision_0.json"
    assert pairs == ["us_2027_rev_basic.codes.json:server/data/hts/us_2027_rev_0.codes.json",
                     "data/hts_notes/2027_basic/us_2027_basic.ch99_notes.json:server/data/hts/us_2027_rev_0.ch99_notes.json"]
    assert (ctx["number"], ctx["stem"], ctx["namespace"]) == ("basic", "us_2027_rev_basic", "us__2027_rev_basic")


def valid_doc() -> dict:
    return build_ch99_notes.build(
        [{"subchapter": "III", "number": "52", "text": "52. (a) An invented paragraph.\n    (b) Another."}],
        {"url": "https://example.invalid/ch99", "sha256": "b" * 64}, "2026_rev_24", "2026HTSRev24", None)


@pytest.mark.parametrize("change", [
    lambda d: d.update(schema_version=2),
    lambda d: d.update(revision="2027_rev_basic"),
    lambda d: d.update(release="2027HTSBasicEdition"),
    lambda d: d.pop("source_sha256"),
    lambda d: d.update(source_sha256="B" * 64),
    lambda d: d.update(source_url="http://example.invalid/ch99"),
    lambda d: d.update(records=[]),
    lambda d: d.update(extra="a field the reader does not know"),
    lambda d: d["records"][0].update(chunk_text=" "),
    lambda d: d["records"][0].update(cite_id="USN-99-III-52a"),
    lambda d: d["records"][0].update(paragraph="a"),
    lambda d: d["records"][0].pop("page"),
])
def test_the_schema_refuses_what_is_not_format_1(change):
    doc = valid_doc()
    assert list(VALIDATOR.iter_errors(doc)) == []
    change(doc)
    assert list(VALIDATOR.iter_errors(doc)) != []


# ─── A failed parse writes nothing ───────────────────────────────────

@pytest.mark.parametrize("text, said", [
    (chapter99("2026_rev_24", "SUBCHAPTER III\nU.S. Notes\nHeading/ Stat.\n"), "no chapter 99 U.S. notes parsed"),
    (chapter99("2026_rev_23"), "header does not match the requested revision"),
    ("", "pdftotext read no text"),
])
def test_a_failed_parse_writes_nothing(tmp_path, offline, text, said):
    offline["2026_rev_24"] = text
    code, out, err = run_step(tmp_path, "2026_rev_24")
    assert code == 2 and said in err
    assert not out.parent.exists() or list(out.parent.iterdir()) == []
    assert list(step.PDF_DIR.iterdir()) == []  # the PDF this run downloaded is gone too


def test_a_failed_parse_keeps_a_pdf_that_was_already_cached(tmp_path, offline):
    step.PDF_DIR.mkdir(parents=True)
    cached = step.PDF_DIR / "chapter99_2026_rev_24.pdf"
    cached.write_bytes(b"%PDF-1.7 cached")
    offline["2026_rev_24"] = chapter99("2026_rev_24", "")
    assert run_step(tmp_path, "2026_rev_24")[0] == 2
    assert cached.read_bytes() == b"%PDF-1.7 cached"


# ─── The previous revision, by number ────────────────────────────────

def test_the_previous_revision_is_ordered_by_year_and_number(tmp_path):
    for revision in ("2026_rev_9", "2026_rev_10", "2026_rev_24", "2025_rev_32"):
        write_manifest(tmp_path, revision, [])
    names = sorted(p.name for p in tmp_path.glob("*/*.manifest.json"))
    assert names[-1] == "us_2026_rev_9.ch99_notes.manifest.json"  # text order: the bug this replaces
    previous = lambda revision: getattr(step.previous_manifest(tmp_path, revision), "name", None)  # noqa: E731
    assert previous("2026_rev_25") == "us_2026_rev_24.ch99_notes.manifest.json"
    assert previous("2026_rev_24") == "us_2026_rev_10.ch99_notes.manifest.json"
    assert previous("2026_rev_10") == "us_2026_rev_9.ch99_notes.manifest.json"
    assert previous("2026_rev_9") == "us_2025_rev_32.ch99_notes.manifest.json"
    assert previous("2025_rev_32") is None


def test_the_previous_revision_across_a_year_boundary_counts_basic_as_revision_0(tmp_path):
    for revision in ("2026_rev_24", "2027_basic", "2027_rev_1"):
        write_manifest(tmp_path, revision, [])
    assert step.revision_key("2026_rev_24") < step.revision_key("2027_basic") == (2027, 0) < step.revision_key("2027_rev_1")
    previous = lambda revision: getattr(step.previous_manifest(tmp_path, revision), "name", None)  # noqa: E731
    assert previous("2027_basic") == "us_2026_rev_24.ch99_notes.manifest.json"
    assert previous("2027_rev_1") == "us_2027_basic.ch99_notes.manifest.json"
    assert previous("2027_rev_2") == "us_2027_rev_1.ch99_notes.manifest.json"


def test_the_drift_gate_reads_the_immediately_previous_revision(tmp_path, offline, capsys):
    root = tmp_path / "hts_notes"
    # Against rev 9, two of five notes would be gone (40%); rev 10, the previous revision, has all three.
    write_manifest(root, "2026_rev_9", ["I-1", "III-1", "III-2", "III-5", "III-6"])
    write_manifest(root, "2026_rev_10", ["I-1", "III-1", "III-2"])
    offline["2026_rev_24"] = chapter99("2026_rev_24")
    code, out, err = run_step(tmp_path, "2026_rev_24", notes_root=root)
    assert code == 0, err
    assert "drift gate passed against us_2026_rev_10.ch99_notes.manifest.json" in capsys.readouterr().out

    write_manifest(root, "2026_rev_10", ["I-1", "III-1", "III-2", "III-3", "III-4"])
    out.unlink()
    step.manifest_path(out).unlink()
    code, out, err = run_step(tmp_path, "2026_rev_24", notes_root=root)
    assert code == 2 and "2 of the 5 chapter 99 notes of us_2026_rev_10" in err
    assert not out.exists() and not step.manifest_path(out).exists()


def test_notes_of_a_subchapter_usitc_deleted_are_not_lost_notes(tmp_path, offline, capsys):
    """The 2027 Basic edition deleted four subchapters whose trade agreement provisions had expired, and with them 33 of
    the 97 notes. The edition's own export settles it: a deleted subchapter has no headings left in it."""
    root = tmp_path / "hts_notes"
    write_manifest(root, "2026_rev_24", ["I-1", "III-1", "III-2", "XV-1", "XV-2", "XVIII-1"])
    offline["2027_basic"] = chapter99("2027_basic")
    export = tmp_path / "edition.json"

    def edition(*headings):
        export.write_text(json.dumps([{"htsno": h} for h in ("0101.21.00", *headings)]))
        return run_step(tmp_path, "2027_basic", notes_root=root, edition_json=export)
    code, out, err = edition("9901.00.50", "9903.01.01")
    assert code == 0, err
    assert "deleted by USITC with their subchapters: XV-1, XV-2, XVIII-1" in capsys.readouterr().out
    assert json.loads(step.manifest_path(out).read_text())["notes"] == ["I-1", "III-1", "III-2"]
    # A subchapter that still has headings lost its notes to the parse, not to USITC.
    code, _, err = edition("9901.00.50", "9903.01.01", "9915.02.05")
    assert code == 2 and "2 of the 6 chapter 99 notes" in err and "XV-1" in err and "XVIII-1" not in err
    # An export with no Chapter 99 at all settles nothing.
    code, _, err = edition()
    assert code == 2 and "3 of the 6 chapter 99 notes" in err


# ─── Isolation from the rest of the rollout ──────────────────────────

def test_a_chapter99_parse_failure_leaves_the_rest_of_the_rollout_intact(tmp_path, offline, monkeypatch):
    """notes -> publish_notes -> ship, with the real Chapter 99 step failing its parse: the notes publish and the ship of
    the revision's other files go on, the other notes outputs are untouched, and the alarm output is raised."""
    spec = us_spec(monkeypatch, tmp_path)
    ctx = us_ctx(spec)
    monkeypatch.setenv("GITHUB_OUTPUT", str(tmp_path / "github_output"))
    monkeypatch.setenv("GITHUB_STEP_SUMMARY", str(tmp_path / "step_summary"))
    monkeypatch.setenv("PINECONE_NOTES_INDEX", "notes-index")
    offline["2026_rev_25"] = chapter99("2026_rev_25", "SUBCHAPTER III\nU.S. Notes\nHeading/ Stat.\n")

    calls = []

    def run(cmd, exit_code):
        calls.append(cmd)
        if cmd[1].endswith("build_hts_notes.py"):
            for key in NOTES_KEYS:
                ctx.artifact(key).parent.mkdir(parents=True, exist_ok=True)
                ctx.artifact(key).write_text(f"{key}\n")

    real_subprocess_run = subprocess.run

    def run_chapter99_in_process(cmd, **kwargs):
        if cmd[1] != str(refresh.CH99_NOTES_STEP):
            return real_subprocess_run(cmd, **kwargs)
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            code = step.main(cmd[2:])
        return subprocess.CompletedProcess(cmd, code, stderr=err.getvalue())

    monkeypatch.setattr(refresh, "run", run)
    monkeypatch.setattr(refresh.subprocess, "run", run_chapter99_in_process)

    refresh.execute_steps(spec, ctx, SimpleNamespace(keep=None, dry_run=True, rates_only=False),
                          ["notes", "publish_notes", "ship"])

    for key in NOTES_KEYS:
        assert ctx.artifact(key).read_text() == f"{key}\n"
    assert not ctx.artifact("ch99_notes_json").exists()
    assert not step.manifest_path(ctx.artifact("ch99_notes_json")).exists()
    publish = [c for c in calls if c[1].endswith("pinecone_sync.py")]
    ship = [c for c in calls if c[1].endswith("sail_gtx_commit.py")]
    assert len(publish) == 3 and len(ship) == 1
    also = [ship[0][i + 1] for i, arg in enumerate(ship[0]) if arg == "--also"]
    assert also == ["us_2026_rev_25.codes.json:server/data/hts/us_2026_rev_25.codes.json"]
    assert "--source" in ship[0] and "hts_2026_revision_25.json" in ship[0]
    outputs = (tmp_path / "github_output").read_text().splitlines()
    assert len(outputs) == 1 and outputs[0].startswith("incomplete=US 2026_rev_25: the Chapter 99 U.S. notes were not built")
    assert "no chapter 99 U.S. notes parsed" in outputs[0] and "--until notes" in outputs[0]


def test_a_crashed_chapter99_step_leaves_no_file_to_ship(tmp_path, monkeypatch):
    """Even a step that dies after a partial write, over a file an earlier run left: nothing of this revision ships."""
    spec = us_spec(monkeypatch, tmp_path)
    ctx = us_ctx(spec)
    monkeypatch.delenv("GITHUB_OUTPUT", raising=False)
    out = ctx.artifact("ch99_notes_json")
    out.parent.mkdir(parents=True)
    out.write_text('{"from": "an earlier run"}')
    crash = tmp_path / "crash.py"
    crash.write_text(textwrap.dedent("""\
        import sys
        out = sys.argv[sys.argv.index("--out") + 1]
        open(out, "w").write('{"partial": ')
        raise SystemExit("RuntimeError: invented crash mid-write")
    """))
    monkeypatch.setattr(refresh, "CH99_NOTES_STEP", crash)
    assert refresh.build_chapter99_notes(ctx) is False
    assert not out.exists()
    assert "invented crash mid-write" in ctx["incomplete"]["ch99_notes_json"]


def test_a_failed_basic_run_prints_its_own_resume_commands(tmp_path, monkeypatch):
    spec = us_spec(monkeypatch, tmp_path)
    ctx = us_ctx(spec, "2027_basic")
    fail = tmp_path / "fail.py"
    fail.write_text('raise SystemExit("ERROR: chapter 99 notes of 2027_basic: an invented failure")\n')
    monkeypatch.setattr(refresh, "CH99_NOTES_STEP", fail)
    assert refresh.build_chapter99_notes(ctx) is False
    said = ctx["incomplete"]["ch99_notes_json"]
    rerun = "python3 scripts/hts_automation/refresh.py -j US --revision 2027_basic --skip-scrape"
    assert f"`{rerun} --until notes`" in said and f"`{rerun} --only ship`" in said
    assert "without us_2027_basic.ch99_notes.json" in said
    assert "add --allow-large-diff to the build" in said
    assert "commit data/hts_notes/2027_basic/us_2027_basic.ch99_notes.manifest.json to this repo by hand" in said
    assert said.endswith("the next revision's drift gate reads it.")  # not cut short


@pytest.mark.parametrize("allow_large_diff", [False, True])
def test_allow_large_diff_lifts_the_chapter99_drift_gate(tmp_path, monkeypatch, allow_large_diff):
    spec = us_spec(monkeypatch, tmp_path)
    ctx = us_ctx(spec)
    monkeypatch.setattr(refresh, "run", lambda cmd, exit_code: None)
    steps = []
    monkeypatch.setattr(refresh.subprocess, "run", lambda cmd, **kw: steps.append(cmd) or subprocess.CompletedProcess(
        cmd, 2, stderr="ERROR: invented\n"))
    refresh.do_notes(spec, ctx, SimpleNamespace(allow_large_diff=allow_large_diff))
    assert len(steps) == 1 and steps[0][1] == str(refresh.CH99_NOTES_STEP)
    assert steps[0][steps[0].index("--edition-json") + 1] == ctx["dataset_json"]
    assert ("--max-removed-pct" in steps[0]) is allow_large_diff
    if allow_large_diff:
        assert steps[0][steps[0].index("--max-removed-pct") + 1] == "100"


def test_a_chapter99_step_that_runs_too_long_is_stopped_and_alarmed(tmp_path, monkeypatch):
    spec = us_spec(monkeypatch, tmp_path)
    ctx = us_ctx(spec)
    ctx.artifact("ch99_notes_json").parent.mkdir(parents=True)
    hang = tmp_path / "hang.py"
    hang.write_text(textwrap.dedent("""\
        import sys, time
        out = sys.argv[sys.argv.index("--out") + 1]
        open(out, "w").write('{"partial": ')
        time.sleep(60)
    """))
    monkeypatch.setattr(refresh, "CH99_NOTES_STEP", hang)
    monkeypatch.setattr(refresh, "CH99_NOTES_TIMEOUT", 1)
    assert refresh.CH99_NOTES_TIMEOUT != 900  # the shipped limit, shortened for the test
    assert refresh.build_chapter99_notes(ctx) is False
    assert not ctx.artifact("ch99_notes_json").exists()
    assert "it ran past 1 seconds and was stopped" in ctx["incomplete"]["ch99_notes_json"]


# ─── Never in Pinecone; never demanded by the ship's preflight ───────

def test_publish_notes_never_consumes_the_chapter99_file(tmp_path, monkeypatch):
    spec = us_spec(monkeypatch, tmp_path)
    assert "ch99_notes_json" not in step_consumes(spec, "publish_notes")
    calls = []
    monkeypatch.setattr(refresh, "run", lambda cmd, exit_code: calls.append(cmd))
    monkeypatch.setenv("PINECONE_NOTES_INDEX", "notes-index")
    refresh.do_publish_notes(spec, us_ctx(spec), SimpleNamespace(keep=None))
    assert len(calls) == 3
    assert not any(".ch99_notes" in str(arg) for cmd in calls for arg in cmd)


def test_the_ship_preflight_does_not_demand_the_optional_chapter99_file(tmp_path, monkeypatch):
    spec = us_spec(monkeypatch, tmp_path)
    assert "codes_json" in step_consumes(spec, "ship") and "ch99_notes_json" not in step_consumes(spec, "ship")
    ctx = us_ctx(spec)
    for key in ("codes_json", "dataset_json"):
        ctx.artifact(key).write_text("{}")
    assert refresh.preflight_artifacts(spec, ["ship"], ctx) == []


# ─── What the ship commits to SAIL GTX ───────────────────────────────

@pytest.mark.parametrize("revision, built", [("2026_rev_25", False), ("2026_rev_25", True), ("2027_basic", True)],
                         ids=["notes-not-built", "notes-built", "basic-edition"])
def test_the_ship_commits_exactly_the_revisions_files(tmp_path, monkeypatch, revision, built):
    """The real sail_gtx_commit.py, against a local stand-in for SAIL GTX holding 2026 revisions 22-24, ships the next
    revision (Rev 25, or the 2027 Basic edition as revision 0) with --prune-keep 3: the oldest dataset and node index
    are pruned, the new revision's are kept, and the Chapter 99 notes files are never pruned."""
    gitconfig = tmp_path / "gitconfig"
    gitconfig.write_text("")
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", str(gitconfig))
    monkeypatch.setenv("GIT_CONFIG_NOSYSTEM", "1")
    monkeypatch.setenv("SAIL_GTX_REPO_PAT", "invented-token")
    monkeypatch.setenv("SAIL_GTX_PRODUCTION_BRANCH", "production")
    monkeypatch.delenv("GITHUB_OUTPUT", raising=False)

    sail = tmp_path / "sail"
    hts = sail / "server" / "data" / "hts"
    hts.mkdir(parents=True)
    for n in (22, 23, 24):
        for name in (f"hts_2026_revision_{n}.json", f"us_2026_rev_{n}.codes.json", f"us_2026_rev_{n}.ch99_notes.json"):
            (hts / name).write_text(f'{{"rev": {n}}}\n')
    # Its offline HTS history holds 22-24, so the prune may remove 22 (test_ship_history.py: what it keeps otherwise).
    (hts / "history").mkdir()
    (hts / "history" / "manifest.json").write_text(json.dumps({"revisions": {f"2026_rev_{n}": {} for n in (22, 23, 24)}}))
    for cmd in (["git", "init", "-q", "-b", "production"], ["git", "add", "-A"],
                ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "seed"]):
        subprocess.run(cmd, cwd=sail, check=True)

    work = tmp_path / "tracker"
    work.mkdir()
    spec = us_spec(monkeypatch, work)
    ctx = us_ctx(spec, revision)
    for key in ("dataset_json", "codes_json") + (("ch99_notes_json",) if built else ()):
        ctx.artifact(key).parent.mkdir(parents=True, exist_ok=True)
        ctx.artifact(key).write_text('{"rev": "new"}\n')

    commits = []
    real_run = sgc._run

    def local_run(cmd, cwd=None):
        if "clone" in cmd:
            cmd = [sail.as_uri() if str(c).startswith("https://") else c for c in cmd]
        result = real_run(cmd, cwd=cwd)
        if cmd[:2] == ["git", "commit"]:
            shown = subprocess.run(["git", "show", "--name-status", "--format=", "HEAD"], cwd=cwd,
                                   capture_output=True, text=True, check=True).stdout
            commits.append({tuple(line.split("\t")) for line in shown.splitlines() if line})
        return result

    def run(cmd, exit_code):
        assert cmd[1].endswith("sail_gtx_commit.py")
        monkeypatch.setattr(sys, "argv", ["sail_gtx_commit.py", *cmd[2:]])
        sgc.main()

    monkeypatch.setattr(sgc, "_run", local_run)
    monkeypatch.setattr(refresh, "run", run)
    refresh.do_ship(spec, ctx, SimpleNamespace(dry_run=True, rates_only=False))

    d = "server/data/hts"
    year, number = {"2026_rev_25": ("2026", 25), "2027_basic": ("2027", 0)}[revision]  # as SAIL GTX numbers it
    expected = {("A", f"{d}/hts_{year}_revision_{number}.json"), ("A", f"{d}/us_{year}_rev_{number}.codes.json"),
                ("D", f"{d}/hts_2026_revision_22.json"), ("D", f"{d}/us_2026_rev_22.codes.json")}
    if built:
        expected |= {("A", f"{d}/us_{year}_rev_{number}.ch99_notes.json")}
        assert "incomplete" not in ctx
    else:
        assert "was not built, so the revision shipped without it" in ctx["incomplete"]["ch99_notes_json"]
    assert commits == [expected]
