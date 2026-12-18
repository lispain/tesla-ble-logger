#!/usr/bin/env python3
"""생성된 차계부 .xlsx를 ZIP·XML·openpyxl로 검증한다."""
import sys, zipfile, re
import xml.etree.ElementTree as ET
from pathlib import Path

NS = {
    "m": "http://schemas.openxmlformats.org/spreadsheetml/2006/main",
    "r": "http://schemas.openxmlformats.org/officeDocument/2006/relationships",
    "ct": "http://schemas.openxmlformats.org/package/2006/content-types",
    "pr": "http://schemas.openxmlformats.org/package/2006/relationships",
}
CELL_LIMIT = 20_000_000


def fail(msg):
    print("FAIL " + msg)
    sys.exit(1)


def check(path: Path, expected_sheet: str):
    print(f"== {path.name}")
    if not path.exists():
        fail(f"{path} 없음")
    with zipfile.ZipFile(path) as z:
        bad = z.testzip()
        if bad:
            fail(f"ZIP CRC 오류: {bad}")
        names = set(z.namelist())
        # 모든 XML/rels 파트가 파싱되는지
        for n in sorted(names):
            if n.endswith(".xml") or n.endswith(".rels"):
                try:
                    ET.fromstring(z.read(n))
                except ET.ParseError as e:
                    fail(f"{n} XML 파싱 실패: {e}")
        # 1) 시트는 하나
        wb = ET.fromstring(z.read("xl/workbook.xml"))
        sheets = wb.findall("m:sheets/m:sheet", NS)
        if len(sheets) != 1:
            fail(f"시트 수 {len(sheets)} (1이어야 함)")
        sheet = sheets[0]
        name = sheet.get("name")
        if name != expected_sheet:
            fail(f"시트 이름 {name!r} != {expected_sheet!r}")
        if sheet.get("state") == "hidden":
            fail("남긴 시트가 숨김 상태")
        view = wb.find("m:bookViews/m:workbookView", NS)
        assert view is not None
        if view.get("activeTab") != "0" or view.get("firstSheet") != "0":
            fail(f"activeTab={view.get('activeTab')} firstSheet={view.get('firstSheet')}")
        # 정의된 이름이 남긴 시트(localSheetId=0)만 가리키는지
        for dn in wb.findall("m:definedNames/m:definedName", NS):
            local = dn.get("localSheetId")
            if local is not None and local != "0":
                fail(f"definedName localSheetId={local} (0이어야 함)")
        # 2) 관계·콘텐츠 형식이 실제 파트와 맞는지
        rels = ET.fromstring(z.read("xl/_rels/workbook.xml.rels"))
        sheet_targets = []
        for rel in rels:
            target = rel.get("Target")
            if rel.get("Type", "").endswith("/worksheet"):
                part = target.lstrip("/")
                if not part.startswith("xl/"):
                    part = "xl/" + part
                sheet_targets.append(part)
                if part not in names:
                    fail(f"관계가 가리키는 파트 없음: {part}")
        if len(sheet_targets) != 1:
            fail(f"워크북 관계의 시트 수 {len(sheet_targets)}")
        sheet_part = sheet_targets[0]
        ct = ET.fromstring(z.read("[Content_Types].xml"))
        overrides = {o.get("PartName").lstrip("/"): o.get("ContentType") for o in ct.findall("ct:Override", NS)}
        for part in overrides:
            if part not in names:
                fail(f"[Content_Types] Override가 없는 파트를 가리킴: {part}")
        # 워크시트 파트 Override는 남긴 것 하나만
        ws_overrides = [p for p in overrides if "/worksheets/sheet" in p and p.endswith(".xml")]
        if ws_overrides != [sheet_part]:
            fail(f"워크시트 Override {ws_overrides} != [{sheet_part}]")
        # 3) 시트 범위(dimension)
        sheet_xml = z.read(sheet_part).decode("utf-8")
        m = re.search(r'<dimension ref="([^"]+)"', sheet_xml)
        if not m:
            fail("dimension 없음")
        ref = m.group(1)
        start, end = ref.split(":")
        er = int(re.sub(r"[A-Z]", "", end))
        ec = 0
        for ch in re.sub(r"[0-9]", "", end):
            ec = ec * 26 + (ord(ch) - 64)
        cells = er * ec
        print(f"   dimension={ref} -> {er}행 × {ec}열 = {cells:,}셀")
        if er > 200:
            fail(f"dimension 행 수가 너무 큼: {er}")
        if cells >= CELL_LIMIT:
            fail("셀 수가 Google Sheets 한도를 넘음")
        rows = [int(x) for x in re.findall(r'<row r="(\d+)"', sheet_xml)]
        if rows and max(rows) > er:
            fail(f"dimension보다 아래 행이 남음: {max(rows)}")
        # 4) sharedStrings 참조가 유효한지
        sst = ET.fromstring(z.read("xl/sharedStrings.xml"))
        si_count = len(sst.findall("m:si", NS))
        sheet_root = ET.fromstring(sheet_xml)
        shared_refs = [int(c.find("m:v", NS).text) for c in sheet_root.iter("{%s}c" % NS["m"])
                       if c.get("t") == "s" and c.find("m:v", NS) is not None]
        if shared_refs and max(shared_refs) >= si_count:
            fail(f"sharedStrings 범위 초과: {max(shared_refs)} >= {si_count}")
        sst_count = sst.get("count")
        sst_unique = sst.get("uniqueCount")
        if sst_count != str(len(shared_refs)):
            fail(f"sst count={sst_count} != 실제 참조 {len(shared_refs)}")
        if sst_unique != str(si_count):
            fail(f"sst uniqueCount={sst_unique} != si {si_count}")
        print(f"   sharedStrings: 참조 {len(shared_refs)}개 / 고유 {si_count}개")
        # 5) app.xml 시트 목록
        app = ET.fromstring(z.read("docProps/app.xml"))
        vt = "{http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes}"
        titles_part = app.find("{%s}TitlesOfParts" % "http://schemas.openxmlformats.org/officeDocument/2006/extended-properties")
        if titles_part is None:
            fail("app.xml TitlesOfParts 없음")
        titles = [e.text for e in titles_part.iter(vt + "lpstr")]
        if not titles or titles[0] != expected_sheet:
            fail(f"app.xml 제목 목록 {titles[:3]}")
        if len(titles) > 3:
            fail(f"app.xml 제목이 너무 많음({len(titles)}): 예전 시트 이름이 남음")
    # 6) openpyxl로 실제 로드
    import openpyxl
    wb2 = openpyxl.load_workbook(path)
    if len(wb2.sheetnames) != 1:
        fail(f"openpyxl 시트 {wb2.sheetnames}")
    ws = wb2[wb2.sheetnames[0]]
    print(f"   openpyxl ok: sheet={ws.title} dims={ws.dimensions} max_row={ws.max_row} max_col={ws.max_column}")
    return ws


def main():
    out = Path("out")
    # 1) 이미 그 달 시트가 있는 경우: 기존 수동 입력을 보존한다.
    ws = check(out / "차계부_2026-12.xlsx", "26' 12월")
    title = ws["A1"].value
    if not title or "차" not in title:
        fail(f"A1 제목 {title!r}")
    if ws["C4"].value != "집:방화동":
        fail(f"기존 입력이 보존되지 않음: C4={ws['C4'].value!r}")
    print(f"   보존 확인: A1={title!r} C4={ws['C4'].value!r} L4={ws['L4'].value!r}")

    # 2) 그 달 시트가 없어 복제한 경우: 값이 새로 채워진다.
    ws2 = check(out / "차계부_2027-01.xlsx", "27' 1월")
    if ws2["A1"].value != "2027'  1 월 차  량  운  행  일  지":
        fail(f"A1 {ws2['A1'].value!r}")
    if ws2["C4"].value != "발산역":
        fail(f"C4 {ws2['C4'].value!r}")
    if ws2["D4"].value != "LG평택":
        fail(f"D4 {ws2['D4'].value!r}")
    if ws2["I4"].value != "마곡 E-pit":
        fail(f"I4 {ws2['I4'].value!r}")
    if ws2["G4"].value != 42:
        fail(f"G4 {ws2['G4'].value!r}")
    if not ws2["A4"].value:
        fail(f"A4(1일) {ws2['A4'].value!r}")
    if not ws2["A34"].value:
        fail(f"A34(31일) {ws2['A34'].value!r}")
    print(f"   신규 확인: A1={ws2['A1'].value!r} C4={ws2['C4'].value!r} G4={ws2['G4'].value!r} L4={ws2['L4'].value!r}")

    # 3) 드라이브에 있는 1개 시트 파일을 다시 받아 같은 달을 갱신하는 경로
    ws3 = check(out / "차계부_2026-12-갱신.xlsx", "26' 12월")
    if ws3["C4"].value != "집:방화동":
        fail(f"갱신 C4 {ws3['C4'].value!r}")
    print("ALL OK")


if __name__ == "__main__":
    main()
