"""Planner logic: pure functions, no network, no secrets."""
import json
from pathlib import Path

import pytest

import spec as spec_mod
from steps import REGISTRY, step_consumes, producer_of

SPEC_DIR = Path(__file__).parents[2] / "config" / "jurisdictions"


def _load(name, monkeypatch):
    monkeypatch.chdir(SPEC_DIR.parents[1])
    return spec_mod.load_spec(SPEC_DIR / name)


def _plan(spec, **kw):
    # import inside: refresh.py inserts sys.path and chdirs only under main()
    import refresh
    return refresh.plan_steps(spec, kw.get("from_step"), kw.get("only"),
                              kw.get("until"), kw.get("dry_run", False))


def test_us_full_plan(monkeypatch):
    s = _load("us.json", monkeypatch)
    assert _plan(s) == ["acquire", "build", "notes", "verify", "publish",
                        "publish_notes", "register", "ship", "envvars", "smoke"]


def test_ca_full_plan(monkeypatch):
    s = _load("ca.json", monkeypatch)
    assert _plan(s) == ["acquire", "build", "verify", "publish", "register", "ship"]


def test_dry_run_drops_external_writes(monkeypatch):
    s = _load("ca.json", monkeypatch)
    assert _plan(s, dry_run=True) == ["acquire", "build", "verify", "ship"]
    # ship still runs (it passes --dry-run through to sail_gtx_commit.py)


def test_from_step_by_name(monkeypatch):
    s = _load("ca.json", monkeypatch)
    assert _plan(s, from_step="publish") == ["publish", "register", "ship"]


def test_from_step_by_index_is_jurisdiction_local(monkeypatch):
    s = _load("ca.json", monkeypatch)
    # 1-based into CA's own list: 3 = verify
    assert _plan(s, from_step="3") == ["verify", "publish", "register", "ship"]


def test_only_and_until(monkeypatch):
    s = _load("us.json", monkeypatch)
    assert _plan(s, only="publish") == ["publish"]
    assert _plan(s, until="build") == ["acquire", "build"]


def test_required_env_is_union_over_scheduled(monkeypatch):
    import refresh
    s = _load("ca.json", monkeypatch)
    # a CA dry-run needs NO secrets except the ship PAT
    env = refresh.required_env(s, _plan(s, dry_run=True))
    assert env == ["SAIL_GTX_REPO_PAT", "SAIL_GTX_PRODUCTION_BRANCH"]
    # the full CA run needs exactly pinecone + supabase + ship
    env_full = set(refresh.required_env(s, _plan(s)))
    assert env_full == {"PINECONE_API_KEY", "SUPABASE_URL",
                        "SUPABASE_SERVICE_ROLE_KEY", "SAIL_GTX_REPO_PAT",
                        "SAIL_GTX_PRODUCTION_BRANCH"}


def test_preflight_flags_missing_artifacts(monkeypatch, tmp_path):
    import refresh
    s = _load("ca.json", monkeypatch)
    monkeypatch.chdir(tmp_path)  # nothing on disk
    ctx = {"source_csv": "nope.csv", "corpus_jsonl": "nope.jsonl",
           "codes_json": "nope.codes.json", "manifest_json": "nope.manifest.json",
           "coverage_json": "nope.coverage.json", "diff_json": "nope.diff.json",
           "dataset_json": "", "env_snapshot": "/tmp/x.json"}
    errors = refresh.preflight_artifacts(s, ["publish", "register", "ship"], ctx)
    # publish consumes corpus_jsonl+manifest (producer build not scheduled),
    # ship consumes codes_json
    joined = "\n".join(errors)
    assert "corpus_jsonl" in joined and "codes_json" in joined
    # ...and scheduling build clears those complaints about build's products
    errors2 = refresh.preflight_artifacts(
        s, ["build", "verify", "publish", "register", "ship"], ctx)
    joined2 = "\n".join(errors2)
    assert "corpus_jsonl" not in joined2 and "codes_json" not in joined2
    # but build itself needs the source now
    assert "source_csv" in joined2


def test_us_ship_consumes_dataset(monkeypatch):
    s = _load("us.json", monkeypatch)
    assert "dataset_json" in step_consumes(s, "ship")
    assert "notes_json" not in step_consumes(s, "ship")
    assert s["notes"]["keep"] == 2
    ca = _load("ca.json", monkeypatch)
    assert "dataset_json" not in step_consumes(ca, "ship")


def test_ship_consumes_all_also_artifacts(monkeypatch):
    """A missing Explorer dataset or duty-rates dir must be a PLAN-time error,
    not a failure four steps into a run after a Pinecone publish."""
    s = _load("eu.json", monkeypatch)
    consumed = step_consumes(s, "ship")
    assert {"codes_json", "explorer_json", "rates_dir",
            "rates_index", "treatments_json"} <= set(consumed)


def test_build_produces_rates_when_spec_enables(monkeypatch):
    from steps import step_produces
    eu = _load("eu.json", monkeypatch)
    assert {"rates_dir", "rates_index", "treatments_json",
            "explorer_json"} <= set(step_produces(eu, "build"))
    us = _load("us.json", monkeypatch)
    assert "rates_dir" not in step_produces(us, "build")
    assert "explorer_json" not in step_produces(us, "build")
    # so the preflight maps them to build
    assert producer_of(eu, "rates_dir") == "build"


def test_producer_map(monkeypatch):
    s = _load("ca.json", monkeypatch)
    assert producer_of(s, "corpus_jsonl") == "build"
    assert producer_of(s, "source_csv") == "acquire"
    assert producer_of(s, "diff_json") == "verify"


def test_us_notes_steps_are_additive_and_declared(monkeypatch):
    from steps import step_produces
    import refresh

    s = _load("us.json", monkeypatch)
    produced = set(step_produces(s, "notes"))
    assert produced == {
        "notes_json", "notes_manifest", "notes_gri_jsonl",
        "notes_section_jsonl", "notes_chapter_jsonl",
        # The chapter 99 U.S. notes file SAIL GTX's post-entry audit reads; shipped, never published to Pinecone.
        "ch99_notes_json",
    }
    assert set(step_consumes(s, "publish_notes")) == produced - {"notes_json", "ch99_notes_json"}
    assert set(refresh.required_env(s, ["publish_notes"])) == {
        "PINECONE_API_KEY", "PINECONE_NOTES_INDEX",
    }


def test_notes_step_builds_then_validates(monkeypatch):
    import refresh

    calls = []
    monkeypatch.setattr(refresh, "run", lambda cmd, exit_code: calls.append((cmd, exit_code)))
    spec = {
        "notes": {
            "max_removed_pct": 4,
            "max_added_pct": 9,
            "no_notes_chapters": [77],
        },
    }
    ctx = {
        "revision": "2026_rev_18",
        "notes_dir": "data/hts_notes/2026_rev_18",
        "notes_manifest": "notes.manifest.json",
        "notes_json": "notes.json",
    }

    refresh.do_notes(spec, ctx, object())

    assert len(calls) == 2
    assert calls[0][0][-4:] == [
        "--revision", "2026_rev_18", "--out-dir", "data/hts_notes/2026_rev_18",
    ]
    assert calls[1][0][-2:] == ["--no-notes-chapter", "77"]
    assert "validate_hts_notes.py" in calls[1][0][1]


def test_publish_notes_targets_explicit_index_and_three_family_namespaces(monkeypatch):
    import refresh

    calls = []
    monkeypatch.setattr(refresh, "run", lambda cmd, exit_code: calls.append((cmd, exit_code)))
    monkeypatch.setenv("PINECONE_NOTES_INDEX", "sail-hts-notes-dense")
    spec = {"notes": {"keep": 3, "golden_queries": "notes-goldens.json"}}
    ctx = {
        "namespace": "us__2026_rev_18",
        "notes_manifest": "notes.manifest.json",
        "notes_gri_jsonl": "gri.jsonl",
        "notes_section_jsonl": "section.jsonl",
        "notes_chapter_jsonl": "chapter.jsonl",
    }
    args = type("Args", (), {"keep": None})()

    refresh.do_publish_notes(spec, ctx, args)

    assert len(calls) == 3
    for family, (cmd, exit_code) in zip(("gri", "section", "chapter"), calls):
        assert exit_code == 3
        assert cmd[cmd.index("--index") + 1] == "sail-hts-notes-dense"
        assert cmd[cmd.index("--family") + 1] == family
        assert cmd[cmd.index("--namespace") + 1] == f"us__2026_rev_18__{family}"


def test_publish_notes_failure_stops_before_register(monkeypatch):
    import refresh

    seen = []

    def fail_publish_notes(*_args):
        seen.append("publish_notes")
        raise RuntimeError("notes publish failed")

    monkeypatch.setitem(refresh.STEP_IMPL, "publish_notes", fail_publish_notes)
    monkeypatch.setitem(
        refresh.STEP_IMPL,
        "register",
        lambda *_args: seen.append("register"),
    )

    with pytest.raises(RuntimeError, match="notes publish failed"):
        refresh.execute_steps(
            {"code": "US"},
            {"revision": "2026_rev_18"},
            object(),
            ["publish_notes", "register"],
        )

    assert seen == ["publish_notes"]


def test_language_artifacts_have_build_as_producer(monkeypatch):
    """CH/EU/KR ship per-language corpora + Explorer datasets; the preflight
    must know build produces them or a full rollout dies at plan time."""
    from steps import step_produces
    ch = _load("ch.json", monkeypatch)
    produced = set(step_produces(ch, "build"))
    for lang in ("de", "fr", "it"):
        assert f"corpus_jsonl_{lang}" in produced
        assert f"explorer_json_{lang}" in produced
        assert producer_of(ch, f"explorer_json_{lang}") == "build"


def test_rates_only_ship_consumes_only_duty_artifacts(monkeypatch):
    """A rates-only refresh never rebuilds the corpus/Explorer artifacts, so
    the preflight must not demand them (CH 2026-09-02 regression)."""
    ch = _load("ch.json", monkeypatch)
    full = set(step_consumes(ch, "ship"))
    reduced = set(step_consumes(ch, "ship", rates_only=True))
    assert "explorer_json_de" in full
    assert reduced <= {"rates_dir", "rates_index", "treatments_json"} | set(
        REGISTRY["ship"].consumes)
    assert "explorer_json_de" not in reduced
    assert "explorer_json" not in reduced
    assert {"rates_dir", "rates_index", "treatments_json"} <= reduced


def test_python_requires_preflight_only_for_acquire_and_build(monkeypatch):
    """Taiwan reads its legacy BIFF .xls with xlrd in acquire AND build. A
    missing module must stop refresh.py before any download, not after."""
    import importlib.util
    import refresh
    s = _load("tw.json", monkeypatch)
    assert s["acquire"]["python_requires"] == ["xlrd"]
    monkeypatch.setattr(importlib.util, "find_spec", lambda name: None)
    assert refresh.missing_python_modules(s, ["acquire", "build"]) == ["xlrd"]
    assert refresh.missing_python_modules(s, ["build"]) == ["xlrd"]
    assert refresh.missing_python_modules(s, ["publish", "register"]) == []
    monkeypatch.setattr(importlib.util, "find_spec", lambda name: object())
    assert refresh.missing_python_modules(s, ["acquire", "build"]) == []
    # Specs that declare nothing are never blocked.
    monkeypatch.setattr(importlib.util, "find_spec", lambda name: None)
    assert refresh.missing_python_modules(_load("ca.json", monkeypatch), ["acquire"]) == []


def test_python_module_hint_names_an_interpreter_that_works(monkeypatch, tmp_path):
    """The venv on PATH may have neither the requirements nor pip, so "pip
    install into this interpreter" is a dead end (observed: "No module named
    pip"). Name one that can import them instead."""
    import subprocess
    import refresh
    good = str(tmp_path / "good-python")
    monkeypatch.setattr(refresh.shutil, "which", lambda name: good)
    monkeypatch.setattr(refresh.subprocess, "run",
                        lambda cmd, **kw: subprocess.CompletedProcess(
                            cmd, 0 if cmd[0] == good else 1))
    monkeypatch.setattr(refresh.importlib.util, "find_spec", lambda name: None)
    hint = refresh.python_module_hint(["xlrd"])
    assert good in hint and "refresh.py" in hint
    assert "has no pip" in hint          # no pip here -> say so, don't suggest it


def test_python_module_hint_suggests_pip_when_available(monkeypatch):
    import subprocess
    import refresh
    monkeypatch.setattr(refresh.shutil, "which", lambda name: None)
    monkeypatch.setattr(refresh.subprocess, "run",
                        lambda cmd, **kw: subprocess.CompletedProcess(cmd, 1))
    monkeypatch.setattr(refresh.importlib.util, "find_spec", lambda name: object())
    hint = refresh.python_module_hint(["xlrd"])
    assert "pip install -r" in hint


# ─── A Basic edition is revision 0 wherever SAIL GTX reads it ────────

def _basic_ctx(monkeypatch, tmp_path):
    import refresh
    from types import SimpleNamespace
    s = _load("us.json", monkeypatch)
    monkeypatch.chdir(tmp_path)
    # usitc_native.latest_revision gives a Basic edition REV_NUM "basic".
    return s, refresh.build_ctx(s, SimpleNamespace(
        year=2027, rev_num="basic", rev_id="2027_basic", effective_date="2027-01-20",
        effective_date_label="January 20, 2027", source_csv="hts.csv", source_json="hts_2027_basic.json"))


def test_register_envvars_and_smoke_give_sail_revision_0_for_a_basic_edition(monkeypatch, tmp_path):
    import subprocess
    import refresh
    s, ctx = _basic_ctx(monkeypatch, tmp_path)
    calls = []
    monkeypatch.setattr(refresh, "run", lambda cmd, exit_code: calls.append(cmd))
    monkeypatch.setattr(refresh, "append_registry", lambda spec, ctx: None)
    monkeypatch.setattr(refresh.subprocess, "run",
                        lambda cmd, **kw: calls.append(cmd) or subprocess.CompletedProcess(cmd, 0))
    refresh.do_register(s, ctx, object())
    refresh.do_envvars(s, ctx, object())
    refresh.do_smoke(s, ctx, object())
    register, envvars, smoke = calls
    for cmd in calls:
        assert cmd[cmd.index("--year") + 1] == "2027" and cmd[cmd.index("--rev-num") + 1] == "0"
    # the Pinecone namespace and this repo's own ids keep "basic"
    assert register[register.index("--pinecone-namespace") + 1] == "us__2027_rev_basic"
    assert (ctx["number"], ctx["revision"]) == ("basic", "2027_basic")


def test_the_gate_compares_a_basic_edition_as_revision_0(monkeypatch, tmp_path):
    import check_upstream
    import refresh
    from types import SimpleNamespace
    s, _ = _basic_ctx(monkeypatch, tmp_path)
    out = tmp_path / "github_output"
    monkeypatch.setenv("GITHUB_OUTPUT", str(out))
    upstream = check_upstream.UpstreamCheck(status="available", rev_id="2027_basic", year=2027, rev_num="basic",
                                            effective_date="2027-01-20")
    adapter = SimpleNamespace(check_latest=lambda spec, args: upstream)
    monkeypatch.setattr(check_upstream, "registry_has", lambda spec, rev: False)

    monkeypatch.setattr(check_upstream, "supabase_latest", lambda code: (2026, 24))
    refresh.gate_if_new(s, adapter, SimpleNamespace())          # newer than 2026 Rev 24: proceed
    assert "gate=proceed" in out.read_text() and "reason=new revision 2027_basic" in out.read_text()

    out.write_text("")
    monkeypatch.setattr(check_upstream, "supabase_latest", lambda code: (2027, 0))
    with pytest.raises(SystemExit) as stop:                      # registered as 2027_rev_0: nothing to do
        refresh.gate_if_new(s, adapter, SimpleNamespace())
    assert stop.value.code == 0 and "gate=skip" in out.read_text()
    assert "REV_NUM=basic" in out.read_text()                   # the tracker's own id in its outputs


@pytest.mark.parametrize("current, previous_in_sail", [
    ("us_2027_rev_1.codes.json", "us_2027_rev_0.codes.json"),          # the revision after a Basic edition
    ("us_2027_rev_basic.codes.json", "us_2026_rev_24.codes.json"),     # a Basic edition is not its own previous
])
def test_verify_fetches_the_previous_index_by_sails_name(monkeypatch, tmp_path, current, previous_in_sail):
    import diff_revisions
    registry = tmp_path / "revision_dates.csv"
    rows = [("2026_rev_24", "2026-12-07"), ("2027_basic", "2027-01-20")]
    if current == "us_2027_rev_1.codes.json":
        rows.append(("2027_rev_1", "2027-02-10"))
    registry.write_text("revision,effective_date\n" + "".join(f"{r},{d}\n" for r, d in rows))
    monkeypatch.setenv("SAIL_GTX_REPO_PAT", "invented-token")
    urls = []

    def urlopen(request, timeout=None):
        urls.append(request.full_url)
        raise OSError("offline")

    monkeypatch.setattr("urllib.request.urlopen", urlopen)
    assert diff_revisions.fetch_prev_from_github("US", tmp_path / current, registry) is None
    assert urls and urls[0].split("?")[0].endswith(f"/server/data/hts/{previous_in_sail}")
