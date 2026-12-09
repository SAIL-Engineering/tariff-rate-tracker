from __future__ import annotations

import json

import pinecone_sync


def test_every_subcommand_accepts_an_explicit_index():
    parser = pinecone_sync.build_parser()
    cases = [
        ["list", "--index", "notes"],
        ["upsert", "--index", "notes", "--jsonl", "x.jsonl", "--namespace", "x"],
        ["verify", "--index", "notes", "--namespace", "x"],
        ["delete", "--index", "notes", "--namespace", "x"],
        ["swap", "--index", "notes", "--jsonl", "x.jsonl", "--namespace", "x"],
    ]
    for argv in cases:
        assert parser.parse_args(argv).index == "notes"


def test_notes_goldens_filter_by_family(tmp_path):
    path = tmp_path / "goldens.json"
    path.write_text(json.dumps([
        {"family": "gri", "query": "unfinished article", "expect_cite_id": "GRI-2(a)"},
        {"family": "chapter", "query": "toy blocks", "expect_cite_id": "N-95-1"},
    ]))

    assert pinecone_sync.load_golden_queries(str(path), "gri") == [
        ("unfinished article", "cite_id", "GRI-2(a)"),
    ]


def test_index_host_uses_the_explicit_name(monkeypatch):
    urls = []
    monkeypatch.setattr(
        pinecone_sync,
        "_request",
        lambda url, **_kwargs: urls.append(url) or {"host": "notes.example"},
    )

    assert pinecone_sync.index_host("sail-hts-notes-dense") == "notes.example"
    assert urls == ["https://api.pinecone.io/indexes/sail-hts-notes-dense"]


def test_notes_swap_prunes_only_its_own_family(monkeypatch):
    namespaces = {
        "us__2026_rev_18": 100,
        "us__2026_rev_18__section": 20,
        "us__2026_rev_18__chapter": 200,
        "us__2026_rev_16__gri": 16,
        "us__2026_rev_17__gri": 17,
        "us__2026_rev_18__gri": 18,
    }
    deleted = []
    monkeypatch.setattr(pinecone_sync, "index_host", lambda _index: "notes.host")
    monkeypatch.setattr(pinecone_sync, "list_namespaces", lambda _host: namespaces)
    monkeypatch.setattr(pinecone_sync, "cmd_upsert", lambda _args: None)
    monkeypatch.setattr(pinecone_sync, "cmd_verify", lambda _args: None)
    monkeypatch.setattr(
        pinecone_sync,
        "_request",
        lambda url, **kwargs: deleted.append((url, kwargs.get("method"))),
    )
    args = type("Args", (), {
        "index": "sail-hts-notes-dense",
        "namespace": "us__2026_rev_18__gri",
        "keep": 2,
    })()

    pinecone_sync.cmd_swap(args)

    assert deleted == [
        ("https://notes.host/namespaces/us__2026_rev_16__gri", "DELETE"),
    ]


# ─── 2026-12: US 2026_rev_24 stuck on an oversized note and its own resume ──

import argparse                                                   # noqa: E402

import pytest                                                     # noqa: E402


def _note(rid, text):
    return {"_id": rid, "cite_id": rid, "chunk_text": text,
            "display_text": f"[{rid}] Chapter 98.XX, Additional U.S. Note 6: {text}"}


def test_an_oversized_note_is_sent_without_its_duplicate_display_text(capsys):
    big = _note("AUSN-98.XX-6", "Haiti HOPE " * 2500)            # ~27 KB, as printed
    small = _note("N-84-1", "short note")
    records = [small, big]
    trimmed = pinecone_sync.fit_metadata(records)
    assert len(trimmed) == 1 and trimmed[0].startswith("AUSN-98.XX-6 (")
    assert "display_text" not in big and big["chunk_text"].startswith("Haiti HOPE")
    assert "display_text" in small                                # untouched
    assert pinecone_sync.metadata_bytes(big) <= pinecone_sync.METADATA_LIMIT_BYTES


def test_a_note_too_big_even_alone_stops_the_run_by_name():
    huge = _note("AUSN-98.XX-9", "x" * 45000)
    with pytest.raises(SystemExit, match="AUSN-98.XX-9 carries"):
        pinecone_sync.fit_metadata([huge])


def _upsert_args(tmp_path, expected, n_records=None):
    jsonl = tmp_path / "us_2026_rev_24.notes.chapter.jsonl"
    n = expected if n_records is None else n_records
    jsonl.write_text("".join(json.dumps(_note(f"US|2026_rev_24|n|{i}", "t")) + "\n" for i in range(n)))
    manifest = tmp_path / "m.json"
    manifest.write_text(json.dumps({"jurisdiction": "US", "revision": "2026_rev_24", "record_count": expected}))
    return argparse.Namespace(index="notes", jsonl=str(jsonl), manifest=str(manifest),
                              family=None, namespace="us__2026_rev_24__chapter", force=False)


def _counts(monkeypatch, *seq):
    seq = list(seq)
    monkeypatch.setattr(pinecone_sync, "index_host", lambda _i: "h")
    monkeypatch.setattr(pinecone_sync, "list_namespaces",
                        lambda _h: {"us__2026_rev_24__chapter": seq.pop(0) if len(seq) > 1 else seq[0]})
    sent = []
    monkeypatch.setattr(pinecone_sync, "upsert_jsonl", lambda h, ns, p: sent.append(ns) or 5)
    monkeypatch.setattr(pinecone_sync, "wait_for_count", lambda h, ns, n: None)
    return sent


def test_a_finished_upload_is_resumed_without_resending(tmp_path, monkeypatch, capsys):
    sent = _counts(monkeypatch, 5)
    pinecone_sync.cmd_upsert(_upsert_args(tmp_path, 5))
    assert sent == [] and "nothing re-sent" in capsys.readouterr().out


def test_a_partial_upload_is_completed_by_id_and_must_land_exactly(tmp_path, monkeypatch):
    sent = _counts(monkeypatch, 3, 5)                # 3 before, 5 after
    pinecone_sync.cmd_upsert(_upsert_args(tmp_path, 5))
    assert sent == ["us__2026_rev_24__chapter"]
    _counts(monkeypatch, 3, 6)                       # an older build's stale id survives
    with pytest.raises(SystemExit, match="held records from another build"):
        pinecone_sync.cmd_upsert(_upsert_args(tmp_path, 5))


def test_a_namespace_holding_more_than_the_manifest_is_still_refused(tmp_path, monkeypatch):
    _counts(monkeypatch, 9)
    with pytest.raises(SystemExit, match="merge two corpora"):
        pinecone_sync.cmd_upsert(_upsert_args(tmp_path, 5))
