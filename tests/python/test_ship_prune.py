"""sail_gtx_commit._prune_old_revisions: newest N per series, by number, and
language variants pruned with their own series instead of outliving it."""
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts" / "hts_automation"))

import sail_gtx_commit as sgc  # noqa: E402

NAMES = [
    "tw_2026_revision_729.json", "tw_2026_revision_910.json",
    "tw_2026_revision_1029.json", "tw_2026_revision_1106.json",
    "tw_2026_revision_729.zh.json", "tw_2026_revision_910.zh.json",
    "tw_2026_revision_1029.zh.json", "tw_2026_revision_1106.zh.json",
    "eu_2026_revision_9.json", "eu_2026_revision_10.json", "eu_2026_revision_11.json",
    "eu_2026_revision_9.de.json", "eu_2026_revision_11.de.json",
    "vn_2026_revision_405.vi.json", "vn_2026_revision_405.json",
]


def test_prunes_by_number_and_takes_language_variants_along(tmp_path):
    data = tmp_path / "server" / "data" / "hts"
    data.mkdir(parents=True)
    for n in NAMES:
        (data / n).write_text("{}")
    for cmd in (["git", "init", "-q"], ["git", "add", "-A"],
                ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid",
                 "commit", "-q", "-m", "seed"]):
        subprocess.run(cmd, cwd=tmp_path, check=True)
    removed = sgc._prune_old_revisions(str(tmp_path), ["server/data/hts/x.json"], keep=2)
    left = sorted(p.name for p in data.iterdir())
    assert sorted(Path(r).name for r in removed) == sorted([
        "tw_2026_revision_729.json", "tw_2026_revision_910.json",
        "tw_2026_revision_729.zh.json", "tw_2026_revision_910.zh.json",
        "eu_2026_revision_9.json"])
    assert "eu_2026_revision_9.de.json" in left       # keep=2 of the de series
    assert {"vn_2026_revision_405.json", "vn_2026_revision_405.vi.json"} <= set(left)


def test_a_ship_keeps_every_chapter99_notes_file_and_still_prunes_the_rest(tmp_path, monkeypatch):
    """A real ship (sail_gtx_commit.main, --prune-keep 3) of revision 25 into a stand-in for SAIL GTX: the five Chapter 99
    notes files there afterwards, a Basic edition's among them, all stay (they are never pruned); the datasets and
    node indexes still prune to the newest 3."""
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", str(tmp_path / "gitconfig"))
    (tmp_path / "gitconfig").write_text("")
    monkeypatch.setenv("GIT_CONFIG_NOSYSTEM", "1")
    monkeypatch.setenv("SAIL_GTX_REPO_PAT", "invented-token")
    sail = tmp_path / "sail"
    data = sail / "server" / "data" / "hts"
    data.mkdir(parents=True)
    notes = ["us_2026_basic.ch99_notes.json"] + [f"us_2026_rev_{n}.ch99_notes.json" for n in (22, 23, 24)]
    for name in notes + [f"hts_2026_revision_{n}.json" for n in (21, 22, 23, 24)] \
            + [f"us_2026_rev_{n}.codes.json" for n in (21, 22, 23, 24)]:
        (data / name).write_text("{}\n")
    # SAIL GTX's offline HTS history holds the revisions the prune removes (test_ship_history.py: what it keeps when not).
    (data / "history").mkdir()
    (data / "history" / "manifest.json").write_text(
        '{"revisions": {"2026_rev_21": {}, "2026_rev_22": {}, "2026_rev_23": {}, "2026_rev_24": {}}}\n')
    for cmd in (["git", "init", "-q", "-b", "production"], ["git", "add", "-A"],
                ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "seed"]):
        subprocess.run(cmd, cwd=sail, check=True)
    built = tmp_path / "built"
    built.mkdir()
    for name in ("hts_2026_revision_25.json", "us_2026_rev_25.codes.json", "us_2026_rev_25.ch99_notes.json"):
        (built / name).write_text('{"rev": 25}\n')

    trees = []
    real_run = sgc._run

    def local_run(cmd, cwd=None):
        cmd = [sail.as_uri() if str(c).startswith("https://") else c for c in cmd]
        out = real_run(cmd, cwd=cwd)
        if cmd[:2] == ["git", "commit"]:
            trees.append(subprocess.run(["git", "ls-files", "server/data/hts"], cwd=cwd, capture_output=True,
                                        text=True, check=True).stdout.split())
        return out

    monkeypatch.setattr(sgc, "_run", local_run)
    d = "server/data/hts"
    monkeypatch.setattr(sys, "argv", [
        "sail_gtx_commit.py", "--owner", "o", "--repo", "r", "--branch", "production",
        "--source", str(built / "hts_2026_revision_25.json"), "--dest-path", f"{d}/hts_2026_revision_25.json",
        "--also", f"{built / 'us_2026_rev_25.codes.json'}:{d}/us_2026_rev_25.codes.json",
        "--also", f"{built / 'us_2026_rev_25.ch99_notes.json'}:{d}/us_2026_rev_25.ch99_notes.json",
        "--prune-keep", "3", "--commit-message", "rev 25", "--dry-run"])
    sgc.main()

    left = {Path(f).name for f in trees[0]}
    assert sorted(n for n in left if n.endswith(".ch99_notes.json")) == sorted(notes + ["us_2026_rev_25.ch99_notes.json"])
    assert sorted(n for n in left if n.startswith("hts_")) == [f"hts_2026_revision_{n}.json" for n in (23, 24, 25)]
    assert sorted(n for n in left if n.endswith(".codes.json")) == [f"us_2026_rev_{n}.codes.json" for n in (23, 24, 25)]
