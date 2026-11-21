"""Taiwan adapter: note_8 parsing (continuation lines, dash levels,
sections), bilingual canonical emission, reconciliation, the logout-stub
tripwire and the three-outcome gate."""
import argparse
import csv
import json
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).parents[2] / "scripts" / "hts_automation"))

from acquire import tw_customs as tw  # noqa: E402


NOTE8_EN = """HS_NO     NOTE\r
01       Chapter 1 live animals\r
0101     Live horses, asses, mules and hinnies\r
01012    -Horses :\r
010121   Pure-bred breeding animals\r
01012100 Live horses, pure-bred breeding animals\r
29       Chapter 29 organic chemicals\r
2931     Other organo-inorganic compounds\r
293153   O-(3-chloropropyl) O-[4-nitro]\r
methylphosphonothionate\r
29315300 Same wrapped leaf\r
S01      SECTION I LIVE ANIMALS; ANIMAL PRODUCTS\r
S06      SECTION VI PRODUCTS OF THE CHEMICAL OR ALLIED INDUSTRIES\r
"""

NOTE8_ZH = """HS_NO     NOTE\r
01       第１章　活動物\r
0101     馬、驢、騾及駃騠\r
01012    ─馬︰\r
010121   純種繁殖用\r
01012100 馬，純種繁殖用\r
29       第２９章　有機化學品\r
2931     其他有機無機化合物\r
293153   某化學品\r
29315300 某化學品葉\r
S01      第１類　活動物；動物產品\r
S06      第６類　化學品\r
"""


# The Ministry of Finance law page's header, as served on 2026-11-21 (trimmed),
# padded to a real page's size.
def _law_page(date="民國 115 年 01 月 28 日", name="海關進口稅則",
              order="華總一經字第11500007801號 令"):
    return (
        '<html><body><table class="table table-bordered tab-edit">\n<tr>\n'
        f'<th>法規名稱：</th>\n<td>{name}<span class="label-eng">'
        '<a href="EngLawList.aspx?id=FL006328" title="英譯資料">英</a></span></td>\n'
        '</tr>\n<tr>\n<th>公發布日：</th>\n<td>\n 民國 17 年 12 月 07 日\n</td>\n</tr>\n'
        '<tr id="ctl00_cp_content_lawheader1_trAmdDate">\n'
        '<th id="ctl00_cp_content_lawheader1_thAmdDate">修正日期：</th>\n'
        f'\t<td>\n            {date}\n            \n        </td>\n</tr>\n'
        '<tr id="ctl00_cp_content_lawheader1_trODWord">\n\t<th>發文字號：</th>\n'
        f'\t<td>\n            {order}</td>\n</tr>\n</table>'
        + "<p>第一類 活動物；動物產品</p>" * 200 + "</body></html>")


@pytest.fixture(autouse=True)
def _no_live_law_page(monkeypatch):
    """The gate reads the Ministry of Finance page; no test reaches the network."""
    monkeypatch.setattr(tw, "fetch_law_page", lambda: _law_page())


def _overlay(tmp_path, monkeypatch, reviewed="2026-01-28",
             windows=(("2026-10-01", "2027-03-31"),)):
    path = tmp_path / "tw.json"
    path.write_text(json.dumps({
        "law_amendment_reviewed": {"amended": reviewed, "order": "華總一經字第11500007801號"},
        "rate_amendments": [
            {"id": f"n{i}", "regulation_id": f"台財關字第{i}號",
             "valid_from": a, "valid_until": b,
             "ends_early": "實施期間如遇稅則修正，機動稅率自動終止實施，改依修正後稅率課徵。"}
            for i, (a, b) in enumerate(windows)],
    }, ensure_ascii=False), encoding="utf-8")
    monkeypatch.setattr(tw, "OVERLAY_PATH", path)


def _write(tmp_path, name, text):
    p = tmp_path / name
    p.write_text(text, encoding="utf-8", newline="")
    return p


def test_parse_note8_continuations_and_sections(tmp_path):
    nodes, sections = tw.parse_note8(_write(tmp_path, "note_8_E.txt", NOTE8_EN))
    by = {n["code"]: n["desc"] for n in nodes}
    # wrapped description joined
    assert by["293153"] == "O-(3-chloropropyl) O-[4-nitro] methylphosphonothionate"
    # dash marker stripped
    assert by["01012"] == "Horses :"
    assert sections["S01"].startswith("SECTION I LIVE ANIMALS")
    assert len(sections) == 2


def test_parse_note8_layout_tripwire(tmp_path):
    bad = "HS_NO     NOTE\r\nnonsense first line\r\n"
    with pytest.raises(SystemExit):
        tw.parse_note8(_write(tmp_path, "bad.txt", bad))


def _leaves():
    return [
        {"code": "01012100003", "zh": "馬，純種繁殖用", "en": "Live horses, pure-bred",
         "col1": "2.5%", "col2": "0% (PA,GT,NI,SV,HN,NZ,SG)", "col3": "2.5%",
         "unit_qty": "HED", "unit_wt": "KGM", "levy": "", "import_reg": "",
         "export_reg": ""},
        {"code": "29315300001", "zh": "某化學品葉", "en": "Wrapped leaf",
         "col1": "免稅" if False else "0%", "col2": "", "col3": "0%",
         "unit_qty": "", "unit_wt": "KGM", "levy": "R", "import_reg": "",
         "export_reg": ""},
    ]


def test_convert_bilingual_with_longest_prefix_parents(tmp_path, monkeypatch):
    note8_en = _write(tmp_path, "note_8_E.txt", NOTE8_EN)
    note8_zh = _write(tmp_path, "note_8_C.txt", NOTE8_ZH)
    monkeypatch.setattr(tw, "parse_main_xls", lambda p: _leaves())
    out = tmp_path / "tw_tariff_2026_rev_729.csv"
    stats = tw.convert(tmp_path / "fake.xls", note8_en, note8_zh, out)
    assert stats["leaves"] == 2

    rows = list(csv.DictReader(out.open(encoding="utf-8")))
    by = {r["GOODS_CODE"]: r for r in rows}
    # 11-digit leaf parented under the 8-digit line, one level deeper
    assert by["01012100003"]["IS_LEAF"] == "1"
    assert int(by["01012100003"]["INDENT"]) == int(by["01012100"]["INDENT"]) + 1
    # 5-digit dash level is a REAL level between 4 and 6
    assert int(by["010121"]["INDENT"]) == int(by["01012"]["INDENT"]) + 1
    assert by["01012100003"]["UNIT"] == "HED"

    zh_rows = list(csv.DictReader((tmp_path / "tw_tariff_2026_rev_729.zh.csv")
                                  .open(encoding="utf-8")))
    zh_by = {r["GOODS_CODE"]: r for r in zh_rows}
    assert zh_by["01012100003"]["DESCRIPTION"] == "馬，純種繁殖用"
    assert [r["GOODS_CODE"] for r in rows] == [r["GOODS_CODE"] for r in zh_rows]


def test_chapters_shared_format(tmp_path):
    note8_en = _write(tmp_path, "note_8_E.txt", NOTE8_EN)
    note8_zh = _write(tmp_path, "note_8_C.txt", NOTE8_ZH)
    out_en, out_zh = tmp_path / "ch.json", tmp_path / "ch.zh.json"
    tw.make_tw_chapters(note8_en, note8_zh, out_en, out_zh)
    import json
    en = json.loads(out_en.read_text(encoding="utf-8"))
    zh = json.loads(out_zh.read_text(encoding="utf-8"))
    assert en[0] == {"chapter": "01", "description": "Live animals",
                     "section": "I",
                     "sectionTitle": "Live animals; animal products"}
    assert zh[0]["description"] == "活動物"
    assert zh[0]["sectionTitle"] == "活動物；動物產品"


class _FakeResp:
    def __init__(self, content=b"", ctype="application/octet-stream"):
        self.content = content
        self.headers = {"Content-Type": ctype}
    def raise_for_status(self):
        pass


def test_logout_stub_retries_once_then_blocks(tmp_path, monkeypatch):
    calls = {"page": 0, "dl": 0}
    stub = _FakeResp(b"<head>Logout</head>", "text/html; charset=UTF-8")

    class S:
        headers = {}
        def get(self, url, **kw):
            if "Download" in url:
                calls["dl"] += 1
                return stub
            calls["page"] += 1
            return _FakeResp(b"x" * 2000, "text/html")

    monkeypatch.setattr(tw, "fetch_page", lambda s: calls.__setitem__("page", calls["page"] + 1))
    with pytest.raises(tw.PortalBlocked):
        tw.download(S(), "note_8_E.txt", tmp_path / "x.txt")
    assert calls["dl"] == 2          # original + one post-re-session retry
    assert calls["page"] == 1        # exactly one re-session


def test_gate_modes(tmp_path, monkeypatch):
    monkeypatch.setattr(tw, "STATE_PATH", tmp_path / "state.json")
    monkeypatch.setattr(tw, "_session", lambda: None)

    # Portal unreachable -> clean in_progress skip
    def boom(session):
        raise tw.PortalBlocked("connect timeout")
    monkeypatch.setattr(tw, "fetch_page", boom)
    chk = tw.check_latest({"code": "TW"}, argparse.Namespace())
    assert chk.status == "in_progress"
    assert "unreachable" in chk.detail

    # Unchanged -> current revision reported (gate resolves to skip)
    tw.save_state({"corpus_revision": "2026_rev_729",
                   "last_modify_date": "2026-07-29",
                   "effective_date": "2026-07-29"})
    monkeypatch.setattr(tw, "fetch_page", lambda s: "CCC CODE last modify date&nbsp;2026-07-29 ")
    chk = tw.check_latest({"code": "TW"}, argparse.Namespace())
    assert chk.status == "available" and chk.rev_id == "2026_rev_729"

    # New modify date -> new revision available
    monkeypatch.setattr(tw, "fetch_page", lambda s: "CCC CODE last modify date 2026-11-15")
    chk = tw.check_latest({"code": "TW"}, argparse.Namespace())
    assert chk.rev_id == "2026_rev_1115" and chk.extras["mode"] == "full"


# The portal's answer to a request it will not serve (observed 2026-11-20 via a
# Taiwan VPN exit): 403 for the browser User-Agent, then this 283-byte page for
# the stock one. It says "this web page only supports browsers"; it is not GC453.
BROWSER_ONLY_STUB = (
    "\n<head>\n<!-- <meta http-equiv=refresh content=\"3; URL=Logout\"> -->\n"
    "</head>\n<body>\n<div align=\"center\">\n\t系統無法繼續處理：\n"
    "\t<h3>Error Message</h3>\n    <p>原因：</p>\n"
    "         本網頁僅支援瀏覽器使用。 <br/>\n</div>\n</body>")


class _PageResp:
    def __init__(self, status, text):
        self.status_code = status
        self.text = text
        self.content = text.encode("utf-8")
        self.headers = {"Content-Type": "text/html"}

    def raise_for_status(self):
        if self.status_code >= 400:
            import requests
            raise requests.HTTPError(f"{self.status_code} Forbidden", response=self)


class _PageSession:
    def __init__(self, *responses):
        self.responses = list(responses)
        self.headers = {}

    def get(self, url, **kw):
        return self.responses.pop(0)


def test_refusal_page_after_403_is_blocked_not_layout_change(tmp_path, monkeypatch):
    forbidden = _PageResp(403, "<title>403 Forbidden</title>")

    with pytest.raises(tw.PortalBlocked, match="browsers"):
        tw.fetch_page(_PageSession(forbidden, _PageResp(200, BROWSER_ONLY_STUB)))

    # The nightly gate reports a clean skip instead of a red run.
    monkeypatch.setattr(tw, "STATE_PATH", tmp_path / "state.json")
    monkeypatch.setattr(tw, "_session",
                        lambda: _PageSession(forbidden, _PageResp(200, BROWSER_ONLY_STUB)))
    chk = tw.check_latest({"code": "TW"}, argparse.Namespace())
    assert chk.status == "in_progress"


def test_refusal_page_without_403_is_blocked(monkeypatch):
    with pytest.raises(tw.PortalBlocked):
        tw.fetch_page(_PageSession(_PageResp(200, BROWSER_ONLY_STUB)))


def test_full_page_without_the_label_still_stops_as_layout_change():
    page = "<html><body>" + "Tariff Database Search System " * 200 + "</body></html>"
    html = tw.fetch_page(_PageSession(_PageResp(200, page)))
    with pytest.raises(SystemExit, match="layout changed"):
        tw.last_modify_date(html)


def test_real_page_passes():
    page = ("<html><body>" + "x" * 3000 +
            "<td>CCC CODE last modify date</td><td>2026-11-18</td></body></html>")
    assert tw.last_modify_date(tw.fetch_page(_PageSession(_PageResp(200, page)))) == "2026-11-18"


def test_stale_cached_workbook_is_not_offered_to_the_duty_build(tmp_path, monkeypatch):
    # The nightly commits state.json for a new edition, but the workbook cache
    # is git-ignored: a laptop can hold an older workbook under the same path.
    monkeypatch.setattr(tw, "STATE_PATH", tmp_path / "state.json")
    xls = tmp_path / "tw_main.xls"
    xls.write_bytes(b"september workbook")
    tw.save_state({"corpus_revision": "2026_rev_1110", "main_xls": str(xls),
                   "main_xls_sha256": "f" * 64})
    assert "tw_main_xls" not in tw._extras()

    tw.save_state({"corpus_revision": "2026_rev_1110", "main_xls": str(xls),
                   "main_xls_sha256": tw._sha256(xls)})
    assert tw._extras()["tw_main_xls"] == str(xls)

    xls.unlink()
    assert "tw_main_xls" not in tw._extras()


def test_law_page_header_is_read():
    assert tw.parse_law_page(_law_page()) == {
        "name": "海關進口稅則", "amended": "2026-01-28",
        "order": "華總一經字第11500007801號"}


def test_law_page_without_the_header_stops_as_layout_change():
    page = _law_page().replace("修正日期：", "最新異動：")
    with pytest.raises(SystemExit, match="layout changed"):
        tw.parse_law_page(page)


def test_law_page_for_another_law_stops():
    with pytest.raises(SystemExit, match="not 海關進口稅則"):
        tw.parse_law_page(_law_page(name="關稅法"))


def test_alarm_levels(tmp_path, monkeypatch):
    _overlay(tmp_path, monkeypatch)
    overlay = json.loads(tw.OVERLAY_PATH.read_text(encoding="utf-8"))
    law = tw.parse_law_page(_law_page())
    assert tw.law_amendment_alarm(law, overlay)[0] == "ok"

    # Amended while the provisional rates are in force: they may have ended.
    law = tw.parse_law_page(_law_page(date="民國 115 年 12 月 01 日",
                                      order="華總一經字第11500099901號 令"))
    level, msg = tw.law_amendment_alarm(law, overlay)
    assert level == "alarm"
    assert "2026-12-01" in msg and "台財關字第0號" in msg and "自動終止" in msg
    assert "\n" not in msg

    # Amended after every window ended: nothing to end early, but say so.
    law = tw.parse_law_page(_law_page(date="民國 116 年 05 月 01 日"))
    level, msg = tw.law_amendment_alarm(law, overlay)
    assert level == "note" and "2027-05-01" in msg


def test_alarm_fires_even_when_the_portal_is_blocked(tmp_path, monkeypatch):
    _overlay(tmp_path, monkeypatch)
    monkeypatch.setattr(tw, "STATE_PATH", tmp_path / "state.json")
    monkeypatch.setattr(tw, "_session", lambda: None)
    monkeypatch.setattr(tw, "fetch_law_page",
                        lambda: _law_page(date="民國 115 年 12 月 01 日"))

    def blocked(session):
        raise tw.PortalBlocked("403")
    monkeypatch.setattr(tw, "fetch_page", blocked)
    out = tmp_path / "gh_output"
    monkeypatch.setenv("GITHUB_OUTPUT", str(out))
    with pytest.raises(SystemExit, match="ALARM"):
        tw.check_latest({"code": "TW"}, argparse.Namespace())
    assert out.read_text(encoding="utf-8").startswith("alarm=海關進口稅則 was amended on 2026-12-01")


def test_unreachable_law_page_is_noted_not_fatal(tmp_path, monkeypatch):
    import requests
    _overlay(tmp_path, monkeypatch)
    monkeypatch.setattr(tw, "STATE_PATH", tmp_path / "state.json")
    monkeypatch.setattr(tw, "_session", lambda: None)

    def down():
        raise requests.ConnectionError("connect timeout")
    monkeypatch.setattr(tw, "fetch_law_page", down)
    monkeypatch.setattr(tw, "fetch_page", lambda s: "CCC CODE last modify date 2026-11-10")
    chk = tw.check_latest({"code": "TW"}, argparse.Namespace())
    assert chk.status == "available" and "not checked" in chk.detail

    # A short refusal page is the same: not a layout change.
    monkeypatch.setattr(tw, "fetch_law_page", lambda: "<html>Forbidden</html>")
    chk = tw.check_latest({"code": "TW"}, argparse.Namespace())
    assert chk.status == "available" and "not checked" in chk.detail


def test_real_overlay_is_reviewed_against_the_current_amendment():
    overlay = json.loads(tw.OVERLAY_PATH.read_text(encoding="utf-8"))
    reviewed = overlay["law_amendment_reviewed"]
    assert reviewed["amended"] == "2026-01-28"
    assert reviewed["order"] == "華總一經字第11500007801號"
    assert tw.law_amendment_alarm(tw.parse_law_page(_law_page()), overlay)[0] == "ok"


def test_rev_mapping():
    assert tw._rev_from_modify_date("2026-07-29") == ("2026_rev_729", 2026, 729)
    assert tw._rev_from_modify_date("2027-01-05") == ("2027_rev_105", 2027, 105)
