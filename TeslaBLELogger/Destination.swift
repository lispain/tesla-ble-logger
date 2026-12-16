import Foundation
import SwiftUI
import CoreLocation

/// Kakao Local 키워드 검색 결과 한 건.
struct DestinationPlace: Identifiable, Equatable, Codable {
    var id: String { "\(name)|\(latitude)|\(longitude)" }
    var name: String
    var roadAddress: String
    var lotAddress: String
    var latitude: Double
    var longitude: Double
    var address: String { roadAddress.isEmpty ? lotAddress : roadAddress }
}

enum TripPurpose: String, Codable, CaseIterable {
    case business
    case personal
    var label: String { self == .business ? "업무용" : "개인용" }
}

enum StopKind: String, Codable {
    case place
    case home
    case company
}

/// 전송할 정차지 한 곳(경유지 또는 최종 목적지).
struct StopDraft: Identifiable, Equatable, Codable {
    var id = UUID()
    var place: DestinationPlace
    var kind: StopKind = .place
    /// 거래처 여부. 단순 경유면 false. 집/회사는 항상 false로 취급한다.
    var isClient: Bool = true
    var clientName: String = ""

    var effectiveIsClient: Bool { kind == .place && isClient }
    var effectiveClientName: String {
        guard effectiveIsClient else { return "" }
        let trimmed = clientName.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? place.name : trimmed
    }
}

/// 전송 기록 한 건. 차계부 연동 규칙을 그대로 담는다.
/// - 업무용만 차계부 기록 대상이다.
/// - 거래처만 이름이 기록되고, 단순 경유는 거리만 포함된다.
/// - 집/회사는 거래처 칸에 들어가지 않는다.
/// - stopIndex/stopCount로 경유지 순서를 복원할 수 있다.
struct SendRecord: Identifiable, Codable {
    var id = UUID()
    var groupId: UUID
    var sentAt: Date
    var stopIndex: Int          // 0부터. 마지막이 최종 목적지
    var stopCount: Int
    var isWaypoint: Bool
    var autoSwitch: Bool
    var purpose: TripPurpose
    var kind: StopKind
    var placeName: String
    var roadAddress: String
    var lotAddress: String
    var latitude: Double
    var longitude: Double
    var isClient: Bool
    var clientName: String

    /// 차계부에 기록되는가 (업무용만).
    var logbookIncluded: Bool { purpose == .business }
    /// 차계부 거래처 칸에 들어가는 이름. 거래처가 아니면 빈칸.
    var logbookClientName: String {
        guard logbookIncluded, kind == .place, isClient else { return "" }
        return clientName
    }
    var address: String { roadAddress.isEmpty ? lotAddress : roadAddress }
    var place: DestinationPlace {
        DestinationPlace(name: placeName, roadAddress: roadAddress,
                         lotAddress: lotAddress, latitude: latitude, longitude: longitude)
    }
}

enum SendRecordCSV {
    static let header = "전송일시,그룹,순서,전체정차지수,경유지여부,자동전환,업무구분,차계부기록대상,장소구분,장소명,도로명주소,지번주소,위도,경도,거래처여부,거래처명,차계부거래처명"

    static func makeCSV(records: [SendRecord]) -> String {
        var lines = [header]
        for record in records.sorted(by: { $0.sentAt < $1.sentAt }) {
            let fields: [String] = [
                formatDate(record.sentAt),
                record.groupId.uuidString,
                String(record.stopIndex + 1),
                String(record.stopCount),
                record.isWaypoint ? "경유지" : "최종목적지",
                record.autoSwitch ? "1km전자동" : "수동",
                record.purpose.label,
                record.logbookIncluded ? "포함" : "제외",
                kindLabel(record.kind),
                record.placeName,
                record.roadAddress,
                record.lotAddress,
                String(format: "%.6f", record.latitude),
                String(format: "%.6f", record.longitude),
                record.isClient && record.kind == .place ? "거래처" : "단순경유",
                record.clientName,
                record.logbookClientName,
            ]
            lines.append(fields.map(escape).joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func kindLabel(_ kind: StopKind) -> String {
        switch kind {
        case .place: return "장소"
        case .home: return "집"
        case .company: return "회사"
        }
    }

    private static func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    private static func escape(_ field: String) -> String {
        if field.contains(",") || field.contains("\"") || field.contains("\n") {
            return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return field
    }
}

enum KakaoPlaceSearch {
    private struct Response: Decodable {
        struct Document: Decodable {
            var place_name: String
            var road_address_name: String
            var address_name: String
            var x: String
            var y: String
        }
        var documents: [Document]
    }

    /// Kakao Local 키워드 검색. 페이지당 최대 15개라 2페이지를 모아 최대 30개를 거리순으로 돌려준다.
    static func search(keyword: String, apiKey: String, near: (lat: Double, lon: Double)?) async throws -> [DestinationPlace] {
        var all: [DestinationPlace] = []
        for page in 1...2 {
            let places = try await fetchPage(keyword: keyword, apiKey: apiKey, near: near, page: page)
            all.append(contentsOf: places)
            if places.count < 15 { break }
        }
        var seen = Set<String>()
        var unique: [DestinationPlace] = []
        for place in all where seen.insert(place.id).inserted {
            unique.append(place)
        }
        if let near {
            let origin = CLLocation(latitude: near.lat, longitude: near.lon)
            unique.sort {
                origin.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude)) <
                origin.distance(from: CLLocation(latitude: $1.latitude, longitude: $1.longitude))
            }
        }
        return Array(unique.prefix(30))
    }

    private static func fetchPage(keyword: String, apiKey: String, near: (lat: Double, lon: Double)?, page: Int) async throws -> [DestinationPlace] {
        var components = URLComponents(string: "https://dapi.kakao.com/v2/local/search/keyword.json")!
        var items = [
            URLQueryItem(name: "query", value: keyword),
            URLQueryItem(name: "size", value: "15"),
            URLQueryItem(name: "page", value: String(page)),
        ]
        if let near {
            items.append(URLQueryItem(name: "x", value: String(near.lon)))
            items.append(URLQueryItem(name: "y", value: String(near.lat)))
            items.append(URLQueryItem(name: "sort", value: "distance"))
        }
        components.queryItems = items
        var request = URLRequest(url: components.url!)
        request.setValue("KakaoAK \(apiKey)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "KakaoPlaceSearch", code: code,
                          userInfo: [NSLocalizedDescriptionKey: "카카오 검색 실패 (HTTP \(code)). 키를 확인하세요"])
        }
        let decoded = try JSONDecoder().decode(Response.self, from: data)
        return decoded.documents.compactMap { doc in
            guard let lat = Double(doc.y), let lon = Double(doc.x) else { return nil }
            return DestinationPlace(name: doc.place_name, roadAddress: doc.road_address_name,
                                    lotAddress: doc.address_name, latitude: lat, longitude: lon)
        }
    }
}

/// CarServer.Action protobuf를 직접 인코딩한다.
/// vendored proto에는 내비게이션 필드가 없어서 wire format으로 만든다.
/// - VehicleAction.navigationGpsDestinationRequest = field 106
///   { 1: lat(double), 2: lon(double), 3: destination(string), 4: order(enum) }
/// - VehicleAction.navigationGpsRequest = field 53
///   { 1: lat(double), 2: lon(double), 3: order(enum) }
/// - order: 공식 nested enum 기준 REPLACE=1, PREPEND=2, APPEND=3.
///   (Teslemetry 신형 정의는 REPLACE=0이라 진단용으로 0도 보낼 수 있게 둔다.)
enum NavigationActionEncoder {
    static func gpsDestination(name: String, latitude: Double, longitude: Double, order: UInt64) -> Data {
        var inner = Data()
        inner.append(doubleField(1, latitude))
        inner.append(doubleField(2, longitude))
        inner.append(stringField(3, name))
        inner.append(varintField(4, order))
        return action(vehicleActionField: 106, inner: inner)
    }

    static func gpsOnly(latitude: Double, longitude: Double, order: UInt64) -> Data {
        var inner = Data()
        inner.append(doubleField(1, latitude))
        inner.append(doubleField(2, longitude))
        inner.append(varintField(3, order))
        return action(vehicleActionField: 53, inner: inner)
    }

    private static func action(vehicleActionField: UInt64, inner: Data) -> Data {
        var vehicleAction = Data()
        vehicleAction.append(lengthDelimitedField(vehicleActionField, inner))
        var action = Data()
        action.append(lengthDelimitedField(2, vehicleAction))
        return action
    }

    private static func varint(_ value: UInt64) -> Data {
        var value = value
        var out = Data()
        repeat {
            var byte = UInt8(value & 0x7F)
            value >>= 7
            if value > 0 { byte |= 0x80 }
            out.append(byte)
        } while value > 0
        return out
    }

    private static func tag(_ field: UInt64, _ wireType: UInt64) -> Data {
        varint((field << 3) | wireType)
    }

    private static func doubleField(_ field: UInt64, _ value: Double) -> Data {
        var out = tag(field, 1)
        var bits = value.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
        return out
    }

    private static func varintField(_ field: UInt64, _ value: UInt64) -> Data {
        tag(field, 0) + varint(value)
    }

    private static func lengthDelimitedField(_ field: UInt64, _ payload: Data) -> Data {
        tag(field, 2) + varint(UInt64(payload.count)) + payload
    }

    private static func stringField(_ field: UInt64, _ value: String) -> Data {
        lengthDelimitedField(field, Data(value.utf8))
    }
}

struct DestinationView: View {
    @EnvironmentObject var model: AppModel
    @State private var keyword = ""
    @State private var results: [DestinationPlace] = []
    @State private var searching = false
    @State private var finalStop: StopDraft?
    @State private var waypoints: [StopDraft] = []
    @State private var purpose: TripPurpose = .business
    @State private var autoSwitch = true
    @State private var addingWaypoint = false
    @State private var csvFile: IdentifiableURL?
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            List {
                routeSection
                if model.hasActiveRoute {
                    activeRouteSection
                }
                searchSection
                if !waypoints.isEmpty {
                    waypointSection
                }
                if let finalStop {
                    finalSection(finalStop)
                }
                recentSection
                settingsSection
            }
            .navigationTitle("목적지 전송")
            .sheet(item: $csvFile) { file in ShareSheet(items: [file.url]) }
            .onAppear { model.startLocationForDestination() }
        }
    }

    // MARK: - 집/회사 + 전송

    private var routeSection: some View {
        Section("목적지") {
            HStack {
                Button("집") { selectHomeCompany(kind: .home) }
                    .buttonStyle(.bordered)
                    .disabled(model.homePlace == nil)
                Button("회사") { selectHomeCompany(kind: .company) }
                    .buttonStyle(.bordered)
                    .disabled(model.companyPlace == nil)
                Spacer()
                if model.homePlace == nil || model.companyPlace == nil {
                    Text("집/회사 좌표는 아래 설정에서 입력")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Picker("업무 구분", selection: $purpose) {
                ForEach(TripPurpose.allCases, id: \.self) { value in
                    Text(value.label).tag(value)
                }
            }
            .pickerStyle(.segmented)
            if !waypoints.isEmpty {
                Picker("경유 방식", selection: $autoSwitch) {
                    Text("1km 전 자동 전환").tag(true)
                    Text("자동 전환 없이 경유").tag(false)
                }
                .pickerStyle(.segmented)
            }
            Button {
                guard let finalStop else { return }
                model.sendRoute(waypoints: waypoints, final: finalStop,
                                purpose: purpose, autoSwitch: autoSwitch)
            } label: {
                Text(waypoints.isEmpty ? "목적지 전송" : "경유지부터 전송")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(finalStop == nil || model.isSendingDestination)
            if !model.destinationStatus.isEmpty {
                Text(model.destinationStatus)
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var activeRouteSection: some View {
        Section("진행 중 경로") {
            Text(model.activeRouteText)
                .font(.footnote).foregroundStyle(.secondary)
            Button("다음 목적지 전송") { model.sendNextStop() }
                .disabled(model.isSendingDestination)
            Button("경로 취소", role: .destructive) { model.cancelRoute() }
        }
    }

    // MARK: - 검색

    private var searchSection: some View {
        Section(addingWaypoint ? "경유지 검색" : "목적지 검색") {
            HStack {
                TextField("예: 행신역, 화성휴게소", text: $keyword)
                    .autocorrectionDisabled()
                Button(searching ? "검색 중" : "검색") {
                    searching = true
                    Task {
                        results = await model.searchPlaces(keyword: keyword)
                        searching = false
                    }
                }
                .disabled(keyword.isEmpty || model.kakaoKey.isEmpty || searching)
            }
            if model.kakaoKey.isEmpty {
                Text("아래 설정에 카카오 키를 먼저 입력하세요")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(results) { place in
                Button { select(place) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(place.name).foregroundStyle(.primary)
                            Spacer()
                            if let distance = model.distanceText(to: place) {
                                Text(distance).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        Text(place.address).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            if waypoints.count < 5 {
                Button(addingWaypoint ? "경유지 추가 취소" : "경유지 추가 (최대 5개)") {
                    addingWaypoint.toggle()
                }
            }
        }
    }

    // MARK: - 경유지 / 최종 목적지

    private var waypointSection: some View {
        Section("경유지 (순서대로)") {
            ForEach(Array(waypoints.enumerated()), id: \.element.id) { index, stop in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("\(index + 1). \(stop.place.name)")
                        Spacer()
                        Button("삭제", role: .destructive) {
                            waypoints.removeAll { $0.id == stop.id }
                        }
                        .font(.footnote)
                    }
                    Text(stop.place.address).font(.footnote).foregroundStyle(.secondary)
                    if purpose == .business {
                        clientPicker(for: stopBinding(id: stop.id))
                    }
                }
            }
            .onMove { waypoints.move(fromOffsets: $0, toOffset: $1) }
        }
    }

    private func finalSection(_ stop: StopDraft) -> some View {
        Section("최종 목적지: \(stop.place.name)") {
            Text(stop.place.address).font(.footnote).foregroundStyle(.secondary)
            if purpose == .business && stop.kind == .place {
                clientPicker(for: finalBinding)
            }
            if purpose == .business && stop.kind != .place {
                Text("집/회사는 거래처 칸에 들어가지 않고 거리만 포함돼요")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if purpose == .personal {
                Text("개인용은 차계부에 기록되지 않아요")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func clientPicker(for binding: Binding<StopDraft>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("구분", selection: binding.isClient) {
                Text("거래처").tag(true)
                Text("단순 경유").tag(false)
            }
            .pickerStyle(.segmented)
            if binding.wrappedValue.isClient {
                TextField("거래처명", text: binding.clientName)
                    .autocorrectionDisabled()
            } else {
                Text("단순 경유는 이름 없이 거리만 포함돼요")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var finalBinding: Binding<StopDraft> {
        Binding(
            get: { finalStop ?? StopDraft(place: DestinationPlace(
                name: "", roadAddress: "", lotAddress: "", latitude: 0, longitude: 0)) },
            set: { finalStop = $0 }
        )
    }

    private func stopBinding(id: UUID) -> Binding<StopDraft> {
        Binding(
            get: { waypoints.first { $0.id == id } ?? StopDraft(place: DestinationPlace(
                name: "", roadAddress: "", lotAddress: "", latitude: 0, longitude: 0)) },
            set: { newValue in
                if let index = waypoints.firstIndex(where: { $0.id == id }) {
                    waypoints[index] = newValue
                }
            }
        )
    }

    // MARK: - 최근 전송

    private var recentSection: some View {
        Section("최근 전송") {
            if model.sendRecords.isEmpty {
                Text("아직 전송 기록이 없습니다").foregroundStyle(.secondary)
            }
            ForEach(model.sendRecordsDescending) { record in
                Button { reuse(record) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(record.placeName).foregroundStyle(.primary)
                            Spacer()
                            Text(record.sentAt, format: .dateTime.month().day().hour().minute())
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Text(recentDetail(record))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .onDelete { model.deleteSendRecords(at: $0) }
            Button("전송 기록 CSV 내보내기") {
                csvFile = model.makeSendRecordCSVFile().map(IdentifiableURL.init)
            }
            .disabled(model.sendRecords.isEmpty)
        }
    }

    private func recentDetail(_ record: SendRecord) -> String {
        var parts = [record.purpose.label]
        if record.isWaypoint { parts.append("경유지 \(record.stopIndex + 1)/\(record.stopCount)") }
        if record.logbookIncluded {
            parts.append(record.logbookClientName.isEmpty ? "거리만 포함" : "거래처: \(record.logbookClientName)")
        } else {
            parts.append("차계부 제외")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - 설정

    private var settingsSection: some View {
        Section("설정") {
            DisclosureGroup("카카오 키 · 집/회사", isExpanded: $showSettings) {
                SecureField("Kakao REST API 키", text: $model.kakaoKey)
                    .autocorrectionDisabled()
                Text("공간 설정에 넣은 카카오 키와 같은 키를 넣으면 됩니다. 키는 이 폰에만 저장돼요.")
                    .font(.footnote).foregroundStyle(.secondary)
                placeFields(title: "집", name: $model.homeName, address: $model.homeAddress,
                            latitude: $model.homeLatitudeText, longitude: $model.homeLongitudeText)
                placeFields(title: "회사", name: $model.companyName, address: $model.companyAddress,
                            latitude: $model.companyLatitudeText, longitude: $model.companyLongitudeText)
            }
        }
    }

    private func placeFields(title: String, name: Binding<String>, address: Binding<String>,
                             latitude: Binding<String>, longitude: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            TextField("\(title) 이름", text: name).autocorrectionDisabled()
            TextField("\(title) 주소", text: address).autocorrectionDisabled()
            HStack {
                TextField("위도", text: latitude).keyboardType(.decimalPad)
                TextField("경도", text: longitude).keyboardType(.decimalPad)
            }
        }
    }

    // MARK: - 선택 동작

    private func select(_ place: DestinationPlace) {
        let stop = StopDraft(place: place, kind: .place, isClient: true, clientName: place.name)
        if addingWaypoint {
            if waypoints.count < 5 { waypoints.append(stop) }
            addingWaypoint = false
        } else {
            finalStop = stop
        }
    }

    private func selectHomeCompany(kind: StopKind) {
        let place = kind == .home ? model.homePlace : model.companyPlace
        guard let place else { return }
        finalStop = StopDraft(place: place, kind: kind, isClient: false, clientName: "")
    }

    private func reuse(_ record: SendRecord) {
        finalStop = StopDraft(place: record.place, kind: record.kind,
                              isClient: record.isClient,
                              clientName: record.clientName.isEmpty ? record.placeName : record.clientName)
        purpose = record.purpose
    }
}
