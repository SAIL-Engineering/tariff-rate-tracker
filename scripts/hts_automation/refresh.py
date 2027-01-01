#!/usr/bin/env python3
"""refresh.py — jurisdiction-driven HTS corpus rollout.

One orchestrator for every jurisdiction, replacing run_locally.sh (US) and
refresh_ca.sh (CA), which remain as thin wrappers. WHAT to run comes from
config/jurisdictions/<jur>.json; HOW each step runs is here + steps.py.

  refresh.py --jurisdiction US                        # latest revision
  refresh.py --jurisdiction US --revision 2026_rev_8
  refresh.py --jurisdiction CA --dry-run              # build + report, no writes
  refresh.py --jurisdiction CA --from-step publish    # resume a broken run
  refresh.py --jurisdiction DO --acquire-adapter manual --source path.csv \
             --effective-date 2026-01-01
  refresh.py --jurisdiction US --plan-only            # show the plan and exit

--from-step accepts a step name (or a 1-based integer into THIS jurisdiction's
step list, printed by --plan-only). The read-only resolve always runs so a
resumed run has the revision facts; artifacts that skipped steps would have
produced must still exist — verified up front, generically.

Exit codes: 0 ok · 1 config/args · 2 build/verify · 3 publish · 4 register ·
5 ship · 6 envvars · 9 smoke (env snapshot is reverted first).
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import traceback
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))

from acquire import get_adapter                       # noqa: E402
from spec import load_spec, render, spec_path_for     # noqa: E402
from steps import (REGISTRY, RATES_ONLY_SHIP_KEYS, step_consumes,  # noqa: E402
                   producer_of)


def log(msg: str) -> None:
    print(f"\n\033[1;36m[refresh]\033[0m {msg}", flush=True)


def run(cmd: list[str], exit_code: int) -> None:
    print("  $ " + " ".join(str(c) for c in cmd), flush=True)
    proc = subprocess.run(cmd)
    if proc.returncode != 0:
        sys.exit(exit_code if proc.returncode == 0 else
                 (proc.returncode if exit_code == 0 else exit_code))


# ─── Context ─────────────────────────────────────────────────────────

class RunCtx(dict):
    """Template context + logical-artifact resolution."""

    def artifact(self, key: str) -> Path:
        return Path(self[key])


BASIC_EDITION = re.compile(r"^\d{4}_basic$")


def sail_revision_number(revision: str, number):
    r"""The revision number SAIL GTX knows a revision by. A US Basic edition (2027_basic, numbered "basic" here) is
    revision 0 there: SAIL's hts_revisions stores it as 2027_rev_0, and its loaders build file names from
    /^(\d{4})_rev_(\d+)$/ (hts_2027_revision_0.json, us_2027_rev_0.codes.json). Any other number is unchanged."""
    return 0 if number == "basic" and BASIC_EDITION.match(str(revision)) else number


def sail_ctx(ctx: RunCtx) -> RunCtx:
    """The context SAIL GTX-bound names render with: {number} as SAIL numbers the revision. Pinecone namespaces and
    this repo's own artifact names keep the tracker's ids (us__2027_rev_basic, us_2027_rev_basic.codes.json)."""
    number = sail_revision_number(ctx["revision"], ctx["number"])
    if number == ctx["number"]:
        return ctx
    out = RunCtx(ctx)
    out["number"] = number
    return out


def build_ctx(spec: dict, res) -> RunCtx:
    ctx = RunCtx()
    ctx.update({
        "jur": spec["code"], "jur_lower": spec["code"].lower(),
        "year": res.year, "number": res.rev_num, "revision": res.rev_id,
        "effective_date": res.effective_date,
        "effective_date_label": res.effective_date_label,
    })
    stem = render(spec["stem_pattern"], ctx)
    ctx["stem"] = stem
    ctx["namespace"] = render(spec["namespace_pattern"], ctx)
    ctx["source_csv"] = res.source_csv
    ctx["dataset_json"] = res.source_json or ""
    ctx["corpus_jsonl"] = f"{stem}.jsonl"
    ctx["codes_json"] = f"{stem}.codes.json"
    ctx["manifest_json"] = f"{stem}.manifest.json"
    ctx["coverage_json"] = f"{stem}.coverage.json"
    ctx["diff_json"] = f"{stem}.diff.json"
    notes_dir = render(
        (spec.get("notes") or {}).get("out_dir", "data/hts_notes/{revision}"),
        ctx,
    )
    notes_prefix = f"{ctx['jur_lower']}_{ctx['revision']}.notes"
    # The prefix was hard-coded to "us_" while the US corpus was the only one.
    # Singapore now has one too (data/hts_notes/sg_2022_rev_101/sg_2022_rev_101.notes.*, from
    # scripts/hts_automation/parse_sg_stcced.py), and jur_lower is "us" for the
    # US, so this is the same string there and these paths stay unchanged.
    # Defining the logical artifacts for every context keeps the generic
    # preflight/ship machinery declarative.
    ctx["notes_dir"] = notes_dir
    ctx["notes_json"] = str(Path(notes_dir) / f"{notes_prefix}.json")
    # Chapter 99 U.S. notes as SAIL GTX's post-entry audit reads them (US: notes.chapter99), shipped to server/data/hts.
    ctx["ch99_notes_json"] = str(Path(notes_dir) / f"{ctx['jur_lower']}_{ctx['revision']}.ch99_notes.json")
    ctx["notes_manifest"] = str(Path(notes_dir) / f"{notes_prefix}.manifest.json")
    for family in ("gri", "section", "chapter"):
        ctx[f"notes_{family}_jsonl"] = str(
            Path(notes_dir) / f"{notes_prefix}.{family}.jsonl"
        )
    # SPA HTS Explorer dataset (jurisdiction-prefixed; US ships the raw USITC
    # JSON as dataset_json instead)
    ctx["explorer_json"] = (f"{ctx['jur_lower']}_{res.year}_revision_{res.rev_num}.json"
                            if spec["source_format"] != "usitc" else "")
    # Multilingual schedules (CH/EU/KR): one Explorer dataset AND one corpus
    # per extra language. Corpus variants publish to `{namespace}_{lang}`
    # namespaces; English stays the unsuffixed default everywhere.
    # built from the adapter's sibling canonical CSVs; EN stays the default,
    # unsuffixed dataset.
    for _lang in spec.get("languages", []):
        ctx[f"explorer_json_{_lang}"] = (
            f"{ctx['jur_lower']}_{res.year}_revision_{res.rev_num}.{_lang}.json"
            if ctx["explorer_json"] else "")
        ctx[f"corpus_jsonl_{_lang}"] = f"{stem}.{_lang}.jsonl"
    # Derived duty rates (CA/EU/DO): per-chapter dir + index + treatments
    ctx["rates_dir"] = (f"{stem}.rates" if spec.get("duty_rates") else "")
    ctx["rates_index"] = (f"{stem}.rates.index.json" if spec.get("duty_rates") else "")
    ctx["treatments_json"] = (f"{ctx['jur_lower']}.treatments.json"
                              if spec.get("duty_rates") else "")
    ctx["env_snapshot"] = os.environ.get("HTS_ENV_SNAPSHOT_PATH",
                                         "/tmp/hts-env-snapshot.json")
    return ctx


# ─── Planning ────────────────────────────────────────────────────────

def plan_steps(spec: dict, from_step: str | None, only: str | None,
               until: str | None, dry_run: bool):
    steps = list(spec["steps"])
    if only:
        if only not in steps:
            sys.exit(f"ERROR: --only {only!r} is not in {spec['code']}'s steps {steps}")
        scheduled = [only]
    else:
        start = 0
        if from_step:
            if from_step.isdigit():
                idx = int(from_step) - 1
                if not (0 <= idx < len(steps)):
                    sys.exit(f"ERROR: --from-step {from_step} out of range 1-{len(steps)} "
                             f"for {spec['code']} ({steps})")
                from_step = steps[idx]
                print(f"[plan] --from-step {idx + 1} = {from_step!r} for {spec['code']}")
            if from_step not in steps:
                sys.exit(f"ERROR: --from-step {from_step!r} is not in {spec['code']}'s "
                         f"steps {steps}")
            start = steps.index(from_step)
        end = len(steps)
        if until:
            if until not in steps:
                sys.exit(f"ERROR: --until {until!r} is not in {spec['code']}'s steps {steps}")
            end = steps.index(until) + 1
        scheduled = steps[start:end]
    if dry_run:
        scheduled = [s for s in scheduled if not REGISTRY[s].skip_on_dry_run]
    return scheduled


def required_env(spec: dict, scheduled: list[str]) -> list[str]:
    need: list[str] = []
    for s in scheduled:
        for var in REGISTRY[s].requires_env:
            if var not in need:
                need.append(var)
    return need


def missing_python_modules(spec: dict, scheduled: list[str]) -> list[str]:
    """Modules in the spec's acquire.python_requires that this interpreter
    cannot import. Only acquire and build use them (Taiwan's legacy BIFF .xls
    is read with xlrd in both). Checked before any network call: those imports
    are deferred, so a missing module used to surface only after every source
    file had downloaded — typically because `python3` on PATH was a venv
    without the requirements installed."""
    if not {"acquire", "build"} & set(scheduled):
        return []
    return [m for m in (spec.get("acquire") or {}).get("python_requires", [])
            if importlib.util.find_spec(m) is None]


def python_module_hint(missing: list[str]) -> str:
    """What to actually DO about missing modules, for THIS machine.

    `python3` on PATH is often a virtualenv for some other tool: the one here
    has neither the requirements nor pip, so telling the user to pip install
    into it ("No module named pip") wastes a round trip. Name an interpreter
    that can already import them, and only suggest pip where pip exists."""
    lines = []
    for candidate in dict.fromkeys(
            [shutil.which("python3"), "/usr/bin/python3", sys.executable]):
        # Compare the paths AS GIVEN: a virtualenv's python3 is usually a
        # symlink to the system one, so resolve() would call two different
        # environments (different site-packages) the same interpreter.
        if not candidate or os.path.normpath(candidate) == os.path.normpath(sys.executable):
            continue
        probe = subprocess.run(
            [candidate, "-c", "import " + ", ".join(missing)],
            capture_output=True)
        if probe.returncode == 0:
            lines.append(f"  Run it with an interpreter that has them:\n"
                         f"    {candidate} scripts/hts_automation/refresh.py "
                         f"{' '.join(sys.argv[1:])}")
            break
    if importlib.util.find_spec("pip") is not None:
        lines.append(f"  Or install them here:\n"
                     f"    {sys.executable} -m pip install -r "
                     f"scripts/hts_automation/requirements.txt")
    else:
        lines.append(f"  ({sys.executable} has no pip, so it cannot install them "
                     f"itself.)")
    return "\n".join(lines)


def preflight_artifacts(spec: dict, scheduled: list[str], ctx: RunCtx,
                        rates_only: bool = False) -> list[str]:
    """For every scheduled step, every consumed artifact whose producer is NOT
    scheduled must already exist on disk. Returns a list of error strings."""
    errors = []
    for s in scheduled:
        for key in step_consumes(spec, s, rates_only=rates_only):
            producer = producer_of(spec, key)
            if producer in scheduled:
                continue
            path = ctx.get(key)
            exists = Path(path).exists() if path else False   # rates_dir is a DIRECTORY
            if not exists:
                errors.append(
                    f"step {s!r} consumes {key} ({path or 'unset'}), but its "
                    f"producer {producer!r} is not scheduled and the file does "
                    f"not exist. Re-run from an earlier step.")
    return errors


# ─── Env file ────────────────────────────────────────────────────────

DEFAULT_NOTES_INDEX = "sail-hts-notes-dense"


def load_env_file() -> None:
    env_file = HERE / ".env.hts_automation"
    if not env_file.exists():
        return
    for line in env_file.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        value = value.strip().strip('"').strip("'")
        os.environ.setdefault(key.strip(), value)


# ─── Step implementations ────────────────────────────────────────────

def do_build(spec: dict, ctx: RunCtx, args) -> None:
    if getattr(args, "rates_only", False):
        _build_duty_rates(spec, ctx)
        return
    cmd = [sys.executable, str(HERE / "build_hts_corpus.py"),
           str(ctx["source_csv"]), spec["chapters_file"], ctx["stem"],
           "--jurisdiction", spec["code"], "--revision", ctx["revision"],
           "--max-depth", str(spec["max_depth"])]
    if spec["source_format"] != "usitc":
        cmd += ["--source-format", spec["source_format"]]
    if spec.get("lang", "en") != "en":
        cmd += ["--lang", spec["lang"]]
    run(cmd, REGISTRY["build"].exit_code)
    for key in ("corpus_jsonl", "codes_json"):
        if not ctx.artifact(key).is_file():
            sys.exit(f"ERROR: build did not produce {ctx[key]}")
    # Language-variant corpora: same tree/record schema, per-language CSV and
    # chapters file, stem suffixed so every artifact lands beside the English
    # one. The language corpus publishes to `{namespace}_{lang}`.
    for _lang in spec.get("languages", []):
        lang_csv = Path(str(ctx["source_csv"])).with_suffix(f".{_lang}.csv")
        if not lang_csv.is_file():
            sys.exit(f"ERROR: language CSV missing: {lang_csv}")
        chapters = Path(spec["chapters_file"]).with_suffix(f".{_lang}.json")
        if not chapters.is_file():
            sys.exit(f"ERROR: language chapters file missing: {chapters}")
        lcmd = [sys.executable, str(HERE / "build_hts_corpus.py"),
                str(lang_csv), str(chapters), f"{ctx['stem']}.{_lang}",
                "--jurisdiction", spec["code"],
                "--revision", ctx["revision"],
                "--max-depth", str(spec["max_depth"]),
                "--lang", _lang]
        if spec["source_format"] != "usitc":
            lcmd += ["--source-format", spec["source_format"]]
        run(lcmd, REGISTRY["build"].exit_code)
        if not ctx.artifact(f"corpus_jsonl_{_lang}").is_file():
            sys.exit(f"ERROR: build did not produce "
                     f"{ctx[f'corpus_jsonl_{_lang}']}")
    if ctx.get("explorer_json"):
        ecmd = [sys.executable, str(HERE / "build_explorer_dataset.py"),
                str(ctx["source_csv"]),
                "--source-format", spec["source_format"],
                "--jurisdiction", spec["code"],
                "--out", ctx["explorer_json"]]
        if spec.get("lang", "en") != "en":
            ecmd += ["--lang", spec["lang"]]
        run(ecmd, REGISTRY["build"].exit_code)
        for _lang in spec.get("languages", []):
            lang_csv = Path(str(ctx["source_csv"])).with_suffix(f".{_lang}.csv")
            if not lang_csv.is_file():
                sys.exit(f"ERROR: language CSV missing: {lang_csv}")
            run([sys.executable, str(HERE / "build_explorer_dataset.py"),
                 str(lang_csv),
                 "--source-format", spec["source_format"],
                 "--jurisdiction", spec["code"],
                 "--out", ctx[f"explorer_json_{_lang}"]],
                REGISTRY["build"].exit_code)
    _build_duty_rates(spec, ctx)


def _build_duty_rates(spec: dict, ctx: RunCtx) -> None:
    duty = spec.get("duty_rates")
    if duty and not ctx.get(duty.get("source_key", "source_csv")):
        # Resuming without the acquire step: the staged workbook path is gone.
        print("  WARNING: duty-rates source not staged (resumed run?) — "
              "skipping build_duty_rates; re-run from acquire to refresh rates",
              file=sys.stderr)
        duty = None
    if duty:
        fmt = duty.get("source_format", spec["source_format"])
        dcmd = [sys.executable, str(HERE / "build_duty_rates.py"),
                str(ctx[duty.get("source_key", "source_csv")]),
                "--source-format", fmt,
                "--jurisdiction", spec["code"],
                "--revision", ctx["revision"]]
        if fmt == "taric":
            dcmd += ["--nomenclature", str(ctx["source_csv"]),
                     "--snapshot-date", str(ctx["effective_date"])]
            for key, flag in (("eu_geo_xlsx", "--geo-areas"),
                              ("eu_exclusions_xlsx", "--exclusions"),
                              ("eu_conditions_xlsx", "--conditions"),
                              ("eu_addcodes_xlsx", "--addcodes")):
                if ctx.get(key):
                    dcmd += [flag, str(ctx[key])]
        elif fmt == "kr":
            import datetime as _dt
            dcmd += ["--nomenclature", str(ctx["source_csv"]),
                     # the KR rates file is validity-driven and refreshed on
                     # its own cadence — current rates are what we serve
                     "--snapshot-date", _dt.date.today().isoformat(),
                     "--classes", "config/kr_rate_classes.json"]
            if ctx.get("kr_rates_date"):
                dcmd += ["--rates-date", str(ctx["kr_rates_date"])]
        elif fmt == "tw":
            dcmd += ["--nomenclature", str(ctx["source_csv"])]
        elif fmt == "uk":
            dcmd += ["--nomenclature", str(ctx["source_csv"]),
                     "--snapshot-date", str(ctx["effective_date"]),
                     "--geo-areas", str(ctx[duty["geo_areas_key"]]),
                     "--declarable", str(ctx[duty["declarable_key"]])]
        elif fmt == "ch":
            dcmd += ["--nomenclature", str(ctx["source_csv"]),
                     "--snapshot-date", str(ctx["effective_date"]),
                     "--geo-areas", str(ctx[duty["geo_areas_key"]]),
                     "--base-data", str(ctx[duty["base_key"]])]
            if ctx.get("ch_master_created"):
                dcmd += ["--created", str(ctx["ch_master_created"])]
        run(dcmd, REGISTRY["build"].exit_code)


def do_verify(spec: dict, ctx: RunCtx, args) -> None:
    gates = spec.get("verify") or {}
    registry = spec.get("registry")
    cmd = [sys.executable, str(HERE / "diff_revisions.py"),
           "--curr", ctx["codes_json"], "--curr-jsonl", ctx["corpus_jsonl"],
           "--jurisdiction", spec["code"], "--out", ctx["diff_json"]]
    if registry:
        cmd += ["--registry", registry]
    for gate, flag in (("max_removed_pct", "--max-removed-pct"),
                       ("max_added_pct", "--max-added-pct"),
                       ("max_leaf_to_internal_pct", "--max-leaf-to-internal-pct"),
                       ("max_redescribed_pct", "--max-redescribed-pct")):
        if gate in gates:
            cmd += [flag, str(gates[gate])]
    if getattr(args, "allow_large_diff", False):
        cmd += ["--allow-large-diff"]
    if os.environ.get("SAIL_GTX_REPO_PAT"):
        cmd += ["--fetch-prev"]
    run(cmd, REGISTRY["verify"].exit_code)


def do_notes(spec: dict, ctx: RunCtx, args) -> None:
    """Build and validate the legal-notes sidecar before any publication."""
    notes = spec.get("notes") or {}
    run([
        sys.executable,
        str(HERE / "build_hts_notes.py"),
        "--revision", ctx["revision"],
        "--out-dir", ctx["notes_dir"],
    ], REGISTRY["notes"].exit_code)

    cmd = [
        sys.executable,
        str(HERE / "validate_hts_notes.py"),
        "--manifest", ctx["notes_manifest"],
        "--sidecar", ctx["notes_json"],
        "--max-removed-pct", str(notes.get("max_removed_pct", 5.0)),
        "--max-added-pct", str(notes.get("max_added_pct", 10.0)),
    ]
    for chapter in notes.get("no_notes_chapters", [77]):
        cmd += ["--no-notes-chapter", str(chapter)]
    run(cmd, REGISTRY["notes"].exit_code)

    if notes.get("chapter99"):
        build_chapter99_notes(ctx, allow_large_diff=getattr(args, "allow_large_diff", False))


CH99_NOTES_STEP = HERE / "ch99_notes_step.py"
# Seconds the Chapter 99 part may take (a download and one pdftotext; seconds in practice) before it is stopped.
CH99_NOTES_TIMEOUT = 900


def build_chapter99_notes(ctx: RunCtx, allow_large_diff: bool = False) -> bool:
    """The notes step's Chapter 99 part, isolated from the rest of the rollout; True when the file was built.

    Chapter 99's U.S. notes (note 52's forced labor relief for USMCA goods, and every other chapter 99 note) go to
    SAIL GTX's post-entry audit, one file per revision, and never to Pinecone. They are built in their own process,
    and a failure there is alarmed, never fatal: no file is left for this revision, record_incomplete raises the
    workflow's failure alarm, and the notes publish and the ship of the revision's other files go on. The ship step
    skips the absent file, and SAIL GTX says the revision's chapter 99 notes are not loaded until it ships.

    --allow-large-diff (a known restructure) lifts the step's drift gate too, as it lifts verify's."""
    out = ctx.artifact("ch99_notes_json")
    cmd = [sys.executable, str(CH99_NOTES_STEP), "--revision", ctx["revision"], "--out", str(out),
           "--notes-root", str(Path(ctx["notes_dir"]).parent)]
    if ctx.get("dataset_json"):
        cmd += ["--edition-json", str(ctx["dataset_json"])]
    if allow_large_diff:
        cmd += ["--max-removed-pct", "100"]
    print("  $ " + " ".join(cmd), flush=True)
    try:
        proc = subprocess.run(cmd, stderr=subprocess.PIPE, text=True, errors="replace", timeout=CH99_NOTES_TIMEOUT)
        sys.stderr.write(proc.stderr or "")
        said = [line.strip() for line in (proc.stderr or "").splitlines() if line.strip()]
        problem = None if proc.returncode == 0 else (said[-1] if said else f"exit {proc.returncode}")
        if problem is None and not out.is_file():
            problem = f"it exited 0 without writing {out.name}"
    except subprocess.TimeoutExpired as exc:  # run() has already killed the step
        problem = f"it ran past {exc.timeout:g} seconds and was stopped"
    except Exception as exc:  # noqa: BLE001 - the isolation boundary: nothing here may stop the rollout
        problem = f"{type(exc).__name__}: {exc}"
    if problem is None:
        return True
    out.unlink(missing_ok=True)  # a file an earlier run left must not ship as this run's
    record_incomplete(ctx, "ch99_notes_json", (
        f"{ctx['jur']} {ctx['revision']}: the Chapter 99 U.S. notes were not built ({problem[:300]}). "
        f"The rollout goes on without {out.name}, so SAIL GTX's post-entry audit reports these notes as not loaded "
        f"until it ships. "
        f"{resume_hint(ctx, 'notes')}"))
    return False


def resume_hint(ctx: RunCtx, producer: str) -> str:
    rerun = f"python3 scripts/hts_automation/refresh.py -j {ctx['jur']} --revision {ctx['revision']} --skip-scrape"
    hint = (f"Once the cause is fixed, build it with `{rerun} --until {producer}` and ship it with "
            f"`{rerun} --only ship` (files already in SAIL GTX are left as they are).")
    if producer == "notes":
        notes = Path(ctx["ch99_notes_json"])
        manifest = notes.with_name(notes.name.removesuffix(".json") + ".manifest.json")
        hint += (f" If the drift gate refused notes that were really removed, add --allow-large-diff to the build. "
                 f"Then commit {manifest} to this repo by hand: only the workflow commits it, and the next "
                 f"revision's drift gate reads it.")
    return hint


def record_incomplete(ctx: RunCtx, key: str, message: str) -> None:
    """A part of the revision that will not ship this run. The rollout goes on; the `incomplete` output raises the
    workflow's failure alarm (its issue, and the leg turns red once everything else has shipped)."""
    gaps = ctx.setdefault("incomplete", {})
    if key in gaps:
        return
    gaps[key] = " ".join(message.split())[:1500]
    print(f"::error title=HTS {ctx['jur']} {ctx['revision']} incomplete::{gaps[key]}", flush=True)
    step_summary(f"### {ctx['jur']} {ctx['revision']}: incomplete\n\n{gaps[key]}\n")
    gh_output(incomplete=" | ".join(gaps.values()))


def do_publish(spec: dict, ctx: RunCtx, args) -> None:
    pub = spec.get("publish") or {}
    keep = str(args.keep if args.keep is not None else pub.get("keep", 3))
    cmd = [sys.executable, str(HERE / "pinecone_sync.py"), "swap",
           "--jsonl", ctx["corpus_jsonl"], "--namespace", ctx["namespace"],
           "--keep", keep]
    if pub.get("golden_queries"):
        cmd += ["--golden-queries", pub["golden_queries"]]
    run(cmd, REGISTRY["publish"].exit_code)
    # Language variants: same record count as English (hard parity check —
    # a language corpus missing lines would silently degrade retrieval for
    # that language), golden queries English-only.
    for _lang in spec.get("languages", []):
        import json as _json
        base_manifest = _json.loads(
            Path(f"{ctx['stem']}.manifest.json").read_text(encoding="utf-8"))
        lang_manifest = _json.loads(
            Path(f"{ctx['stem']}.{_lang}.manifest.json").read_text(encoding="utf-8"))
        if base_manifest.get("record_count") != lang_manifest.get("record_count"):
            sys.exit(f"ERROR: {_lang} corpus record_count "
                     f"{lang_manifest.get('record_count')} != English "
                     f"{base_manifest.get('record_count')} — language corpora "
                     f"must be structurally identical")
        lcmd = [sys.executable, str(HERE / "pinecone_sync.py"), "swap",
                "--jsonl", ctx[f"corpus_jsonl_{_lang}"],
                "--namespace", f"{ctx['namespace']}_{_lang}",
                "--keep", keep, "--skip-golden"]
        run(lcmd, REGISTRY["publish"].exit_code)


def do_publish_notes(spec: dict, ctx: RunCtx, args) -> None:
    """Publish the separately searchable legal-note families: gri, section and
    chapter, or the subset the spec declares (Vietnam's source has no GRIs)."""
    notes = spec.get("notes") or {}
    index = os.environ["PINECONE_NOTES_INDEX"]
    keep = str(args.keep if args.keep is not None else notes.get("keep", 3))
    goldens = notes.get("golden_queries")
    if not goldens:
        sys.exit("ERROR: notes.golden_queries is required for publish_notes")

    for family in notes.get("families", ("gri", "section", "chapter")):
        cmd = [
            sys.executable,
            str(HERE / "pinecone_sync.py"),
            "swap",
            "--index", index,
            "--jsonl", ctx[f"notes_{family}_jsonl"],
            "--manifest", ctx["notes_manifest"],
            "--family", family,
            "--namespace", f"{ctx['namespace']}__{family}",
            "--golden-queries", goldens,
            "--keep", keep,
        ]
        run(cmd, REGISTRY["publish_notes"].exit_code)


def do_register(spec: dict, ctx: RunCtx, args) -> None:
    reg = spec.get("register") or {}
    cmd = [sys.executable, str(HERE / "supabase_insert_revision.py"),
           "--country", spec["code"],
           "--year", str(ctx["year"]),
           "--rev-num", str(sail_ctx(ctx)["number"]),
           "--effective-date", ctx["effective_date"],
           "--effective-date-label", ctx["effective_date_label"],
           "--tariff-schedule-name", spec["tariff_schedule_name"],
           "--ragie-partition-id", render(reg.get("ragie_partition_id_template",
                                                  "{jur_lower}_tariff_{year}"), ctx),
           "--pinecone-namespace", ctx["namespace"]]
    if reg.get("promote_country_pointer"):
        cmd += ["--promote-country-pointer"]
    run(cmd, REGISTRY["register"].exit_code)
    append_registry(spec, ctx)


def append_registry(spec: dict, ctx: RunCtx) -> None:
    """Record the published revision in the per-jurisdiction registry CSV.
    (config/revision_dates.csv is US-only and owned by the R scrape — never
    written here.)"""
    registry = spec.get("registry")
    if not registry:
        return
    import csv as _csv
    import datetime as _dt
    path = Path(registry)
    fields = ["revision", "effective_date", "effective_date_label",
              "source_url", "source_sha256", "acquired_at", "notes"]
    rows = []
    if path.exists():
        with path.open(newline="", encoding="utf-8") as fh:
            reader = _csv.DictReader(fh)
            if reader.fieldnames and list(reader.fieldnames) != fields:
                # Not ours to write (US points registry at the R-owned
                # revision_dates.csv for verify's --registry). Rewriting it
                # with our 7 fields would truncate provenance and crash.
                print(f"  registry {registry} has a different schema "
                      f"(owned elsewhere) — not writing")
                return
            rows = list(reader)
    new = {"revision": ctx["revision"], "effective_date": ctx["effective_date"],
           "effective_date_label": ctx["effective_date_label"],
           "source_url": ctx.get("source_url", ""),
           "source_sha256": ctx.get("source_sha256", ""),
           "acquired_at": _dt.datetime.now(_dt.timezone.utc)
                             .isoformat(timespec="seconds"),
           "notes": ""}
    replaced = False
    for i, r in enumerate(rows):
        if r.get("revision") == new["revision"]:
            # MERGE, never replace: a resumed run resolves offline and has no
            # source_url — overwriting a populated field with "" would destroy
            # provenance recorded by the original acquire.
            merged = dict(r)
            for k, v in new.items():
                if v:
                    merged[k] = v
            merged["notes"] = r.get("notes", "")
            rows[i] = merged
            replaced = True
    if not replaced:
        rows.append(new)
    with path.open("w", newline="", encoding="utf-8") as fh:
        w = _csv.DictWriter(fh, fieldnames=fields)
        w.writeheader()
        w.writerows(rows)
    print(f"  registry updated -> {registry}")


def do_ship(spec: dict, ctx: RunCtx, args) -> None:
    ship = spec.get("ship") or {}
    cmd = [sys.executable, str(HERE / "sail_gtx_commit.py"),
           "--owner", ship.get("owner", "SAIL-Engineering"),
           "--repo", ship.get("repo", "sail-gtx-prerelease"),
           "--branch", os.environ.get("SAIL_GTX_PRODUCTION_BRANCH", "")]
    # Destinations are named as SAIL GTX numbers the revision (a Basic edition is revision 0 there).
    dest_ctx = sail_ctx(ctx)
    if ship.get("dest_path"):
        cmd += ["--source", str(ctx[ship.get("source", "dataset_json")]),
                "--dest-path", render(ship["dest_path"], dest_ctx)]
    also = ship.get("also", [])
    if getattr(args, "rates_only", False):
        also = [e for e in also if e.get("from") in RATES_ONLY_SHIP_KEYS]
    for extra in also:
        src_path = ctx.get(extra.get("from", ""))
        if not src_path:
            sys.exit(f"ERROR: ship.also references unknown/empty artifact key "
                     f"{extra.get('from')!r} — check the jurisdiction spec")
        if extra.get("optional") and not Path(src_path).exists():
            # An optional part whose build failed in isolation (the notes step's Chapter 99 part): the revision
            # ships without it, and the alarm says so.
            print(f"  {extra['from']} ({src_path}) was not built: shipping the revision without it", flush=True)
            record_incomplete(ctx, extra["from"], (
                f"{ctx['jur']} {ctx['revision']}: {Path(src_path).name} was not built, so the revision shipped "
                f"without it. {resume_hint(ctx, producer_of(spec, extra['from']) or 'build')}"))
            continue
        cmd += ["--also", f"{src_path}:{render(extra['to'], dest_ctx)}"]
    cmd += history_ship_args(ship, ctx, dest_ctx)
    cmd += ["--prune-keep", str(ship.get("prune_keep", 3))]
    if ship.get("tag_name"):
        cmd += ["--tag-name", render(ship["tag_name"], ctx)]
    cmd += ["--commit-message",
            render(ship.get("commit_message",
                            "chore: {jur} tariff {revision} artifacts"), ctx)]
    if args.dry_run:
        cmd += ["--dry-run"]
    # The parts of the ship that did not happen (the history append, a prune it kept back) come back as alarms; the
    # ship itself goes on, and each is raised like an isolated part's failure.
    fd, alarm_file = tempfile.mkstemp(prefix="ship-alarms-", suffix=".jsonl")
    os.close(fd)
    try:
        run(cmd + ["--alarm-file", alarm_file], REGISTRY["ship"].exit_code)
    finally:
        for key, message in read_alarms(alarm_file):
            record_incomplete(ctx, key, message)
        Path(alarm_file).unlink(missing_ok=True)


def history_ship_args(ship: dict, ctx: RunCtx, dest_ctx: RunCtx) -> list[str]:
    """sail_gtx_commit.py's --history-* arguments from ship.history: SAIL GTX's append script adds the shipped export
    to its offline HTS history in the same commit, at the effective date register writes to hts_revisions, with the
    download's retrieval record. The edition is SAIL GTX's number for the revision (a Basic edition is revision 0
    there; the script stores it as YYYY_basic)."""
    history = ship.get("history")
    if not history or not ship.get("dest_path"):
        return []
    args = ["--history-script", history.get("script", "scripts/pea/append-hts-history.py"),
            "--history-edition", render(history.get("edition", "{year}_rev_{number}"), dest_ctx),
            "--history-effective-date", str(ctx["effective_date"]),
            "--history-export", render(ship["dest_path"], dest_ctx),
            "--history-dir", history.get("dir", "server/data/hts/history")]
    record = render(history["source_record"], ctx) if history.get("source_record") else ""
    if record:
        args += ["--history-source-record", record]
    # The revisions published between the history's newest edition and this one, which no ship carried, go in first
    # from the archive files acquire downloaded (every dated revision of the year) and their retrieval records.
    if history.get("calendar"):
        args += ["--history-calendar", history["calendar"]]
    if history.get("archive_dir"):
        args += ["--history-archive-dir", history["archive_dir"]]
    return args


def read_alarms(path: str) -> list[tuple[str, str]]:
    """The alarms sail_gtx_commit.py wrote (one JSON object per line); a line it could not finish is skipped."""
    out = []
    try:
        with open(path, encoding="utf-8") as fh:
            for line in fh:
                try:
                    item = json.loads(line)
                except ValueError:
                    continue
                if isinstance(item, dict) and item.get("key") and item.get("message"):
                    out.append((str(item["key"]), str(item["message"])))
    except OSError:
        pass
    return out


def do_envvars(spec: dict, ctx: RunCtx, args) -> None:
    run([sys.executable, str(HERE / "update_env_vars.py"), "set",
         "--year", str(ctx["year"]), "--rev-num", str(sail_ctx(ctx)["number"]),
         "--effective-date-label", ctx["effective_date_label"],
         "--snapshot-out", ctx["env_snapshot"]],
        REGISTRY["envvars"].exit_code)


def do_smoke(spec: dict, ctx: RunCtx, args) -> None:
    smoke = spec.get("smoke") or {}
    cmd = [sys.executable, str(HERE / "smoke_test.py"),
           "--year", str(ctx["year"]), "--rev-num", str(sail_ctx(ctx)["number"]),
           "--country", smoke.get("country", spec["code"])]
    if smoke.get("golden_queries"):
        cmd += ["--golden-queries", smoke["golden_queries"]]
    if not getattr(args, "run_classify", False):
        cmd += ["--skip-classify"]
    proc = subprocess.run(cmd)
    if proc.returncode != 0:
        print("\nSmoke test FAILED.", file=sys.stderr)
        snapshot = Path(ctx["env_snapshot"])
        if "envvars" in spec["steps"] and snapshot.exists():
            print("Rolling back env vars from snapshot...", file=sys.stderr)
            subprocess.run([sys.executable, str(HERE / "update_env_vars.py"),
                            "revert", "--snapshot", str(snapshot)])
        sys.exit(REGISTRY["smoke"].exit_code)


STEP_IMPL = {"build": do_build, "notes": do_notes, "verify": do_verify,
             "publish": do_publish, "publish_notes": do_publish_notes,
             "register": do_register, "ship": do_ship, "envvars": do_envvars,
             "smoke": do_smoke}


def execute_steps(spec: dict, ctx: RunCtx, args, scheduled: list[str]) -> None:
    """Execute in declared order; any step failure aborts all later steps."""
    for step in scheduled:
        if step == "acquire":
            continue  # already ran during resolution
        log(f"step {step} ({spec['code']} {ctx['revision']})")
        STEP_IMPL[step](spec, ctx, args)


# ─── Nightly gate ────────────────────────────────────────────────────

HOLD_ALARM_DAYS = 7     # a held upstream release stays green this long (spec: hold_alarm_days)
UNREAD_ALARM_DAYS = 0   # a source nobody could read stays green this long (spec: unread_alarm_days); 0 = red at once


def _today():
    import datetime as _dt
    return _dt.date.today()


def _held_days(check) -> int | None:
    """Days since the held release's own date (EU: the first day of its
    release month), or None when the adapter reports no usable date."""
    import datetime as _dt
    try:
        return (_today() - _dt.date.fromisoformat(str(check.effective_date)[:10])).days
    except ValueError:
        return None


def step_summary(markdown: str) -> None:
    """Append to the Actions job summary when running under Actions."""
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if path:
        with open(path, "a", encoding="utf-8") as fh:
            fh.write(markdown + "\n")


def gh_output(**kv) -> None:
    """Append key=value lines to $GITHUB_OUTPUT when running under Actions."""
    path = os.environ.get("GITHUB_OUTPUT")
    if not path:
        return
    with open(path, "a", encoding="utf-8") as fh:
        for k, v in kv.items():
            fh.write(f"{k}={v}\n")


def end_unread(spec: dict, detail: str, grace: int) -> None:
    """End a gate whose source could not be read. Nothing was learned, so it never says "up to date": it names the
    source and the day it was last read. Green with a warning only within `grace` days of that read, for a source whose
    short outages are ordinary; red otherwise, which is the alert (issues are disabled on this repo)."""
    import upstream_reads
    code, detail = spec["code"], " ".join(str(detail).split())[:600]
    last = upstream_reads.last_read(code)
    days = (_today() - last).days if last else None
    when = f"Last read {last} ({days} days ago)." if last else "No read is on record."
    msg = f"{code}: the source could not be read ({detail}). {when} Whether a newer revision exists is unknown."
    red = days is None or grace <= 0 or days > grace
    log(f"gate: {msg}")
    step_summary(f"### {code}: source not read\n\n{msg}\n"
                 + ("" if red else f"\nThe leg turns red after {grace} days unread.\n"))
    print(f"::{'error' if red else 'warning'} title=HTS {code} source not read::{msg}")
    if red:
        gh_output(gate="unread", reason=msg, unread_overdue=msg)
        sys.exit(f"ERROR: {msg}")
    gh_output(gate="unread", reason=msg)
    sys.exit(0)


def gate_if_new(spec: dict, adapter, args) -> None:
    """--if-new: compare the latest UPSTREAM revision against the latest
    revision REGISTERED in Supabase; exit 0 when there is nothing new. Runs
    before the expensive fetch. Supabase is the source of truth — the registry
    CSV records acquired, not published, so it only colors the messages."""
    from check_upstream import registry_has, supabase_latest

    check_fn = getattr(adapter, "check_latest", None)
    if check_fn is None:
        log(f"gate: adapter cannot check upstream — proceeding")
        gh_output(gate="proceed", reason="adapter has no check_latest")
        return
    log(f"gate: checking upstream for {spec['code']}")
    try:
        check = check_fn(spec, args)
    except Exception as exc:                        # noqa: BLE001
        # An adapter returns "unread" for the outages its country sees; anything it did not foresee is red at once.
        traceback.print_exc()
        end_unread(spec, f"{type(exc).__name__}: {exc}", grace=0)
    if check.status == "unread":
        end_unread(spec, check.detail, grace=int(spec.get("unread_alarm_days", UNREAD_ALARM_DAYS)))
    import upstream_reads
    upstream_reads.record_read(spec["code"], _today())
    gh_output(upstream_read=_today().isoformat())
    review = (check.extras or {}).get("review")
    if review:
        print(f"::error title=HTS {spec['code']} edition waits for a date::{review}")
        step_summary(f"### {spec['code']}: an edition waits for its effective date\n\n{review}\n")
        gh_output(gate="review", reason=review)
        sys.exit(f"ERROR: {review}")

    if check.status == "in_progress":
        print(f"::warning title=HTS {spec['code']} release in progress::"
              f"{check.detail}")
        log(f"gate: upstream release in progress — nothing to do yet "
            f"({check.detail})")
        gh_output(gate="in_progress", reason=check.detail)
        sys.exit(0)

    # Adapters may attach a decision payload (e.g. the UK's two-stage gate:
    # mode=rates_only when only the duty measures moved). Stash it for
    # fetch(); a rates-only refresh bypasses the registered-revision
    # comparison entirely — the corpus revision is not advancing.
    args.upstream_extras = dict(check.extras or {})
    if args.upstream_extras.get("mode") == "rates_only":
        log(f"gate: {check.detail}")
        gh_output(gate="rates_only", reason=check.detail,
                  REV_ID=check.rev_id or "", YEAR=check.year or "",
                  REV_NUM=check.rev_num or "",
                  EFFECTIVE_DATE=check.effective_date)
        args.rates_only = True
        return

    try:
        registered = supabase_latest(spec["code"])
    except Exception as exc:                        # noqa: BLE001
        # register needs Supabase anyway; guessing here risks a duplicate
        # publish (Pinecone refuses) or a silent skip of a real revision.
        sys.exit(f"ERROR: gate cannot verify published state for "
                 f"{spec['code']} (Supabase unreachable: {exc}) — "
                 f"refusing to guess")

    # A Basic edition ("basic" upstream) is revision 0, as register stores it in hts_revisions: without this the gate
    # could not compare it, and would roll the published Basic edition out again every night until Rev 1.
    upstream_num = sail_revision_number(check.rev_id, check.rev_num)
    if not isinstance(upstream_num, int):
        log(f"gate: upstream revision {check.rev_id!r} has non-numeric "
            f"rev_num — cannot compare, proceeding (register will validate)")
        gh_output(gate="proceed", reason=f"non-numeric rev_num {check.rev_num!r}",
                  REV_ID=check.rev_id or "", YEAR=check.year or "",
                  REV_NUM=check.rev_num or "",
                  EFFECTIVE_DATE=check.effective_date)
        return

    upstream = (check.year, upstream_num)
    outputs = dict(REV_ID=check.rev_id, YEAR=check.year, REV_NUM=check.rev_num,
                   EFFECTIVE_DATE=check.effective_date)
    if registered is None:
        log(f"gate: no {spec['code']} revision registered yet — first rollout "
            f"({check.rev_id})")
        gh_output(gate="proceed", reason="first revision", **outputs)
        return
    if upstream > registered:
        # An adapter may vet the newer release before anything is built: a
        # complete but unusable upstream release (EU 2026-12: older than the
        # published one, leaf join impossible) is HELD -- a warning and exit
        # 0, the published revision keeps serving -- instead of failing red
        # every night until the publisher corrects it.
        vet = getattr(adapter, "vet_release", None)
        reason = vet(spec, args, check, registered) if vet else None
        if reason:
            # Green only for a grace period: a hold that outlives it turns the
            # leg red every night, or stale data would sit behind a green run
            # (issues are disabled on this repo, so a warning alerts no one).
            days = _held_days(check)
            limit = int(spec.get("hold_alarm_days", HOLD_ALARM_DAYS))
            step_summary(f"### {spec['code']}: release held\n\n{reason}\n\n"
                         f"Held {days if days is not None else '?'} days; "
                         f"the leg turns red after {limit}.\n")
            log(f"gate: {reason}")
            if days is not None and days > limit:
                msg = (f"{reason} Held {days} days since {check.effective_date} "
                       f"(alarm after {limit}).")
                print(f"::error title=HTS {spec['code']} release held {days} days::{msg}")
                gh_output(gate="held", reason=reason, held_overdue=msg, **outputs)
                sys.exit(f"ERROR: {msg}")
            print(f"::warning title=HTS {spec['code']} release held::{reason}")
            gh_output(gate="held", reason=reason, **outputs)
            sys.exit(0)
        resume = (" (already acquired locally — resuming an interrupted "
                  "rollout)" if registry_has(spec, check.rev_id) else "")
        log(f"gate: NEW revision {check.rev_id} upstream "
            f"(published: {registered[0]}_rev_{registered[1]}){resume}")
        gh_output(gate="proceed", reason=f"new revision {check.rev_id}", **outputs)
        return
    if upstream == registered:
        log(f"gate: up to date — {check.rev_id} is already published")
        gh_output(gate="skip", reason=f"up to date at {check.rev_id}", **outputs)
        sys.exit(0)
    print(f"::warning title=HTS {spec['code']} registry ahead of upstream::"
          f"published {registered[0]}_rev_{registered[1]} > upstream "
          f"{check.rev_id} — offset misconfiguration or upstream retraction")
    log(f"gate: published {registered[0]}_rev_{registered[1]} is AHEAD of "
        f"upstream {check.rev_id} — investigate; skipping is the safe action")
    gh_output(gate="skip", reason="registry ahead of upstream", **outputs)
    sys.exit(0)


# ─── Main ────────────────────────────────────────────────────────────

def main() -> int:
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--jurisdiction", "-j", required=True, help="US, CA, EU, DO, ...")
    p.add_argument("--revision", help="override, e.g. 2026_rev_8")
    p.add_argument("--dry-run", action="store_true",
                   help="build + report; skip every externally-writing step "
                        "(ship still runs with its own --dry-run)")
    p.add_argument("--from-step", help="step name, or 1-based index into this "
                                       "jurisdiction's step list")
    p.add_argument("--only", help="run exactly one step")
    p.add_argument("--until", help="stop after this step")
    p.add_argument("--plan-only", action="store_true",
                   help="print the plan (steps, env, artifacts) and exit")
    p.add_argument("--if-new", action="store_true",
                   help="exit 0 without running anything when the latest "
                        "upstream revision is already registered in Supabase "
                        "(the nightly idempotency gate)")
    p.add_argument("--acquire-adapter", help="override the spec's adapter "
                                             "(e.g. manual when a scraper breaks)")
    p.add_argument("--source", help="manual adapter: path to the source file")
    p.add_argument("--effective-date", help="manual adapter: ISO effective date")
    p.add_argument("--keep", type=int, default=None,
                   help="namespaces to retain at publish (default: spec, usually 3)")
    p.add_argument("--skip-scrape", action="store_true",
                   help="usitc adapter: skip the USITC release-list scrape")
    p.add_argument("--run-classify", action="store_true",
                   help="smoke: also run the classify canary")
    p.add_argument("--allow-large-diff", action="store_true",
                   help="verify: accept a diff beyond the gates (known restructure)")
    args = p.parse_args()

    os.chdir(REPO_ROOT)
    spec = load_spec(spec_path_for(args.jurisdiction))

    adapter_name = args.acquire_adapter or spec["acquire"]["adapter"]
    adapter = get_adapter(adapter_name)

    scheduled = plan_steps(spec, args.from_step, args.only, args.until, args.dry_run)

    # System-binary preflight (mdbtools etc.) — before any network call.
    if "acquire" in scheduled and not args.acquire_adapter:
        for binary in spec["acquire"].get("system_requires", []):
            if not shutil.which(binary):
                sys.exit(f"ERROR: {binary!r} not found on PATH (needed by the "
                         f"{adapter_name} adapter).\n"
                         f"  Debian/Ubuntu: sudo apt-get install -y mdbtools\n"
                         f"  macOS:         brew install mdbtools\n"
                         f"Or export the table elsewhere and re-run with "
                         f"--acquire-adapter manual --source <csv>.")

    missing_mods = missing_python_modules(spec, scheduled)
    if missing_mods:
        sys.exit(f"ERROR: Python module(s) {', '.join(missing_mods)} cannot be "
                 f"imported by {sys.executable}, and the {spec['code']} acquire/"
                 f"build steps need them.\n"
                 + python_module_hint(missing_mods))

    load_env_file()
    # sail-gtx reads notes from this index unless told otherwise
    # (server/src/config.ts pineconeNotesIndexName), so default to the same.
    os.environ.setdefault("PINECONE_NOTES_INDEX", DEFAULT_NOTES_INDEX)
    need = required_env(spec, scheduled)
    missing = [v for v in need if not os.environ.get(v)]

    if args.if_new and "acquire" in scheduled and not args.plan_only:
        gate_if_new(spec, adapter, args)
    if getattr(args, "rates_only", False):
        # Nomenclature unchanged upstream: refresh ONLY the duty artifacts
        # under the standing corpus revision. No publish/register/verify.
        scheduled = [st for st in scheduled
                     if st in ("acquire", "build", "ship")]
        log(f"rates-only refresh: steps reduced to {' -> '.join(scheduled)}")

    # Resolve (read-only) always runs; acquire (network) only when scheduled
    # and never under --plan-only.
    log(f"resolve {spec['code']} revision ({adapter_name})")
    do_fetch = "acquire" in scheduled and not args.plan_only
    res = adapter.fetch(spec, args) if do_fetch else adapter.resolve(spec, args)
    ctx = build_ctx(spec, res)
    ctx["source_url"] = getattr(res, "source_url", "")
    ctx["source_sha256"] = getattr(res, "source_sha256", "")
    ctx.update(getattr(res, "extras", {}) or {})

    errors = preflight_artifacts(spec, scheduled, ctx,
                                 rates_only=getattr(args, "rates_only", False))

    print(f"\n[plan] jurisdiction {spec['code']}  revision {ctx['revision']}  "
          f"namespace {ctx['namespace']}")
    for i, s in enumerate(spec["steps"], 1):
        mark = "RUN " if s in scheduled else "skip"
        print(f"[plan]   {i}. [{mark}] {s}")
    if need:
        print(f"[plan] env required: {', '.join(need)}")
    if args.plan_only:
        for e in errors:
            print(f"[plan] PREFLIGHT: {e}")
        if missing:
            print(f"[plan] env MISSING: {', '.join(missing)}")
        return 0

    if missing:
        sys.exit(f"ERROR: missing env vars for scheduled steps: {', '.join(missing)}\n"
                 f"       (set them in scripts/hts_automation/.env.hts_automation)")
    if errors:
        for e in errors:
            print(f"ERROR: {e}", file=sys.stderr)
        return 2

    execute_steps(spec, ctx, args, scheduled)

    if ctx.get("incomplete"):
        # Exit 0 so the workflow commits the registry; it raises the alarm and turns the leg red from the output.
        log(f"DONE, INCOMPLETE: {spec['code']} {ctx['revision']}: "
            + " | ".join(ctx["incomplete"].values()))
        return 0
    log(f"DONE — {spec['code']} {ctx['revision']} "
        f"(effective {ctx['effective_date']}): {' -> '.join(scheduled)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
