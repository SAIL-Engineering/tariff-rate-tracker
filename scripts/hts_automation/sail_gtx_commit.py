#!/usr/bin/env python3
"""
sail_gtx_commit.py — copy the new HTS JSON dataset into the sail-gtx-prerelease
repo and push to the production branch.

Idempotent: if the destination file already exists with identical bytes,
the script exits 0 without committing. Otherwise it commits with a generated
message and pushes to the production branch specified by `--branch`.

Authentication uses HTTPS basic-auth with the PAT — we clone using the URL
form `https://x-access-token:<PAT>@github.com/<owner>/<repo>.git` so no
git config or ~/.netrc setup is required on the runner.

Environment:
  SAIL_GTX_REPO_PAT     Fine-grained PAT with contents:write on sail-gtx-prerelease
  GIT_USER_NAME         Optional, defaults to 'sail-gtx-bot'
  GIT_USER_EMAIL        Optional, defaults to 'sail-gtx-bot@users.noreply.github.com'

Usage:
  python sail_gtx_commit.py \
      --owner SAIL-Engineering --repo sail-gtx-prerelease \
      --branch illegal-transshipment \
      --source data/hts_archives/hts_2026_revision_8.json \
      --dest-path server/data/hts/hts_2026_revision_8.json \
      --dest-path public/data/hts-explorer/hts_2026_revision_8.json \
      --tag-name hts-2026-rev8 \
      --commit-message "chore: HTS 2026 Rev 8 dataset (effective 2026-05-22)"

Pass --dest-path more than once to write the same source to several locations in
a single commit.

AS OF 2026-07-27 there is only ONE destination: server/data/hts/.
`public/data/hts-explorer/hts_*.json` used to be a second committed copy of the
same bytes; it is now gitignored and generated at dev/build time by
vite/htsManifestPlugin.ts, which copies the LATEST revision out of
server/data/hts/ and writes the sibling manifest.json the SPA fetches. Both
consumers only ever read one revision at a time, so committing every revision
twice was duplicating ~107 MB and shipping ~97 MB of never-fetched JSON to
Vercel on every deploy.

--dest-path remains repeatable, and --prune-keep bounds how many revisions
accumulate in each destination directory.

The offline HTS history (--history-*): after copying the files and before
pruning, SAIL GTX's own scripts/pea/append-hts-history.py runs in the clone, with
none of this run's environment, and adds the shipped US export to
server/data/hts/history, in the same commit. First, oldest first, it adds each US
revision the calendar dates after the history's newest edition that no ship
carried (the nightly gate ships only the newest), from the tracker's downloaded
archive file and its retrieval record. Its absence skips the step with a log
line; a failure discards what that edition left in the clone, raises the alarm
(--alarm-file, which refresh.py turns into record_incomplete) and the ship goes
on, as it does when a skipped revision has no archive file. Pruning never deletes a full US export
or node map whose edition that history's manifest does not hold: the file stays
and the alarm is raised, so a revision is never lost from SAIL GTX.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile


def _env(name: str, required: bool = True, default: str = "") -> str:
    v = os.environ.get(name, default).strip()
    if not v and required:
        sys.exit(f"ERROR: env var {name} is required")
    return v


# Secret strings (e.g. the PAT, which is embedded in the clone URL) to scrub from
# anything we echo — otherwise a live token lands in terminal scrollback / CI logs.
_SECRETS: list[str] = []


def _redact(text: str) -> str:
    for s in _SECRETS:
        if s:
            text = text.replace(s, "***")
    return text


def _run(cmd: list[str], cwd: str | None = None) -> str:
    print(f"$ {_redact(' '.join(cmd))}", flush=True)
    r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    if r.stdout:
        print(_redact(r.stdout), end="", flush=True)
    if r.returncode != 0:
        sys.stderr.write(_redact(r.stderr))
        sys.exit(f"ERROR: command failed (rc={r.returncode})")
    return r.stdout


def _sha256_of_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(8192), b""):
            h.update(chunk)
    return h.hexdigest()


# Datasets. The legacy US name carries no jurisdiction (hts_2026_revision_17
# .json); every other jurisdiction (and, eventually, the US too) uses the
# prefixed form (ca_2026_revision_1.json). Both regexes feed ONE per-
# jurisdiction series map so one jurisdiction's datasets can never evict
# another's — the exact bug the unprefixed regex had once CA started shipping.
_REV_FILE_RE = re.compile(r"^([a-z]{2})_(\d{4})_revision_(\d+)\.json$")
_LEGACY_REV_FILE_RE = re.compile(r"^hts_(\d{4})_revision_(\d+)\.json$")  # => "us"
# Language variants of a dataset (ch_2026_revision_901.de.json,
# vn_2026_revision_405.vi.json). Each language is its own series, so a variant
# leaves with the revision it belongs to instead of outliving it.
_REV_LANG_FILE_RE = re.compile(r"^([a-z]{2})_(\d{4})_revision_(\d+)\.([a-z]{2})\.json$")
# Node index emitted by build_hts_corpus.py, e.g. us_2026_rev_13.codes.json.
_CODES_FILE_RE = re.compile(r"^([a-z]{2})_(\d{4})_rev_(\d+)\.codes\.json$")
# Derived duty rates: the per-revision index file plus its chapter directory.
_RATES_INDEX_RE = re.compile(r"^([a-z]{2})_(\d{4})_rev_(\d+)\.rates\.index\.json$")
_RATES_DIR_RE = re.compile(r"^([a-z]{2})_(\d{4})_rev_(\d+)\.rates$")
# Chapter 99 U.S. notes (us_<revision>.ch99_notes.json) match none of these on purpose: they are never pruned
# (retention decision 2026-12-09), so the post-entry audit reads the notes of every revision it was ever shipped.


# Where alarms go for the caller (refresh.py do_ship reads it and raises each through record_incomplete): one JSON
# object per line, {"key": ..., "message": ...}. Unset when run by hand; alarms are printed either way.
_ALARM_FILE: str | None = None


def _alarm(key: str, message: str) -> None:
    """A part of this ship that did not happen. The ship goes on; the caller raises the workflow's alarm."""
    message = " ".join(message.split())
    print(f"ALARM ({key}): {_redact(message)}", flush=True)
    if _ALARM_FILE:
        with open(_ALARM_FILE, "a", encoding="utf-8") as fh:
            fh.write(json.dumps({"key": key, "message": _redact(message)}) + "\n")


def _history_edition(year: int, number: int) -> str:
    """The offline HTS history's id for a revision SAIL GTX numbers (year, number): revision 0 is the Basic edition."""
    return f"{year}_basic" if number == 0 else f"{year}_rev_{number}"


# SAIL GTX's offline HTS history in the clone (--history-dir): the append script writes it, the prune guard reads it.
HISTORY_DIR = "server/data/hts/history"


def _history_editions(workdir: str, history_dir: str) -> tuple[set[str], str | None]:
    """The editions SAIL GTX's offline HTS history holds (<history_dir>/manifest.json in the clone), and why none when
    unreadable."""
    shown = f"{history_dir.rstrip('/')}/manifest.json"
    try:
        with open(os.path.join(workdir, shown), encoding="utf-8") as fh:
            manifest = json.load(fh)
    except (OSError, ValueError) as exc:
        return set(), f"{shown} is not readable ({type(exc).__name__})"
    # Any other shape (a list, a string, revisions that are not an object) holds nothing: every US file is kept.
    revisions = manifest.get("revisions") if isinstance(manifest, dict) else None
    if not isinstance(revisions, dict):
        return set(), f"{shown} lists no revisions"
    return set(revisions), None


def _is_us_guarded(name: str) -> bool:
    """A full US export (hts_Y_revision_N.json, us_Y_revision_N.json) or US node map (us_Y_rev_N.codes.json): the files
    the prune keeps until the offline HTS history holds their edition."""
    m = _REV_FILE_RE.match(name) or _CODES_FILE_RE.match(name)
    return bool(_LEGACY_REV_FILE_RE.match(name) or (m and m.group(1) == "us"))


def _git_quiet(cmd: list[str], cwd: str) -> None:
    """A clean-up git command whose failure must not stop the ship (nothing it touches is staged)."""
    r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    if r.returncode != 0:
        print(f"warning: {' '.join(cmd)} failed: {_redact(r.stderr.strip())}", flush=True)


def _appender_env(home: str) -> dict[str, str]:
    """The whole environment SAIL GTX's append script runs with. It is code from SAIL GTX's branch, so it sees none of
    this run's secrets (SAIL_GTX_REPO_PAT, the Supabase, Railway, Vercel and Pinecone keys, GITHUB_OUTPUT, GITHUB_ENV):
    only PATH, a UTF-8 locale, no bytecode, and a HOME of its own that is removed after it."""
    return {"PATH": os.environ.get("PATH") or os.defpath, "LANG": "C.UTF-8", "PYTHONDONTWRITEBYTECODE": "1", "HOME": home}


def _edition_key(edition: str) -> tuple[int, int] | None:
    """Where an edition (YYYY_basic, YYYY_rev_N; YYYY_rev_0 is the Basic edition) falls in edition order; None for any
    other name."""
    m = re.fullmatch(r"(\d{4})_(?:basic|rev_(\d+))", (edition or "").strip())
    return (int(m.group(1)), int(m.group(2) or 0)) if m else None


def _unshipped_editions(workdir: str, args) -> tuple[list[tuple[str, str | None, str | None]], str | None]:
    """The US editions the calendar (--history-calendar, the tracker's config/revision_dates.csv) lists after the
    history's newest edition and before this one, oldest first: revisions upstream published that no ship carried
    (the nightly gate ships only the newest). Each comes with its effective date and why it cannot be appended (None
    when it can); the second value says why the calendar could not be read."""
    this = _edition_key(args.history_edition)
    held, unreadable = _history_editions(workdir, args.history_dir)
    keys = [k for k in map(_edition_key, held) if k]
    if unreadable or this is None or not keys:
        return [], None  # the append of this revision raises what is wrong with the history
    newest = max(keys)
    try:
        with open(args.history_calendar, newline="", encoding="utf-8-sig") as fh:
            rows = list(csv.DictReader(fh))
    except (OSError, csv.Error, UnicodeDecodeError) as exc:
        return [], f"{args.history_calendar} is not readable ({type(exc).__name__})"
    found: dict[tuple[int, int], tuple[str, str | None, str | None]] = {}
    for row in rows:
        edition = (row.get("revision") or "").strip()
        key = _edition_key(edition)
        if key is None or not newest < key < this:
            continue
        date = (row.get("effective_date") or "").strip()
        if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", date):
            found[key] = (edition, None, "revision_dates.csv gives it no effective date")
        elif (row.get("needs_review") or "").strip().upper() == "TRUE":
            found[key] = (edition, date, "its date in revision_dates.csv still needs review")
        else:
            found[key] = (edition, date, None)
    return [found[k] for k in sorted(found)], None


def _archive_file(archive_dir: str, edition: str) -> str:
    """The tracker's download of an edition, as usitc_native.build_local_path names it: <dir>/hts_<edition>.json."""
    return os.path.join(archive_dir, f"hts_{edition}.json")


def _stage_history(workdir: str, history: str) -> str | None:
    """Stage the history as an append left it, so a later failure goes back only this far; why not, when git refuses."""
    added = subprocess.run(["git", "add", "--", history], cwd=workdir, capture_output=True, text=True)
    return None if added.returncode == 0 else f"git add failed: {_redact(added.stderr.strip())}"


def _discard_history(workdir: str, history: str) -> None:
    """Drop what a failed append left: the history's files back as last staged, the files it added removed."""
    tracked = subprocess.run(["git", "ls-files", "--", history], cwd=workdir, capture_output=True, text=True)
    if tracked.stdout.strip():
        _git_quiet(["git", "checkout", "--", history], workdir)
    _git_quiet(["git", "clean", "-fdq", "--", history], workdir)


def _append_edition(workdir: str, args, env: dict[str, str], edition: str, effective_date: str, export: str,
                    record: str | None) -> tuple[int | None, str | None]:
    """Run the append script in the clone for one edition and stage what it wrote: (exit code, why it did not go in),
    (0, None) when it did. Its output is discarded when it did not."""
    script = os.path.join(workdir, args.history_script)
    # -I: isolated (no PYTHON* variables, no user site, the script's own folder not put on sys.path; the append script
    # adds its folder itself). -B: no bytecode written into the clone.
    cmd = [sys.executable, "-I", "-B", script, "--edition", edition, "--effective-date", effective_date,
           "--export", export, "--history-dir", args.history_dir]
    if record:
        cmd += ["--source-record", record]
    print(f"$ {_redact(' '.join(cmd))}", flush=True)
    code, problem = None, None
    try:
        r = subprocess.run(cmd, cwd=workdir, capture_output=True, text=True, timeout=600, env=env)
        code = r.returncode
        if r.stdout:
            print(_redact(r.stdout), end="", flush=True)
        if r.returncode != 0:
            said = [line.strip() for line in (r.stderr or "").splitlines() if line.strip()]
            sys.stderr.write(_redact(r.stderr or ""))
            problem = _redact(said[-1]) if said else f"exit {r.returncode}"
    except subprocess.TimeoutExpired as exc:
        problem = f"it ran past {exc.timeout:g} seconds and was stopped"
    except Exception as exc:  # noqa: BLE001 - the isolation boundary: nothing here may stop the ship
        problem = f"{type(exc).__name__}: {exc}"
    problem = problem or _stage_history(workdir, args.history_dir)
    if problem:
        _discard_history(workdir, args.history_dir)
    return code, problem


def _extend_history(workdir: str, args) -> list[str]:
    """Run SAIL GTX's append script in the clone, oldest first: for each US revision published after the history's
    newest edition that no ship carried, from the tracker's archive file and its retrieval record (nothing is
    downloaded here), then for the shipped export. Returns the history paths to commit.

    Absent script: skipped with a log line. Each edition goes in whole or not at all: a failed append's output is
    discarded and the editions before it stay. An edition that does not go in raises the alarm; the ship goes on."""
    script = os.path.join(workdir, args.history_script)
    if not os.path.isfile(script):
        print(f"history: {args.history_script} is not in the SAIL GTX clone; "
              f"the offline HTS history is not extended this ship", flush=True)
        return []
    history = args.history_dir
    unshipped, unreadable = _unshipped_editions(workdir, args) if args.history_calendar else ([], None)
    gaps: list[str] = []
    home = tempfile.mkdtemp(prefix="sail-history-home-")
    try:
        env = _appender_env(home)
        for edition, date, why in unshipped:
            archive = _archive_file(args.history_archive_dir or "", edition)
            if why is None and not (args.history_archive_dir and os.path.isfile(archive)):
                why = f"no archive file {archive}" if args.history_archive_dir else "no archive folder was given"
            if why is None:
                print(f"history: {edition} was published after the history's newest edition and never shipped; "
                      f"appending it from {archive}", flush=True)
                record = archive + ".source.json"
                _, why = _append_edition(workdir, args, env, edition, date, os.path.abspath(archive),
                                         os.path.abspath(record) if os.path.isfile(record) else None)
            if why:
                gaps.append(f"{edition} ({date or 'undated'}): {why[:200]}")
        record = args.history_source_record
        if not (record and os.path.isfile(record)):
            print(f"history: no retrieval record for the export ({record or 'none given'}); "
                  f"the snapshot records the export's own hash and a null retrieval time", flush=True)
            record = None
        code, problem = _append_edition(workdir, args, env, args.history_edition, args.history_effective_date,
                                        args.history_export, os.path.abspath(record) if record else None)
    finally:
        shutil.rmtree(home, ignore_errors=True)
    if unreadable:
        _alarm("hts_history_gap", (
            f"US {args.history_edition}: the revisions published since SAIL GTX's offline HTS history's newest edition "
            f"were not looked for: {unreadable}."))
    if gaps:
        archive_dir = args.history_archive_dir or "data/hts_archives"
        _alarm("hts_history_gap", (
            f"US {args.history_edition}: SAIL GTX's offline HTS history lacks {len(gaps)} revision(s) published after "
            f"its newest edition that no ship carried: {'; '.join(gaps)}. Until each is added, the audit reads entries "
            f"dated in its window under the revision before it. To add one: in the tariff-rate tracker, "
            f"`python3 scripts/hts_automation/usitc_native.py download --year <year>`; then in SAIL GTX, "
            f"`python3 scripts/pea/append-hts-history.py --edition <edition> --effective-date <date> "
            f"--export <tariff-rate-tracker>/{archive_dir}/hts_<edition>.json "
            f"--source-record <tariff-rate-tracker>/{archive_dir}/hts_<edition>.json.source.json`."))
    if problem and code == 3:
        # The script's conflict exit: the history already holds this edition, with other rows or another date. It is
        # not missing from SAIL GTX; it is held as it was, and only a person rewrites it.
        _alarm("hts_history", (
            f"{args.history_edition}: SAIL GTX's offline HTS history already holds it, with other rows or another "
            f"effective date than this ship's {args.history_effective_date} ({problem[:300]}). Nothing was rewritten: "
            f"the history keeps the edition as it holds it, and the prune treats it as held. If "
            f"config/revision_dates.csv corrected its date, correct it by hand in SAIL GTX: `python3 "
            f"scripts/pea/append-hts-history.py --edition {args.history_edition} --effective-date "
            f"{args.history_effective_date} --export {args.history_export} --correct-date`. Other rows mean USITC "
            f"changed a published edition: review it before anything is rewritten."))
    elif problem:
        _alarm("hts_history", (
            f"{args.history_edition}: SAIL GTX's offline HTS history was not extended ({problem[:300]}). "
            f"The revision shipped without it: until the history holds it, SAIL GTX's HTS history test fails, its "
            f"invoice tariff column fill reads entries dated from {args.history_effective_date} under the revision "
            f"before it, and a later ship keeps the export rather than prune it. Once the cause is fixed, re-run the "
            f"ship, or in SAIL GTX run `python3 scripts/pea/append-hts-history.py --catch-up --calendar "
            f"<tariff-rate-tracker>/config/revision_dates.csv`."))
    staged = subprocess.run(["git", "diff", "--cached", "--quiet", "--", history], cwd=workdir)
    if staged.returncode == 1:
        return [history]
    if problem is None:
        print(f"history: {history} already holds {args.history_edition}; nothing to commit", flush=True)
    return []


def _prune_old_revisions(workdir: str, dest_paths: list[str], keep: int, history_dir: str = HISTORY_DIR) -> list[str]:
    """Delete all but the `keep` most recent revision datasets in each directory
    touched by this commit, staging the deletions so they land atomically with
    the new file.

    Ordering is by (year, revision) parsed from the filename — NOT lexical, which
    would sort revision_9 after revision_10. Chapter 99 notes files are never
    pruned: no pattern here matches them.

    A full US export (hts_Y_revision_N.json) or US node map (us_Y_rev_N.codes.json)
    is pruned only when SAIL GTX's offline HTS history (<history_dir>/manifest.json,
    the --history-dir the append script writes) holds its edition. Otherwise it stays, and the alarm says which and why: once
    deleted, that revision would be gone from SAIL GTX. Only a ship of US files prunes
    them: another jurisdiction's leg, whose files share the directory, leaves them to
    the US leg and never raises the US alarm under its own name."""
    removed: list[str] = []
    ships_us = any(_is_us_guarded(os.path.basename(d)) for d in dest_paths)
    for directory in sorted({os.path.dirname(d) for d in dest_paths if os.path.dirname(d)}):
        abs_dir = os.path.join(workdir, directory)
        if not os.path.isdir(abs_dir):
            continue
        # Datasets and node indexes are pruned as SEPARATE series, each keeping
        # `keep` entries, because indexes are per-jurisdiction (us_*, ca_*) while
        # datasets are not. Pooling them would let one jurisdiction's indexes
        # evict another's.
        datasets: dict[str, list] = {}
        indexes: dict[str, list] = {}
        for name in os.listdir(abs_dir):
            m = _REV_FILE_RE.match(name)
            if m:
                datasets.setdefault(m.group(1), []).append(
                    ((int(m.group(2)), int(m.group(3))), name))
                continue
            vm = _REV_LANG_FILE_RE.match(name)
            if vm:
                datasets.setdefault(f"{vm.group(1)}:{vm.group(4)}", []).append(
                    ((int(vm.group(2)), int(vm.group(3))), name))
                continue
            lm = _LEGACY_REV_FILE_RE.match(name)
            if lm:
                datasets.setdefault("us", []).append(
                    ((int(lm.group(1)), int(lm.group(2))), name))
                continue
            c = _CODES_FILE_RE.match(name)
            if c:
                indexes.setdefault(c.group(1), []).append(
                    ((int(c.group(2)), int(c.group(3))), name))
                continue
            ri = _RATES_INDEX_RE.match(name)
            if ri:
                indexes.setdefault(ri.group(1) + ":rates-index", []).append(
                    ((int(ri.group(2)), int(ri.group(3))), name))
                continue
            rd = _RATES_DIR_RE.match(name)
            if rd and os.path.isdir(os.path.join(abs_dir, name)):
                indexes.setdefault(rd.group(1) + ":rates-dir", []).append(
                    ((int(rd.group(2)), int(rd.group(3))), name))

        # The US dataset series ("us": legacy hts_* and prefixed us_* names) and the US node-map series ("us") are the
        # ones the offline history must hold before a file of theirs goes.
        series = [(key == "us", group) for key, group in datasets.items()] \
            + [(key == "us", group) for key, group in indexes.items()]
        held: tuple[set[str], str | None] | None = None
        kept: list[tuple[str, str]] = []
        for guarded, group in series:
            if guarded and not ships_us:
                continue
            group.sort(reverse=True)
            for (year, number), name in group[keep:]:
                rel = f"{directory}/{name}"
                if guarded:
                    held = held or _history_editions(workdir, history_dir)
                    edition = _history_edition(year, number)
                    if edition not in held[0]:
                        kept.append((rel, edition))
                        print(f"kept: {rel} (the offline HTS history does not hold {edition})")
                        continue
                # a .rates chapter DIRECTORY prunes recursively
                _run(["git", "rm", "--quiet", "-r", rel], cwd=workdir)
                removed.append(rel)
                print(f"pruned: {rel}")
        if kept:
            editions = sorted({e for _, e in kept})
            why = held[1] if held and held[1] else f"{history_dir.rstrip('/')}/manifest.json does not list them"
            _alarm("hts_history_prune", (
                f"US: kept {len(kept)} file(s) the prune would have deleted ({', '.join(r for r, _ in kept)}): SAIL GTX's "
                f"offline HTS history does not hold {', '.join(editions)} ({why}). Deleting them would remove those "
                f"revisions from SAIL GTX. Append them (in SAIL GTX: `python3 scripts/pea/append-hts-history.py "
                f"--catch-up --calendar <tariff-rate-tracker>/config/revision_dates.csv`); the next ship prunes them."))
    return removed


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--owner", required=True)
    p.add_argument("--repo", required=True)
    p.add_argument("--branch", required=True,
                   help="Production branch to push to (e.g. illegal-transshipment)")
    p.add_argument("--source", default=None, help="Local path to the JSON file")
    p.add_argument("--dest-path", action="append", dest="dest_paths", default=[],
                   metavar="PATH",
                   help="Path inside the target repo (repeatable to write the same "
                        "source to several locations in ONE commit, e.g. "
                        "server/data/hts/... AND public/data/hts-explorer/...).")
    p.add_argument("--also", action="append", default=[], dest="also", metavar="SRC:DEST",
                   help="Additional SRC:DEST pair to include in the SAME commit "
                        "(repeatable). Used for the .codes.json node index that must "
                        "ship with its dataset: the validator reads the index, and an "
                        "index describing a different revision than the dataset beside "
                        "it is worse than no index at all, so they cannot be allowed to "
                        "land in separate commits.")
    p.add_argument("--commit-message", required=True)
    p.add_argument("--tag-name", default=None,
                   help="Optional lightweight tag, e.g. hts-2026-rev8")
    p.add_argument("--prune-keep", type=int, default=0, metavar="N",
                   help="Keep only the N most recent hts_YYYY_revision_##.json in "
                        "each destination directory, deleting older ones in the SAME "
                        "commit. 0 (default) disables pruning. Each revision is "
                        "~13.5 MB and lands fortnightly, so without this the target "
                        "repo grows ~350 MB/year of files nothing reads — both the "
                        "SPA and the server load exactly ONE revision at a time.")
    p.add_argument("--history-script", default=None, metavar="PATH",
                   help="SAIL GTX's HTS history append script, relative to the clone "
                        "(scripts/pea/append-hts-history.py). Given, the shipped US export "
                        "is appended to the offline HTS history in the same commit.")
    p.add_argument("--history-edition", default=None,
                   help="The revision as SAIL GTX numbers it (2027_rev_0 for a Basic edition)")
    p.add_argument("--history-effective-date", default=None,
                   help="The effective date registered in hts_revisions (YYYY-MM-DD)")
    p.add_argument("--history-export", default=None, metavar="PATH",
                   help="The shipped export, relative to the clone")
    p.add_argument("--history-source-record", default=None, metavar="PATH",
                   help="Local retrieval record of the export (<file>.source.json); skipped when absent")
    p.add_argument("--history-calendar", default=None, metavar="PATH",
                   help="The tracker's revision calendar (config/revision_dates.csv). Given, every US revision it "
                        "dates after the history's newest edition and before this one (published, never shipped) "
                        "is appended first, oldest first, from --history-archive-dir")
    p.add_argument("--history-archive-dir", default=None, metavar="PATH",
                   help="The tracker's downloaded exports (data/hts_archives/hts_<edition>.json and its "
                        ".source.json record); read only, nothing is downloaded")
    p.add_argument("--history-dir", default=HISTORY_DIR, metavar="PATH",
                   help="The history directory in the clone: passed to the script, staged when it changes, and "
                        "read by the prune guard")
    p.add_argument("--alarm-file", default=None, metavar="PATH",
                   help="Append each alarm as a JSON line here for the caller (refresh.py)")
    p.add_argument("--dry-run", action="store_true",
                   help="Clone + diff + write locally, but do not push")
    args = p.parse_args()
    global _ALARM_FILE
    _ALARM_FILE = args.alarm_file
    if args.history_script and not (args.history_edition and args.history_effective_date and args.history_export):
        sys.exit("ERROR: --history-script needs --history-edition, --history-effective-date and --history-export")

    if args.source and not os.path.isfile(args.source):
        sys.exit(f"ERROR: source file not found: {args.source}")
    if args.source and not args.dest_paths:
        sys.exit("ERROR: --source given but no --dest-path")
    if args.dest_paths and not args.source:
        sys.exit("ERROR: --dest-path given but no --source")

    extra_pairs = []
    for spec in args.also:
        # rsplit so Windows-style or absolute paths containing ':' still work.
        src, _, dest = spec.rpartition(":")
        if not src or not dest:
            sys.exit(f"ERROR: --also expects SRC:DEST, got {spec!r}")
        if os.path.isdir(src):
            # A directory ships its whole tree (e.g. the per-chapter duty-rate
            # files), each file landing at DEST/<relative path>, all in the
            # same commit.
            for root, _dirs, files in os.walk(src):
                for name in sorted(files):
                    fsrc = os.path.join(root, name)
                    rel = os.path.relpath(fsrc, src)
                    extra_pairs.append((fsrc, os.path.join(dest, rel)))
            continue
        if not os.path.isfile(src):
            sys.exit(f"ERROR: --also source not found: {src}")
        extra_pairs.append((src, dest))

    if not args.source and not extra_pairs:
        sys.exit("ERROR: nothing to ship — give --source/--dest-path or --also")

    token = _env("SAIL_GTX_REPO_PAT")
    _SECRETS.append(token)  # scrub the PAT from every echoed command / git output
    user_name = _env("GIT_USER_NAME", required=False, default="sail-gtx-bot") or "sail-gtx-bot"
    user_email = _env("GIT_USER_EMAIL", required=False,
                      default="sail-gtx-bot@users.noreply.github.com") \
        or "sail-gtx-bot@users.noreply.github.com"

    remote = f"https://x-access-token:{token}@github.com/{args.owner}/{args.repo}.git"

    workdir = tempfile.mkdtemp(prefix="sail-gtx-clone-")
    try:
        # `-c credential.helper=` disables the credential helper for THIS clone.
        #
        # Without it, cloning `https://x-access-token:<PAT>@github.com/...` makes
        # the helper (e.g. `store`) persist that PAT for host github.com. Because
        # helpers match on host, every later `git push` from ANY local repo then
        # sends this token instead of the developer's own. This PAT is
        # deliberately narrow (contents:write, no `workflow` scope), so pushes
        # touching .github/workflows/ start failing with
        # "refusing to allow a Personal Access Token to ... without workflow
        # scope" — a confusing error that has nothing to do with the branch being
        # pushed. Empty value = no helper, so nothing is written.
        _run(["git", "-c", "credential.helper=", "clone",
              "--depth", "1", "--branch", args.branch, remote, workdir])

        _run(["git", "config", "user.name", user_name], cwd=workdir)
        _run(["git", "config", "user.email", user_email], cwd=workdir)

        # (source, dest) work list: the primary dataset for every --dest-path,
        # then each --also pair.
        work = ([(args.source, d) for d in args.dest_paths] if args.source else []) \
            + extra_pairs

        changed: list[str] = []
        for src, dest_path in work:
            src_sha = _sha256_of_file(src)
            dest_abs = os.path.join(workdir, dest_path)
            os.makedirs(os.path.dirname(dest_abs), exist_ok=True)
            if os.path.isfile(dest_abs) and _sha256_of_file(dest_abs) == src_sha:
                print(f"no-op: {dest_path} already matches source (sha256={src_sha})")
                continue
            shutil.copyfile(src, dest_abs)
            _run(["git", "add", dest_path], cwd=workdir)
            changed.append(dest_path)

        if args.history_script:
            # After the copies (the export is in place) and before the prune (which reads the history's manifest).
            changed.extend(_extend_history(workdir, args))

        if args.prune_keep > 0:
            # Prune every directory this commit touched — including --also
            # destinations. Driving pruning off --dest-path alone made
            # prune_keep a silent no-op for jurisdictions that ship only
            # node indexes / datasets / duty rates via --also.
            all_dests = list(args.dest_paths) + [d for _, d in extra_pairs]
            changed.extend(_prune_old_revisions(workdir, all_dests, args.prune_keep, args.history_dir))

        if not changed:
            print("no-op: all destinations already match source; nothing to commit")
            return

        _run(["git", "commit", "-m", args.commit_message], cwd=workdir)

        if args.tag_name:
            _run(["git", "tag", args.tag_name], cwd=workdir)

        if args.dry_run:
            print("[dry-run] not pushing")
            return

        _run(["git", "push", "origin", f"HEAD:{args.branch}"], cwd=workdir)
        if args.tag_name:
            # `|| true`-style behaviour: tag push should not blow up the run
            # if the tag already exists on remote (idempotent re-runs).
            try:
                _run(["git", "push", "origin", args.tag_name], cwd=workdir)
            except SystemExit:
                print(f"warning: failed to push tag {args.tag_name} (may already exist)")
        print("push complete")
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


if __name__ == "__main__":
    main()
