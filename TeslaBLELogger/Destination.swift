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

    /// Kakao Local 키워드 검색. 페이지당 최대 15개라 2페이지를 모아 최대 30개를 일치도(정확도)순으로 돌려준다.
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
        // 일치도순: 이름 정확 일치 > 검색어로 시작 > 이름에 포함 > 주소만 매칭.
        // 같은 등급에서는 짧은 이름 우선, 그 다음 카카오 정확도 순서 유지.
        // 거리순 정렬은 하지 않는다(거리 표시는 화면에서만).
        let query = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
        func rank(_ place: DestinationPlace) -> Int {
            let name = place.name.replacingOccurrences(of: " ", with: "")
            if name == query { return 0 }
            if name.hasPrefix(query) { return 1 }
            if name.contains(query) { return 2 }
            let address = (place.roadAddress + place.lotAddress)
                .replacingOccurrences(of: " ", with: "")
            if address.contains(query) { return 3 }
            return 4
        }
        let sorted = unique.enumerated().sorted { a, b in
            let ra = rank(a.element), rb = rank(b.element)
            if ra != rb { return ra < rb }
            if a.element.name.count != b.element.name.count {
                return a.element.name.count < b.element.name.count
            }
            return a.offset < b.offset
        }.map(\.element)
        return Array(sorted.prefix(30))
    }

    private struct AddressResponse: Decodable {
        struct Document: Decodable {
            struct Address: Decodable { var address_name: String }
            var address_name: String
            var x: String
            var y: String
            var address: Address?
            var road_address: Address?
        }
        var documents: [Document]
    }

    /// Kakao Local 주소 검색으로 주소 한 줄을 좌표로 바꾼다.
    /// 집처럼 좌표를 모르는 장소도 주소만 입력하면 쓸 수 있게 한다.
    static func geocode(address: String, apiKey: String) async throws -> DestinationPlace {
        var components = URLComponents(string: "https://dapi.kakao.com/v2/local/search/address.json")!
        components.queryItems = [
            URLQueryItem(name: "query", value: address),
            URLQueryItem(name: "size", value: "1"),
        ]
        var request = URLRequest(url: components.url!)
        request.setValue("KakaoAK \(apiKey)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "KakaoAddressSearch", code: code,
                          userInfo: [NSLocalizedDescriptionKey: "카카오 주소 검색 실패 (HTTP \(code)). 키를 확인하세요"])
        }
        let decoded = try JSONDecoder().decode(AddressResponse.self, from: data)
        guard let doc = decoded.documents.first,
              let lat = Double(doc.y), let lon = Double(doc.x) else {
            throw NSError(domain: "KakaoAddressSearch", code: 0,
                          userInfo: [NSLocalizedDescriptionKey: "주소를 찾지 못했어요. 도로명주소를 정확히 입력하세요"])
        }
        return DestinationPlace(
            name: doc.address_name,
            roadAddress: doc.road_address?.address_name ?? "",
            lotAddress: doc.address?.address_name ?? doc.address_name,
            latitude: lat, longitude: lon)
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
            items.append(URLQueryItem(name: "sort", value: "accuracy"))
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
/// - VehicleAction.navigationRequest = field 21
///   { 1: destination(string), 2: order(enum) }
/// - VehicleAction.navigationGpsRequest = field 53
///   { 1: lat(double), 2: lon(double), 3: order(enum) }
/// - VehicleAction.navigationGpsDestinationRequest = field 106
///   { 1: lat(double), 2: lon(double), 3: destination(string), 4: order(enum) }
/// - order: 현재 RemoteNavTripOrder_E 기준 REPLACE=0, PREPEND=1, APPEND=2.
///   구형 nested enum(REPLACE=1)으로 보내면 현재 차량에서는 prepend로 해석돼
///   카드에서 멈출 수 있다. destination에는 이름만 넣지 않고 이름+주소를 넣어
///   차량이 좌표만 다시 해석해 근처 건물명으로 바꾸는 일을 줄인다.
enum NavigationActionEncoder {
    static func gpsDestination(name: String, latitude: Double, longitude: Double, order: UInt64?) -> Data {
        var inner = Data()
        inner.append(doubleField(1, latitude))
        inner.append(doubleField(2, longitude))
        inner.append(stringField(3, name))
        if let order { inner.append(varintField(4, order)) }
        return action(vehicleActionField: 106, inner: inner)
    }

    static func address(_ text: String, order: UInt64) -> Data {
        var inner = Data()
        inner.append(stringField(1, text))
        inner.append(varintField(2, order))
        return action(vehicleActionField: 21, inner: inner)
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

// MARK: - 공간(차계부 허브) 스타일 색상/공통 UI

private extension Color {
    static let hubBackground = Color(red: 0.95, green: 0.95, blue: 0.97)  // #f2f2f7
    static let hubCard = Color.white
    static let hubInner = Color(red: 0.95, green: 0.95, blue: 0.97)       // #f2f2f7
    static let hubAccent = Color(red: 0.0, green: 0.48, blue: 1.0)        // #007aff
    static let hubGray = Color(red: 0.44, green: 0.44, blue: 0.47)        // #707078
    static let hubBorder = Color(red: 0.85, green: 0.85, blue: 0.87)
}

/// 둘 중 하나를 고르는 큰 segmented control. 선택된 쪽이 흰 배경으로 뜬다.
private struct HubSegmented<T: Hashable>: View {
    let options: [(value: T, label: String)]
    @Binding var selection: T

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { selection = option.value }
                } label: {
                    Text(option.label)
                        .font(.system(size: 19, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .foregroundStyle(selection == option.value ? Color.primary : Color.hubGray)
                        .background(selection == option.value ? Color.white : Color.clear)
                        .shadow(color: selection == option.value ? Color.black.opacity(0.12) : Color.clear, radius: 3, y: 1)
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Color.hubInner)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}

private struct HubCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Color.hubCard)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .shadow(color: Color.black.opacity(0.05), radius: 6, y: 2)
    }
}

private extension View {
    func hubTextField() -> some View {
        self
            .font(.system(size: 18))
            .foregroundStyle(.primary)
            .tint(.hubAccent)
            .padding(14)
            .background(Color.hubInner)
            .clipShape(RoundedRectangle(cornerRadius: 12))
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
    @State private var showSearchResults = false
    @State private var editingKakaoKey = false
    @State private var showAllRecent = false
    @State private var scrollRequest: String?
    @State private var highlightedWaypointID: UUID?
    @FocusState private var searchFocused: Bool

    /// 최하단에 고정 표시하는 경로 요약.
    /// 경유지가 없으면 "목적지: 어디", 있으면 "경유지: 어디 → 목적지: 어디".
    private var routeSummaryText: String? {
        guard let finalStop else { return nil }
        if waypoints.isEmpty {
            return "목적지: \(finalStop.place.name)"
        }
        var parts = waypoints.enumerated().map { index, stop in
            waypoints.count == 1
                ? "경유지: \(stop.place.name)"
                : "경유지 \(index + 1): \(stop.place.name)"
        }
        parts.append("목적지: \(finalStop.place.name)")
        return parts.joined(separator: " → ")
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 14) {
                        homeCompanySection
                        if model.hasActiveRoute {
                            activeRouteSection
                        }
                        searchSection
                            .id("search")
                        if let finalStop {
                            finalSection(finalStop)
                                .id("final")
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                        waypointSection
                        sendSection
                            .id("send")
                        recentSection
                        settingsSection
                    }
                    .padding(18)
                    .animation(.easeInOut(duration: 0.25), value: waypoints.count)
                    .animation(.easeInOut(duration: 0.25), value: finalStop?.id)
                }
                .onChange(of: scrollRequest) { target in
                    guard let target else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        withAnimation(.easeInOut(duration: 0.3)) {
                            proxy.scrollTo(target, anchor: .center)
                        }
                        scrollRequest = nil
                    }
                }
            }
            .background(Color.hubBackground)
            .safeAreaInset(edge: .bottom) {
                if let routeSummaryText {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.turn.up.right.diamond.fill")
                            .foregroundStyle(Color.hubAccent)
                        Text(routeSummaryText)
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.hubCard)
                    .overlay(alignment: .top) {
                        Rectangle().fill(Color.hubBorder).frame(height: 1)
                    }
                    .shadow(color: Color.black.opacity(0.08), radius: 6, y: -2)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.25), value: routeSummaryText)
            .navigationTitle("목적지 전송")
            .sheet(item: $csvFile) { file in ShareSheet(items: [file.url]) }
            .onAppear { model.startLocationForDestination() }
        }
        .environment(\.colorScheme, .light)
    }

    // MARK: - 집/회사

    private var homeCompanySection: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                homeCompanyButton(title: "집", kind: .home, enabled: model.homePlace != nil)
                homeCompanyButton(title: "회사", kind: .company, enabled: model.companyPlace != nil)
            }
            if model.homePlace == nil || model.companyPlace == nil {
                Text("집은 아래 설정에서 주소 입력")
                    .font(.footnote).foregroundStyle(Color.hubGray)
            }
        }
    }

    private func homeCompanyButton(title: String, kind: StopKind, enabled: Bool) -> some View {
        Button { selectHomeCompany(kind: kind) } label: {
            Text(title)
                .font(.system(size: 22, weight: .bold))
                .frame(maxWidth: .infinity, minHeight: 60)
                .foregroundStyle(enabled ? Color.primary : Color.hubGray)
                .background(Color.hubCard)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .shadow(color: Color.black.opacity(0.05), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    // MARK: - 검색

    private var searchSection: some View {
        HubCard {
            if addingWaypoint {
                HStack(spacing: 8) {
                    Image(systemName: "plus.circle.fill")
                    Text("경유지 추가 중 — 검색해서 경유지를 선택하세요")
                        .font(.system(size: 16, weight: .bold))
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.white)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.hubAccent)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            HStack(spacing: 8) {
                TextField(addingWaypoint ? "경유지 검색" : "예: 행신역, 화성휴게소", text: $keyword)
                    .focused($searchFocused)
                    .autocorrectionDisabled()
                    .font(.system(size: 18))
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                    .tint(.hubAccent)
                    .padding(15)
                    .background(Color.hubInner)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                Button(searching ? "검색 중" : "검색") {
                    searching = true
                    showSearchResults = true
                    Task {
                        results = await model.searchPlaces(keyword: keyword)
                        searching = false
                        showSearchResults = !results.isEmpty
                    }
                }
                .font(.system(size: 18, weight: .bold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.white)
                .padding(.horizontal, 20)
                .frame(minHeight: 54)
                .background(Color.hubAccent)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .buttonStyle(.plain)
                .disabled(keyword.isEmpty || model.kakaoKey.isEmpty || searching)
                .opacity(keyword.isEmpty || model.kakaoKey.isEmpty || searching ? 0.5 : 1)
            }
            if model.kakaoKey.isEmpty {
                Text("아래 설정에 카카오 키를 먼저 입력하세요")
                    .font(.footnote).foregroundStyle(Color.hubGray)
            }
            if !results.isEmpty {
                HStack {
                    Spacer()
                    Button(showSearchResults ? "접기" : "펼치기") {
                        withAnimation { showSearchResults.toggle() }
                    }
                    .font(.footnote)
                    .foregroundStyle(Color.hubGray)
                }
            }
            if showSearchResults && !results.isEmpty {
                // 한 번에 10개 정도만 보이는 높이로 고정하고, 나머지는 이 안에서 스크롤한다.
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(results) { place in
                            Button { select(place) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(place.name).foregroundStyle(.primary)
                                        Spacer()
                                        if let distance = model.distanceText(to: place) {
                                            Text(distance).font(.footnote).foregroundStyle(Color.hubGray)
                                        }
                                    }
                                    Text(place.address).font(.footnote).foregroundStyle(Color.hubGray)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .frame(height: min(CGFloat(results.count) * 58, 580))
                .background(Color.hubInner)
                .clipShape(RoundedRectangle(cornerRadius: 16))
            }
            if waypoints.count < 5 {
                Button {
                    toggleAddingWaypoint()
                } label: {
                    Label(addingWaypoint ? "경유지 추가 취소" : "경유지 추가 (최대 5개)",
                          systemImage: addingWaypoint ? "xmark.circle.fill" : "plus.circle.fill")
                        .font(.system(size: 17, weight: .bold))
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .foregroundStyle(addingWaypoint ? Color.white : Color.hubAccent)
                        .background(addingWaypoint ? Color.hubAccent : Color.hubInner)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14)
                                .stroke(Color.hubAccent, lineWidth: addingWaypoint ? 0 : 1)
                        )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 경유지 / 최종 목적지

    @ViewBuilder
    private var waypointSection: some View {
        ForEach(Array(waypoints.enumerated()), id: \.element.id) { index, stop in
            HubCard {
                HStack {
                    Text("경유지 \(index + 1)")
                        .font(.footnote.bold()).foregroundStyle(Color.hubGray)
                    Spacer()
                    if index > 0 {
                        Button("위로") { waypoints.swapAt(index, index - 1) }
                            .font(.footnote).foregroundStyle(Color.hubGray)
                    }
                    Button("삭제") { waypoints.removeAll { $0.id == stop.id } }
                        .font(.footnote).foregroundStyle(.red)
                }
                Text(stop.place.name)
                    .font(.system(size: 22, weight: .bold)).foregroundStyle(.primary)
                Text(stop.place.address)
                    .font(.subheadline).foregroundStyle(Color.hubGray)
                if purpose == .business {
                    clientPicker(for: stopBinding(id: stop.id))
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(Color.hubAccent,
                            lineWidth: highlightedWaypointID == stop.id ? 2.5 : 0)
            )
            .id("waypoint-\(stop.id.uuidString)")
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private func finalSection(_ stop: StopDraft) -> some View {
        HubCard {
            Text("목적지")
                .font(.footnote.bold()).foregroundStyle(Color.hubGray)
            Text(stop.place.name)
                .font(.system(size: 22, weight: .bold)).foregroundStyle(.primary)
            Text(stop.place.address)
                .font(.subheadline).foregroundStyle(Color.hubGray)
            HubSegmented(options: [(TripPurpose.business, "업무용"), (TripPurpose.personal, "개인용")],
                           selection: $purpose)
            if purpose == .business && stop.kind == .place {
                clientPicker(for: finalBinding)
            }
        }
    }

    private func clientPicker(for binding: Binding<StopDraft>) -> some View {
        VStack(spacing: 12) {
            HubSegmented(options: [(true, "거래처"), (false, "단순 경유")],
                           selection: binding.isClient)
            if binding.wrappedValue.isClient {
                TextField("거래처명", text: binding.clientName)
                    .autocorrectionDisabled()
                    .hubTextField()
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

    // MARK: - 전송

    private var sendSection: some View {
        VStack(spacing: 12) {
            if !waypoints.isEmpty {
                HubSegmented(options: [(true, "1km 전 자동 전환"), (false, "자동 전환 없이 경유")],
                               selection: $autoSwitch)
            }
            Button {
                guard let finalStop else { return }
                model.sendRoute(waypoints: waypoints, final: finalStop,
                                purpose: purpose, autoSwitch: autoSwitch)
            } label: {
                Text(waypoints.isEmpty ? "목적지 전송" : "경유지부터 전송")
                    .font(.system(size: 24, weight: .heavy))
                    .frame(maxWidth: .infinity, minHeight: 64)
                    .foregroundStyle(.white)
                    .background(Color.hubAccent)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(.plain)
            .disabled(finalStop == nil || model.isSendingDestination)
            .opacity(finalStop == nil || model.isSendingDestination ? 0.5 : 1)
            if !model.destinationStatus.isEmpty {
                Text(model.destinationStatus)
                    .font(.footnote).foregroundStyle(Color.hubGray)
            }
            if let finalStop {
                DisclosureGroup("자동 시작·이름 유지 진단") {
                VStack(spacing: 8) {
                    Text("한 번씩만 눌러 추가 터치 없이 바로 설정되고, 집/회사 이름이 근처 건물명으로 바뀌지 않는지 확인하세요. 둘 다 되는 형식이 있으면 그 아래 버튼으로 기본값으로 저장하세요.")
                        .font(.footnote).foregroundStyle(Color.hubGray)
                    Text("현재 기본 형식: \(model.preferredDestinationVariant.label)")
                        .font(.footnote.weight(.bold)).foregroundStyle(Color.hubGray)
                    ForEach(Array(TeslaBLEService.DestinationVariant.diagnosticVariants.enumerated()), id: \.offset) { index, variant in
                        diagnosticButton("진단 \(index + 1): \(variant.label)", place: finalStop.place,
                                         variant: variant)
                        Button("진단 \(index + 1)이 자동 시작+이름 유지됐어요 — 기본값으로 저장") {
                            model.setPreferredDestinationVariant(variant)
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.hubAccent)
                        .disabled(model.preferredDestinationVariant == variant)
                    }
                }
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.hubGray)
            }
        }
    }

    private func diagnosticButton(_ title: String, place: DestinationPlace,
                                  variant: TeslaBLEService.DestinationVariant) -> some View {
        Button(title) { model.sendDestination(place, variant: variant) }
            .font(.system(size: 16, weight: .semibold))
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(Color.hubInner)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .buttonStyle(.plain)
            .disabled(model.isSendingDestination)
    }

    private var activeRouteSection: some View {
        HubCard {
            Text("진행 중 경로").font(.headline).foregroundStyle(.primary)
            Text(model.activeRouteText)
                .font(.footnote).foregroundStyle(Color.hubGray)
            Button("다음 목적지 전송") { model.sendNextStop() }
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(Color.hubAccent)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .buttonStyle(.plain)
                .disabled(model.isSendingDestination)
            Button("경로 취소") { model.cancelRoute() }
                .foregroundStyle(.red)
        }
    }

    // MARK: - 최근 전송

    private var recentSection: some View {
        HubCard {
            Text("최근 전송").font(.headline).foregroundStyle(.primary)
            if model.sendRecords.isEmpty {
                Text("아직 전송 기록이 없습니다").foregroundStyle(Color.hubGray)
            }
            ForEach(Array((showAllRecent ? model.sendRecordsDescending
                                           : Array(model.sendRecordsDescending.prefix(5))).enumerated()),
                    id: \.element.id) { index, record in
                HStack(alignment: .top, spacing: 8) {
                    Button { reuse(record) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(record.placeName).foregroundStyle(.primary)
                                Spacer()
                                Text(record.sentAt, format: .dateTime.month().day().hour().minute())
                                    .font(.footnote).foregroundStyle(Color.hubGray)
                            }
                            Text(recentDetail(record))
                                .font(.footnote).foregroundStyle(Color.hubGray)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Button {
                        model.deleteSendRecords(at: IndexSet(integer: index))
                    } label: {
                        Image(systemName: "trash").foregroundStyle(Color.hubGray)
                    }
                    .buttonStyle(.plain)
                }
                Divider()
            }
            if model.sendRecords.count > 5 {
                Button {
                    withAnimation { showAllRecent.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text(showAllRecent ? "접기" : "더 보기 (\(model.sendRecords.count - 5)개 더)")
                        Image(systemName: showAllRecent ? "chevron.up" : "chevron.down")
                            .font(.footnote)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.hubAccent)
            }
            Button("전송 기록 CSV 내보내기") {
                csvFile = model.makeSendRecordCSVFile().map(IdentifiableURL.init)
            }
            .foregroundStyle(Color.hubAccent)
            .disabled(model.sendRecords.isEmpty)
            .opacity(model.sendRecords.isEmpty ? 0.5 : 1)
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
        HubCard {
            DisclosureGroup(model.kakaoKey.isEmpty ? "카카오 키 · 집/회사" : "집/회사 설정",
                            isExpanded: $showSettings) {
                VStack(alignment: .leading, spacing: 14) {
                    if model.kakaoKey.isEmpty || editingKakaoKey {
                        SecureField("Kakao REST API 키", text: $model.kakaoKey)
                            .autocorrectionDisabled()
                            .hubTextField()
                        Text("공간 설정에 넣은 카카오 키와 같은 키를 넣으면 됩니다. 키는 이 폰에만 저장돼요.")
                            .font(.footnote).foregroundStyle(Color.hubGray)
                        if editingKakaoKey && !model.kakaoKey.isEmpty {
                            Button("입력 완료") { editingKakaoKey = false }
                                .foregroundStyle(Color.hubAccent)
                        }
                    } else {
                        HStack {
                            Text("카카오 키 입력됨").foregroundStyle(Color.hubGray)
                            Spacer()
                            Button("키 변경") { editingKakaoKey = true }
                                .font(.footnote).foregroundStyle(Color.hubAccent)
                        }
                    }
                    SecureField("카카오 네이티브 앱 키 (단속 안내용)", text: $model.kakaoNativeKey)
                        .autocorrectionDisabled()
                        .hubTextField()
                    Text("카카오디벨로퍼스 같은 앱의 네이티브 앱 키를 넣고, iOS 번들 ID에 com.lispain.teslablelogger를 등록해야 단속카메라·구간단속 안내가 켜져요.")
                        .font(.footnote).foregroundStyle(Color.hubGray)
                    PlaceFieldsView(title: "집", name: $model.homeName, address: $model.homeAddress,
                                    latitude: $model.homeLatitudeText, longitude: $model.homeLongitudeText)
                    PlaceFieldsView(title: "회사", name: $model.companyName, address: $model.companyAddress,
                                    latitude: $model.companyLatitudeText, longitude: $model.companyLongitudeText)
                }
                .padding(.top, 10)
            }
            .foregroundStyle(.primary)
            .tint(Color.hubGray)
        }
    }

    // MARK: - 선택 동작

    /// 경유지 추가 버튼 반응: 안내 배너를 띄우고, 검색란을 비우고 포커스를 주며
    /// 검색 카드로 스크롤한다. 다시 누르면 취소된다.
    private func toggleAddingWaypoint() {
        withAnimation(.easeInOut(duration: 0.25)) {
            addingWaypoint.toggle()
            if addingWaypoint {
                keyword = ""
                results = []
                showSearchResults = false
            }
        }
        if addingWaypoint {
            scrollRequest = "search"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                searchFocused = true
            }
        } else {
            searchFocused = false
        }
    }

    private func select(_ place: DestinationPlace) {
        let stop = StopDraft(place: place, kind: .place, isClient: true, clientName: place.name)
        // 선택하면 검색 결과 목록은 접는다. 다시 보려면 "펼치기"를 누르면 된다.
        if addingWaypoint {
            guard waypoints.count < 5 else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                waypoints.append(stop)
                addingWaypoint = false
                showSearchResults = false
                highlightedWaypointID = stop.id
            }
            searchFocused = false
            // 목적지 박스 바로 아래에 뜬 경유지 박스로 스크롤해 보여준다.
            scrollRequest = "waypoint-\(stop.id.uuidString)"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                if highlightedWaypointID == stop.id {
                    withAnimation { highlightedWaypointID = nil }
                }
            }
        } else {
            withAnimation(.easeInOut(duration: 0.25)) {
                finalStop = stop
                showSearchResults = false
            }
            searchFocused = false
        }
    }

    private func selectHomeCompany(kind: StopKind) {
        let place = kind == .home ? model.homePlace : model.companyPlace
        guard let place else { return }
        withAnimation(.easeInOut(duration: 0.25)) {
            finalStop = StopDraft(place: place, kind: kind, isClient: false, clientName: "")
            showSearchResults = false
        }
        scrollRequest = "final"
    }

    private func reuse(_ record: SendRecord) {
        withAnimation(.easeInOut(duration: 0.25)) {
            finalStop = StopDraft(place: record.place, kind: record.kind,
                                  isClient: record.isClient,
                                  clientName: record.clientName.isEmpty ? record.placeName : record.clientName)
            purpose = record.purpose
            showSearchResults = false
        }
        scrollRequest = "final"
    }
}

/// 집/회사 설정 입력란. 주소만 넣고 버튼을 누르면 카카오 주소 검색으로 좌표를 채운다.
private struct PlaceFieldsView: View {
    @EnvironmentObject var model: AppModel
    let title: String
    @Binding var name: String
    @Binding var address: String
    @Binding var latitude: String
    @Binding var longitude: String
    @State private var converting = false
    @State private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline).foregroundStyle(.primary)
            TextField("\(title) 이름", text: $name).autocorrectionDisabled().hubTextField()
            TextField("\(title) 주소", text: $address).autocorrectionDisabled().hubTextField()
            HStack(spacing: 8) {
                TextField("위도", text: $latitude).keyboardType(.decimalPad).hubTextField()
                TextField("경도", text: $longitude).keyboardType(.decimalPad).hubTextField()
            }
            Button(converting ? "좌표 찾는 중" : "주소로 좌표 찾기") {
                converting = true
                message = ""
                Task {
                    if let place = await model.geocodeAddress(address) {
                        latitude = String(format: "%.6f", place.latitude)
                        longitude = String(format: "%.6f", place.longitude)
                        if !place.address.isEmpty { address = place.address }
                        message = "좌표를 채웠어요"
                    } else {
                        message = model.destinationStatus
                    }
                    converting = false
                }
            }
            .foregroundStyle(Color.hubAccent)
            .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty || model.kakaoKey.isEmpty || converting)
            .opacity(address.trimmingCharacters(in: .whitespaces).isEmpty || model.kakaoKey.isEmpty || converting ? 0.5 : 1)
            if model.kakaoKey.isEmpty {
                Text("카카오 키를 넣으면 주소만으로 좌표를 찾을 수 있어요")
                    .font(.footnote).foregroundStyle(Color.hubGray)
            } else if !message.isEmpty {
                Text(message).font(.footnote).foregroundStyle(Color.hubGray)
            }
        }
    }
}
