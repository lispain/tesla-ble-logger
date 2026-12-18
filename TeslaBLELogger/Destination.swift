import Foundation
import SwiftUI
import CoreLocation

/// 검색 결과를 준 API. 예전에 저장한 전송 기록에는 이 값이 없어서 카카오로 읽는다.
enum PlaceSource: String, Codable {
    case kakao
    case google

    var label: String { self == .google ? "Google" : "Kakao" }
}

/// 목적지 검색 결과 한 건. 카카오·Google Places 어느 쪽에서 온 결과도 같은 형식으로 담는다.
struct DestinationPlace: Identifiable, Equatable, Codable {
    var name: String
    var roadAddress: String
    var lotAddress: String
    var latitude: Double
    var longitude: Double
    /// 이 결과를 준 API. 저장된 기록과의 하위 호환을 위해 없으면 카카오로 본다.
    var source: PlaceSource = .kakao
    /// 검색할 때 Google Places(New)가 준 Place ID(places.id).
    /// 있으면 목적지 전송(Place ID 형식)에서 네트워크 재조회 없이 그대로 `refId:`로 쓴다.
    /// 예전에 저장한 검색·전송 기록에는 이 값이 없으므로 옵셔널이고, 없으면 nil로 읽는다.
    var googlePlaceId: String? = nil

    var id: String { "\(name)|\(latitude)|\(longitude)" }
    var address: String { roadAddress.isEmpty ? lotAddress : roadAddress }

    init(name: String, roadAddress: String, lotAddress: String,
         latitude: Double, longitude: Double, source: PlaceSource = .kakao,
         googlePlaceId: String? = nil) {
        self.name = name
        self.roadAddress = roadAddress
        self.lotAddress = lotAddress
        self.latitude = latitude
        self.longitude = longitude
        self.source = source
        self.googlePlaceId = googlePlaceId
    }

    private enum CodingKeys: String, CodingKey {
        case name, roadAddress, lotAddress, latitude, longitude, source, googlePlaceId
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        roadAddress = try container.decode(String.self, forKey: .roadAddress)
        lotAddress = try container.decode(String.self, forKey: .lotAddress)
        latitude = try container.decode(Double.self, forKey: .latitude)
        longitude = try container.decode(Double.self, forKey: .longitude)
        source = try container.decodeIfPresent(PlaceSource.self, forKey: .source) ?? .kakao
        googlePlaceId = try container.decodeIfPresent(String.self, forKey: .googlePlaceId)
    }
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
    /// 전송에 실제로 쓴 Google Place ID. 있으면 다음에 같은 곳을 보낼 때 재조회 없이 쓴다.
    /// (예전 저장 기록에는 없어서 옵셔널)
    var googlePlaceId: String? = nil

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
                         lotAddress: lotAddress, latitude: latitude, longitude: longitude,
                         googlePlaceId: googlePlaceId)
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

/// Google Places API (New) 텍스트 검색.
/// https://places.googleapis.com/v1/places:searchText 에 키워드를 보내고
/// 이름·주소·좌표만 받는다(FieldMask로 필요한 필드만 요청해 호출량을 줄인다).
enum GooglePlaceSearch {
    private struct Response: Decodable {
        struct DisplayName: Decodable { var text: String }
        struct Location: Decodable {
            var latitude: Double
            var longitude: Double
        }
        struct Place: Decodable {
            var id: String?
            var displayName: DisplayName?
            var formattedAddress: String?
            var location: Location?
        }
        var places: [Place]?
    }

    static func search(keyword: String, apiKey: String,
                       near: (lat: Double, lon: Double)?) async throws -> [DestinationPlace] {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw NSError(domain: "GooglePlaceSearch", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "설정에서 Google Places API 키를 먼저 넣어 주세요"])
        }
        var request = URLRequest(url: URL(string: "https://places.googleapis.com/v1/places:searchText")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "X-Goog-Api-Key")
        request.setValue("places.id,places.displayName,places.formattedAddress,places.location",
                         forHTTPHeaderField: "X-Goog-FieldMask")
        var body: [String: Any] = [
            "textQuery": keyword,
            "languageCode": "ko",
            "regionCode": "KR",
            "maxResultCount": 15,
        ]
        if let near {
            let center: [String: Any] = ["latitude": near.lat, "longitude": near.lon]
            body["locationBias"] = ["circle": ["center": center, "radius": 30000.0] as [String: Any]]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "GooglePlaceSearch", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Google 검색 응답을 읽지 못했어요"])
        }
        guard http.statusCode == 200 else {
            throw NSError(domain: "GooglePlaceSearch", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "Google 검색 실패 (HTTP \(http.statusCode)). 키와 Places API (New) 사용 설정을 확인하세요"])
        }
        let decoded = try JSONDecoder().decode(Response.self, from: data)
        return (decoded.places ?? []).compactMap { item in
            guard let location = item.location,
                  let name = item.displayName?.text, !name.isEmpty else { return nil }
            let address = item.formattedAddress ?? ""
            // places.id 응답값을 그대로 보관한다. 이후 목적지 전송에서 재조회 없이 쓴다.
            let placeId = item.id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return DestinationPlace(name: name, roadAddress: address, lotAddress: "",
                                    latitude: location.latitude, longitude: location.longitude,
                                    source: .google,
                                    googlePlaceId: placeId.isEmpty ? nil : placeId)
        }
    }
}

/// 카카오·Google Places 결과를 합칠 때 쓰는 규칙.
enum PlaceSearch {
    /// 키가 있는 API로 검색한다. 둘 다 있으면 병렬로 보내 결과를 합치고,
    /// 한쪽이 실패해도 다른 쪽 결과는 그대로 돌려준다.
    static func searchCombined(keyword: String, kakaoKey: String, googleKey: String,
                               near: (lat: Double, lon: Double)?) async -> (places: [DestinationPlace], status: String) {
        let kakao = kakaoKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let google = googleKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kakao.isEmpty || !google.isEmpty else {
            return ([], "설정에서 카카오 REST 키나 Google Places API 키를 먼저 넣어 주세요")
        }
        if kakao.isEmpty {
            do {
                let places = try await GooglePlaceSearch.search(keyword: keyword, apiKey: google, near: near)
                return (places, "Google 검색 결과 \(places.count)개")
            } catch {
                return ([], error.localizedDescription)
            }
        }
        if google.isEmpty {
            do {
                let places = try await KakaoPlaceSearch.search(keyword: keyword, apiKey: kakao, near: near)
                return (places, "검색 결과 \(places.count)개")
            } catch {
                return ([], error.localizedDescription)
            }
        }

        async let kakaoTask = KakaoPlaceSearch.search(keyword: keyword, apiKey: kakao, near: near)
        async let googleTask = GooglePlaceSearch.search(keyword: keyword, apiKey: google, near: near)
        var kakaoPlaces: [DestinationPlace]?
        var googlePlaces: [DestinationPlace]?
        var kakaoError: Error?
        var googleError: Error?
        do { kakaoPlaces = try await kakaoTask } catch { kakaoError = error }
        do { googlePlaces = try await googleTask } catch { googleError = error }

        // 카카오 순서를 먼저 두고, 카카오에 없는 Google 결과만 뒤에 붙인다.
        var merged: [DestinationPlace] = []
        for place in kakaoPlaces ?? [] where !merged.contains(where: { isDuplicate(place, $0) }) {
            merged.append(place)
        }
        for place in googlePlaces ?? [] {
            if let index = merged.firstIndex(where: { isDuplicate(place, $0) }) {
                // 카카오 결과가 먼저 들어간 같은 장소면 Google Place ID만 옮겨 붙인다.
                // 이렇게 해야 카카오로 검색한 장소도 Place ID 형식 전송에서 재조회를 건너뛴다.
                if merged[index].googlePlaceId == nil, let id = place.googlePlaceId, !id.isEmpty {
                    merged[index].googlePlaceId = id
                }
                continue
            }
            merged.append(place)
        }
        let places = Array(ranked(merged, keyword: keyword).prefix(30))

        var status = "검색 결과 \(places.count)개"
        let kakaoCount = kakaoPlaces?.count ?? 0
        let googleCount = googlePlaces?.count ?? 0
        if kakaoError == nil && googleError == nil {
            status += " (카카오 \(kakaoCount) · Google \(googleCount))"
        } else if let googleError {
            status += " · Google 검색 실패: \(googleError.localizedDescription)"
        } else if let kakaoError {
            status += " · 카카오 검색 실패: \(kakaoError.localizedDescription)"
        }
        return (places, status)
    }

    /// 같은 장소가 두 API에서 모두 왔으면 하나로 묶는다.
    /// 이름이 같거나 한쪽이 다른 쪽을 품고 있으면서 120m 안이면 같은 곳으로 본다.
    static func isDuplicate(_ a: DestinationPlace, _ b: DestinationPlace) -> Bool {
        let meters = GeoMath.distanceM(lat1: a.latitude, lon1: a.longitude,
                                       lat2: b.latitude, lon2: b.longitude)
        guard meters <= 120 else { return false }
        let nameA = compact(a.name)
        let nameB = compact(b.name)
        if nameA.isEmpty || nameB.isEmpty { return meters <= 30 }
        return nameA == nameB || nameA.contains(nameB) || nameB.contains(nameA)
    }

    /// 일치도순: 이름 정확 일치 > 검색어로 시작 > 이름에 포함 > 주소만 매칭.
    /// 같은 등급에서는 짧은 이름 우선, 그 다음 원래 순서(카카오 먼저)를 지킨다.
    static func ranked(_ places: [DestinationPlace], keyword: String) -> [DestinationPlace] {
        let query = compact(keyword)
        func rank(_ place: DestinationPlace) -> Int {
            let name = compact(place.name)
            if name == query { return 0 }
            if name.hasPrefix(query) { return 1 }
            if name.contains(query) { return 2 }
            let address = compact(place.roadAddress + place.lotAddress)
            if address.contains(query) { return 3 }
            return 4
        }
        return places.enumerated().sorted { a, b in
            let ra = rank(a.element), rb = rank(b.element)
            if ra != rb { return ra < rb }
            if a.element.name.count != b.element.name.count {
                return a.element.name.count < b.element.name.count
            }
            return a.offset < b.offset
        }.map(\.element)
    }

    private static func compact(_ text: String) -> String {
        text.replacingOccurrences(of: " ", with: "").lowercased()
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
/// 진단 13용: 장소 이름·주소·좌표로 Google Place ID를 찾는다.
/// Places API (New) 텍스트 검색을 쓰고, 좌표에서 가장 가까운 결과를 고른다.
enum GooglePlaceIDLookup {
    static func placeID(for place: DestinationPlace, apiKey: String) async throws -> String {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw NSError(domain: "GooglePlaceID", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "설정에서 Google Places API 키를 먼저 넣어 주세요"])
        }
        var request = URLRequest(url: URL(string: "https://places.googleapis.com/v1/places:searchText")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "X-Goog-Api-Key")
        request.setValue("places.id,places.displayName,places.location", forHTTPHeaderField: "X-Goog-FieldMask")
        let query = [place.name, place.address].filter { !$0.isEmpty }.joined(separator: " ")
        let body: [String: Any] = [
            "textQuery": query,
            "languageCode": "ko",
            "regionCode": "KR",
            "maxResultCount": 5,
            "locationBias": ["circle": [
                "center": ["latitude": place.latitude, "longitude": place.longitude],
                "radius": 2000.0,
            ]],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "GooglePlaceID", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "Google Place ID 조회 실패 (HTTP \(http.statusCode)) · 키와 Places API 사용 설정을 확인해 주세요"])
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let places = json["places"] as? [[String: Any]], !places.isEmpty else {
            throw NSError(domain: "GooglePlaceID", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Google에서 이 장소의 Place ID를 찾지 못했어요"])
        }
        // 좌표가 있는 결과 중 목적지와 가장 가까운 것을 고른다.
        var best: (id: String, distance: Double)?
        for item in places {
            guard let id = item["id"] as? String, !id.isEmpty else { continue }
            var distance = Double.greatestFiniteMagnitude
            if let location = item["location"] as? [String: Any],
               let lat = (location["latitude"] as? NSNumber)?.doubleValue,
               let lon = (location["longitude"] as? NSNumber)?.doubleValue {
                distance = GeoMath.distanceM(lat1: place.latitude, lon1: place.longitude,
                                             lat2: lat, lon2: lon)
            }
            if best == nil || distance < best!.distance { best = (id, distance) }
        }
        guard let best else {
            throw NSError(domain: "GooglePlaceID", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Google에서 이 장소의 Place ID를 찾지 못했어요"])
        }
        return best.id
    }
}

enum NavigationActionEncoder {
    /// 진단 전송의 한 단계. payload를 하나 보내고,
    /// 다음 단계까지의 간격은 **다음 단계**의 delayNanoseconds가 정한다(0이면 간격 없이 바로).
    struct Step {
        let label: String
        let payload: Data
        let delayNanoseconds: UInt64

        init(label: String, payload: Data, delayNanoseconds: UInt64 = 0) {
            self.label = label
            self.payload = payload
            self.delayNanoseconds = delayNanoseconds
        }
    }

    /// name이 nil이면 destination 문자열 필드 자체를 빼고, 빈 문자열이면 빈 값으로 실어 보낸다.
    static func gpsDestination(name: String?, latitude: Double, longitude: Double, order: UInt64?) -> Data {
        action(vehicleActionField: 106,
               inner: gpsDestinationInner(name: name, latitude: latitude,
                                          longitude: longitude, order: order))
    }

    /// field 106(GpsDestinationDefinition) 안쪽 바이트. 이름+주소+좌표와 order를 함께 싣는다.
    static func gpsDestinationInner(name: String?, latitude: Double, longitude: Double,
                                    order: UInt64?) -> Data {
        var inner = Data()
        inner.append(doubleField(1, latitude))
        inner.append(doubleField(2, longitude))
        if let name { inner.append(stringField(3, name)) }
        if let order { inner.append(varintField(4, order)) }
        return inner
    }

    static func address(_ text: String, order: UInt64) -> Data {
        navigationText(text, order: order)
    }

    /// NavigationRequest(field 21)에 문자열 하나를 order와 함께 싣는다.
    /// 진단 30은 여기에 `https://maps.google.com/?q=위도,경도` URL을 넣는다.
    static func navigationText(_ text: String, order: UInt64) -> Data {
        var inner = Data()
        inner.append(stringField(1, text))
        inner.append(varintField(2, order))
        return action(vehicleActionField: 21, inner: inner)
    }

    static func gpsOnly(latitude: Double, longitude: Double, order: UInt64?) -> Data {
        action(vehicleActionField: 53,
               inner: gpsOnlyInner(latitude: latitude, longitude: longitude, order: order))
    }

    /// field 53(좌표만) 안쪽 바이트.
    static func gpsOnlyInner(latitude: Double, longitude: Double, order: UInt64?) -> Data {
        var inner = Data()
        inner.append(doubleField(1, latitude))
        inner.append(doubleField(2, longitude))
        if let order { inner.append(varintField(3, order)) }
        return inner
    }

    /// 한 CarServer_VehicleAction 안에 내비 필드 두 개를 **동시에** 실은 Action 바이트(진단 26).
    ///
    /// vendored proto(TeslaBLEKeyKitCore)에는 내비 필드 21·53·90·106이 없어서
    /// SwiftProtobuf의 `oneof(vehicleActionMsg)`로는 두 필드를 한 객체에 같이 넣을 수 없다.
    /// 그래서 `CarServer_Action { vehicleAction(field 2) { <field 106><field 53> } }`를
    /// wire format으로 직접 써서 만든다. 차 입장에서는 oneof를 위반한 패킷이 되고,
    /// 그때 차가 두 번째 필드를 버리는지·거부하는지·둘 다 반영하는지가 이 진단의 대상이다.
    /// (전송은 `TeslaVehicle.sendRawInfotainmentAction(Data)`가 바이트를 그대로 AES-GCM으로
    ///  실어 보내므로 UnknownStorage를 거칠 필요가 없다 — 0.7.45에서 확인함.)
    static func combinedNavigation(_ fields: [(field: UInt64, inner: Data)]) -> Data {
        var vehicleAction = Data()
        for field in fields {
            vehicleAction.append(lengthDelimitedField(field.field, field.inner))
        }
        var action = Data()
        action.append(lengthDelimitedField(2, vehicleAction))
        return action
    }

    /// NavigationWaypointsRequest(field 90).
    /// proto는 `string waypoints = 1` 한 칸이고, 항목은 쉼표로 이어 붙인 한 문자열이다.
    /// (`"refId:ChIJ…,refId:ChIJ…"` — 마지막 항목이 최종 목적지, 앞은 경유지)
    /// 예전처럼 항목마다 field 1을 따로 실으면 같은 필드가 여러 번 나가 마지막 항목만 남는다.
    /// 실차 제보로 항목은 9곳까지만 확실히 처리되고, Place ID는 `ChIJ`로 시작하는 온전한 값이어야 한다.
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
    @State private var addingWaypoint = false
    @State private var showSettings = false
    @State private var showSearchResults = false
    @State private var editingKakaoKey = false
    @State private var editingGoogleKey = false
    @State private var showDiagnosis = false
    @State private var testVariant: TeslaBLEService.DestinationVariant?
    @State private var scrollRequest: String?
    @State private var highlightedWaypointID: UUID?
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
        !model.kakaoKey.isEmpty || !model.googlePlacesKey.isEmpty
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
                        settingsSection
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
            .onAppear { model.startLocationForDestination() }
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
                Text("설정에서 카카오 REST 키나 Google Places 키를 먼저 넣어 주세요")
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
                HStack(spacing: 5) {
                    Text(place.source.label)
                        .font(.system(size: 9, weight: .heavy))
                        .foregroundStyle(place.source == .google ? DriveTheme.blue : DriveTheme.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background((place.source == .google ? DriveTheme.blue : DriveTheme.orange).opacity(0.16))
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    Text(place.address)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.white.opacity(0.6))
                        .lineLimit(1)
                }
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
                DriveSegmented(options: [(true, "1km 전 자동 전환"), (false, "수동 전환")],
                               tint: DriveTheme.blue,
                               selection: $autoSwitch)
            }
            DrivePrimaryButton(title: waypoints.isEmpty ? "목적지 전송" : "경유지부터 전송",
                               tint: DriveTheme.blue,
                               enabled: finalStop != nil && !model.isSendingDestination) {
                guard let finalStop else { return }
                model.sendRoute(waypoints: waypoints, final: finalStop,
                                purpose: purpose, autoSwitch: autoSwitch)
            }
            if !model.destinationStatus.isEmpty {
                Text(model.destinationStatus)
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if finalStop != nil {
                diagnosisCard
            }
        }
    }

    // 실차에서 9가지 전송 형식을 하나씩 테스트하기 위한 임시 메뉴.
    // 테스트가 끝나면 이 카드와 testVariant 상태를 지우면 된다.
    private var diagnosisCard: some View {
        DriveCard(spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { showDiagnosis.toggle() }
            } label: {
                DriveDisclosureRow(title: "목적지 전송 형식",
                                   subtitle: "현재 기본값: \(model.preferredDestinationVariant.label)",
                                   isExpanded: showDiagnosis)
            }
            .buttonStyle(.plain)
            if showDiagnosis {
                HStack(spacing: 8) {
                    variantMenu
                    Spacer(minLength: 4)
                    Button {
                        if let place = finalStop?.place {
                            model.sendDestination(place, variant: activeTestVariant)
                        }
                    } label: {
                        Text("테스트 전송")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 14)
                            .frame(height: 34)
                            .background(DriveTheme.blue)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(finalStop == nil || model.isSendingDestination)
                    .opacity(finalStop == nil ? 0.45 : 1)
                    Button {
                        model.setPreferredDestinationVariant(activeTestVariant)
                    } label: {
                        Text("기본값 저장")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(activeTestVariant == model.preferredDestinationVariant
                                             ? DriveTheme.textTertiary : DriveTheme.blue)
                    }
                    .buttonStyle(.plain)
                    .disabled(activeTestVariant == model.preferredDestinationVariant)
                }
                Text(activeTestVariant.label)
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textTertiary)
                    .lineLimit(2)
                if finalStop == nil {
                    Text("테스트하려면 먼저 목적지를 선택하세요")
                        .font(.system(size: 12))
                        .foregroundStyle(DriveTheme.textTertiary)
                }
            }
        }
    }

    /// 지금 테스트할 형식. 아직 고르지 않았으면 현재 기본값을 그대로 쓴다.
    private var activeTestVariant: TeslaBLEService.DestinationVariant {
        testVariant ?? model.preferredDestinationVariant
    }

    private var testVariantNumber: Int? {
        TeslaBLEService.DestinationVariant.diagnosticVariants
            .firstIndex(of: activeTestVariant)
            .map { $0 + 1 }
    }

    private var variantMenu: some View {
        Menu {
            ForEach(Array(TeslaBLEService.DestinationVariant.diagnosticVariants.enumerated()),
                    id: \.offset) { index, variant in
                Button {
                    testVariant = variant
                } label: {
                    if activeTestVariant == variant {
                        Label("진단 \(index + 1) · \(variant.label)", systemImage: "checkmark")
                    } else {
                        Text("진단 \(index + 1) · \(variant.label)")
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(testVariantNumber.map { "진단 \($0)" } ?? "형식 선택")
                    .font(.system(size: 13, weight: .bold))
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
            }
            .foregroundStyle(DriveTheme.blue)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(DriveTheme.field)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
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

    // MARK: - 집/회사 · 카카오 키 설정

    private var settingsSection: some View {
        DriveCard(spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { showSettings.toggle() }
            } label: {
                DriveDisclosureRow(title: "집/회사 · 검색 키",
                                   subtitle: !hasSearchKey
                                    ? "카카오 REST 키나 Google Places 키를 넣어야 검색이 돼요"
                                    : "주소와 키는 이 폰에만 저장돼요",
                                   isExpanded: showSettings)
            }
            .buttonStyle(.plain)
            if showSettings {
                if model.kakaoKey.isEmpty || editingKakaoKey {
                    SecureField("Kakao REST API 키", text: $model.kakaoKey)
                        .autocorrectionDisabled()
                        .driveField()
                    Text("카카오디벨로퍼스 REST API 키를 넣으면 검색과 경로 안내가 켜져요. 키는 이 폰에만 저장됩니다.")
                        .font(.system(size: 12))
                        .foregroundStyle(DriveTheme.textSecondary)
                    if editingKakaoKey && !model.kakaoKey.isEmpty {
                        DriveTextButton(title: "입력 완료") { editingKakaoKey = false }
                    }
                } else {
                    HStack(spacing: 8) {
                        Text("카카오 키 입력됨")
                            .font(.system(size: 13))
                            .foregroundStyle(DriveTheme.textSecondary)
                        Spacer(minLength: 8)
                        Button("키 변경") { editingKakaoKey = true }
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(DriveTheme.blue)
                            .buttonStyle(.plain)
                    }
                }
                DriveHairline()
                // Google Places 키. 카카오 키와 같이 넣으면 두 검색 결과를 합쳐 보여 준다.
                if model.googlePlacesKey.isEmpty || editingGoogleKey {
                    SecureField("Google Places API 키", text: $model.googlePlacesKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .driveField()
                    Text("Google Cloud에서 Places API (New)를 켠 키를 넣으세요. 카카오 키와 같이 넣으면 두 결과를 합쳐 보여 줍니다. 키는 이 폰에만 저장됩니다.")
                        .font(.system(size: 12))
                        .foregroundStyle(DriveTheme.textSecondary)
                    if editingGoogleKey && !model.googlePlacesKey.isEmpty {
                        DriveTextButton(title: "입력 완료") { editingGoogleKey = false }
                    }
                } else {
                    HStack(spacing: 8) {
                        Text("Google 키 입력됨")
                            .font(.system(size: 13))
                            .foregroundStyle(DriveTheme.textSecondary)
                        Spacer(minLength: 8)
                        Button("키 변경") { editingGoogleKey = true }
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(DriveTheme.blue)
                            .buttonStyle(.plain)
                    }
                }
                DriveHairline()
                PlaceFieldsView(title: "집", name: $model.homeName, address: $model.homeAddress,
                                latitude: $model.homeLatitudeText, longitude: $model.homeLongitudeText)
                DriveHairline()
                PlaceFieldsView(title: "회사", name: $model.companyName, address: $model.companyAddress,
                                latitude: $model.companyLatitudeText, longitude: $model.companyLongitudeText)
            }
        }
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
