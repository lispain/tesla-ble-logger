import Foundation
import SwiftUI

// MARK: - 경로상 휴게소와 충전기
//
// 경로(카카오 길찾기 좌표) 주변에서 휴게소를 찾고, 공공데이터포털의
// 한국환경공단_전기자동차 충전소 정보(kind=C0, kindDetail=C001 = 고속도로 휴게소)에서
// 휴게소별 NACS·DC콤보 기수와 사용 가능 기수를 붙인다. 조회는 전국 일괄이 아니라
// 경로상 휴게소가 속한 시도(zcode)만 지역별로 받아, 한 지역 실패가 전체를 막지 않게 한다.
//
// 키(data.go.kr)가 없거나 조회에 실패하면 기수 없이 커넥터 종류 아이콘만 남긴다.
// 표시 순서는 항상 NACS → DC콤보.

// MARK: 충전기 요약

/// 커넥터 하나의 기수. available이 nil이면 상태를 못 받았다는 뜻.
struct ChargerCount: Equatable {
    var available: Int?
    var total: Int

    /// "3/5" (사용가능/전체) 또는 상태를 모르면 "5기"
    var text: String {
        if let available { return "\(available)/\(total)" }
        return "\(total)기"
    }

    var isAvailable: Bool { (available ?? 0) > 0 }
}

/// 휴게소 한 곳 안의 운영사(브랜드) 하나가 가진 충전기 기수.
/// 한 줄에 브랜드명과 NACS·DC콤보 타일을 나란히 그린다. 표시 순서는 NACS → DC콤보 고정.
struct RestAreaBrandChargers: Equatable, Identifiable {
    var brand: String
    var nacs: ChargerCount?
    var combo: ChargerCount?

    var id: String { brand }

    /// 이 브랜드가 가진 충전기 총 기수 (NACS + DC콤보).
    var total: Int { (nacs?.total ?? 0) + (combo?.total ?? 0) }
    var hasNACS: Bool { nacs != nil }
    var hasAnyConnector: Bool { nacs != nil || combo != nil }
}

/// 휴게소 한 곳의 충전기 요약.
struct RestAreaChargers: Equatable {
    var nacs: ChargerCount?
    var combo: ChargerCount?
    /// 운영사별 기수. 브랜드를 못 받았거나 예전 캐시면 비어 있다.
    var brands: [RestAreaBrandChargers] = []
    /// 공공데이터 충전기 목록을 받아 이 휴게소와 매칭까지 끝냈는지.
    var dataAvailable = false
    var updatedAt: Date?

    static let unknown = RestAreaChargers()

    var hasAnyConnector: Bool { nacs != nil || combo != nil }
}

/// 경로 시작부터의 거리(alongM)를 가진 내부 휴게소 값.
struct RestAreaSeed: Identifiable, Equatable {
    var id: String
    var name: String
    var latitude: Double
    var longitude: Double
    var alongM: Double
    var chargers: RestAreaChargers = .unknown
}

/// 화면에 그릴 휴게소. distanceM은 지금 위치에서 남은 거리.
struct RouteRestArea: Identifiable, Equatable {
    var id: String
    var name: String
    var latitude: Double
    var longitude: Double
    var distanceM: Double
    var subtitle: String = ""
    var chargers: RestAreaChargers = .unknown
}

/// 파란 박스를 펼쳤을 때 한 줄로 보여 줄 항목 (분기점 또는 휴게소).
struct RouteTimelineItem: Identifiable {
    enum Kind: Equatable { case junction, restArea }
    var id: String
    var kind: Kind
    var title: String
    var subtitle: String
    var distanceM: Double
    var restArea: RouteRestArea?
}

// MARK: 커넥터 타입 코드 (한국환경공단 안내 기준)
// 01 DC차데모 02 AC완속 03 차데모+AC3상 04 DC콤보 05 차데모+DC콤보
// 06 차데모+AC3상+DC콤보 07 AC3상 08 DC콤보(완속) 09 NACS 10 DC콤보+NACS

private let comboChargerTypes: Set<Int> = [4, 5, 6, 8, 10]
private let nacsChargerTypes: Set<Int> = [9, 10]

/// 휴게소로 보면 안 되는 업종. 휴게소 부속 시설(편의점·카페·주차장·주유소·충전소)과
/// 이름만 "휴게소"인 도심 일반 가게(음식점·찜질방·부동산)를 함께 걸러 낸다.
private let nonRestAreaCategoryTokens: [String] = [
    "음식점", "카페", "술집", "숙박", "편의점", "마트", "부동산",
    "찜질방", "목욕", "공연", "스포츠", "패션", "취미", "주차장",
    "주유", "충전소", "공원", "문화", "의료", "학원", "판매", "약국",
]

/// 이름만 보아도 고속도로 휴게소가 아닌 도심 시설(카카오가 교통,수송 > 휴게소로 분류하는 것들).
private let nonRestAreaNameTokens: [String] = [
    "복지관", "고객쉼터", "라운지", "만남의장소",
]

// MARK: - 내부 값

private struct RestAreaCandidate: Sendable {
    var name: String
    var latitude: Double
    var longitude: Double
    var alongM: Double
}

private struct ChargerUnit: Codable, Sendable {
    var chgerId: String
    var chgerType: Int
    var stat: Int
    /// 정리된 운영사 표시명("워터", "한전", "SK일렉링크" …). 모르면 빈 문자열.
    /// 예전 캐시에는 이 값이 없어 nil로 읽힌다 — 그런 캐시는 버리고 새로 조회한다.
    var brand: String? = nil
}

private struct ChargerStation: Codable, Sendable {
    var statId: String
    var name: String
    var lat: Double
    var lon: Double
    var chargers: [ChargerUnit]
    /// 시도 코드(zcode, 행정구역코드 앞 2자리). 지역별 조회·부분 실패 병합에 쓴다.
    /// 예전 캐시에는 없어 nil로 읽힌다.
    var zcode: String? = nil
}

private struct CachedStations: Codable {
    var savedAt: Date
    var stations: [ChargerStation]
}

/// JSON을 못 받았을 때(기본 XML 응답) item 태그만 뽑아 쓰는 대비책.
private final class ItemXMLParser: NSObject, XMLParserDelegate {
    var rows: [[String: String]] = []
    var totalCount: Int?
    private var current: [String: String] = [:]
    private var text = ""
    private var inItem = false

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if elementName == "item" {
            inItem = true
            current = [:]
        }
        text = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        if elementName == "item" {
            inItem = false
            if !current.isEmpty { rows.append(current) }
            current = [:]
            text = ""
            return
        }
        guard inItem else {
            if elementName == "totalCount" {
                totalCount = Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            text = ""
            return
        }
        current[elementName] = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = ""
    }
}

private struct StationFetchOutcome: Sendable {
    var stations: [ChargerStation]?
    var diagnostic: String
    /// 조회에 성공한 시도 코드. 전국 조회 성공이면 ["*"].
    var succeededZcodes: [String] = []
    /// 조회에 실패한 시도 코드. 이 지역은 옛 캐시를 유지한다.
    var failedZcodes: [String] = []
}

// MARK: - 서비스

@MainActor
final class HighwayRestService {
    /// (휴게소 목록, 안내 한 줄)을 돌려준다.
    var onUpdate: (@MainActor (_ seeds: [RestAreaSeed], _ note: String) -> Void)?
    /// 진단 로그 (키·좌표는 남기지 않는다).
    var onLog: ((String) -> Void)?

    private(set) var seeds: [RestAreaSeed] = []
    private(set) var note = ""

    private var routeKey = ""
    private var generation = 0
    private var cacheLoaded = false
    private var stations: [ChargerStation] = []
    private var stationsFetchedAt: Date = .distantPast
    private var lastStatusAttempt: Date = .distantPast
    private var statusRefreshing = false
    private var rebuilding = false
    /// 공공데이터 키가 들어 있는지. 안내 문구가 실제 상태와 어긋나지 않게 따로 기억한다.
    private var hasDataKey = false
    /// 키는 있는데 충전기 조회가 실패한 상태인지.
    private var stationsFetchFailed = false
    private var lastDataKey = ""
    private var lastKakaoKey = ""
    /// 휴게소 id → 시도 코드(zcode). 경로상 휴게소가 속한 지역만 조회하기 위한 것.
    private var seedZcodes: [String: String] = [:]
    /// 시도 경계 휴게소의 충전소가 옆 시도에 있을 때 함께 조회할 시도 코드.
    private var extraZcodes: Set<String> = []
    /// 지금 stations가 어느 시도까지 조회된 값인지. ["*"]면 전국 조회분이다.
    private var stationsCoveredZcodes: Set<String> = []
    private var statusRetryTask: Task<Void, Never>?
    private var statusRetryCount = 0

    // MARK: 바깥에서 부르는 입구

    func load(routeKey: String, polyline: RoutePolyline, guideRestPoints: [RouteRestPoint],
              kakaoKey: String, dataGoKrKey: String) {
        hasDataKey = !dataGoKrKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        lastDataKey = dataGoKrKey.trimmingCharacters(in: .whitespacesAndNewlines)
        lastKakaoKey = kakaoKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if routeKey == self.routeKey, rebuilding || !seeds.isEmpty {
            refreshStatusesIfNeeded(dataGoKrKey: dataGoKrKey)
            return
        }
        self.routeKey = routeKey
        seedZcodes = [:]
        extraZcodes = []
        generation += 1
        let generation = self.generation
        rebuilding = true
        seeds = []
        note = "휴게소를 찾는 중"
        publish()
        Task {
            await self.rebuild(polyline: polyline, guideRestPoints: guideRestPoints,
                               kakaoKey: kakaoKey, dataGoKrKey: dataGoKrKey, generation: generation)
        }
    }

    /// 펼쳐 볼 때마다 충전 상태를 새로 받아 온다 (1분에 한 번).
    func refreshStatusesIfNeeded(dataGoKrKey: String, force: Bool = false) {
        let key = dataGoKrKey.trimmingCharacters(in: .whitespacesAndNewlines)
        lastDataKey = key
        let keyAppeared = !key.isEmpty && !hasDataKey
        hasDataKey = !key.isEmpty
        if keyAppeared {
            // 키를 새로 넣은 경우 1분 제한에 걸리지 않게 바로 다시 조회한다.
            lastStatusAttempt = .distantPast
            stationsFetchFailed = false
            if !seeds.isEmpty { note = noteText(); publish() }
        }
        guard !key.isEmpty, !statusRefreshing, !seeds.isEmpty else { return }
        guard force || Date().timeIntervalSince(lastStatusAttempt) > 60 else { return }
        lastStatusAttempt = Date()
        statusRefreshing = true
        let generation = self.generation
        Task {
            await self.resolveSeedZcodes()
            guard generation == self.generation else { self.statusRefreshing = false; return }
            let outcome = await Self.fetchStations(serviceKey: key, zcodes: self.neededZcodes())
            self.statusRefreshing = false
            guard generation == self.generation else { return }
            self.onLog?("진단: 충전기 조회(갱신) · \(outcome.diagnostic)")
            self.applyFetchOutcome(outcome)
        }
    }

    func clear() {
        statusRetryTask?.cancel()
        statusRetryCount = 0
        generation += 1
        rebuilding = false
        seedZcodes = [:]
        extraZcodes = []
        routeKey = ""
        seeds = []
        note = ""
        publish()
    }

    // MARK: 경로 주변 휴게소 찾기

    private func rebuild(polyline: RoutePolyline, guideRestPoints: [RouteRestPoint],
                         kakaoKey: String, dataGoKrKey: String, generation: Int) async {
        rebuilding = true
        defer {
            if generation == self.generation { rebuilding = false }
        }
        loadStationCacheIfNeeded()
        await searchRestAreas(polyline: polyline, guideRestPoints: guideRestPoints,
                              kakaoKey: kakaoKey, generation: generation)
        guard generation == self.generation else { return }
        await resolveSeedZcodes()
        guard generation == self.generation else { return }
        await fetchStationsIfNeeded(dataGoKrKey: dataGoKrKey, generation: generation)
        guard generation == self.generation else { return }
        applyChargers()
    }

    private func searchRestAreas(polyline: RoutePolyline, guideRestPoints: [RouteRestPoint],
                                 kakaoKey: String, generation: Int) async {
        var candidates: [RestAreaCandidate] = []

        // 1) 길찾기 안내 문구에 이름으로 들어 있는 휴게소 (키 없이도 얻을 수 있는 것)
        for point in guideRestPoints {
            let projection = polyline.project(lat: point.latitude, lon: point.longitude)
            guard projection.offsetM < 2000 else { continue }
            candidates.append(RestAreaCandidate(name: point.name, latitude: point.latitude,
                                                longitude: point.longitude, alongM: projection.alongM))
        }

        // 2) 경로선을 따라 일정 간격으로 카카오 장소 검색 (한 번에 4개씩)
        if !kakaoKey.isEmpty {
            // 긴 경로도 끝까지 훑도록 간격을 경로 길이에 맞춘다 (최대 48곳).
            let step = max(9000.0, polyline.totalM / 47.0)
            let samples = Self.samplePoints(polyline: polyline, stepM: step, maxCount: 48)
            var start = 0
            while start < samples.count {
                guard generation == self.generation else { return }
                let end = min(start + 4, samples.count)
                let batch = Array(samples[start..<end])
                let found = await withTaskGroup(of: [RestAreaCandidate].self) { group -> [RestAreaCandidate] in
                    for sample in batch {
                        group.addTask {
                            await Self.searchRestAreasOnce(lat: sample.lat, lon: sample.lon,
                                                           radiusM: 8000, apiKey: kakaoKey)
                        }
                    }
                    var collected: [RestAreaCandidate] = []
                    for await items in group { collected.append(contentsOf: items) }
                    return collected
                }
                candidates.append(contentsOf: found)
                start = end
            }
        }

        guard generation == self.generation else { return }

        // 경로선에서 먼 곳(다른 길의 휴게소)은 버리고, 같은 곳을 두 번 찾은 것은 합친다.
        var resolved: [RestAreaCandidate] = []
        for candidate in candidates.sorted(by: { $0.alongM < $1.alongM }) {
            let projection = polyline.project(lat: candidate.latitude, lon: candidate.longitude)
            guard projection.offsetM < 700 else { continue }
            var item = candidate
            item.alongM = projection.alongM
            // 같은 휴게소 본체와 부속 시설(화물차힐링센터 등)은 이름이 달라
            // 기존 이름·150m 규칙을 피한다. 같은 본체명+가까운 위치면 하나로 합치고
            // 방면이 적힌 본체를 남긴다. 반대 방면끼리는 서로 다른 휴게소라 합치지 않는다.
            if let index = resolved.firstIndex(where: { Self.isSameRestArea($0, item) }) {
                if Self.restAreaPriority(item.name) > Self.restAreaPriority(resolved[index].name) {
                    resolved[index] = item
                }
                continue
            }
            resolved.append(item)
        }

        // 같은 휴게소의 반대 방면(예: 서울방향 주행 중 목포방향)이 같이 잡히면
        // 경로 진행 방향 쪽만 남긴다. 안내 문구에 있는 방면이 정답이고,
        // 없으면 진행 방향 오른쪽(우측통행)에 있는 쪽을 남긴다.
        let guideDirections = Dictionary(grouping: guideRestPoints, by: { Self.baseName($0.name) })
            .mapValues { Set($0.map { Self.restDirection($0.name) }.filter { !$0.isEmpty }) }
        resolved = resolved.filter { candidate in
            let direction = Self.restDirection(candidate.name)
            guard !direction.isEmpty else { return true }
            let base = Self.baseName(candidate.name)
            let rivals = resolved.filter {
                Self.baseName($0.name) == base
                    && !Self.restDirection($0.name).isEmpty
                    && Self.restDirection($0.name) != direction
                    && abs($0.alongM - candidate.alongM) < 2000
            }
            guard !rivals.isEmpty else { return true }
            if let guide = guideDirections[base], !guide.isEmpty {
                return guide.contains(direction)
            }
            let mine = Self.signedOffsetM(polyline: polyline, lat: candidate.latitude, lon: candidate.longitude)
            // 오른쪽이면 음수. 내가 오른쪽이고 상대가 왼쪽이면 나만 남는다.
            return rivals.allSatisfy { rival in
                let theirs = Self.signedOffsetM(polyline: polyline, lat: rival.latitude, lon: rival.longitude)
                if (mine < 0) != (theirs < 0) { return mine < 0 }
                return abs(mine) <= abs(theirs)
            }
        }

        var seeds: [RestAreaSeed] = []
        for candidate in resolved.prefix(30) {
            var seed = RestAreaSeed(id: "\(candidate.name)@\(Int(candidate.alongM))",
                                    name: candidate.name, latitude: candidate.latitude,
                                    longitude: candidate.longitude, alongM: candidate.alongM)
            seed.chargers = matchChargers(for: seed)
            seeds.append(seed)
        }
        self.seeds = seeds
        self.note = noteText()
        publish()
    }


    /// 경로 진행 방향 기준 부호 있는 거리. 오른쪽이면 음수, 왼쪽이면 양수.
    nonisolated private static func signedOffsetM(polyline: RoutePolyline, lat: Double, lon: Double) -> Double {
        let metersPerDegLat = 111_320.0
        let metersPerDegLon = 111_320.0 * cos(lat * .pi / 180)
        var best = Double.greatestFiniteMagnitude
        var bestSigned = 0.0
        for index in 1..<max(1, polyline.points.count) {
            let a = polyline.points[index - 1]
            let b = polyline.points[index]
            let ax = (a.lon - lon) * metersPerDegLon, ay = (a.lat - lat) * metersPerDegLat
            let bx = (b.lon - lon) * metersPerDegLon, by = (b.lat - lat) * metersPerDegLat
            let dx = bx - ax, dy = by - ay
            let lengthSquared = dx * dx + dy * dy
            var t = 0.0
            if lengthSquared > 0 { t = max(0, min(1, -(ax * dx + ay * dy) / lengthSquared)) }
            let px = ax + dx * t, py = ay + dy * t
            let offset = (px * px + py * py).squareRoot()
            if offset < best {
                best = offset
                // 진행 벡터 × (후보→투영점 반대) 부호로 좌우를 가른다.
                let cross = dx * (-py) - dy * (-px)
                bestSigned = cross >= 0 ? offset : -offset
            }
        }
        return bestSigned
    }

    nonisolated private static func isSameRestArea(_ lhs: RestAreaCandidate, _ rhs: RestAreaCandidate) -> Bool {
        let distance = GeoMath.distanceM(lat1: lhs.latitude, lon1: lhs.longitude,
                                         lat2: rhs.latitude, lon2: rhs.longitude)
        if lhs.name == rhs.name && abs(lhs.alongM - rhs.alongM) < 600 { return true }
        if distance < 150 { return true }
        let lhsBase = baseName(lhs.name), rhsBase = baseName(rhs.name)
        guard !lhsBase.isEmpty, lhsBase == rhsBase else { return false }
        guard abs(lhs.alongM - rhs.alongM) < 1500, distance < 1500 else { return false }
        let lhsDirection = restDirection(lhs.name), rhsDirection = restDirection(rhs.name)
        // 반대 방면은 별개 휴게소다. 한쪽이 부속 시설(방면 없음)이면 같은 곳으로 본다.
        return lhsDirection.isEmpty || rhsDirection.isEmpty || lhsDirection == rhsDirection
    }

    /// 부속 시설 이름 뒤에 붙는 말을 방면으로 오인하지 않게 걸러 낸 방면.
    nonisolated private static func restDirection(_ name: String) -> String {
        let value = direction(name)
        let subsidiary = ["힐링", "화물", "쉼터", "주차", "센터", "주유", "충전", "편의"]
        if subsidiary.contains(where: { value.contains($0) }) { return "" }
        return value
    }

    /// 같은 곳이 겹치면 남길 우선순위. 방면 적힌 본체 > 본체 > 부속 시설.
    nonisolated private static func restAreaPriority(_ name: String) -> Int {
        var score = 0
        if !restDirection(name).isEmpty { score += 40 }
        if name.contains("방향") { score += 20 }
        let subsidiary = ["힐링센터", "화물차", "쉼터", "주차장", "주유소", "충전소", "편의점"]
        if subsidiary.contains(where: { name.contains($0) }) { score -= 50 }
        score -= min(20, name.count)
        return score
    }

    nonisolated private static func samplePoints(polyline: RoutePolyline, stepM: Double, maxCount: Int) -> [RoutePoint] {
        guard !polyline.isEmpty, stepM > 0 else { return [] }
        var points: [RoutePoint] = []
        var along = stepM * 0.5
        while along < polyline.totalM && points.count < maxCount {
            points.append(polyline.point(at: along))
            along += stepM
        }
        return points
    }

    nonisolated private static func searchRestAreasOnce(lat: Double, lon: Double, radiusM: Int,
                                                        apiKey: String) async -> [RestAreaCandidate] {
        var components = URLComponents(string: "https://dapi.kakao.com/v2/local/search/keyword.json")
        components?.queryItems = [
            URLQueryItem(name: "query", value: "휴게소"),
            URLQueryItem(name: "x", value: String(lon)),
            URLQueryItem(name: "y", value: String(lat)),
            URLQueryItem(name: "radius", value: String(radiusM)),
            URLQueryItem(name: "size", value: "15"),
            URLQueryItem(name: "sort", value: "distance"),
        ]
        guard let url = components?.url else { return [] }
        var request = URLRequest(url: url)
        request.setValue("KakaoAK \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 12
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let documents = json["documents"] as? [[String: Any]] else { return [] }
        return documents.compactMap { document in
            let name = document["place_name"] as? String ?? ""
            let category = document["category_name"] as? String ?? ""
            guard Self.isHighwayRestArea(name: name, category: category) else { return nil }
            guard let x = Double(document["x"] as? String ?? ""),
                  let y = Double(document["y"] as? String ?? "") else { return nil }
            return RestAreaCandidate(name: name, latitude: y, longitude: x, alongM: 0)
        }
    }

    /// 카카오 로컬의 category_name으로 진짜 고속도로 휴게소만 통과시킨다.
    ///
    /// 실제 휴게소는 "교통,수송 > 휴게소 > 고속도로휴게소"(안성·덕평·행담도 등)이거나
    /// "교통,수송 > 휴게소"(죽전간이휴게소·서안성휴게소 등)다. 반면 이름에 "휴게소"만
    /// 들어간 일반 가게가 같은 키워드 검색에 섞인다 — "일상휴게소"(음식점 > 일식 >
    /// 돈까스,우동), "땡굴이휴게소"(음식점 > 간식 > 토스트), "토르마린저온찜질휴게소"
    /// (가정,생활 > 목욕탕,사우나 > 찜질방). 휴게소 안의 편의점·카페·주차장·주유소·
    /// 충전소도 같이 걸리므로 업종으로 걸러 낸다.
    /// 휴게소로 보면 안 되는 업종은 위 nonRestAreaCategoryTokens를 본다.
    nonisolated static func isHighwayRestArea(name: String, category: String) -> Bool {
        guard category.contains("휴게소") else { return false }
        // 교통,수송 계열(휴게소·고속도로휴게소·졸음쉼터)만 휴게소 후보다.
        guard category.hasPrefix("교통,수송") else { return false }
        for token in nonRestAreaCategoryTokens where category.contains(token) {
            return false
        }
        // 이름이 휴게소인 곳만. 교통,수송 > 휴게소로 분류된 도심 시설(시장 고객쉼터·
        // 복지관 휴게소·공항 만남의장소·군 라운지)은 휴게소가 아니다.
        guard name.contains("휴게소") else { return false }
        for token in nonRestAreaNameTokens where name.contains(token) {
            return false
        }
        return true
    }

    // MARK: 공공데이터포털 충전기

    /// 04 DC콤보, 05 차데모+콤보, 06 차데모+AC3상+콤보, 08 콤보(완속), 10 콤보+NACS
    /// 09 NACS, 10 콤보+NACS
    /// (타입 번호는 한국환경공단 충전소 정보 안내 기준)

    private func fetchStationsIfNeeded(dataGoKrKey: String, generation: Int) async {
        let key = dataGoKrKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            note = noteText()
            publish()
            return
        }
        // 첫 표시는 캐시로 즉시 보여 주되, 1분이 지난 캐시는 경로를 불러올 때
        // 백그라운드에서 최신 조회로 교체한다. 오래된 캐시가 그대로 남지 않게 한다.
        // 캐시가 신선해도 이 경로의 시도가 조회 범위에 없으면 새로 받아야 한다.
        let needed = neededZcodes()
        let covered = stationsCoveredZcodes.contains("*") || needed.allSatisfy { stationsCoveredZcodes.contains($0) }
        let fresh = !stations.isEmpty && covered && Date().timeIntervalSince(stationsFetchedAt) < 60
        guard !fresh, !statusRefreshing else {
            note = noteText()
            publish()
            return
        }
        lastStatusAttempt = Date()
        statusRefreshing = true
        let outcome = await Self.fetchStations(serviceKey: key, zcodes: needed)
        statusRefreshing = false
        guard generation == self.generation else { return }
        onLog?("진단: 충전기 조회(경로) · \(outcome.diagnostic)")
        applyFetchOutcome(outcome)
    }

    /// 조회 실패 시 펼침을 기다리지 않고 15초→30초→60초 간격으로 다시 시도한다.
    /// 성공하거나 경로가 끝나면 멈춘다. 정상 갱신 주기는 기존대로 1분이다.
    private func scheduleStatusRetry() {
        guard !lastDataKey.isEmpty, !seeds.isEmpty else { return }
        statusRetryTask?.cancel()
        let delay: UInt64 = statusRetryCount == 0 ? 15 : (statusRetryCount == 1 ? 30 : 60)
        statusRetryCount += 1
        let generation = self.generation
        onLog?("진단: 충전기 조회 재시도 예약 · \(delay)초 뒤 · \(statusRetryCount)번째")
        statusRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            guard !Task.isCancelled, let self, generation == self.generation else { return }
            self.refreshStatusesIfNeeded(dataGoKrKey: self.lastDataKey, force: true)
        }
    }

    /// 이 경로 휴게소들이 속한 시도 코드 목록. 하나도 못 구하면 빈 배열(=전국 조회 fallback).
    private func neededZcodes() -> [String] {
        Array(Set(seeds.compactMap { seedZcodes[$0.id] }).union(extraZcodes)).sorted()
    }

    /// 휴게소 좌표 → 시도 코드(zcode). 카카오 좌표→행정구역 변환을 쓰고,
    /// 키가 없으면 캐시된 가까운 충전소의 zcode로 대신한다.
    private func resolveSeedZcodes() async {
        let missing = seeds.filter { seedZcodes[$0.id] == nil }
        guard !missing.isEmpty else { return }
        for seed in seeds {
            // 캐시에 이 휴게소 근처 충전소가 있으면 그 시도도 조회 범위에 넣는다
            // (휴게소는 이 시도, 충전소는 경계 너머 옆 시도인 경우 대비).
            for station in stations {
                guard let zcode = station.zcode,
                      GeoMath.distanceM(lat1: seed.latitude, lon1: seed.longitude,
                                        lat2: station.lat, lon2: station.lon) < 800 else { continue }
                if seedZcodes[seed.id] == nil { seedZcodes[seed.id] = zcode }
                extraZcodes.insert(zcode)
            }
        }
        let unresolved = seeds.filter { seedZcodes[$0.id] == nil }
        guard !unresolved.isEmpty, !lastKakaoKey.isEmpty else { return }
        let apiKey = lastKakaoKey
        let resolved = await withTaskGroup(of: (String, String?).self) { group -> [(String, String?)] in
            for seed in unresolved {
                group.addTask {
                    (seed.id, await Self.regionZcode(lat: seed.latitude, lon: seed.longitude, apiKey: apiKey))
                }
            }
            var collected: [(String, String?)] = []
            for await item in group { collected.append(item) }
            return collected
        }
        for (id, zcode) in resolved {
            if let zcode { seedZcodes[id] = zcode }
        }
        onLog?("진단: 휴게소 지역 코드 · 휴게소 \(seeds.count)곳 · 시도 \(neededZcodes().joined(separator: ","))")
    }

    /// 카카오 좌표→행정구역 변환에서 시도 코드(행정구역코드 앞 2자리)만 뽑는다.
    nonisolated private static func regionZcode(lat: Double, lon: Double, apiKey: String) async -> String? {
        var components = URLComponents(string: "https://dapi.kakao.com/v2/local/geo/coord2regioncode.json")
        components?.queryItems = [
            URLQueryItem(name: "x", value: String(lon)),
            URLQueryItem(name: "y", value: String(lat)),
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue("KakaoAK \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let documents = json["documents"] as? [[String: Any]] else { return nil }
        // 법정동(B) 코드가 공공데이터 zcode와 같은 행정구역코드 체계다.
        let document = documents.first { ($0["region_type"] as? String) == "B" } ?? documents.first
        guard let code = document?["code"] as? String, code.count >= 2 else { return nil }
        return String(code.prefix(2))
    }

    /// 지역별 조회 결과를 기존 stations와 합친다. 실패한 지역은 옛 값을 유지해
    /// 한 지역 실패가 경로 전체 휴게소를 "?"로 만들지 않게 한다.
    private func applyFetchOutcome(_ outcome: StationFetchOutcome) {
        guard let fetched = outcome.stations else {
            stationsFetchFailed = stations.isEmpty || !outcome.failedZcodes.isEmpty
            note = noteText()
            publish()
            scheduleStatusRetry()
            return
        }
        var merged: [String: ChargerStation] = [:]
        for station in stations where station.zcode.map({ outcome.failedZcodes.contains($0) }) ?? false {
            merged[station.statId] = station
        }
        for station in fetched { merged[station.statId] = station }
        stations = Array(merged.values)
        stationsFetchedAt = Date()
        stationsCoveredZcodes = Set(outcome.succeededZcodes)
            .union(stationsCoveredZcodes.intersection(Set(outcome.failedZcodes)))
        saveStationCache()
        if outcome.failedZcodes.isEmpty {
            stationsFetchFailed = false
            statusRetryCount = 0
            statusRetryTask?.cancel()
        } else {
            stationsFetchFailed = true
            scheduleStatusRetry()
        }
        applyChargers()
    }

    private func applyChargers() {
        guard !seeds.isEmpty else {
            note = noteText()
            publish()
            return
        }
        var updated = seeds
        for index in updated.indices {
            updated[index].chargers = matchChargers(for: updated[index])
        }
        seeds = updated
        let matched = updated.filter { $0.chargers.hasAnyConnector }.count
        onLog?("진단: 충전기 매칭 · 충전소 \(stations.count)곳 · 휴게소 \(matched)/\(updated.count)곳에 기수 표시")
        note = noteText()
        publish()
    }

    private func publish() {
        onUpdate?(seeds, note)
    }

    private func noteText() -> String {
        if seeds.isEmpty { return "경로상 휴게소 정보가 없어요" }
        if let updated = seeds.compactMap({ $0.chargers.updatedAt }).max() {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "ko_KR")
            formatter.dateFormat = Calendar.current.isDateInToday(updated) ? "HH:mm" : "M/d HH:mm"
            return "충전 상태 \(formatter.string(from: updated)) 기준"
        }
        if !hasDataKey { return "충전 정보 미확인 · 설정에서 키 등록" }
        if stations.isEmpty || stationsFetchFailed {
            return "충전 정보를 불러오지 못했어요 · 자동으로 다시 시도 중"
        }
        return "이 경로 휴게소의 충전기 정보가 없어요"
    }

    // MARK: 충전기 ↔ 휴게소 매칭

    private func matchChargers(for seed: RestAreaSeed) -> RestAreaChargers {
        guard !stations.isEmpty else { return .unknown }
        let base = Self.baseName(seed.name)
        let direction = Self.direction(seed.name)

        var pool: [ChargerStation] = []
        for station in stations {
            let distance = GeoMath.distanceM(lat1: seed.latitude, lon1: seed.longitude,
                                             lat2: station.lat, lon2: station.lon)
            guard distance < 800 else { continue }
            let stationBase = Self.baseName(station.name)
            let nameMatches = !base.isEmpty && !stationBase.isEmpty
                && (stationBase == base || stationBase.contains(base) || base.contains(stationBase))
            // 이름이 달라도 휴게소 바로 옆(120m)이면 같은 휴게소의 충전기로 본다.
            if nameMatches || distance < 120 { pool.append(station) }
        }
        guard !pool.isEmpty else {
            return RestAreaChargers(nacs: nil, combo: nil, dataAvailable: true, updatedAt: stationsFetchedAt)
        }

        // 상·하행 휴게소가 가까이 있어도 방면이 다르면 다른 곳이다. 한 방면만 남긴다.
        pool = Self.preferDirection(pool, directionHint: direction, seed: seed)

        let units = pool.flatMap { $0.chargers }
        return RestAreaChargers(
            nacs: Self.count(units, types: nacsChargerTypes),
            combo: Self.count(units, types: comboChargerTypes),
            brands: Self.brandChargers(units),
            dataAvailable: true,
            updatedAt: stationsFetchedAt)
    }

    /// 충전기를 운영사별로 묶어 화면용 목록으로 만든다.
    /// 정렬: NACS가 있는 브랜드 먼저 → 총 기수 많은 순 → 이름순.
    nonisolated private static func brandChargers(_ units: [ChargerUnit]) -> [RestAreaBrandChargers] {
        var buckets: [String: [ChargerUnit]] = [:]
        var order: [String] = []
        for unit in units {
            let name = (unit.brand ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let key = name.isEmpty ? "운영사 미확인" : name
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(unit)
        }
        var result: [RestAreaBrandChargers] = []
        for key in order {
            guard let group = buckets[key] else { continue }
            let nacs = count(group, types: nacsChargerTypes)
            let combo = count(group, types: comboChargerTypes)
            guard nacs != nil || combo != nil else { continue }
            result.append(RestAreaBrandChargers(brand: key, nacs: nacs, combo: combo))
        }
        result.sort { lhs, rhs in
            if lhs.hasNACS != rhs.hasNACS { return lhs.hasNACS }
            if lhs.total != rhs.total { return lhs.total > rhs.total }
            return lhs.brand.localizedStandardCompare(rhs.brand) == .orderedAscending
        }
        return result
    }

    /// 공공데이터 응답의 운영사 필드(bnm·busiNm·busiId)를 화면에 쓰는 짧은 이름으로 정리한다.
    /// 브라이트에너지파트너스는 "워터", 기후에너지환경부는 "환경부", 한국전력공사는 "한전".
    nonisolated static func brandName(bnm: String?, busiNm: String?, busiId: String?) -> String {
        let name = (bnm ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let busi = (busiNm ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let id = (busiId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if id == "BE" || name.contains("브라이트에너지") || busi.contains("브라이트에너지") { return "워터" }
        if id == "ME" || name.contains("환경부") || busi.contains("환경부") { return "환경부" }
        if id == "KP" || name.contains("한국전력") || busi.contains("한국전력") { return "한전" }
        if !name.isEmpty { return name }
        if !busi.isEmpty { return busi }
        return ""
    }

    nonisolated private static func count(_ units: [ChargerUnit], types: Set<Int>) -> ChargerCount? {
        let matched = units.filter { types.contains($0.chgerType) }
        guard !matched.isEmpty else { return nil }
        let known = matched.contains { $0.stat != 0 && $0.stat != 9 }
        let available = matched.filter { $0.stat == 2 }.count
        return ChargerCount(available: known ? available : nil, total: matched.count)
    }

    nonisolated private static func preferDirection(_ pool: [ChargerStation], directionHint: String,
                                                    seed: RestAreaSeed) -> [ChargerStation] {
        var groups: [String: [ChargerStation]] = [:]
        for station in pool {
            groups[direction(station.name), default: []].append(station)
        }
        if groups.count <= 1 { return pool }
        if !directionHint.isEmpty, let matched = groups[directionHint], !matched.isEmpty { return matched }
        // 방면을 모르면 휴게소 좌표에 가장 가까운 방면 그룹을 쓴다.
        var bestKey = ""
        var bestDistance = Double.greatestFiniteMagnitude
        for (key, group) in groups {
            let distance = group.map {
                GeoMath.distanceM(lat1: seed.latitude, lon1: seed.longitude, lat2: $0.lat, lon2: $0.lon)
            }.min() ?? .greatestFiniteMagnitude
            if distance < bestDistance {
                bestDistance = distance
                bestKey = key
            }
        }
        return groups[bestKey] ?? pool
    }

    /// "입장휴게소(서울방향)" → "입장"
    nonisolated private static func baseName(_ name: String) -> String {
        var text = name
        if let open = text.firstIndex(of: "(") {
            text = String(text[text.startIndex..<open])
        }
        text = text.replacingOccurrences(of: " ", with: "")
        if let range = text.range(of: "휴게소") {
            text = String(text[text.startIndex..<range.lowerBound])
        }
        return text
    }

    /// "입장휴게소(서울방향)" → "서울"
    nonisolated private static func direction(_ name: String) -> String {
        var text = name.replacingOccurrences(of: " ", with: "")
        if let open = text.firstIndex(of: "("),
           let close = text.lastIndex(of: ")"), open < close {
            text = String(text[text.index(after: open)..<close])
        } else if let range = text.range(of: "휴게소") {
            text = String(text[range.upperBound...])
        } else {
            return ""
        }
        if let range = text.range(of: "방향") {
            text = String(text[text.startIndex..<range.lowerBound])
        }
        return text
    }

    // MARK: 공공데이터 조회

    /// 경로 휴게소가 속한 시도(zcode)만 조회한다. 지역마다 따로 받아 한 지역이
    /// 실패해도 다른 지역 휴게소는 기수가 뜨게 한다. zcodes가 비면(지역 코드를
    /// 못 구한 경우) 기존 전국 조회로 fallback한다.
    nonisolated private static func fetchStations(serviceKey: String, zcodes: [String]) async -> StationFetchOutcome {
        guard !zcodes.isEmpty else {
            var outcome = await fetchStationsInRegion(serviceKey: serviceKey, zcode: nil)
            if outcome.stations != nil { outcome.succeededZcodes = ["*"] }
            outcome.diagnostic = "전국 조회(fallback) · " + outcome.diagnostic
            return outcome
        }
        let outcomes = await withTaskGroup(of: (String, StationFetchOutcome).self) { group -> [(String, StationFetchOutcome)] in
            for zcode in zcodes {
                group.addTask { (zcode, await fetchStationsInRegion(serviceKey: serviceKey, zcode: zcode)) }
            }
            var collected: [(String, StationFetchOutcome)] = []
            for await item in group { collected.append(item) }
            return collected.sorted { $0.0 < $1.0 }
        }
        var stations: [ChargerStation] = []
        var succeeded: [String] = []
        var failed: [String] = []
        var details: [String] = []
        for (zcode, outcome) in outcomes {
            if let fetched = outcome.stations, !fetched.isEmpty {
                stations.append(contentsOf: fetched)
                succeeded.append(zcode)
            } else if outcome.stations != nil {
                // 그 시도의 고속도로 휴게소 충전기가 0곳인 정상 응답도 성공으로 본다.
                succeeded.append(zcode)
            } else {
                failed.append(zcode)
            }
            details.append("\(zcode): \(outcome.diagnostic)")
        }
        return StationFetchOutcome(
            stations: stations.isEmpty && succeeded.isEmpty ? nil : stations,
            diagnostic: "지역 조회 시도 \(zcodes.joined(separator: ",")) · 충전소 \(stations.count)곳"
                + (failed.isEmpty ? "" : " · 실패 시도 \(failed.joined(separator: ","))")
                + " · " + details.joined(separator: " / "),
            succeededZcodes: succeeded, failedZcodes: failed)
    }

    nonisolated private static func fetchStationsInRegion(serviceKey: String, zcode: String?) async -> StationFetchOutcome {
        let trimmed = serviceKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return StationFetchOutcome(stations: nil, diagnostic: "키 없음")
        }
        // 공공데이터포털은 인코딩된 키와 디코딩된 키를 모두 준다. %가 있으면 이미 인코딩된 키다.
        let key = trimmed.contains("%") ? (trimmed.removingPercentEncoding ?? trimmed) : trimmed
        var rows: [[String: String]] = []
        var page = 1
        var lastDiagnostic = "응답 없음"
        while page <= 6 {
            var components = URLComponents(string: "https://apis.data.go.kr/B552584/EvCharger/getChargerInfo")
            components?.queryItems = [
                URLQueryItem(name: "serviceKey", value: key),
                URLQueryItem(name: "pageNo", value: String(page)),
                URLQueryItem(name: "numOfRows", value: "9999"),
                URLQueryItem(name: "dataType", value: "JSON"),
                // 고속도로 휴게소 충전소만 (C0 / C001)
                URLQueryItem(name: "kind", value: "C0"),
                URLQueryItem(name: "kindDetail", value: "C001"),
            ]
            if let zcode {
                components?.queryItems?.append(URLQueryItem(name: "zcode", value: zcode))
            }
            guard let url = components?.url else {
                return StationFetchOutcome(stations: finish(rows, defaultZcode: zcode), diagnostic: "URL 생성 실패 · 누적 행 \(rows.count)")
            }
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await URLSession.shared.data(for: request)
            } catch {
                // 네트워크 오류는 키 문제와 구분되게 남긴다 (키 자체는 기록하지 않는다).
                return StationFetchOutcome(stations: finish(rows, defaultZcode: zcode),
                                           diagnostic: "네트워크 오류 \((error as NSError).code) · 누적 행 \(rows.count)")
            }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return StationFetchOutcome(stations: finish(rows, defaultZcode: zcode),
                                           diagnostic: "HTTP \(http.statusCode) · 누적 행 \(rows.count)")
            }
            let payload = parsePayload(data)
            lastDiagnostic = payload.diagnostic
            // 서버가 kind 필터를 무시하면 전국 20만 건을 받게 된다. 그런 응답은 포기하고 아이콘만 쓴다.
            if let total = payload.totalCount, total > 20_000 {
                return StationFetchOutcome(stations: nil,
                                           diagnostic: "kind 필터 무시 의심 · totalCount=\(total)")
            }
            guard !payload.rows.isEmpty else { break }
            // 응답에 구분 코드가 실려 있으면 한 번 더 걸러 둔다.
            let filtered = payload.rows.filter { row in
                guard let kind = row["kind"], let detail = row["kindDetail"] else { return true }
                return kind.uppercased() == "C0" && detail.uppercased() == "C001"
            }
            guard !filtered.isEmpty else {
                lastDiagnostic += " · kindDetail 필터 후 0행"
                break
            }
            rows.append(contentsOf: filtered)
            if rows.count > 20_000 {
                return StationFetchOutcome(stations: nil, diagnostic: "행 수 초과 \(rows.count)")
            }
            if payload.rows.count < 9999 { break }
            page += 1
        }
        let stations = finish(rows, defaultZcode: zcode)
        // 정상 응답인데 0행이면 그 지역에 휴게소 충전기가 없는 것으로 보고 성공 처리한다.
        let resolved = stations ?? (lastDiagnostic.hasPrefix("정상 응답") ? [] : nil)
        return StationFetchOutcome(stations: resolved,
                                   diagnostic: "\(lastDiagnostic) · 행 \(rows.count) · 충전소 \(stations?.count ?? 0)곳")
    }

    nonisolated private static func finish(_ rows: [[String: String]], defaultZcode: String?) -> [ChargerStation]? {
        guard !rows.isEmpty else { return nil }
        return stations(from: rows, defaultZcode: defaultZcode)
    }

    nonisolated private static func parsePayload(_ data: Data)
        -> (rows: [[String: String]], totalCount: Int?, diagnostic: String) {
        if let object = try? JSONSerialization.jsonObject(with: data) {
            if let json = object as? [String: Any], let parsed = jsonPayload(json) {
                return parsed
            }
            // 실제 응답은 문서 구조(response.body.items.item)와 다를 수 있다.
            // statId를 가진 행 배열을 어디에 있든 찾아 쓴다.
            if let rows = findChargerRows(object), !rows.isEmpty {
                return (rows, findTotalCount(object), "정상 응답(구조 탐색) · 행 \(rows.count)")
            }
            let keys = (object as? [String: Any])?.keys.sorted().joined(separator: ",") ?? "배열"
            return ([], findTotalCount(object),
                    "JSON 파싱 결과 0행 · \(data.count)바이트 · 최상위 키 \(keys)")
        }
        let xml = xmlPayload(data)
        return (xml.rows, xml.totalCount,
                xml.rows.isEmpty ? "JSON/XML 파싱 결과 0행 · \(data.count)바이트" : "XML 응답 · \(xml.rows.count)행")
    }

    nonisolated private static func jsonPayload(_ json: [String: Any])
        -> (rows: [[String: String]], totalCount: Int?, diagnostic: String)? {
        guard let response = json["response"] as? [String: Any] else { return nil }
        let header = response["header"] as? [String: Any]
        let resultCode = header?["resultCode"] as? String ?? ""
        let resultMsg = header?["resultMsg"] as? String ?? ""
        if !resultCode.isEmpty, resultCode != "00", resultCode != "0" {
            // 키 미등록·한도 초과 등은 resultCode로 구분된다.
            return ([], nil, "API 오류 resultCode=\(resultCode) \(resultMsg)")
        }
        let body = response["body"] as? [String: Any]
        var total = (body?["totalCount"] as? NSNumber)?.intValue
        if total == nil {
            total = ((response["header"] as? [String: Any])?["totalCount"] as? NSNumber)?.intValue
        }
        if total == nil, let text = body?["totalCount"] as? String {
            total = Int(text)
        }
        var raw: [Any] = []
        if let list = body?["items"] as? [Any] {
            raw = list
        } else if let items = body?["items"] as? [String: Any] {
            if let list = items["item"] as? [Any] {
                raw = list
            } else if let single = items["item"] as? [String: Any] {
                raw = [single]
            }
        }
        guard !raw.isEmpty else { return nil }
        let rows = raw.compactMap { element -> [String: String]? in
            guard let dictionary = element as? [String: Any] else { return nil }
            var row: [String: String] = [:]
            for (key, value) in dictionary {
                if let string = value as? String {
                    row[key] = string
                } else if let number = value as? NSNumber {
                    row[key] = number.stringValue
                }
            }
            return row.isEmpty ? nil : row
        }
        return (rows, total, "정상 응답 · resultCode=\(resultCode.isEmpty ? "-" : resultCode) · totalCount=\(total.map(String.init) ?? "-")")
    }

    /// JSON 어디에 있든 statId를 가진 객체 배열을 행으로 바꾼다.
    nonisolated private static func findChargerRows(_ object: Any) -> [[String: String]]? {
        if let list = object as? [Any] {
            let dicts = list.compactMap { $0 as? [String: Any] }
            if dicts.count == list.count, !dicts.isEmpty,
               dicts.contains(where: { $0["statId"] != nil }) {
                return dicts.map { dictionary in
                    var row: [String: String] = [:]
                    for (key, value) in dictionary {
                        if let string = value as? String { row[key] = string }
                        else if let number = value as? NSNumber { row[key] = number.stringValue }
                    }
                    return row
                }
            }
            for element in list {
                if let rows = findChargerRows(element) { return rows }
            }
        } else if let dictionary = object as? [String: Any] {
            for value in dictionary.values {
                if let rows = findChargerRows(value) { return rows }
            }
        }
        return nil
    }

    nonisolated private static func findTotalCount(_ object: Any) -> Int? {
        if let dictionary = object as? [String: Any] {
            if let number = dictionary["totalCount"] as? NSNumber { return number.intValue }
            if let text = dictionary["totalCount"] as? String, let value = Int(text) { return value }
            for value in dictionary.values {
                if let found = findTotalCount(value) { return found }
            }
        } else if let list = object as? [Any] {
            for element in list {
                if let found = findTotalCount(element) { return found }
            }
        }
        return nil
    }

    nonisolated private static func xmlPayload(_ data: Data) -> (rows: [[String: String]], totalCount: Int?) {
        let delegate = ItemXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return (delegate.rows, delegate.totalCount)
    }

    /// 충전기 행 → 충전소 단위 묶음.
    nonisolated private static func stations(from rows: [[String: String]], defaultZcode: String?) -> [ChargerStation] {
        var byId: [String: ChargerStation] = [:]
        for row in rows {
            if (row["delYn"] ?? "N").uppercased() == "Y" { continue }
            guard let statId = row["statId"], !statId.isEmpty else { continue }
            guard let lat = Double(row["lat"] ?? ""), let lon = Double(row["lng"] ?? ""),
                  lat != 0, lon != 0 else { continue }
            let name = row["statNm"] ?? ""
            let type = Int(row["chgerType"] ?? "") ?? 0
            let stat = Int(row["stat"] ?? "") ?? 9
            let chgerId = row["chgerId"] ?? ""
            // 운영사: bnm(기관명) 우선, 없으면 busiNm(사업자명). busiId는 위 세 곳의 약어.
            let brand = brandName(bnm: row["bnm"], busiNm: row["busiNm"], busiId: row["busiId"])
            let rowZcode = (row["zcode"] ?? "").trimmingCharacters(in: .whitespaces)
            var station = byId[statId] ?? ChargerStation(statId: statId, name: name,
                                                         lat: lat, lon: lon, chargers: [],
                                                         zcode: rowZcode.isEmpty ? defaultZcode : rowZcode)
            station.chargers.append(ChargerUnit(chgerId: chgerId, chgerType: type, stat: stat,
                                                brand: brand))
            byId[statId] = station
        }
        return Array(byId.values)
    }

    /// 캐시 파일 이름. 브랜드 필드가 붙은 0.7.38부터 v2로 올려, 예전 파일과 섞이지 않게 한다.
    private static var cacheURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("highway-rest-chargers-v2.json")
    }

    private func saveStationCache() {
        guard let url = Self.cacheURL else { return }
        let payload = CachedStations(savedAt: stationsFetchedAt, stations: stations)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func loadStationCacheIfNeeded() {
        guard !cacheLoaded else { return }
        cacheLoaded = true
        guard let url = Self.cacheURL, let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(CachedStations.self, from: data) else { return }
        // 브랜드 정보가 빈 예전 캐시면 쓰지 않고, 다음 조회에서 새로 받아 채운다.
        let hasBrands = payload.stations.allSatisfy { station in
            !station.chargers.isEmpty && station.chargers.allSatisfy { $0.brand != nil }
        }
        guard hasBrands else { return }
        stations = payload.stations
        stationsFetchedAt = payload.savedAt
        stationsCoveredZcodes = Set(payload.stations.compactMap { $0.zcode })
    }
}

// MARK: - 충전 커넥터 아이콘·배지
//
// NACS와 DC콤보를 작은 벡터 도형으로 그린다. 배지 순서는 언제나 NACS가 먼저다.

enum ChargerConnector {
    case nacs
    case combo

    var label: String {
        switch self {
        case .nacs: return "NACS"
        case .combo: return "DC콤보"
        }
    }
}

/// NACS 커넥터 앞면: 둥근 캡슐에 두 개의 슬롯과 가운데 접점.
struct NACSConnectorShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let width = rect.width, height = rect.height
        path.addRoundedRect(
            in: CGRect(x: rect.minX + width * 0.22, y: rect.minY + height * 0.04,
                       width: width * 0.56, height: height * 0.92),
            cornerSize: CGSize(width: width * 0.28, height: width * 0.28))
        path.addRoundedRect(
            in: CGRect(x: rect.minX + width * 0.31, y: rect.minY + height * 0.18,
                       width: width * 0.13, height: height * 0.40),
            cornerSize: CGSize(width: 2, height: 2))
        path.addRoundedRect(
            in: CGRect(x: rect.minX + width * 0.56, y: rect.minY + height * 0.18,
                       width: width * 0.13, height: height * 0.40),
            cornerSize: CGSize(width: 2, height: 2))
        path.addEllipse(in: CGRect(x: rect.midX - width * 0.07, y: rect.minY + height * 0.68,
                                   width: width * 0.14, height: width * 0.14))
        return path
    }
}

/// DC콤보(CCS1) 커넥터 앞면: 위쪽 두 개의 큰 DC 핀, 아래 세 개의 작은 핀.
struct DCComboConnectorShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let width = rect.width, height = rect.height
        path.addRoundedRect(
            in: CGRect(x: rect.minX + width * 0.06, y: rect.minY + height * 0.02,
                       width: width * 0.88, height: height * 0.96),
            cornerSize: CGSize(width: width * 0.30, height: width * 0.30))
        path.addEllipse(in: CGRect(x: rect.minX + width * 0.26, y: rect.minY + height * 0.22,
                                   width: width * 0.18, height: width * 0.18))
        path.addEllipse(in: CGRect(x: rect.minX + width * 0.56, y: rect.minY + height * 0.22,
                                   width: width * 0.18, height: width * 0.18))
        for index in 0..<3 {
            let x = rect.minX + width * (0.24 + Double(index) * 0.20)
            path.addEllipse(in: CGRect(x: x, y: rect.minY + height * 0.60,
                                       width: width * 0.12, height: width * 0.12))
        }
        return path
    }
}

/// 커넥터 종류 배지. count가 있으면 "사용가능/전체", 없으면 아이콘만.
struct ChargerTypeBadge: View {
    var connector: ChargerConnector
    var count: ChargerCount?
    /// 공공데이터로 확인되지 않은 자리표시 배지인지.
    var placeholder = false

    private var tint: Color {
        switch connector {
        case .nacs: return DriveTheme.red
        case .combo: return DriveTheme.blue
        }
    }

    private var countColor: Color {
        guard let count, let available = count.available else { return DriveTheme.textSecondary }
        return available > 0 ? DriveTheme.green : DriveTheme.textSecondary
    }

    var body: some View {
        HStack(spacing: 3) {
            Group {
                switch connector {
                case .nacs:
                    NACSConnectorShape().fill(tint, style: FillStyle(eoFill: true))
                case .combo:
                    DCComboConnectorShape().fill(tint, style: FillStyle(eoFill: true))
                }
            }
            .frame(width: 11, height: 11)
            if let count {
                Text(count.text)
                    .font(.system(size: 10, weight: .heavy))
                    .foregroundStyle(countColor)
                    .lineLimit(1)
            } else if placeholder {
                Text("?")
                    .font(.system(size: 9, weight: .heavy))
                    .foregroundStyle(DriveTheme.textTertiary)
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 2.5)
        .background(tint.opacity(placeholder ? 0.08 : 0.16))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(tint.opacity(placeholder ? 0.18 : 0.40), lineWidth: 0.8)
        )
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .opacity(placeholder ? 0.7 : 1)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        if let count {
            return "\(connector.label) \(count.text)"
        }
        return "\(connector.label) 확인 전"
    }
}

/// 휴게소 한 곳의 커넥터 배지 줄. NACS가 있으면 반드시 DC콤보보다 앞에 온다.
struct RestAreaChargerBadges: View {
    let chargers: RestAreaChargers

    var body: some View {
        HStack(spacing: 4) {
            if let nacs = chargers.nacs {
                ChargerTypeBadge(connector: .nacs, count: nacs)
            }
            if let combo = chargers.combo {
                ChargerTypeBadge(connector: .combo, count: combo)
            }
            if !chargers.hasAnyConnector {
                if chargers.dataAvailable {
                    Text("NACS·DC콤보 없음")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DriveTheme.textTertiary)
                } else {
                    ChargerTypeBadge(connector: .nacs, count: nil, placeholder: true)
                    ChargerTypeBadge(connector: .combo, count: nil, placeholder: true)
                }
            }
        }
    }
}
