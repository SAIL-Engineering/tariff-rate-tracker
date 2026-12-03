"""acquire/eu_taric.fetch(): the manifest-parsing path, against fixtures in
the vendored downloader's REAL schema (latest.json is a POINTER; the file
list lives in metadata.json). The first version of fetch() read a schema
that did not exist and KeyError'd — this test pins the contract."""
import json
from pathlib import Path

import pytest

from acquire import eu_taric


class _Args:
    source = None
    revision = None
    effective_date = None


def test_fetch_parses_pointer_and_manifest(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    out_dir = tmp_path / "data/eu_tariff_source/.circabc_download"
    release_dir = out_dir / "2026" / "2026-08"
    release_dir.mkdir(parents=True)

    files = []
    for logical in ("nomenclature_en", "nomenclature_fr", "declarable_codes",
                    "duties_import", "geo_composition", "measure_exclusions",
                    "measure_conditions", "addcodes_descriptions"):
        f = release_dir / f"{logical}.xlsx"
        f.write_bytes(b"PK\x03\x04fixture")
        files.append({"logical_name": logical, "local_file": str(f)})

    manifest_path = release_dir / "metadata.json"
    manifest_path.write_text(json.dumps({"files": files}))
    (out_dir / "latest.json").write_text(json.dumps({
        "dataset": "EU TARIC monthly database extraction",
        "release_month": "2026-08",
        "snapshot_date": None,
        "release_folder_id": "x",
        "release_folder_url": "https://circabc.europa.eu/ui/group/g/library/x",
        "metadata_file": str(manifest_path),
        "updated_at_utc": "2026-08-27T00:00:00Z",
    }))

    monkeypatch.setattr(eu_taric, "convert",
                        lambda nom, dec, dest, check_lang=None, as_of=None:
                        dest.parent.mkdir(parents=True, exist_ok=True)
                        or dest.write_text("GOODS_CODE\n"))
    import acquire.vendor.eu_taric_downloader as vendor
    monkeypatch.setattr(vendor, "main", lambda argv: 0)

    spec = {"acquire": {"options": {}}, "registry": None}
    res = eu_taric.fetch(spec, _Args())
    assert res.rev_id == "2026_rev_8" and res.year == 2026 and res.rev_num == 8
    assert res.effective_date == "2026-08-01"
    assert res.source_url.startswith("https://circabc")
    assert set(res.extras) == {"eu_duties_xlsx", "eu_geo_xlsx",
                               "eu_exclusions_xlsx", "eu_conditions_xlsx",
                               "eu_addcodes_xlsx"}


def test_fetch_fails_without_exclusions(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    out_dir = tmp_path / "data/eu_tariff_source/.circabc_download"
    release_dir = out_dir / "2026" / "2026-08"
    release_dir.mkdir(parents=True)
    files = []
    for logical in ("nomenclature_en", "declarable_codes", "duties_import",
                    "geo_composition"):
        f = release_dir / f"{logical}.xlsx"
        f.write_bytes(b"PK\x03\x04")
        files.append({"logical_name": logical, "local_file": str(f)})
    mp = release_dir / "metadata.json"
    mp.write_text(json.dumps({"files": files}))
    (out_dir / "latest.json").write_text(json.dumps(
        {"release_month": "2026-08", "metadata_file": str(mp)}))
    import acquire.vendor.eu_taric_downloader as vendor
    monkeypatch.setattr(vendor, "main", lambda argv: 0)
    with pytest.raises(SystemExit, match="Measure exclusions"):
        eu_taric.fetch({"acquire": {"options": {}}}, _Args())


# ─── end dates: future vs past ───────────────────────────────────────

import csv as _csv                                           # noqa: E402
import datetime as _dt                                       # noqa: E402


def _write(path, rows):
    with path.open("w", newline="", encoding="utf-8") as fh:
        _csv.writer(fh).writerows(rows)
    return path


def _sources(tmp_path, nom_end, dec_end):
    """One chapter + one heading + one 10-digit line, with the end dates under
    test on the 10-digit line (Nomenclature uses DD-MM-YYYY, Declarable DDMMYYYY)."""
    nom = _write(tmp_path / "nom.csv", [
        ["Goods code", "Start date", "End date", "Language", "Hier. Pos.",
         "Indent", "Description", "Descr. start date"],
        ["0100000000 80", "01-01-1972", "", "EN", "", "", "LIVE ANIMALS", ""],
        ["0201000000 80", "01-01-1972", "", "EN", "", "-", "Meat of bovine animals", ""],
        ["0201300031 80", "01-01-2022", nom_end, "EN", "", "--", "Thick flank", ""],
    ])
    dec = _write(tmp_path / "dec.csv", [
        ["Goods code", "Start date", "Decl. start date", "IS_LEAF", "End date"],
        # Every nomenclature line has a declarable row (the real files are
        # row-for-row); only leaves carry IS_LEAF=1.
        ["0100000000 80", "01-01-1972", "01-01-1972", "0", ""],
        ["0201000000 80", "01-01-1972", "01-01-1972", "0", ""],
        ["0201300031 80", "01-01-2022", "01-01-2022", "1", dec_end],
    ])
    return nom, dec


def _rows(path):
    with path.open(newline="", encoding="utf-8") as fh:
        return list(_csv.DictReader(fh))


def test_future_end_date_keeps_the_code_and_its_leaf_flag(tmp_path):
    """TARIC's 2026-10 release end-dated 80 nomenclature lines and 83
    declarable rows at 31-12-2026. They are declarable until then: dropping
    them lost 71 live codes and broke the join for 3 (EU/XI failed from
    2026-10-02)."""
    nom, dec = _sources(tmp_path, "31-12-2026", "31122026")
    out = tmp_path / "out.csv"
    stats = eu_taric.convert(nom, dec, out, as_of=_dt.date(2026, 10, 1))
    assert stats["end_dated_dropped"] == 0 and stats["unjoined"] == 0
    rows = _rows(out)
    assert [r["GOODS_CODE"] for r in rows] == ["0100000000", "0201000000", "0201300031"]
    assert rows[-1]["IS_LEAF"] == "1"


def test_past_end_date_drops_the_code(tmp_path):
    nom, dec = _sources(tmp_path, "31-12-2026", "31122026")
    out = tmp_path / "out.csv"
    stats = eu_taric.convert(nom, dec, out, as_of=_dt.date(2027, 1, 1))
    assert stats["end_dated_dropped"] == 1
    assert [r["GOODS_CODE"] for r in _rows(out)] == ["0100000000", "0201000000"]


def test_missing_declarable_entry_still_fails_loudly(tmp_path):
    nom, dec = _sources(tmp_path, "", "")
    _write(dec, [  # the 10-digit line's row is gone
        ["Goods code", "Start date", "Decl. start date", "IS_LEAF", "End date"],
        ["0100000000 80", "01-01-1972", "01-01-1972", "0", ""],
        ["0201000000 80", "01-01-1972", "01-01-1972", "0", ""],
    ])
    with pytest.raises(SystemExit, match="no entry in"):
        eu_taric.convert(nom, dec, tmp_path / "out.csv", as_of=_dt.date(2026, 10, 1))


def test_unparseable_date_fails_loudly(tmp_path):
    nom, dec = _sources(tmp_path, "2026/12/31", "31122026")
    with pytest.raises(SystemExit, match="unparseable TARIC date"):
        eu_taric.convert(nom, dec, tmp_path / "out.csv", as_of=_dt.date(2026, 10, 1))


@pytest.mark.parametrize("raw,expected", [
    ("31-12-2026", _dt.date(2026, 12, 31)),
    ("31122026", _dt.date(2026, 12, 31)),
    ("", None),
    (None, None),
])
def test_parse_eu_date(raw, expected):
    assert eu_taric._parse_eu_date(raw) == expected


# ─── 2026-12: a release older than the published one ─────────────────
# Shaped on the real December export: 2918220000 80 stays open in
# Nomenclature, but its only Declarable codes row is the leaf row that ended
# 22-09-2026 (the September subdivision into 2918220020 / 2918220080, and the
# parent's IS_LEAF 0 row from 23-09-2026, are missing).

def _december(tmp_path, with_parent_row=False):
    nom = _write(tmp_path / "nom.csv", [
        ["Goods code", "Start date", "End date", "Language", "Hier. Pos.",
         "Indent", "Description", "Descr. start date"],
        ["2900000000 80", "01-01-1972", "", "EN", "", "", "ORGANIC CHEMICALS", ""],
        ["2918000000 80", "01-01-1972", "", "EN", "", "-", "Carboxylic acids", ""],
        ["2918220000 80", "01-01-1972", "", "EN", "", "- - ", "o-Acetylsalicylic acid", ""],
        ["2918300000 80", "01-01-1972", "", "EN", "", "- ", "Other", ""],
        ["2918990000 80", "08-08-2026", "", "EN", "", "- ", "Newest line", ""],
    ])
    dec_rows = [
        ["Goods code", "Start date", "Decl. start date", "IS_LEAF", "End date"],
        ["2900000000 80", "01-01-1972", "01-01-1972", "0", ""],
        ["2918000000 80", "01-01-1972", "01-01-1972", "0", ""],
        ["2918220000 80", "01-01-1972", "01-07-2025", "1", "22092026"],
        ["2918300000 80", "01-01-1972", "01-01-1972", "1", ""],
        ["2918990000 80", "08-08-2026", "08-08-2026", "1", ""],
    ]
    if with_parent_row:
        dec_rows.append(["2918220000 80", "01-01-1972", "23-09-2026", "0", ""])
    return nom, _write(tmp_path / "dec.csv", dec_rows)


def test_leaf_conflict_names_the_line_and_both_sheets_dates(tmp_path):
    nom, dec = _december(tmp_path)
    found = eu_taric.leaf_conflicts(eu_taric._read_rows(nom), eu_taric._read_rows(dec),
                                    _dt.date(2026, 12, 1))
    assert [c["code"] for c in found] == ["2918220000"]
    assert eu_taric.describe_leaf_conflict(found[0]) == (
        "2918220000 80: Nomenclature valid 1972-01-01 to open; Declarable codes: "
        "IS_LEAF 1, declarable 2025-07-01 to 2026-09-22")
    with pytest.raises(SystemExit) as exc:
        eu_taric.convert(nom, dec, tmp_path / "out.csv", as_of=_dt.date(2026, 12, 1))
    msg = str(exc.value)
    assert "2918220000 80: Nomenclature valid 1972-01-01 to open" in msg
    assert "Do not re-open expired leaf rows" in msg


def test_a_parent_row_in_force_is_not_a_conflict(tmp_path):
    """The October export: the parent turned IS_LEAF 0 from 23-09-2026."""
    nom, dec = _december(tmp_path, with_parent_row=True)
    assert eu_taric.leaf_conflicts(eu_taric._read_rows(nom), eu_taric._read_rows(dec),
                                   _dt.date(2026, 12, 1)) == []


def _published(path, rows):
    return _write(path, [["GOODS_CODE", "SUFFIX", "INDENT", "DESCRIPTION", "IS_LEAF", "START_DATE"], *rows])


def test_release_older_than_the_published_one_is_a_regression(tmp_path):
    nom, _ = _december(tmp_path)
    prev = _published(tmp_path / "eu_tariff_2026_rev_11.csv", [
        ["2918220020", "80", "4", "o-Acetylsalicylic acid (CAS RN 50-78-2)", "1", "23-09-2026"],
        ["2918220080", "80", "4", "Other", "1", "23-09-2026"],
        ["2932130030", "80", "4", "x", "1", "31-10-2026"],
        ["2918300000", "80", "2", "Other", "1", "01-01-1972"],
    ])
    reg = eu_taric.release_regression(eu_taric._read_rows(nom), prev)
    assert reg["newest_start"] == "2026-08-08" and reg["previous_newest_start"] == "2026-10-31"
    assert [c for c, _ in reg["lost"]] == ["2918220020 80", "2918220080 80", "2932130030 80"]
    assert "lacks 3 lines the published release carries" in eu_taric.describe_regression(reg)


def test_a_newer_release_is_not_a_regression(tmp_path):
    """Good releases drop lines too (15 open 2026-08 lines are absent from
    2026-09); only going back in time is a regression."""
    nom, _ = _december(tmp_path)
    prev = _published(tmp_path / "eu_tariff_2026_rev_7.csv", [
        ["2918300000", "80", "2", "Other", "1", "01-01-1972"],
        ["7019630019", "80", "4", "dropped by a good release", "1", "01-07-2026"],
    ])
    assert eu_taric.release_regression(eu_taric._read_rows(nom), prev) is None
    assert eu_taric.release_regression(eu_taric._read_rows(nom), None) is None


def test_previous_canonical_csv_is_the_newest_older_one(tmp_path):
    d = tmp_path / "eu"
    d.mkdir()
    for name in ("eu_tariff_2026_rev_9.csv", "eu_tariff_2026_rev_11.csv",
                 "eu_tariff_2026_rev_11.de.csv", "eu_tariff_2026_rev_12.csv"):
        (d / name).write_text("x")
    tmpl = str(d / "eu_tariff_{year}_rev_{number}.csv")
    assert eu_taric.previous_canonical_csv(tmpl, 2026, 12).name == "eu_tariff_2026_rev_11.csv"
    assert eu_taric.previous_canonical_csv(tmpl, 2026, 9) is None


def _vet(tmp_path, monkeypatch, nom, dec, prev_dir):
    from check_upstream import UpstreamCheck

    def download_file(session, node, dest, timeout, force):
        assert force is True                 # a republished file is always seen
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(Path(node["src"]).read_bytes())

    # patch the real module's functions: `from .vendor import ...` resolves the
    # package attribute, so a sys.modules stand-in is bypassed once the real
    # module has been imported (test_fetch_parses_pointer_and_manifest does)
    import acquire.vendor.eu_taric_downloader as vendor
    monkeypatch.setattr(vendor, "make_session", lambda: None)
    monkeypatch.setattr(vendor, "download_file", download_file)
    monkeypatch.chdir(tmp_path)
    check = UpstreamCheck(status="available", rev_id="2026_rev_12", year=2026, rev_num=12,
                          effective_date="2026-12-01",
                          extras={"eu_release": "2026-12",
                                  "eu_nodes": {"nomenclature_en": {"name": "Nomenclature EN.csv", "src": str(nom)},
                                               "declarable_codes": {"name": "Declarable codes.csv", "src": str(dec)}}})
    spec = {"code": "EU", "acquire": {"options": {"dest": str(prev_dir / "eu_tariff_{year}_rev_{number}.csv")}}}
    return eu_taric.vet_release(spec, None, check, (2026, 11))


def test_vet_release_holds_the_december_shape(tmp_path, monkeypatch, capsys):
    src = tmp_path / "src"
    src.mkdir()
    nom, dec = _december(src)
    _published(src / "eu_tariff_2026_rev_11.csv", [
        ["2918220020", "80", "4", "o-Acetylsalicylic acid (CAS RN 50-78-2)", "1", "23-09-2026"]])
    reason = _vet(tmp_path, monkeypatch, nom, dec, src)
    assert reason.startswith("CIRCABC release 2026-12 is held: older than the published release (1 lines lost)")
    assert "2026_rev_11 stays published" in reason
    out = capsys.readouterr().out
    assert "lost: 2918220020 80 (published from 2026-09-23)" in out
    assert "2918220000 80: Nomenclature valid 1972-01-01 to open" in out


def test_vet_release_passes_a_good_release(tmp_path, monkeypatch):
    src = tmp_path / "src"
    src.mkdir()
    nom, dec = _december(src, with_parent_row=True)
    _published(src / "eu_tariff_2026_rev_11.csv", [["2918300000", "80", "2", "Other", "1", "01-01-1972"]])
    assert _vet(tmp_path, monkeypatch, nom, dec, src) is None


def test_a_re_uploaded_copy_is_the_same_workbook_and_the_newest_wins():
    """CIRCABC staff re-upload corrected files beside the originals with a copy
    suffix ("Declarable codes (1).xlsx" was the only declarable file in
    2026-06). An exact-name match would keep reading the broken original, or
    see no file at all, and a corrected release would never be built."""
    from acquire.vendor import eu_taric_downloader as vendor

    def node(name, modified, nid):   # the CIRCABC children payload's shape
        return {"id": nid, "name": name, "type": "cm:content",
                "properties": {"mimetype": "application/vnd.ms-excel", "modified": modified}}

    old = node("Declarable codes.xlsx", "2026-12-01T09:33:00Z", "old")
    new = node("Declarable codes (1).xlsx", "2026-12-04T08:00:00Z", "new")
    tight = node("Measure conditions(1).xlsx", "2026-02-02T08:43:00Z", "mc")
    upper = node("Nomenclature DE.XLSX", "2026-04-10T06:23:00Z", "de")
    picked = vendor.match_required_files([old, new, tight, upper])
    assert picked["declarable_codes"]["id"] == "new"
    assert picked["measure_conditions"]["id"] == "mc"
    assert picked["nomenclature_de"]["id"] == "de"
