import Foundation

// LogbookWorkbook.makeWorkbook을 실제로 실행해 xlsx 결과를 만든다.
// CI(macOS)에서만 쓰는 검증용 도구다(앱 타깃에는 포함되지 않는다).

let root = FileManager.default.currentDirectoryPath
let outDir = root + "/out"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func load(_ path: String) throws -> Data {
    try Data(contentsOf: URL(fileURLWithPath: path))
}

let template = try load(root + "/TeslaBLELogger/logbook-template.xlsx")
let rows = [
    WorkbookDayRow(day: 1, departure: "발산역", clients: ["LG평택"], clientKm: 42,
                   destName: "마곡 E-pit", destKm: 18),
    WorkbookDayRow(day: 2, departure: "집", clients: ["엑스엠더블유(대전)"], clientKm: 120,
                   destName: "회사", destKm: 30),
    WorkbookDayRow(day: 3, departure: "회사 & <테스트>", clients: ["A\"B"], clientKm: 7,
                   destName: "집", destKm: 0),
    WorkbookDayRow(day: 31, departure: "집", clients: [], clientKm: nil,
                   destName: "회사", destKm: 12),
]

// 1) 그 달 시트가 이미 있는 경우(2026-12월): 보존 + 채우기
let december = try LogbookWorkbook.makeWorkbook(template: template, year: 2026, month: 12, rows: rows)
try december.write(to: URL(fileURLWithPath: outDir + "/차계부_2026-12.xlsx"))

// 2) 그 달 시트가 없는 경우(2027-01월): 가장 최근 시트 복제
let january = try LogbookWorkbook.makeWorkbook(template: template, year: 2027, month: 1, rows: rows)
try january.write(to: URL(fileURLWithPath: outDir + "/차계부_2027-01.xlsx"))

// 3) 드라이브에 있는 1개 시트 파일을 다시 받아 같은 달을 갱신하는 경로
let decemberUpdated = try LogbookWorkbook.makeWorkbook(
    template: december, year: 2026, month: 12,
    rows: rows + [WorkbookDayRow(day: 4, departure: "집", clients: ["신규거래처"], clientKm: 33,
                                 destName: "회사", destKm: 9)])
try decemberUpdated.write(to: URL(fileURLWithPath: outDir + "/차계부_2026-12-갱신.xlsx"))

print("generated: 3 files")
