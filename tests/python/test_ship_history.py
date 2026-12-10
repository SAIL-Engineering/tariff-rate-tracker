"""SAIL GTX's offline HTS history on ship (sail_gtx_commit.py --history-*, refresh.py ship.history): the shipped US
export is appended in the ship's own commit; a failure of the append discards its output, raises the alarm and still
ships; an absent append script is skipped; and the prune never deletes a full US export or node map whose edition the
history does not hold, whatever happened to the append. A Basic edition is revision 0 in SAIL GTX: it ships as
2027_rev_0, and the history (SAIL's append script stores it so) names it 2027_basic.

The SAIL GTX clone is a local stand-in, its append script a stub with SAIL's contract; nothing touches the network.
"""
import hashlib
import importlib.util
import inspect
import io
import json
import subprocess
import sys
import textwrap
from pathlib import Path
from types import SimpleNamespace

import pytest

import refresh
import sail_gtx_commit as sgc
import spec as spec_mod

REPO = Path(__file__).resolve().parents[2]
D = "server/data/hts"
SCRIPT = "scripts/pea/append-hts-history.py"

# SAIL GTX's append contract, stood in: --edition YYYY_rev_N (revision 0 is YYYY_basic), --effective-date,
# --export (relative to the clone), optional --source-record; it adds <edition>.json.gz and a manifest entry. The
# "fail" mode leaves partial output behind and exits 1, as a crash mid-write would. It runs with no environment of the
# ship's, so its log path and mode are written into it; each call logs its arguments, folder, environment and flags.
STUB = textwrap.dedent("""\
    import json, os, re, sys
    args = dict(zip(sys.argv[1::2], sys.argv[2::2]))
    with open(@LOG@, "a") as fh:
        fh.write(json.dumps({"argv": sys.argv[1:], "cwd": os.getcwd(), "env": dict(os.environ),
                             "isolated": sys.flags.isolated, "home_exists": os.path.isdir(os.environ.get("HOME", ""))}) + "\\n")
    edition = re.sub(r"_rev_0$", "_basic", args["--edition"])
    history = args.get("--history-dir", "server/data/hts/history")
    manifest = json.load(open(f"{history}/manifest.json"))
    if @MODE@ == "conflict" and edition in manifest["revisions"]:
        sys.stderr.write(f"ERROR: {edition}: the history holds it with another effective date. Nothing was rewritten.\\n")
        sys.exit(3)
    open(f"{history}/{edition}.json.gz", "wb").write(b"invented snapshot")
    manifest["revisions"][edition] = {"effective_date": args["--effective-date"], "file": f"{edition}.json.gz"}
    json.dump(manifest, open(f"{history}/manifest.json", "w"))
    if @MODE@ in ("fail", "fail:" + args["--edition"]):
        sys.stderr.write("ERROR: invented failure while writing the manifest\\n")
        sys.exit(1)
    print(f"{edition}: appended")
""")


@pytest.fixture
def git_env(tmp_path, monkeypatch):
    (tmp_path / "gitconfig").write_text("")
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", str(tmp_path / "gitconfig"))
    monkeypatch.setenv("GIT_CONFIG_NOSYSTEM", "1")
    monkeypatch.setenv("SAIL_GTX_REPO_PAT", "invented-token")
    monkeypatch.delenv("GITHUB_OUTPUT", raising=False)
    monkeypatch.setattr(sgc, "_ALARM_FILE", None)
    return tmp_path


def stand_in(root: Path, *, exports=(22, 23, 24), held=(22, 23, 24), script=True, extra=(), mode="append",
             history=f"{D}/history") -> Path:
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
        (sail / history).mkdir(parents=True)
        (sail / history / "manifest.json").write_text(
            json.dumps({"revisions": {e if "_" in str(e) else f"2026_rev_{e}": {} for e in held}}))
    if script:
        (sail / SCRIPT).parent.mkdir(parents=True)
        (sail / SCRIPT).write_text(STUB.replace("@LOG@", repr(str(root / "stub.log"))).replace("@MODE@", repr(mode)))
    for cmd in (["git", "init", "-q", "-b", "production"], ["git", "add", "-A"],
                ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "seed"]):
        subprocess.run(cmd, cwd=sail, check=True)
    return sail


def ship(monkeypatch, root: Path, sail: Path, revision: int = 25, *, history=True, record=True, keep=3,
         history_dir=None, calendar=None, archive_dir=None) -> dict:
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
            where = history_dir or f"{D}/history"
            seen["files"] |= set(git("ls-files", where).split())
            try:
                seen["manifest"] = json.loads(git("show", f"HEAD:{where}/manifest.json") or "null") \
                    if f"{where}/manifest.json" in seen["files"] else None
            except ValueError:
                seen["manifest"] = None
            seen["dirty"] = git("status", "--porcelain", "--", where)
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
    if history_dir:
        argv += ["--history-dir", history_dir]
    if calendar:
        argv += ["--history-calendar", str(calendar)]
    if archive_dir:
        argv += ["--history-archive-dir", str(archive_dir)]
    monkeypatch.setattr(sys, "argv", argv)
    sgc.main()
    seen["alarms"] = [json.loads(line) for line in alarms.read_text().splitlines()] if alarms.exists() else []
    log = root / "stub.log"
    seen["stub"] = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
    return seen


def test_a_ship_appends_its_export_to_the_history_in_the_same_commit(git_env, monkeypatch):
    sail = stand_in(git_env)
    seen = ship(monkeypatch, git_env, sail)
    # The append ran in the clone, on the shipped file, at the registered date, with the download's record.
    [call] = seen["stub"]
    args = dict(zip(call["argv"][::2], call["argv"][1::2]))
    assert args["--edition"] == "2026_rev_25" and args["--effective-date"] == "2026-12-21"
    assert args["--export"] == f"{D}/hts_2026_revision_25.json"
    assert Path(args["--source-record"]).is_absolute() and args["--source-record"].endswith("hts_2026_rev_25.json.source.json")
    assert Path(call["cwd"]).name.startswith("sail-gtx-clone-")
    # One commit: the export, its node map, the history's new snapshot and manifest, and the prune of Rev 22.
    assert seen["changes"] == {
        ("A", f"{D}/hts_2026_revision_25.json"), ("A", f"{D}/us_2026_rev_25.codes.json"),
        ("A", f"{D}/history/2026_rev_25.json.gz"), ("M", f"{D}/history/manifest.json"),
        ("D", f"{D}/hts_2026_revision_22.json"), ("D", f"{D}/us_2026_rev_22.codes.json")}
    assert "2026_rev_25" in seen["manifest"]["revisions"]
    assert seen["alarms"] == [] and seen["dirty"] == ""


def test_the_append_script_sees_none_of_the_ships_secrets(git_env, monkeypatch):
    for name in ("SUPABASE_SERVICE_ROLE_KEY", "RAILWAY_TOKEN", "VERCEL_TOKEN", "PINECONE_API_KEY",
                 "SAIL_GTX_API_AUTH_TOKEN", "GITHUB_ENV", "PYTHONPATH"):
        monkeypatch.setenv(name, f"invented-{name.lower()}")
    monkeypatch.setenv("GITHUB_OUTPUT", str(git_env / "github_output"))
    sail = stand_in(git_env)
    seen = ship(monkeypatch, git_env, sail)
    [call] = seen["stub"]
    # Only PATH, a UTF-8 locale, no bytecode and a HOME of its own; Python runs it isolated (-I).
    assert set(call["env"]) == {"PATH", "LANG", "PYTHONDONTWRITEBYTECODE", "HOME"}
    assert call["env"]["LANG"] == "C.UTF-8" and call["env"]["PYTHONDONTWRITEBYTECODE"] == "1"
    assert call["env"]["HOME"] != str(Path.home()) and call["home_exists"] and not Path(call["env"]["HOME"]).exists()
    assert call["isolated"] == 1
    assert not any("invented-" in value for value in call["env"].values())
    assert "2026_rev_25" in seen["manifest"]["revisions"] and seen["alarms"] == []


CALENDAR_HEADER = "revision,effective_date,policy_effective_date,needs_review,policy_event\n"


def archives(root: Path, rows: str, present=(), records=()) -> tuple[Path, Path]:
    """The tracker's side: its revision calendar and the archive files acquire downloaded (invented bytes)."""
    calendar = root / "revision_dates.csv"
    calendar.write_text(CALENDAR_HEADER + rows)
    folder = root / "hts_archives"
    folder.mkdir()
    for edition in present:
        (folder / f"hts_{edition}.json").write_text(f'{{"edition": "{edition}"}}\n')
    for edition in records:
        (folder / f"hts_{edition}.json.source.json").write_text('{"url": "invented"}\n')
    return calendar, folder


def appended(seen: dict) -> list[tuple[str, str, str, str | None]]:
    """(edition, effective date, export, source record) of each append the stub ran, in order."""
    out = []
    for call in seen["stub"]:
        a = dict(zip(call["argv"][::2], call["argv"][1::2]))
        out.append((a["--edition"], a["--effective-date"], a["--export"], a.get("--source-record")))
    return out


def test_revisions_published_but_never_shipped_go_in_first_oldest_first(git_env, monkeypatch):
    # The history's newest is Rev 24; upstream published Rev 25 and 26, the nightly gate shipped neither, and this
    # ship is Rev 27. Rev 23 (held) and a later Rev 28 are outside the gap.
    sail = stand_in(git_env)
    calendar, folder = archives(git_env, "2026_rev_23,2026-11-10,NA,FALSE,x\n2026_rev_26,2026-12-14,NA,FALSE,\"a, b\"\n"
                                         "2026_rev_25,2026-12-11,NA,FALSE,y\n2026_rev_27,2026-12-21,NA,FALSE,z\n"
                                         "2026_rev_28,2027-01-04,NA,FALSE,later\n",
                                present=("2026_rev_25", "2026_rev_26", "2026_rev_28"), records=("2026_rev_25",))
    seen = ship(monkeypatch, git_env, sail, revision=27, calendar=calendar, archive_dir=folder)
    assert appended(seen) == [
        ("2026_rev_25", "2026-12-11", str(folder / "hts_2026_rev_25.json"), str(folder / "hts_2026_rev_25.json.source.json")),
        ("2026_rev_26", "2026-12-14", str(folder / "hts_2026_rev_26.json"), None),
        ("2026_rev_27", "2026-12-21", f"{D}/hts_2026_revision_27.json", str(git_env / "built/hts_2026_rev_27.json.source.json"))]
    assert {f"{D}/history/2026_rev_{n}.json.gz" for n in (25, 26, 27)} <= {c[1] for c in seen["changes"] if c[0] == "A"}
    assert sorted(seen["manifest"]["revisions"]) == [f"2026_rev_{n}" for n in (22, 23, 24, 25, 26, 27)]
    assert seen["alarms"] == [] and seen["dirty"] == ""


def test_a_skipped_revision_without_an_archive_file_raises_the_alarm_and_the_ship_still_commits(git_env, monkeypatch):
    sail = stand_in(git_env)
    calendar, folder = archives(git_env, "2026_rev_25,2026-12-11,NA,FALSE,\n2026_rev_26,2026-12-14,NA,FALSE,\n"
                                         "2026_rev_27,2026-12-21,NA,FALSE,\n", present=("2026_rev_25",))
    seen = ship(monkeypatch, git_env, sail, revision=27, calendar=calendar, archive_dir=folder)
    assert [a[0] for a in appended(seen)] == ["2026_rev_25", "2026_rev_27"]
    assert ("A", f"{D}/hts_2026_revision_27.json") in seen["changes"]
    assert sorted(seen["manifest"]["revisions"]) == [f"2026_rev_{n}" for n in (22, 23, 24, 25, 27)]
    [alarm] = seen["alarms"]
    assert alarm["key"] == "hts_history_gap" and alarm["message"].startswith("US 2026_rev_27:")
    assert f"2026_rev_26 (2026-12-14): no archive file {folder / 'hts_2026_rev_26.json'}" in alarm["message"]
    assert "2026_rev_25" not in alarm["message"]
    assert "usitc_native.py download --year" in alarm["message"] and "append-hts-history.py --edition" in alarm["message"]


def test_a_skipped_revision_that_fails_or_is_not_dated_alone_stays_out(git_env, monkeypatch):
    # Rev 25's append fails after writing (its output is discarded, nothing of it lands), Rev 26's date still needs
    # review and Rev 27 has none; Rev 28 and the shipped Rev 29 go in.
    sail = stand_in(git_env, mode="fail:2026_rev_25")
    calendar, folder = archives(git_env, "2026_rev_25,2026-12-11,NA,FALSE,\n2026_rev_26,2026-12-14,NA,TRUE,\n"
                                         "2026_rev_27,NA,NA,FALSE,\n2026_rev_28,2026-12-18,NA,FALSE,\n",
                                present=("2026_rev_25", "2026_rev_26", "2026_rev_27", "2026_rev_28"))
    seen = ship(monkeypatch, git_env, sail, revision=29, calendar=calendar, archive_dir=folder)
    assert [a[0] for a in appended(seen)] == ["2026_rev_25", "2026_rev_28", "2026_rev_29"]
    assert sorted(seen["manifest"]["revisions"]) == [f"2026_rev_{n}" for n in (22, 23, 24, 28, 29)]
    assert f"{D}/history/2026_rev_25.json.gz" not in seen["files"] and seen["dirty"] == ""
    [alarm] = seen["alarms"]
    assert "2026_rev_25 (2026-12-11): ERROR: invented failure" in alarm["message"]
    assert "2026_rev_26 (2026-12-14): its date in revision_dates.csv still needs review" in alarm["message"]
    assert "2026_rev_27 (undated): revision_dates.csv gives it no effective date" in alarm["message"]


def test_the_archive_file_is_named_as_the_tracker_downloads_it():
    import usitc_native
    for edition in ("2026_rev_14", "2027_basic"):
        assert Path(sgc._archive_file("data/hts_archives", edition)).name == usitc_native.build_local_path(edition).name


def test_one_history_dir_for_the_script_the_commit_and_the_prune_guard(git_env, monkeypatch):
    # The history lives elsewhere than the default: the script writes there, the commit takes it from there, and the
    # prune guard reads that manifest (the default path does not exist, so reading it would keep Rev 22 and alarm).
    other = "server/data/other-history"
    sail = stand_in(git_env, history=other)
    seen = ship(monkeypatch, git_env, sail, history_dir=other)
    [call] = seen["stub"]
    assert call["argv"][call["argv"].index("--history-dir") + 1] == other
    assert seen["changes"] == {
        ("A", f"{D}/hts_2026_revision_25.json"), ("A", f"{D}/us_2026_rev_25.codes.json"),
        ("A", f"{other}/2026_rev_25.json.gz"), ("M", f"{other}/manifest.json"),
        ("D", f"{D}/hts_2026_revision_22.json"), ("D", f"{D}/us_2026_rev_22.codes.json")}
    assert seen["alarms"] == [] and seen["dirty"] == ""
    assert not (sail / D / "history").exists()


def test_a_history_failure_discards_its_output_alarms_and_still_ships(git_env, monkeypatch):
    sail = stand_in(git_env, mode="fail")
    seen = ship(monkeypatch, git_env, sail)
    # The revision shipped (and Rev 22, which the history holds, was pruned); nothing of the failed append is in the
    # commit or left in the clone.
    assert seen["changes"] == {
        ("A", f"{D}/hts_2026_revision_25.json"), ("A", f"{D}/us_2026_rev_25.codes.json"),
        ("D", f"{D}/hts_2026_revision_22.json"), ("D", f"{D}/us_2026_rev_22.codes.json")}
    assert sorted(seen["manifest"]["revisions"]) == ["2026_rev_22", "2026_rev_23", "2026_rev_24"]
    assert f"{D}/history/2026_rev_25.json.gz" not in seen["files"] and seen["dirty"] == ""
    [alarm] = seen["alarms"]
    assert alarm["key"] == "hts_history"
    assert "2026_rev_25" in alarm["message"] and "invented failure while writing the manifest" in alarm["message"]
    assert "append-hts-history.py --catch-up" in alarm["message"]


def test_an_edition_the_history_already_holds_otherwise_is_not_called_shipped_without_it(git_env, monkeypatch):
    # Rev 24 shipped again with a corrected date: the history keeps what it holds, and the alarm says so, with the
    # manual correction; the ship never passes --correct-date itself.
    sail = stand_in(git_env, mode="conflict")
    seen = ship(monkeypatch, git_env, sail, revision=24)
    [call] = seen["stub"]
    assert "--correct-date" not in call["argv"]
    [alarm] = seen["alarms"]
    assert alarm["key"] == "hts_history"
    assert "already holds it" in alarm["message"] and "shipped without it" not in alarm["message"]
    assert (f"append-hts-history.py --edition 2026_rev_24 --effective-date 2026-12-21 --export "
            f"{D}/hts_2026_revision_24.json --correct-date") in alarm["message"]


def test_a_missing_script_is_skipped_and_the_prune_still_keeps_what_the_history_lacks(git_env, monkeypatch, capsys):
    # This SAIL GTX branch predates the append script; its history holds Rev 21 but not Rev 22.
    sail = stand_in(git_env, exports=(21, 22, 23, 24), held=(21, 23, 24), script=False,
                    extra=[f"ca_2026_revision_{n}.json" for n in (1, 2, 3, 4, 5)])
    seen = ship(monkeypatch, git_env, sail)
    assert "is not in the SAIL GTX clone" in capsys.readouterr().out
    assert seen["stub"] == []
    assert seen["changes"] == {
        ("A", f"{D}/hts_2026_revision_25.json"), ("A", f"{D}/us_2026_rev_25.codes.json"),
        ("D", f"{D}/hts_2026_revision_21.json"), ("D", f"{D}/us_2026_rev_21.codes.json"),
        # Another jurisdiction's series is not the history's business: it prunes as before.
        ("D", f"{D}/ca_2026_revision_1.json"), ("D", f"{D}/ca_2026_revision_2.json")}
    assert {f"{D}/hts_2026_revision_22.json", f"{D}/us_2026_rev_22.codes.json"} <= seen["files"]
    [alarm] = seen["alarms"]
    assert alarm["key"] == "hts_history_prune" and alarm["message"].startswith("US: kept 2 file(s)")
    assert "hts_2026_revision_22.json" in alarm["message"] and "us_2026_rev_22.codes.json" in alarm["message"]
    assert "does not hold 2026_rev_22" in alarm["message"]


def test_without_a_history_manifest_no_us_export_is_pruned(git_env, monkeypatch):
    sail = stand_in(git_env, exports=(21, 22, 23, 24), held=None, script=False)
    seen = ship(monkeypatch, git_env, sail, history=False)
    assert seen["changes"] == {("A", f"{D}/hts_2026_revision_25.json"), ("A", f"{D}/us_2026_rev_25.codes.json")}
    [alarm] = seen["alarms"]
    assert alarm["key"] == "hts_history_prune" and "2026_rev_21, 2026_rev_22" in alarm["message"]
    assert "manifest.json is not readable" in alarm["message"]


def test_another_jurisdictions_leg_leaves_the_us_files_alone_and_raises_no_us_alarm(git_env, monkeypatch):
    # A CA leg ships into the same directory; the history lacks Rev 21 and 22. The CA series prunes as before; the US
    # files are the US leg's to prune, under its guard and its own name.
    sail = stand_in(git_env, exports=(21, 22, 23, 24), held=(23, 24), script=False,
                    extra=[f"ca_2026_revision_{n}.json" for n in (1, 2, 3, 4, 5)])
    built = git_env / "built"
    built.mkdir()
    (built / "ca_2026_revision_6.json").write_text("{}\n")
    real_run = sgc._run
    seen = {}

    def local_run(cmd, cwd=None):
        cmd = [sail.as_uri() if str(c).startswith("https://") else c for c in cmd]
        out = real_run(cmd, cwd=cwd)
        if cmd[:2] == ["git", "commit"]:
            seen["changes"] = {tuple(line.split("\t")) for line in subprocess.run(
                ["git", "show", "--no-renames", "--name-status", "--format=", "HEAD"], cwd=cwd,
                capture_output=True, text=True, check=True).stdout.splitlines() if line}
        return out

    monkeypatch.setattr(sgc, "_run", local_run)
    alarms = git_env / "alarms.jsonl"
    monkeypatch.setattr(sys, "argv", [
        "sail_gtx_commit.py", "--owner", "o", "--repo", "r", "--branch", "production",
        "--source", str(built / "ca_2026_revision_6.json"), "--dest-path", f"{D}/ca_2026_revision_6.json",
        "--prune-keep", "3", "--commit-message", "ca 6", "--alarm-file", str(alarms), "--dry-run"])
    sgc.main()
    assert seen["changes"] == {
        ("A", f"{D}/ca_2026_revision_6.json"),
        ("D", f"{D}/ca_2026_revision_1.json"), ("D", f"{D}/ca_2026_revision_2.json"), ("D", f"{D}/ca_2026_revision_3.json")}
    assert not alarms.exists()


@pytest.mark.parametrize("manifest", ["[]", '"revisions"', '{"revisions": ["2026_rev_21"]}', "{"],
                         ids=["list", "string", "revisions-a-list", "truncated"])
def test_a_malformed_manifest_keeps_every_us_file_and_raises_the_alarm(git_env, monkeypatch, manifest):
    sail = stand_in(git_env, exports=(21, 22, 23, 24), held=None, script=False)
    (sail / D / "history").mkdir()
    (sail / D / "history" / "manifest.json").write_text(manifest)
    subprocess.run(["git", "add", "-A"], cwd=sail, check=True)
    subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "bad"],
                   cwd=sail, check=True)
    seen = ship(monkeypatch, git_env, sail, history=False)
    assert seen["changes"] == {("A", f"{D}/hts_2026_revision_25.json"), ("A", f"{D}/us_2026_rev_25.codes.json")}
    [alarm] = seen["alarms"]
    assert alarm["key"] == "hts_history_prune" and "2026_rev_21, 2026_rev_22" in alarm["message"]
    assert "history/manifest.json" in alarm["message"]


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
    removed = sgc._prune_old_revisions(str(tmp_path), [f"{D}/hts_2027_revision_3.json"], keep=3)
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


@pytest.mark.parametrize("revision, edition, export", [
    ("2026_rev_25", "2026_rev_25", "hts_2026_revision_25.json"),
    ("2027_basic", "2027_rev_0", "hts_2027_revision_0.json"),
], ids=["revision", "basic-edition"])
def test_the_ship_step_passes_the_history_its_edition_date_export_and_record(tmp_path, monkeypatch, revision, edition, export):
    monkeypatch.delenv("GITHUB_OUTPUT", raising=False)
    spec = us_spec(monkeypatch, tmp_path)
    ctx = us_ctx(spec, revision)
    calls = []
    monkeypatch.setattr(refresh, "run", lambda cmd, exit_code: calls.append(cmd))
    refresh.do_ship(spec, ctx, SimpleNamespace(dry_run=True, rates_only=False))
    cmd = calls[0]
    arg = lambda name: cmd[cmd.index(name) + 1]
    assert arg("--history-script") == "scripts/pea/append-hts-history.py"
    # SAIL GTX's number for the revision: a Basic edition is 0 there (its script stores it as YYYY_basic).
    assert arg("--history-edition") == edition
    assert arg("--history-effective-date") == "2027-01-01"
    assert arg("--history-export") == arg("--dest-path") == f"server/data/hts/{export}"
    assert arg("--history-source-record") == ctx["dataset_json"] + ".source.json"
    assert arg("--history-dir") == "server/data/hts/history"
    assert arg("--history-calendar") == "config/revision_dates.csv" and arg("--history-archive-dir") == "data/hts_archives"
    assert cmd.index("--history-script") < cmd.index("--prune-keep")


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


# ─── the retrieval record: what the tracker writes, as SAIL GTX checks it ────────────

def sail_rules():
    """SAIL GTX's check_source, copied into fixtures/sail_check_source.py with the hash both repositories pin."""
    spec = importlib.util.spec_from_file_location("sail_check_source", Path(__file__).parent / "fixtures/sail_check_source.py")
    rules = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(rules)
    return rules


class _Response(io.BytesIO):
    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()


def test_the_retrieval_record_the_tracker_writes_passes_sail_gtxs_check(tmp_path, monkeypatch):
    rules = sail_rules()
    text = inspect.getsource(rules.check_source) + "OFFICIAL_HOSTS = " + repr(rules.OFFICIAL_HOSTS) + "\n"
    assert hashlib.sha256(text.encode()).hexdigest() == rules.SAIL_CHECK_SOURCE_SHA256, \
        "fixtures/sail_check_source.py is not the copy both repositories pin"
    import usitc_native as u
    body = b'[{"htsno": "0101", "indent": "0", "description": "invented"}]'
    monkeypatch.setattr(u.urllib.request, "urlopen", lambda url, timeout=300: _Response(body))
    # The archive file, and the live export of the current release the download falls back to before USITC posts it.
    for url in (u.build_download_url("2026_rev_99", "json", overrides={}), u.CURRENT_EXPORT_URL):
        dest = tmp_path / "hts_2026_rev_99.json"
        assert u.download_hts_file(url, dest, "json", min_size_mb=0)
        record = json.loads(u.source_record_path(dest).read_text(encoding="utf-8"))
        rules.check_source("2026_rev_99", dest.read_bytes(), record)
    # A record that does not name these bytes is what SAIL GTX refuses.
    for drift in ({"sha256": None}, {"bytes": str(len(body))}, {"retrieved_at": "2026-12-21 05:00"}, {"url": "http://www.usitc.gov/x"}):
        with pytest.raises(rules.HistoryError):
            rules.check_source("2026_rev_99", body, {**record, **drift})
