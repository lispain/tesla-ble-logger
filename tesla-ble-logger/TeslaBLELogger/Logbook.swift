import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 차계부 데이터 모델
// 공간(테슬라 차계부 허브) 주행 기록 탭의 규칙을 그대로 옮겼다.
// - 업무용 구간만 차계부에 들어간다.
// - 거래처만 거래처 칸에 이름이 들어가고, 단순 경유·집·회사는 거리만 포함된다.
// - 거래처주행거리 = 출발부터 첫 거래처 도착까지, 도착지주행거리 = 그 뒤부터 집/회사 복귀까지.
// - 집/회사로 복귀하지 않은 날은 최종도착지와 도착지주행거리를 비운다.
// - 사용자가 직접 바꾼 구간/행은 자동 연결·자동 등록이 덮어쓰지 않는다.

enum LegPurpose: String, Codable, CaseIterable {
    case business
    case personal
    case unclassified
    var label: String {
        switch self {
        case .business: return "업무용"
        case .personal: return "개인용"
        case .unclassified: return "미분류"
        }
    }
    var csvLabel: String {
        switch self {
        case .business: return "업무"
        case .personal: return "개인"
        case .unclassified: return "미분류"
        }
    }
}

struct LogbookLeg: Identifiable, Codable, Equatable {
    var id = UUID()
    var vehicleName: String = "모델Y"
    var startAt: Date
    var endAt: Date
    var fromName: String
    var toName: String
    var fromLatitude: Double?
    var fromLongitude: Double?
    var toLatitude: Double?
    var toLongitude: Double?
    var distanceKm: Double
    var purpose: LegPurpose = .unclassified
    /// 거래처 여부. nil이면 아직 정해지지 않음.
    var isClient: Bool?
    var clientName: String = ""
    var included: Bool = true
    var userEdited: Bool = false
    var mergedGroupId: UUID?
    /// "app" = 자체 기록, "import" = 기존 CSV 가져오기
    var source: String = "app"

    var dateKey: String { LogbookStore.dateKey(for: startAt) }
    var isHomeOrCompanyArrival: Bool {
        let name = LogbookStore.normalizedPlaceName(toName)
        return name == "집:방화동" || name == "사무실"
    }
}

struct DayLog: Identifiable, Codable, Equatable {
    var id = UUID()
    var dateKey: String          // yyyy-MM-dd
    var departure: String
    var clients: [String]        // 최대 3개
    var clientKm: Int?
    var destName: String         // 집:방화동 / 사무실 / ""
    var destKm: Int?
    var confirmed: Bool = false
    var userEdited: Bool = false

    var routeText: String {
        var parts = [departure]
        parts.append(contentsOf: clients.filter { !$0.isEmpty })
        if !destName.isEmpty { parts.append(destName) }
        return parts.joined(separator: " → ")
    }
    var totalKm: Int? {
        guard let clientKm else { return nil }
        return clientKm + (destKm ?? 0)
    }
}

private struct LogbookState: Codable {
    var legs: [LogbookLeg] = []
    var dayLogs: [DayLog] = []
}

// MARK: - 저장소와 로직

@MainActor
final class LogbookStore: ObservableObject {
    @Published var legs: [LogbookLeg] = []
    @Published var dayLogs: [DayLog] = []
    @Published var statusText: String = ""

    private let stateURL: URL

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        stateURL = documents.appendingPathComponent("logbook-state.json")
        load()
    }

    // MARK: 날짜/이름 유틸

    static func dateKey(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Seoul")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    static func monthKey(year: Int, month: Int) -> String {
        String(format: "%04d-%02d", year, month)
    }

    /// 공간 표기로 맞춘다. 집 -> 집:방화동, 회사 -> 사무실.
    static func normalizedPlaceName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        switch trimmed {
        case "집": return "집:방화동"
        case "회사": return "사무실"
        default: return trimmed
        }
    }

    static func distanceMeters(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let earth = 6371000.0
        let dLat = (lat2 - lat1) * .pi / 180
        let dLon = (lon2 - lon1) * .pi / 180
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1 * .pi / 180) * cos(lat2 * .pi / 180) * sin(dLon / 2) * sin(dLon / 2)
        return earth * 2 * atan2(sqrt(a), sqrt(1 - a))
    }

    private func load() {
        guard let data = try? Data(contentsOf: stateURL),
              let state = try? JSONDecoder().decode(LogbookState.self, from: data) else { return }
        legs = state.legs
        dayLogs = state.dayLogs
    }

    func save() {
        let state = LogbookState(legs: legs, dayLogs: dayLogs)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }

    // MARK: 자체 기록 구간 동기화 + 전송 기록 자동 연결

    /// 앱이 기록한 구간을 차계부 구간으로 가져오고, 전송 기록과 맞춰 분류를 자동 적용한다.
    /// TesDrive는 쓰지 않는다. 중복 구간(같은 날짜, 시작 2분 이내, 거리 0.2km 이내)은 합치지 않고 건너뛴다.
    @discardableResult
    func sync(appLegs: [TripLeg], sends: [SendRecord],
              home: DestinationPlace?, company: DestinationPlace?) -> Int {
        var added = 0
        for appLeg in appLegs.sorted(by: { $0.startAt < $1.startAt }) {
            let duplicate = legs.contains { leg in
                leg.dateKey == Self.dateKey(for: appLeg.startAt)
                    && abs(leg.startAt.timeIntervalSince(appLeg.startAt)) <= 120
                    && abs(leg.distanceKm - appLeg.distanceKm) <= 0.2
            }
            if duplicate { continue }
            let fromName = resolveName(latitude: appLeg.startLatitude, longitude: appLeg.startLongitude,
                                       sends: sends, home: home, company: company)
            let toName = resolveName(latitude: appLeg.endLatitude, longitude: appLeg.endLongitude,
                                     sends: sends, home: home, company: company)
            let toName = Self.normalizedPlaceName(row[toCol])
            if toName == "집:방화동" || toName == "사무실" { isClient = false }
            legs.append(LogbookLeg(
                vehicleName: appLeg.vehicleName,
                startAt: appLeg.startAt, endAt: appLeg.endAt,
                fromName: fromName, toName: toName,
                fromLatitude: appLeg.startLatitude, fromLongitude: appLeg.startLongitude,
                toLatitude: appLeg.endLatitude, toLongitude: appLeg.endLongitude,
                distanceKm: appLeg.distanceKm, source: "app"))
            added += 1
        }
        legs.sort { $0.startAt < $1.startAt }
        autoLink(sends: sends)
        autoRegisterAll()
        save()
        return added
    }

    private func resolveName(latitude: Double?, longitude: Double?,
                             sends: [SendRecord],
                             home: DestinationPlace?, company: DestinationPlace?) -> String {
        guard let latitude, let longitude else { return "위치 미상" }
        if let home, Self.distanceMeters(lat1: latitude, lon1: longitude,
                                         lat2: home.latitude, lon2: home.longitude) <= 1500 {
            return "집:방화동"
        }
        if let company, Self.distanceMeters(lat1: latitude, lon1: longitude,
                                            lat2: company.latitude, lon2: company.longitude) <= 1500 {
            return "사무실"
        }
        // 전송 기록 중 가장 가까운 도착지 이름
        var best: (name: String, meters: Double)?
        for send in sends {
            let meters = Self.distanceMeters(lat1: latitude, lon1: longitude,
                                             lat2: send.latitude, lon2: send.longitude)
            if meters <= 2000, best == nil || meters < best!.meters {
                best = (send.placeName, meters)
            }
        }
        if let best { return Self.normalizedPlaceName(best.name) }
        return String(format: "%.2f, %.2f", latitude, longitude)
    }

    /// 전송 때 고른 업무용/개인용·거래처 여부를 구간에 자동 적용한다.
    /// 같은 날짜, 전송 후 구간 종료, 도착 좌표 2km 이내 또는 이름 일치면 확정 연결.
    func autoLink(sends: [SendRecord]) {
        for index in legs.indices {
            if legs[index].userEdited { continue }
            let leg = legs[index]
            let candidates = sends.filter { send in
                Self.dateKey(for: send.sentAt) == leg.dateKey
                    && send.sentAt <= leg.endAt
                    && send.sentAt >= leg.startAt.addingTimeInterval(-4 * 3600)
            }
            var matched: SendRecord?
            for send in candidates.sorted(by: { $0.sentAt > $1.sentAt }) {
                if let lat = leg.toLatitude, let lon = leg.toLongitude {
                    let meters = Self.distanceMeters(lat1: lat, lon1: lon,
                                                     lat2: send.latitude, lon2: send.longitude)
                    if meters <= 2000 { matched = send; break }
                }
                if Self.normalizedPlaceName(send.placeName) == Self.normalizedPlaceName(leg.toName)
                    || (send.kind == .home && Self.normalizedPlaceName(leg.toName) == "집:방화동")
                    || (send.kind == .company && Self.normalizedPlaceName(leg.toName) == "사무실") {
                    matched = send; break
                }
            }
            guard let send = matched else { continue }
            legs[index].purpose = send.purpose == .business ? .business : .personal
            legs[index].included = send.purpose == .business
            if send.kind == .place {
                legs[index].isClient = send.isClient
                legs[index].clientName = send.isClient ? send.clientName : ""
                if legs[index].toName.contains(",") {
                    legs[index].toName = Self.normalizedPlaceName(send.placeName)
                }
            } else {
                legs[index].isClient = false
                legs[index].clientName = ""
            }
        }
    }

    // MARK: 구간 편집

    func updateLeg(_ leg: LogbookLeg) {
        guard let index = legs.firstIndex(where: { $0.id == leg.id }) else { return }
        var edited = leg
        edited.userEdited = true
        // 업무용으로 바꾸면 포함, 개인용으로 바꾸면 제외가 기본이다.
        if edited.purpose == .business { edited.included = true }
        if edited.purpose == .personal { edited.included = false }
        legs[index] = edited
        autoRegister(dateKey: edited.dateKey)
        save()
    }

    func deleteLeg(id: UUID) {
        legs.removeAll { $0.id == id }
        save()
    }

    /// 중간 정차로 쪼개진 구간들을 하나로 합친다. 계산과 CSV에서 한 구간으로 취급한다.
    func mergeLegs(ids: Set<UUID>) {
        guard ids.count >= 2 else { return }
        let groupId = UUID()
        for index in legs.indices where ids.contains(legs[index].id) {
            legs[index].mergedGroupId = groupId
        }
        save()
    }

    func unmergeLeg(id: UUID) {
        guard let groupId = legs.first(where: { $0.id == id })?.mergedGroupId else { return }
        for index in legs.indices where legs[index].mergedGroupId == groupId {
            legs[index].mergedGroupId = nil
        }
        save()
    }

    /// 합친 구간을 하나로 접은 목록. 계산/CSV용.
    func effectiveLegs(_ source: [LogbookLeg]) -> [LogbookLeg] {
        var result: [LogbookLeg] = []
        var seenGroups = Set<UUID>()
        for leg in source.sorted(by: { $0.startAt < $1.startAt }) {
            guard let groupId = leg.mergedGroupId else {
                result.append(leg)
                continue
            }
            if seenGroups.contains(groupId) { continue }
            seenGroups.insert(groupId)
            let group = source.filter { $0.mergedGroupId == groupId }
                .sorted { $0.startAt < $1.startAt }
            guard let first = group.first, let last = group.last else { continue }
            var merged = first
            merged.endAt = last.endAt
            merged.toName = last.toName
            merged.toLatitude = last.toLatitude
            merged.toLongitude = last.toLongitude
            merged.distanceKm = group.reduce(0) { $0 + $1.distanceKm }
            if let clientLeg = group.first(where: { $0.isClient == true }) {
                merged.isClient = true
                merged.clientName = clientLeg.clientName
            }
            result.append(merged)
        }
        return result.sorted { $0.startAt < $1.startAt }
    }

    func legs(year: Int, month: Int) -> [LogbookLeg] {
        let prefix = Self.monthKey(year: year, month: month)
        return legs.filter { $0.dateKey.hasPrefix(prefix) }
            .sorted { $0.startAt < $1.startAt }
    }

    // MARK: 날짜별 차계부 행 계산/자동 등록

    /// 그날 업무용 포함 구간으로 차계부 행을 계산한다. 거래처가 없으면 행을 만들지 않는다.
    func proposeDayLog(dateKey: String) -> DayLog? {
        let dayLegs = effectiveLegs(legs.filter { $0.dateKey == dateKey })
            .filter { $0.purpose == .business && $0.included }
        guard let first = dayLegs.first else { return nil }
        let clientLegs = dayLegs.filter { $0.isClient == true && !$0.isHomeOrCompanyArrival }
        guard let firstClient = clientLegs.first else { return nil }

        var clients: [String] = []
        for leg in clientLegs {
            let name = leg.clientName.trimmingCharacters(in: .whitespaces).isEmpty
                ? Self.normalizedPlaceName(leg.toName)
                : leg.clientName.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, clients.last != name, clients.count < 3 {
                clients.append(name)
            }
        }
        guard !clients.isEmpty else { return nil }

        var clientKm = 0.0
        var destKm = 0.0
        var passedFirstClient = false
        for leg in dayLegs {
            if passedFirstClient {
                destKm += leg.distanceKm
            } else {
                clientKm += leg.distanceKm
                if leg.id == firstClient.id { passedFirstClient = true }
            }
        }
        let last = dayLegs.last
        let returned = last.map { $0.isHomeOrCompanyArrival } ?? false
        return DayLog(
            dateKey: dateKey,
            departure: Self.normalizedPlaceName(first.fromName),
            clients: clients,
            clientKm: Int(clientKm.rounded()),
            destName: returned ? Self.normalizedPlaceName(last!.toName) : "",
            destKm: returned ? Int(destKm.rounded()) : nil)
    }

    /// 확신할 수 있는 업무일만 초안으로 자동 등록한다. 사용자가 저장한 행은 덮지 않는다.
    func autoRegister(dateKey: String) {
        guard let proposed = proposeDayLog(dateKey: dateKey) else { return }
        if let index = dayLogs.firstIndex(where: { $0.dateKey == dateKey }) {
            if dayLogs[index].userEdited || dayLogs[index].confirmed { return }
            var updated = proposed
            updated.id = dayLogs[index].id
            dayLogs[index] = updated
        } else {
            dayLogs.append(proposed)
        }
        dayLogs.sort { $0.dateKey < $1.dateKey }
    }

    func autoRegisterAll() {
        let dates = Set(legs.map(\.dateKey))
        for dateKey in dates { autoRegister(dateKey: dateKey) }
    }

    func dayLogs(year: Int, month: Int) -> [DayLog] {
        let prefix = Self.monthKey(year: year, month: month)
        return dayLogs.filter { $0.dateKey.hasPrefix(prefix) }
            .sorted { $0.dateKey < $1.dateKey }
    }

    func saveDayLog(_ dayLog: DayLog) {
        var edited = dayLog
        edited.userEdited = true
        if let index = dayLogs.firstIndex(where: { $0.id == edited.id }) {
            dayLogs[index] = edited
        } else if let index = dayLogs.firstIndex(where: { $0.dateKey == edited.dateKey }) {
            edited.id = dayLogs[index].id
            dayLogs[index] = edited
        } else {
            dayLogs.append(edited)
        }
        dayLogs.sort { $0.dateKey < $1.dateKey }
        save()
    }

    func deleteDayLog(id: UUID) {
        dayLogs.removeAll { $0.id == id }
        save()
    }

    // MARK: 월별 CSV (공간 백업 형식 11열, 분류 포함)

    static let monthlyCSVHeader = "유형,차량,시작 일시,종료 일시,출발지,목적지,주행거리(km),업무/개인,업체명,포함여부,업체명여부"

    func monthlyCSV(year: Int, month: Int) -> String {
        var lines = [Self.monthlyCSVHeader]
        for leg in effectiveLegs(legs(year: year, month: month)) {
            let fields: [String] = [
                "주행",
                leg.vehicleName,
                Self.formatDateTime(leg.startAt),
                Self.formatDateTime(leg.endAt),
                leg.fromName,
                leg.toName,
                String(format: "%.3f", leg.distanceKm),
                leg.purpose.csvLabel,
                leg.isClient == true ? leg.clientName : "",
                leg.included ? "포함" : "제외",
                leg.isClient == nil ? "" : (leg.isClient == true ? "업체명" : "업체명아님"),
            ]
            lines.append(fields.map(Self.escapeCSV).joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    func monthlyCSVFileName(year: Int, month: Int) -> String {
        "\(Self.monthKey(year: year, month: month)).csv"
    }

    /// 기존 공간 CSV(11열)나 TesDrive 형식 CSV(17열)를 가져와 이어 쓴다.
    /// 이미 있는 구간(같은 날짜, 시작 2분 이내, 거리 0.2km 이내)은 건너뛴다.
    @discardableResult
    func importCSV(data: Data) throws -> Int {
        guard let text = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "LogbookImport", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "CSV를 읽지 못했어요"])
        }
        let rows = Self.parseCSV(text)
        guard let header = rows.first else { return 0 }
        func column(_ name: String) -> Int? { header.firstIndex(of: name) }
        guard let startCol = column("시작 일시"), let endCol = column("종료 일시"),
              let fromCol = column("출발지"), let toCol = column("목적지"),
              let distanceCol = column("주행거리(km)") else {
            throw NSError(domain: "LogbookImport", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "차계부 CSV 형식이 아니에요"])
        }
        let vehicleCol = column("차량")
        let purposeCol = column("업무/개인")
        let clientCol = column("업체명")
        let includedCol = column("포함여부")
        let clientFlagCol = column("업체명여부")

        var added = 0
        for row in rows.dropFirst() {
            guard row.count > max(startCol, endCol, fromCol, toCol, distanceCol),
                  let startAt = Self.parseDateTime(row[startCol]),
                  let endAt = Self.parseDateTime(row[endCol]),
                  let distance = Double(row[distanceCol]) else { continue }
            let duplicate = legs.contains { leg in
                leg.dateKey == Self.dateKey(for: startAt)
                    && abs(leg.startAt.timeIntervalSince(startAt)) <= 120
                    && abs(leg.distanceKm - distance) <= 0.2
            }
            if duplicate { continue }
            var purpose: LegPurpose = .unclassified
            if let purposeCol, row.count > purposeCol {
                switch row[purposeCol] {
                case "업무": purpose = .business
                case "개인": purpose = .personal
                default: purpose = .unclassified
                }
            }
            var isClient: Bool?
            if let clientFlagCol, row.count > clientFlagCol {
                if row[clientFlagCol] == "업체명" { isClient = true }
                else if row[clientFlagCol] == "업체명아님" { isClient = false }
            }
            let clientName = (clientCol != nil && row.count > clientCol!) ? row[clientCol!] : ""
            if isClient == nil, !clientName.isEmpty { isClient = true }
            let included = (includedCol != nil && row.count > includedCol!)
                ? row[includedCol!] != "제외" : purpose != .personal
            let fromCoord = Self.parseCoordinate(row[fromCol])
            let toCoord = Self.parseCoordinate(row[toCol])
            let toName = Self.normalizedPlaceName(row[toCol])
            if toName == "집:방화동" || toName == "사무실" { isClient = false }
            legs.append(LogbookLeg(
                vehicleName: (vehicleCol != nil && row.count > vehicleCol!) ? row[vehicleCol!] : "모델Y",
                startAt: startAt, endAt: endAt,
                fromName: Self.normalizedPlaceName(row[fromCol]),
                toName: toName,
                fromLatitude: fromCoord?.lat, fromLongitude: fromCoord?.lon,
                toLatitude: toCoord?.lat, toLongitude: toCoord?.lon,
                distanceKm: distance, purpose: purpose, isClient: isClient,
                clientName: clientName, included: included,
                userEdited: purpose != .unclassified, source: "import"))
            added += 1
        }
        legs.sort { $0.startAt < $1.startAt }
        autoRegisterAll()
        save()
        return added
    }

    private static func parseCoordinate(_ text: String) -> (lat: Double, lon: Double)? {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let lat = Double(parts[0]), let lon = Double(parts[1]),
              (33...39).contains(lat), (124...132).contains(lon) else { return nil }
        return (lat, lon)
    }

    static func formatDateTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Seoul")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    static func parseDateTime(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Seoul")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        if let date = formatter.date(from: text.trimmingCharacters(in: .whitespaces)) {
            return date
        }
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text.trimmingCharacters(in: .whitespaces))
    }

    static func escapeCSV(_ field: String) -> String {
        if field.contains(",") || field.contains("\"") || field.contains("\n") {
            return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return field
    }

    static func parseCSV(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        var chars = Array(text.replacingOccurrences(of: "\u{FEFF}", with: ""))
        chars.append("\n")
        var i = 0
        while i < chars.count {
            let char = chars[i]
            if inQuotes {
                if char == "\"" {
                    if i + 1 < chars.count, chars[i + 1] == "\"" {
                        field.append("\"")
                        i += 1
                    } else {
                        inQuotes = false
                    }
                } else {
                    field.append(char)
                }
            } else if char == "\"" {
                inQuotes = true
            } else if char == "," {
                row.append(field)
                field = ""
            } else if char == "\n" || char == "\r" {
                if char == "\r", i + 1 < chars.count, chars[i + 1] == "\n" { i += 1 }
                row.append(field)
                field = ""
                if row.count > 1 || !(row.first ?? "").isEmpty {
                    rows.append(row)
                }
                row = []
            } else {
                field.append(char)
            }
            i += 1
        }
        return rows
    }
}

// MARK: - 주행 기록 화면 (공간 주행 기록 탭과 같은 구성)

private extension Color {
    static let logBackground = Color(red: 0.95, green: 0.95, blue: 0.97)
    static let logAccent = Color(red: 0.0, green: 0.48, blue: 1.0)
    static let logGray = Color(red: 0.44, green: 0.44, blue: 0.47)
    static let logInner = Color(red: 0.95, green: 0.95, blue: 0.97)
}

struct LogbookView: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var store = LogbookStore()
    @StateObject private var drive = GoogleDriveSync()
    @State private var year: Int
    @State private var month: Int
    @State private var shareFile: IdentifiableURL?
    @State private var importingCSV = false
    @State private var mergeSelection: Set<UUID> = []
    @State private var expandedLegs: Set<UUID> = []
    @State private var editingDayLog: DayLog?
    @State private var showDriveGuide = false
    @State private var driveClientId = ""

    init() {
        let now = Date()
        let calendar = Calendar(identifier: .gregorian)
        _year = State(initialValue: calendar.component(.year, from: now))
        _month = State(initialValue: calendar.component(.month, from: now))
    }

    private var monthLegs: [LogbookLeg] { store.legs(year: year, month: month) }
    private var monthDayLogs: [DayLog] { store.dayLogs(year: year, month: month) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    monthSection
                    updateSection
                    dayLogSection
                    legSection
                    fileSection
                    driveSection
                }
                .padding(18)
            }
            .background(Color.logBackground)
            .navigationTitle("주행 기록")
            .sheet(item: $shareFile) { file in ShareSheet(items: [file.url]) }
            .sheet(item: $editingDayLog) { dayLog in
                DayLogEditView(dayLog: dayLog) { edited in
                    store.saveDayLog(edited)
                }
            }
            .fileImporter(isPresented: $importingCSV,
                          allowedContentTypes: [.commaSeparatedText, .plainText]) { result in
                importCSVFile(result)
            }
            .onAppear {
                driveClientId = drive.clientId
                refresh()
            }
        }
        .preferredColorScheme(.light)
    }

    private func refresh() {
        let added = store.sync(appLegs: model.legs, sends: model.sendRecords,
                               home: model.homePlace, company: model.companyPlace)
        if added > 0 {
            store.statusText = "새 구간 \(added)개를 가져왔어요"
        }
    }

    // MARK: 월 선택 / 업데이트

    private var monthSection: some View {
        card {
            HStack {
                Button { moveMonth(-1) } label: {
                    Image(systemName: "chevron.left").font(.system(size: 20, weight: .bold))
                }
                Spacer()
                Text("\(year)년 \(month)월")
                    .font(.system(size: 22, weight: .bold))
                Spacer()
                Button { moveMonth(1) } label: {
                    Image(systemName: "chevron.right").font(.system(size: 20, weight: .bold))
                }
            }
            Text("구간 \(monthLegs.count)개 · 차계부 \(monthDayLogs.count)일")
                .font(.footnote).foregroundStyle(Color.logGray)
        }
    }

    private func moveMonth(_ delta: Int) {
        var newMonth = month + delta
        var newYear = year
        if newMonth < 1 { newMonth = 12; newYear -= 1 }
        if newMonth > 12 { newMonth = 1; newYear += 1 }
        month = newMonth
        year = newYear
    }

    private var updateSection: some View {
        card {
            Button {
                refresh()
                store.autoRegisterAll()
                store.statusText = "차계부를 업데이트했어요"
            } label: {
                Text("지금 차계부 업데이트")
                    .font(.system(size: 20, weight: .bold))
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .foregroundStyle(.white)
                    .background(Color.logAccent)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(.plain)
            if !store.statusText.isEmpty {
                Text(store.statusText)
                    .font(.footnote).foregroundStyle(Color.logGray)
            }
        }
    }

    // MARK: 차계부 행

    private var dayLogSection: some View {
        card {
            Text("차계부")
                .font(.system(size: 20, weight: .bold))
            if monthDayLogs.isEmpty {
                Text("아직 차계부 행이 없어요. 업무용 구간에 거래처를 지정하면 자동으로 만들어져요.")
                    .font(.footnote).foregroundStyle(Color.logGray)
            }
            ForEach(monthDayLogs) { dayLog in
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(dayLogTitle(dayLog))
                            .font(.system(size: 17, weight: .bold))
                        Text(dayLog.routeText)
                            .font(.system(size: 16))
                        Text(dayLogDetail(dayLog))
                            .font(.footnote).foregroundStyle(Color.logGray)
                    }
                    Spacer(minLength: 0)
                    VStack(spacing: 6) {
                        Button("수정") { editingDayLog = dayLog }
                        Button(dayLog.confirmed ? "확정됨" : "확정") {
                            var edited = dayLog
                            edited.confirmed.toggle()
                            store.saveDayLog(edited)
                        }
                        Button("삭제", role: .destructive) { store.deleteDayLog(id: dayLog.id) }
                    }
                    .font(.system(size: 15, weight: .semibold))
                }
                .padding(.vertical, 6)
                if dayLog.id != monthDayLogs.last?.id { Divider() }
            }
            Button("차계부 행 직접 추가") {
                editingDayLog = DayLog(dateKey: LogbookStore.dateKey(for: Date()),
                                       departure: "집:방화동", clients: [""],
                                       clientKm: nil, destName: "", destKm: nil)
            }
            .font(.system(size: 16, weight: .semibold))
        }
    }

    private func dayLogTitle(_ dayLog: DayLog) -> String {
        let parts = dayLog.dateKey.split(separator: "-")
        guard parts.count == 3, let month = Int(parts[1]), let day = Int(parts[2]) else {
            return dayLog.dateKey
        }
        return "\(month)/\(day)"
    }

    private func dayLogDetail(_ dayLog: DayLog) -> String {
        var parts: [String] = []
        if let clientKm = dayLog.clientKm { parts.append("거래처까지 \(clientKm)km") }
        if let destKm = dayLog.destKm { parts.append("이후 \(destKm)km") }
        if let total = dayLog.totalKm { parts.append("합계 \(total)km") }
        parts.append(dayLog.confirmed ? "확정" : "초안")
        return parts.joined(separator: " · ")
    }

    // MARK: 구간 목록

    private var legSection: some View {
        card {
            HStack {
                Text("주행 구간")
                    .font(.system(size: 20, weight: .bold))
                Spacer()
                if mergeSelection.count >= 2 {
                    Button("선택 구간 합치기") {
                        store.mergeLegs(ids: mergeSelection)
                        mergeSelection = []
                        store.autoRegisterAll()
                    }
                    .font(.system(size: 15, weight: .bold))
                }
            }
            if monthLegs.isEmpty {
                Text("이 달 구간이 없어요. 상태 탭에서 기록을 시작하거나 기존 CSV를 가져오세요.")
                    .font(.footnote).foregroundStyle(Color.logGray)
            }
            ForEach(monthLegs) { leg in
                legRow(leg)
                if leg.id != monthLegs.last?.id { Divider() }
            }
        }
    }

    @ViewBuilder
    private func legRow(_ leg: LogbookLeg) -> some View {
        let collapsed = leg.purpose == .personal && !expandedLegs.contains(leg.id)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    if mergeSelection.contains(leg.id) { mergeSelection.remove(leg.id) }
                    else { mergeSelection.insert(leg.id) }
                } label: {
                    Image(systemName: mergeSelection.contains(leg.id)
                          ? "checkmark.square.fill" : "square")
                        .font(.system(size: 20))
                        .foregroundStyle(Color.logAccent)
                }
                .buttonStyle(.plain)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(leg.fromName) → \(leg.toName)")
                        .font(.system(size: 17, weight: .bold))
                        .lineLimit(collapsed ? 1 : 2)
                    Text(legSubtitle(leg))
                        .font(.footnote).foregroundStyle(Color.logGray)
                }
                Spacer(minLength: 0)
                if leg.mergedGroupId != nil {
                    Button("합치기 취소") {
                        store.unmergeLeg(id: leg.id)
                        store.autoRegisterAll()
                    }
                    .font(.system(size: 14, weight: .semibold))
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if leg.purpose == .personal {
                    if expandedLegs.contains(leg.id) { expandedLegs.remove(leg.id) }
                    else { expandedLegs.insert(leg.id) }
                }
            }
            if !collapsed {
                legControls(leg)
            }
        }
        .padding(.vertical, 6)
    }

    private func legSubtitle(_ leg: LogbookLeg) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.timeZone = TimeZone(identifier: "Asia/Seoul")
        formatter.dateFormat = "M/d HH:mm"
        var text = "\(formatter.string(from: leg.startAt)) · \(String(format: "%.1f", leg.distanceKm))km · \(leg.purpose.label)"
        if leg.mergedGroupId != nil { text += " · 합쳐진 구간" }
        return text
    }

    @ViewBuilder
    private func legControls(_ leg: LogbookLeg) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("업무 구분", selection: purposeBinding(leg)) {
                Text("업무용").tag(LegPurpose.business)
                Text("개인용").tag(LegPurpose.personal)
                Text("미분류").tag(LegPurpose.unclassified)
            }
            .pickerStyle(.segmented)
            if leg.purpose == .business {
                Picker("거래처 여부", selection: clientBinding(leg)) {
                    Text("거래처").tag(true)
                    Text("단순 경유").tag(false)
                }
                .pickerStyle(.segmented)
                if leg.isClient == true {
                    TextField("거래처명", text: clientNameBinding(leg))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 17))
                }
            }
            HStack(spacing: 10) {
                TextField("출발지", text: fromNameBinding(leg))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 16))
                Toggle("포함", isOn: includedBinding(leg))
                    .fixedSize()
            }
            Button("구간 삭제", role: .destructive) {
                store.deleteLeg(id: leg.id)
            }
            .font(.system(size: 15, weight: .semibold))
        }
    }

    private func purposeBinding(_ leg: LogbookLeg) -> Binding<LegPurpose> {
        Binding(get: { leg.purpose }, set: { newValue in
            var edited = leg
            edited.purpose = newValue
            store.updateLeg(edited)
        })
    }

    private func clientBinding(_ leg: LogbookLeg) -> Binding<Bool> {
        Binding(get: { leg.isClient ?? true }, set: { newValue in
            var edited = leg
            edited.isClient = newValue
            if newValue, edited.clientName.isEmpty {
                edited.clientName = LogbookStore.normalizedPlaceName(leg.toName)
            }
            store.updateLeg(edited)
        })
    }

    private func clientNameBinding(_ leg: LogbookLeg) -> Binding<String> {
        Binding(get: { leg.clientName }, set: { newValue in
            var edited = leg
            edited.clientName = newValue
            store.updateLeg(edited)
        })
    }

    private func fromNameBinding(_ leg: LogbookLeg) -> Binding<String> {
        Binding(get: { leg.fromName }, set: { newValue in
            var edited = leg
            edited.fromName = newValue
            store.updateLeg(edited)
        })
    }

    private func includedBinding(_ leg: LogbookLeg) -> Binding<Bool> {
        Binding(get: { leg.included }, set: { newValue in
            var edited = leg
            edited.included = newValue
            store.updateLeg(edited)
        })
    }

    // MARK: 파일 (엑셀/CSV)

    private var fileSection: some View {
        card {
            Text("차계부 파일")
                .font(.system(size: 20, weight: .bold))
            Button("엑셀 차계부 내보내기") { exportExcel() }
                .font(.system(size: 17, weight: .bold))
            Button("월별 CSV 내보내기 (\(store.monthlyCSVFileName(year: year, month: month)))") {
                exportMonthlyCSV()
            }
            .font(.system(size: 17, weight: .semibold))
            Button("기존 차계부 CSV 가져오기") { importingCSV = true }
                .font(.system(size: 17, weight: .semibold))
            Text("기존 공간 CSV를 가져오면 그 뒤부터 앱에서 이어서 작성해요. 월별 CSV는 한 달에 파일 하나만 유지해요.")
                .font(.footnote).foregroundStyle(Color.logGray)
        }
    }

    private func exportMonthlyCSV() {
        let csv = store.monthlyCSV(year: year, month: month)
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data(csv.utf8))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(store.monthlyCSVFileName(year: year, month: month))
        do {
            try data.write(to: url, options: .atomic)
            shareFile = IdentifiableURL(url: url)
        } catch {
            store.statusText = "CSV를 만들지 못했어요"
        }
    }

    private func exportExcel() {
        guard let templateURL = Bundle.main.url(forResource: "logbook-template", withExtension: "xlsx"),
              let template = try? Data(contentsOf: templateURL) else {
            store.statusText = "엑셀 양식 파일을 찾지 못했어요"
            return
        }
        let rows = monthDayLogs.map { dayLog -> WorkbookDayRow in
            let day = Int(dayLog.dateKey.split(separator: "-").last ?? "") ?? 1
            return WorkbookDayRow(day: day, departure: dayLog.departure,
                                  clients: dayLog.clients, clientKm: dayLog.clientKm,
                                  destName: dayLog.destName, destKm: dayLog.destKm)
        }
        do {
            let data = try LogbookWorkbook.makeWorkbook(template: template,
                                                        year: year, month: month, rows: rows)
            let name = "차계부_\(LogbookStore.monthKey(year: year, month: month)).xlsx"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try data.write(to: url, options: .atomic)
            shareFile = IdentifiableURL(url: url)
        } catch {
            store.statusText = "엑셀을 만들지 못했어요: \(error.localizedDescription)"
        }
    }

    private func importCSVFile(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                let added = try store.importCSV(data: data)
                store.statusText = "기존 CSV에서 구간 \(added)개를 가져왔어요"
            } catch {
                store.statusText = error.localizedDescription
            }
        case .failure:
            store.statusText = "파일을 가져오지 못했어요"
        }
    }

    // MARK: 구글 드라이브

    private var driveSection: some View {
        card {
            Text("구글 드라이브")
                .font(.system(size: 20, weight: .bold))
            if drive.isConnected {
                Button("월별 CSV 드라이브에 저장") { saveToDrive() }
                    .font(.system(size: 17, weight: .bold))
                Button("드라이브에서 월별 CSV 가져오기") { loadFromDrive() }
                    .font(.system(size: 17, weight: .semibold))
            } else {
                TextField("구글 OAuth 클라이언트 ID", text: $driveClientId)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("구글 드라이브 연결") {
                    drive.clientId = driveClientId.trimmingCharacters(in: .whitespaces)
                    Task { await drive.connect() }
                }
                .font(.system(size: 17, weight: .bold))
                .disabled(driveClientId.trimmingCharacters(in: .whitespaces).isEmpty)
                Button(showDriveGuide ? "설정 안내 접기" : "설정 안내 보기") {
                    showDriveGuide.toggle()
                }
                .font(.system(size: 15, weight: .semibold))
                if showDriveGuide {
                    Text(GoogleDriveSync.setupGuide)
                        .font(.footnote).foregroundStyle(Color.logGray)
                }
                Text("연결 전에는 월별 CSV 내보내기로 드라이브 앱에 직접 저장할 수 있어요.")
                    .font(.footnote).foregroundStyle(Color.logGray)
            }
            if !drive.statusText.isEmpty {
                Text(drive.statusText)
                    .font(.footnote).foregroundStyle(Color.logGray)
            }
        }
    }

    private func saveToDrive() {
        let csv = store.monthlyCSV(year: year, month: month)
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data(csv.utf8))
        let fileName = store.monthlyCSVFileName(year: year, month: month)
        Task {
            do {
                try await drive.uploadMonthlyCSV(fileName: fileName, data: data,
                                                 folderName: "주행기록")
            } catch {
                drive.statusText = "드라이브 저장 실패: \(error.localizedDescription)"
            }
        }
    }

    private func loadFromDrive() {
        let fileName = store.monthlyCSVFileName(year: year, month: month)
        Task {
            do {
                if let data = try await drive.downloadMonthlyCSV(fileName: fileName,
                                                                 folderName: "주행기록") {
                    let added = try store.importCSV(data: data)
                    store.statusText = "드라이브 CSV에서 구간 \(added)개를 가져왔어요"
                } else {
                    store.statusText = "드라이브에 \(fileName) 파일이 없어요"
                }
            } catch {
                drive.statusText = "드라이브 가져오기 실패: \(error.localizedDescription)"
            }
        }
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .shadow(color: Color.black.opacity(0.05), radius: 6, y: 2)
    }
}

// MARK: - 차계부 행 수정

private struct DayLogEditView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: DayLog
    @State private var clientKmText: String
    @State private var destKmText: String
    let onSave: (DayLog) -> Void

    init(dayLog: DayLog, onSave: @escaping (DayLog) -> Void) {
        _draft = State(initialValue: dayLog)
        _clientKmText = State(initialValue: dayLog.clientKm.map(String.init) ?? "")
        _destKmText = State(initialValue: dayLog.destKm.map(String.init) ?? "")
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("날짜") {
                    TextField("yyyy-MM-dd", text: $draft.dateKey)
                        .autocorrectionDisabled()
                }
                Section("출발지") {
                    TextField("출발지", text: $draft.departure)
                }
                Section("거래처") {
                    ForEach(0..<3, id: \.self) { index in
                        TextField("거래처 \(index + 1)", text: clientBinding(index))
                    }
                    TextField("거래처주행거리 km", text: $clientKmText)
                        .keyboardType(.numberPad)
                }
                Section("최종도착지") {
                    TextField("집:방화동 또는 사무실 (복귀 안 했으면 비움)", text: $draft.destName)
                    TextField("도착지주행거리 km", text: $destKmText)
                        .keyboardType(.numberPad)
                }
                Section {
                    Toggle("확정", isOn: $draft.confirmed)
                }
            }
            .navigationTitle("차계부 행 수정")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("저장") {
                        draft.clients = draft.clients.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                        draft.clientKm = Int(clientKmText)
                        draft.destKm = draft.destName.isEmpty ? nil : Int(destKmText)
                        onSave(draft)
                        dismiss()
                    }
                }
            }
        }
    }

    private func clientBinding(_ index: Int) -> Binding<String> {
        Binding(get: {
            index < draft.clients.count ? draft.clients[index] : ""
        }, set: { newValue in
            while draft.clients.count <= index { draft.clients.append("") }
            draft.clients[index] = newValue
        })
    }
}
