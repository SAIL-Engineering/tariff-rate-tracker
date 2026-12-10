"""The prune and SAIL GTX's offline HTS history (sail_gtx_commit.py): a full US export or node map whose edition the
history does not hold is never pruned, and the alarm reaches refresh.py's record_incomplete. A Basic edition is
revision 0 in SAIL GTX, and the history names it 2027_basic.

The SAIL GTX clone is a local stand-in; nothing touches the network.
"""
import json
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest

import refresh
import sail_gtx_commit as sgc
import spec as spec_mod

REPO = Path(__file__).resolve().parents[2]
D = "server/data/hts"
SCRIPT = "scripts/pea/append-hts-history.py"

@pytest.fixture
def git_env(tmp_path, monkeypatch):
    (tmp_path / "gitconfig").write_text("")
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", str(tmp_path / "gitconfig"))
    monkeypatch.setenv("GIT_CONFIG_NOSYSTEM", "1")
    monkeypatch.setenv("SAIL_GTX_REPO_PAT", "invented-token")
    monkeypatch.setenv("HISTORY_STUB_LOG", str(tmp_path / "stub.log"))
    monkeypatch.delenv("HISTORY_STUB_MODE", raising=False)
    monkeypatch.delenv("GITHUB_OUTPUT", raising=False)
    monkeypatch.setattr(sgc, "_ALARM_FILE", None)
    return tmp_path


def stand_in(root: Path, *, exports=(22, 23, 24), held=(22, 23, 24), script=True, extra=()) -> Path:
    """A SAIL GTX production branch: full US exports and node maps, its history manifest, its append script."""
    sail = root / "sail"
    hts = sail / D
    hts.mkdir(parents=True)
    for n in exports:
        for name in (f"hts_2026_revision_{n}.json", f"us_2026_rev_{n}.codes.json"):
            (hts / name).write_text(f'{{"rev": {n}}}\n')
    for name in extra:
        (hts / name).write_text("{}\n")
    if held is not None:
        (hts / "history").mkdir()
        (hts / "history" / "manifest.json").write_text(
            json.dumps({"revisions": {e if "_" in str(e) else f"2026_rev_{e}": {} for e in held}}))
    if script:
        (sail / SCRIPT).parent.mkdir(parents=True)
        (sail / SCRIPT).write_text(STUB)
    for cmd in (["git", "init", "-q", "-b", "production"], ["git", "add", "-A"],
                ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "seed"]):
        subprocess.run(cmd, cwd=sail, check=True)
    return sail


def ship(monkeypatch, root: Path, sail: Path, revision: int = 25, *, history=True, record=True, keep=3) -> dict:
    """sail_gtx_commit.main() ships Rev <revision> into the stand-in; what its commit held, and the alarms."""
    built = root / "built"
    built.mkdir(exist_ok=True)
    export = built / f"hts_2026_rev_{revision}.json"
    export.write_text(f'{{"rev": {revision}}}\n')
    (built / f"us_2026_rev_{revision}.codes.json").write_text("{}\n")
    if record:
        (built / f"hts_2026_rev_{revision}.json.source.json").write_text('{"url": "invented"}\n')
    seen = {}
    real_run = sgc._run

    def local_run(cmd, cwd=None):
        cmd = [sail.as_uri() if str(c).startswith("https://") else c for c in cmd]
        out = real_run(cmd, cwd=cwd)
        if cmd[:2] == ["git", "commit"]:
            git = lambda *a: subprocess.run(["git", *a], cwd=cwd, capture_output=True, text=True, check=True).stdout
            seen["files"] = set(git("ls-files", D).split())
            seen["changes"] = {tuple(line.split("\t")) for line in git("show", "--no-renames", "--name-status", "--format=", "HEAD").splitlines() if line}
            seen["manifest"] = json.loads(git("show", f"HEAD:{D}/history/manifest.json") or "null") \
                if f"{D}/history/manifest.json" in seen["files"] else None
            seen["dirty"] = git("status", "--porcelain", "--", f"{D}/history")
        return out

    monkeypatch.setattr(sgc, "_run", local_run)
    alarms = root / "alarms.jsonl"
    argv = ["sail_gtx_commit.py", "--owner", "o", "--repo", "r", "--branch", "production",
            "--source", str(export), "--dest-path", f"{D}/hts_2026_revision_{revision}.json",
            "--also", f"{built / f'us_2026_rev_{revision}.codes.json'}:{D}/us_2026_rev_{revision}.codes.json",
            "--prune-keep", str(keep), "--commit-message", f"rev {revision}", "--alarm-file", str(alarms), "--dry-run"]
    if history:
        argv += ["--history-script", SCRIPT, "--history-edition", f"2026_rev_{revision}",
                 "--history-effective-date", "2026-12-21", "--history-export", f"{D}/hts_2026_revision_{revision}.json",
                 "--history-source-record", str(built / f"hts_2026_rev_{revision}.json.source.json")]
    monkeypatch.setattr(sys, "argv", argv)
    sgc.main()
    seen["alarms"] = [json.loads(line) for line in alarms.read_text().splitlines()] if alarms.exists() else []
    log = root / "stub.log"
    seen["stub"] = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
    return seen


def test_without_a_history_manifest_no_us_export_is_pruned(git_env, monkeypatch):
    sail = stand_in(git_env, exports=(21, 22, 23, 24), held=None, script=False)
    seen = ship(monkeypatch, git_env, sail, history=False)
    assert seen["changes"] == {("A", f"{D}/hts_2026_revision_25.json"), ("A", f"{D}/us_2026_rev_25.codes.json")}
    [alarm] = seen["alarms"]
    assert alarm["key"] == "hts_history_prune" and "2026_rev_21, 2026_rev_22" in alarm["message"]
    assert "manifest.json is not readable" in alarm["message"]


@pytest.mark.parametrize("held, pruned", [(["2027_basic"], True), (["2027_rev_0"], False)], ids=["held-as-basic", "not-held"])
def test_the_prune_reads_a_basic_editions_revision_0_files_as_yyyy_basic(tmp_path, monkeypatch, held, pruned):
    hts = tmp_path / D
    hts.mkdir(parents=True)
    names = [f"hts_2027_revision_{n}.json" for n in range(4)] + [f"us_2027_rev_{n}.codes.json" for n in range(4)]
    for name in names:
        (hts / name).write_text("{}\n")
    (hts / "history").mkdir()
    (hts / "history" / "manifest.json").write_text(json.dumps({"revisions": {e: {} for e in held + ["2027_rev_1"]}}))
    for cmd in (["git", "init", "-q"], ["git", "add", "-A"],
                ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "seed"]):
        subprocess.run(cmd, cwd=tmp_path, check=True)
    alarms = tmp_path / "alarms.jsonl"
    monkeypatch.setattr(sgc, "_ALARM_FILE", str(alarms))
    removed = sgc._prune_old_revisions(str(tmp_path), [f"{D}/x.json"], keep=3)
    basic = {f"{D}/hts_2027_revision_0.json", f"{D}/us_2027_rev_0.codes.json"}
    assert set(removed) == (basic if pruned else set())
    assert alarms.exists() != pruned
    if not pruned:
        assert "does not hold 2027_basic" in alarms.read_text()


# ─── refresh.py: the ship step's arguments and its alarms ────────────

def us_spec(monkeypatch, cwd: Path) -> dict:
    monkeypatch.chdir(REPO)  # load_spec checks chapters_file against the repo
    spec = spec_mod.load_spec(REPO / "config" / "jurisdictions" / "us.json")
    monkeypatch.chdir(cwd)
    return spec


def us_ctx(spec: dict, revision: str) -> refresh.RunCtx:
    """The run context the usitc adapter gives, its Chapter 99 notes built (so only the ship's own alarms count)."""
    year, _, number = revision.partition("_rev_")
    year, number = (year, int(number)) if number else (revision.removesuffix("_basic"), "basic")
    stem = f"hts_{year}_{'basic' if number == 'basic' else f'rev_{number}'}"
    ctx = refresh.build_ctx(spec, SimpleNamespace(
        year=int(year), rev_num=number, rev_id=revision, effective_date="2027-01-01",
        effective_date_label="January 1, 2027", source_csv=f"data/hts_archives_csv/{stem}.csv",
        source_json=f"data/hts_archives/{stem}.json"))
    ctx.artifact("ch99_notes_json").parent.mkdir(parents=True, exist_ok=True)
    ctx.artifact("ch99_notes_json").write_text("{}")
    return ctx


def test_each_ship_alarm_is_raised_through_record_incomplete_even_when_the_ship_fails(tmp_path, monkeypatch):
    spec = us_spec(monkeypatch, tmp_path)
    output = tmp_path / "github_output"
    monkeypatch.setenv("GITHUB_OUTPUT", str(output))
    monkeypatch.delenv("GITHUB_STEP_SUMMARY", raising=False)
    files = []

    def fake_ship(cmd, exit_code, fail=False):
        path = cmd[cmd.index("--alarm-file") + 1]
        files.append(path)
        with open(path, "a", encoding="utf-8") as fh:
            fh.write(json.dumps({"key": "hts_history", "message": "invented: the append failed"}) + "\n")
            fh.write(json.dumps({"key": "hts_history_prune", "message": "invented: kept two files"}) + "\n")
            fh.write('{"key": "half a line')
        if fail:
            sys.exit(exit_code)

    ctx = us_ctx(spec, "2026_rev_25")
    monkeypatch.setattr(refresh, "run", fake_ship)
    refresh.do_ship(spec, ctx, SimpleNamespace(dry_run=True, rates_only=False))
    assert ctx["incomplete"] == {"hts_history": "invented: the append failed", "hts_history_prune": "invented: kept two files"}
    assert output.read_text().splitlines()[-1] == "incomplete=invented: the append failed | invented: kept two files"
    assert not Path(files[0]).exists()

    ctx = us_ctx(spec, "2026_rev_25")
    monkeypatch.setattr(refresh, "run", lambda cmd, exit_code: fake_ship(cmd, exit_code, fail=True))
    with pytest.raises(SystemExit):
        refresh.do_ship(spec, ctx, SimpleNamespace(dry_run=True, rates_only=False))
    assert set(ctx["incomplete"]) == {"hts_history", "hts_history_prune"}
    assert not Path(files[1]).exists()
