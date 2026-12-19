import Foundation
import SwiftUI
import CoreLocation

/// 목적지 검색 결과 한 건. 카카오 장소 검색에서 온 결과를 담는다.
struct DestinationPlace: Identifiable, Equatable, Codable {
    var name: String
    var roadAddress: String
    var lotAddress: String
    var latitude: Double
    var longitude: Double

    var id: String { "\(name)|\(latitude)|\(longitude)" }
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

    private struct CoordAddressResponse: Decodable {
        struct Document: Decodable {
            struct Address: Decodable { var address_name: String }
            var road_address: Address?
            var address: Address?
        }
        var documents: [Document]
    }

    /// 좌표를 주소로 바꾼다. 좌표만 남은 구간의 추정 표시에 쓴다.
    static func reverseAddress(latitude: Double, longitude: Double, apiKey: String) async throws -> String {
        var components = URLComponents(string: "https://dapi.kakao.com/v2/local/geo/coord2address.json")!
        components.queryItems = [
            URLQueryItem(name: "x", value: String(longitude)),
            URLQueryItem(name: "y", value: String(latitude)),
        ]
        var request = URLRequest(url: components.url!)
        request.setValue("KakaoAK \(apiKey)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "KakaoCoordAddress", code: code,
                          userInfo: [NSLocalizedDescriptionKey: "카카오 주소 변환 실패 (HTTP \(code))"])
        }
        let decoded = try JSONDecoder().decode(CoordAddressResponse.self, from: data)
        guard let doc = decoded.documents.first,
              let name = doc.road_address?.address_name ?? doc.address?.address_name else {
            throw NSError(domain: "KakaoCoordAddress", code: 0,
                          userInfo: [NSLocalizedDescriptionKey: "주소를 찾지 못했어요"])
        }
        return name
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
/// - VehicleAction.navigationWaypointsRequest = field 90
///   { 1: waypoints(string) }
/// 실차 검증된 목적지 전송 형식은 field 90의 `location:위도|경도|encodeURIComponent(이름)` 하나다.
enum NavigationActionEncoder {
    /// NavigationWaypointsRequest(field 90).
    /// proto는 `string waypoints = 1` 한 칸이고, 항목은 쉼표로 이어 붙인 한 문자열이다.
    /// (`"location:위도|경도|이름"` — 마지막 항목이 최종 목적지, 앞은 경유지)
    /// 예전처럼 항목마다 field 1을 따로 실으면 같은 필드가 여러 번 나가 마지막 항목만 남는다.
    static func waypoints(_ entries: [String]) -> Data {
        let values = entries
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var inner = Data()
        if !values.isEmpty { inner.append(stringField(1, values.joined(separator: ","))) }
        return action(vehicleActionField: 90, inner: inner)
    }

    /// Tesdrive 4.3.3과 같은 field 90 `location:` 형식(2026-12-18 조사 결과).
    /// `location:<위도>|<경도>|<퍼센트 인코딩한 이름>` — 이름이 없으면 좌표만 쓴다.
    /// trip_plan_options(field 2)·order 필드는 싣지 않는다.
    static func waypointsLocation(name: String, latitude: Double, longitude: Double) -> Data {
        waypoints([locationString(name: name, latitude: latitude, longitude: longitude)])
    }

    /// `location:위도|경도|이름` 문자열. 이름은 JS `encodeURIComponent`와 같은 규칙으로 인코딩한다.
    /// (`CharacterSet.alphanumerics`는 한글을 남기므로 쓰지 않는다)
    static func locationString(name: String, latitude: Double, longitude: Double) -> String {
        var value = "location:\(latitude)|\(longitude)"
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty,
           let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: uriComponentAllowed) {
            value += "|\(encoded)"
        }
        return value
    }

    /// JS `encodeURIComponent`가 인코딩하지 않는 문자들. 한글·공백·`|`·`,`는 모두 인코딩된다.
    static let uriComponentAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")

    private static func action(vehicleActionField: UInt64, inner: Data) -> Data {
        var action = Data()
        action.append(lengthDelimitedField(2, lengthDelimitedField(vehicleActionField, inner)))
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

    private static func lengthDelimitedField(_ field: UInt64, _ payload: Data) -> Data {
        tag(field, 2) + varint(UInt64(payload.count)) + payload
    }

    private static func stringField(_ field: UInt64, _ value: String) -> Data {
        lengthDelimitedField(field, Data(value.utf8))
    }
}

// MARK: - 목적지 탭 (시안 1: 검색 · 집/회사 · 업무/거래처 · 검색 결과)

struct DestinationView: View {
    @EnvironmentObject var model: AppModel
    @State private var keyword = ""
    @State private var results: [DestinationPlace] = []
    @State private var searching = false
    @State private var finalStop: StopDraft?
    @State private var waypoints: [StopDraft] = []
    @State private var purpose: TripPurpose = .business
    @State private var autoSwitch = true
    /// 경유지 자동 전환 거리(km). 설정에 저장해 다음 경로에도 이어진다(2~10km).
    @AppStorage(DriveSettingsKey.waypointAutoSwitchKm) private var autoSwitchKm = 2.0
    @State private var addingWaypoint = false
    @State private var showSearchResults = false
    @State private var scrollRequest: String?
    @State private var highlightedWaypointID: UUID?
    /// 현재 최종 목적지를 한 번만 자동으로 채웠는지. 해제하면 다시 채우지 않는다.
    @State private var didPrefillFinalStop = false
    @FocusState private var searchFocused: Bool

    /// 최하단에 고정 표시하는 경로 요약.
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

    private var hasSearchKey: Bool {
        !model.kakaoKey.isEmpty
    }

    private var searchEnabled: Bool {
        !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && hasSearchKey && !searching
    }

    private var homeSubtitle: String {
        model.homePlace == nil ? "주소 설정 필요" : "저장된 주소"
    }

    private var companySubtitle: String {
        var address = model.companyAddress.trimmingCharacters(in: .whitespaces)
        guard !address.isEmpty else { return "주소 설정 필요" }
        if address.hasPrefix("서울시 ") {
            address.removeFirst("서울시 ".count)
        }
        return address
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 16) {
                        DriveScreenHeader(title: "목적지", subtitle: "검색해서 차량으로 바로 전송해요")
                        if model.hasActiveRoute {
                            activeRouteCard
                        }
                        searchCard
                            .id("search")
                        homeCompanyRow
                        selectedStopBlock
                        waypointCards
                        searchResultsSection
                        sendSection
                        recentSection
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 30)
                    .animation(.easeInOut(duration: 0.22), value: waypoints.count)
                    .animation(.easeInOut(duration: 0.22), value: finalStop?.id)
                }
                .scrollDismissesKeyboard(.interactively)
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
            .background(DriveTheme.background.ignoresSafeArea())
            .safeAreaInset(edge: .bottom) { routeSummaryBar }
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                model.startLocationForDestination()
                // 목적지 하나로 주행 중이면 지금 가는 곳을 최종 목적지로 채워 둔다.
                // 경유지만 검색해 추가하고 "경유지부터 전송"을 누르면,
                // 경유지 2km 전에 최종 목적지로 자동 전환된다.
                if !didPrefillFinalStop, finalStop == nil,
                   let current = model.currentFinalStopForWaypoint() {
                    finalStop = current.stop
                    purpose = current.purpose
                    didPrefillFinalStop = true
                }
            }
        }
        .environment(\.colorScheme, .dark)
    }

    // MARK: - 진행 중 경로

    private var activeRouteCard: some View {
        DriveCard(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.turn.up.right.diamond.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(DriveTheme.blue)
                Text("진행 중 경로")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(DriveTheme.textPrimary)
            }
            Text(model.activeRouteText)
                .font(.system(size: 12))
                .foregroundStyle(DriveTheme.textSecondary)
            DrivePrimaryButton(title: "다음 목적지 전송",
                               tint: DriveTheme.blue,
                               enabled: !model.isSendingDestination) {
                model.sendNextStop()
            }
            DriveTextButton(title: "경로 취소", tint: DriveTheme.red) {
                model.cancelRoute()
            }
        }
    }

    // MARK: - 검색

    private var searchCard: some View {
        DriveCard(spacing: 10) {
            if addingWaypoint {
                HStack(spacing: 8) {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 13, weight: .bold))
                    Text("경유지 추가 중 — 검색해서 경유지를 선택하세요")
                        .font(.system(size: 13, weight: .bold))
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Color.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DriveTheme.blue)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(DriveTheme.textTertiary)
                    TextField(addingWaypoint ? "경유지 검색" : "장소·주소 검색", text: $keyword)
                        .focused($searchFocused)
                        .autocorrectionDisabled()
                        .font(.system(size: 15))
                        .foregroundStyle(DriveTheme.textPrimary)
                        .tint(DriveTheme.blue)
                        .submitLabel(.search)
                        .onSubmit { runSearch() }
                    if !keyword.isEmpty {
                        Button {
                            keyword = ""
                            results = []
                            showSearchResults = false
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(DriveTheme.textTertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 48)
                .background(DriveTheme.field)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                Button {
                    runSearch()
                } label: {
                    Text(searching ? "검색 중" : "검색")
                        .font(.system(size: 14, weight: .bold))
                        .lineLimit(1)
                        .foregroundStyle(searchEnabled ? Color.white : DriveTheme.textTertiary)
                        .padding(.horizontal, 14)
                        .frame(height: 48)
                        .background(searchEnabled ? DriveTheme.blue : DriveTheme.cardRaised)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!searchEnabled)
            }
            if !hasSearchKey {
                Text("설정에서 카카오 REST 키를 먼저 넣어 주세요")
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textTertiary)
            }
            if waypoints.count < 5 {
                Button {
                    toggleAddingWaypoint()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: addingWaypoint ? "xmark.circle.fill" : "plus.circle.fill")
                            .font(.system(size: 13, weight: .bold))
                        Text(addingWaypoint ? "경유지 추가 취소" : "경유지 추가 (최대 5개)")
                            .font(.system(size: 13, weight: .bold))
                    }
                    .foregroundStyle(addingWaypoint ? Color.white : DriveTheme.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: 42)
                    .background(addingWaypoint ? DriveTheme.cardRaised : Color.clear)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(addingWaypoint ? Color.clear : DriveTheme.stroke, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func runSearch() {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, hasSearchKey, !searching else { return }
        searchFocused = false
        searching = true
        Task {
            let found = await model.searchPlaces(keyword: trimmed)
            results = found
            searching = false
            showSearchResults = !found.isEmpty
            if !found.isEmpty {
                scrollRequest = "results"
            }
        }
    }

    // MARK: - 집/회사

    private var homeCompanyRow: some View {
        HStack(spacing: 10) {
            homeCompanyCard(title: "집", subtitle: homeSubtitle, systemImage: "house.fill",
                            tint: DriveTheme.green, kind: .home, enabled: model.homePlace != nil)
            homeCompanyCard(title: "회사", subtitle: companySubtitle, systemImage: "building.2.fill",
                            tint: DriveTheme.blue, kind: .company, enabled: model.companyPlace != nil)
        }
    }

    private func homeCompanyCard(title: String, subtitle: String, systemImage: String,
                                 tint: Color, kind: StopKind, enabled: Bool) -> some View {
        Button {
            selectHomeCompany(kind: kind)
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(tint.opacity(0.16))
                    Image(systemName: systemImage)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(tint)
                }
                .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(DriveTheme.textPrimary)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(DriveTheme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DriveTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
    }

    // MARK: - 선택한 목적지 · 업무/거래처

    @ViewBuilder
    private var selectedStopBlock: some View {
        if let stop = finalStop {
            VStack(spacing: 8) {
                DriveSegmented(options: [(TripPurpose.business, "업무용"),
                                         (TripPurpose.personal, "개인용")],
                               tint: DriveTheme.blue,
                               selection: $purpose)
                if purpose == .business && stop.kind == .place {
                    clientPicker(for: finalBinding)
                }
            }
            destinationSummary(stop)
        }
    }

    @ViewBuilder
    private func clientPicker(for binding: Binding<StopDraft>) -> some View {
        VStack(spacing: 8) {
            DriveSegmented(options: [(true, "거래처"), (false, "단순 경유")],
                           tint: DriveTheme.green,
                           selection: binding.isClient)
            if binding.wrappedValue.isClient {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 4) {
                        Text("거래처")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(DriveTheme.textPrimary)
                        Text("(차계부에 기록)")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(DriveTheme.blue)
                    }
                    TextField("예: 대륙정공", text: binding.clientName)
                        .autocorrectionDisabled()
                        .driveField()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func destinationSummary(_ stop: StopDraft) -> some View {
        DriveCard(spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: kindIcon(stop.kind))
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(DriveTheme.blue)
                Text(kindTitle(stop.kind))
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(DriveTheme.textSecondary)
                Spacer(minLength: 8)
                Button("해제") {
                    didPrefillFinalStop = true
                    withAnimation(.easeInOut(duration: 0.2)) { finalStop = nil }
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(DriveTheme.textTertiary)
                .buttonStyle(.plain)
            }
            Text(stop.place.name)
                .font(.system(size: 20, weight: .heavy))
                .foregroundStyle(DriveTheme.textPrimary)
                .lineLimit(2)
            Text(stop.place.address)
                .font(.system(size: 13))
                .foregroundStyle(DriveTheme.textSecondary)
                .lineLimit(2)
        }
    }

    private func kindIcon(_ kind: StopKind) -> String {
        switch kind {
        case .home: return "house.fill"
        case .company: return "building.2.fill"
        case .place: return "mappin"
        }
    }

    private func kindTitle(_ kind: StopKind) -> String {
        switch kind {
        case .home: return "집"
        case .company: return "회사"
        case .place: return "목적지"
        }
    }

    // MARK: - 경유지

    @ViewBuilder
    private var waypointCards: some View {
        ForEach(Array(waypoints.enumerated()), id: \.element.id) { index, stop in
            DriveCard(spacing: 8) {
                HStack(spacing: 8) {
                    Text("경유지 \(index + 1)")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(DriveTheme.green)
                    Spacer(minLength: 8)
                    if index > 0 {
                        Button("위로") { waypoints.swapAt(index, index - 1) }
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(DriveTheme.textSecondary)
                            .buttonStyle(.plain)
                    }
                    Button("삭제") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            waypoints.removeAll { $0.id == stop.id }
                        }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DriveTheme.red)
                    .buttonStyle(.plain)
                }
                Text(stop.place.name)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(DriveTheme.textPrimary)
                    .lineLimit(2)
                Text(stop.place.address)
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textSecondary)
                    .lineLimit(2)
                if purpose == .business {
                    clientPicker(for: stopBinding(id: stop.id))
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.radius, style: .continuous)
                    .stroke(DriveTheme.blue, lineWidth: highlightedWaypointID == stop.id ? 2 : 0)
            )
            .id("waypoint-\(stop.id.uuidString)")
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    // MARK: - 검색 결과

    /// 검색 결과 한 행 높이 56 + 구분선 1. 최대 5행까지만 보인다.
    private var searchResultsListHeight: CGFloat {
        let visible = min(results.count, 5)
        return CGFloat(visible * 56 + max(visible - 1, 0))
    }

    @ViewBuilder
    private var searchResultsSection: some View {
        if showSearchResults && !results.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("검색 결과 \(results.count)")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(DriveTheme.textSecondary)
                    Spacer(minLength: 8)
                    Button("접기") {
                        withAnimation(.easeInOut(duration: 0.2)) { showSearchResults = false }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DriveTheme.textSecondary)
                    .buttonStyle(.plain)
                }
                // 결과는 5개만 보이고 나머지는 목록 안에서 스크롤한다.
                // 새 검색이면 목록을 새로 만들어 스크롤이 맨 위에서 시작한다.
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 0) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { index, place in
                            Button {
                                select(place)
                            } label: {
                                searchResultRow(place)
                            }
                            .buttonStyle(.plain)
                            if index < results.count - 1 {
                                Rectangle()
                                    .fill(DriveTheme.stroke)
                                    .frame(height: 1)
                                    .padding(.leading, 60)
                            }
                        }
                    }
                }
                .id(results.map(\.id).joined(separator: "\n"))
                .frame(height: searchResultsListHeight)
                .background(DriveTheme.card)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .id("results")
        }
    }

    private func searchResultRow(_ place: DestinationPlace) -> some View {
        let selected = finalStop?.place.id == place.id
        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? DriveTheme.blue : DriveTheme.cardRaised)
                Image(systemName: "mappin")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(selected ? Color.white : DriveTheme.blue)
            }
            .frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(place.name)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                Text(place.address)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.white.opacity(0.6))
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if let distance = model.distanceText(to: place) {
                Text(distance)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.85))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 56, maxHeight: 56, alignment: .leading)
        .background(selected ? DriveTheme.blue.opacity(0.22) : Color.clear)
        .contentShape(Rectangle())
    }

    // MARK: - 전송

    private var sendSection: some View {
        VStack(spacing: 10) {
            if !waypoints.isEmpty {
                DriveCard(spacing: 12) {
                    DriveToggleRow(title: "경유지 자동 전환",
                                   subtitle: autoSwitch
                                       ? "경유지에 가까워지면 다음 목적지를 자동으로 전송해요"
                                       : "끄면 경유지 도착 후 다음 목적지 전송 버튼으로 직접 넘깁니다",
                                   isOn: $autoSwitch)
                    if autoSwitch {
                        DriveHairline()
                        autoSwitchDistanceSlider
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: autoSwitch)
            }
            DrivePrimaryButton(title: waypoints.isEmpty ? "목적지 전송" : "경유지부터 전송",
                               tint: DriveTheme.blue,
                               enabled: finalStop != nil && !model.isSendingDestination) {
                guard let finalStop else { return }
                model.sendRoute(waypoints: waypoints, final: finalStop,
                                purpose: purpose, autoSwitch: autoSwitch,
                                autoSwitchKm: autoSwitchKm)
            }
            if !model.destinationStatus.isEmpty {
                Text(model.destinationStatus)
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// 경유지 자동 전환 거리 슬라이더(2~10km, 1km 간격).
    private var autoSwitchDistanceSlider: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Text("자동 전환 거리")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DriveTheme.textSecondary)
                Spacer(minLength: 8)
                Text("\(Int(clampedAutoSwitchKm)) km 전 자동 전환")
                    .font(.system(size: 14, weight: .heavy))
                    .foregroundStyle(DriveTheme.blue)
            }
            Slider(value: Binding(
                get: { clampedAutoSwitchKm },
                set: { autoSwitchKm = min(max($0.rounded(), 2), 10) }
            ), in: 2...10, step: 1)
            .tint(DriveTheme.blue)
            HStack {
                Text("2 km")
                Spacer(minLength: 0)
                Text("10 km")
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(DriveTheme.textTertiary)
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var clampedAutoSwitchKm: Double {
        min(max(autoSwitchKm.rounded(), 2), 10)
    }

    // MARK: - 최근 전송

    private var recentSection: some View {
        DriveCard(spacing: 10) {
            HStack(spacing: 8) {
                Text("최근 전송")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(DriveTheme.textPrimary)
            }
            if model.recentSendRecords.isEmpty {
                Text("아직 전송 기록이 없습니다")
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textTertiary)
            } else {
                // 5개 높이만 보여주고 나머지는 접기 없이 스크롤한다.
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(model.recentSendRecords) { record in
                            HStack(alignment: .top, spacing: 8) {
                                Button {
                                    reuse(record)
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 8) {
                                            Text(record.placeName)
                                                .font(.system(size: 14, weight: .semibold))
                                                .foregroundStyle(DriveTheme.textPrimary)
                                                .lineLimit(1)
                                            Spacer(minLength: 0)
                                            Text(record.sentAt, format: .dateTime.month().day().hour().minute())
                                                .font(.system(size: 11))
                                                .foregroundStyle(DriveTheme.textTertiary)
                                        }
                                        Text(recentDetail(record))
                                            .font(.system(size: 11))
                                            .foregroundStyle(DriveTheme.textSecondary)
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                Button {
                                    model.deleteSendRecord(id: record.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 12))
                                        .foregroundStyle(DriveTheme.textTertiary)
                                }
                                .buttonStyle(.plain)
                            }
                            .frame(height: 44)
                            DriveHairline()
                        }
                    }
                }
                .frame(height: CGFloat(min(model.recentSendRecords.count, 5)) * 45)
                .scrollIndicators(.visible)
            }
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

    // MARK: - 하단 고정 경로 요약

    @ViewBuilder
    private var routeSummaryBar: some View {
        if let routeSummaryText {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.turn.up.right.diamond.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(DriveTheme.blue)
                Text(routeSummaryText)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(DriveTheme.textPrimary)
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DriveTheme.cardRaised)
            .overlay(alignment: .top) {
                Rectangle().fill(DriveTheme.stroke).frame(height: 1)
            }
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    // MARK: - 선택 동작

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
        if addingWaypoint {
            guard waypoints.count < 5 else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                waypoints.append(stop)
                addingWaypoint = false
                showSearchResults = false
                highlightedWaypointID = stop.id
            }
            searchFocused = false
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
        searchFocused = false
    }

    private func reuse(_ record: SendRecord) {
        withAnimation(.easeInOut(duration: 0.25)) {
            finalStop = StopDraft(place: record.place, kind: record.kind,
                                  isClient: record.isClient,
                                  clientName: record.clientName.isEmpty ? record.placeName : record.clientName)
            purpose = record.purpose
            showSearchResults = false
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
}

/// 집/회사 설정 입력란. 주소만 넣고 버튼을 누르면 카카오 주소 검색으로 좌표를 채운다.
struct PlaceFieldsView: View {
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
            Text(title)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(DriveTheme.textPrimary)
            TextField("\(title) 이름", text: $name)
                .autocorrectionDisabled()
                .driveField()
            TextField("\(title) 주소", text: $address)
                .autocorrectionDisabled()
                .driveField()
            HStack(spacing: 8) {
                TextField("위도", text: $latitude)
                    .keyboardType(.decimalPad)
                    .driveField()
                TextField("경도", text: $longitude)
                    .keyboardType(.decimalPad)
                    .driveField()
            }
            Button {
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
            } label: {
                Text(converting ? "좌표 찾는 중" : "주소로 좌표 찾기")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DriveTheme.blue)
                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty || model.kakaoKey.isEmpty || converting)
            .opacity(address.trimmingCharacters(in: .whitespaces).isEmpty || model.kakaoKey.isEmpty || converting ? 0.5 : 1)
            if model.kakaoKey.isEmpty {
                Text("카카오 키를 넣으면 주소만으로 좌표를 찾을 수 있어요")
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textTertiary)
            } else if !message.isEmpty {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textTertiary)
            }
        }
    }
}
