import Foundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 공통 거리/방위 계산

enum GeoMath {
    static func distanceM(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let r = 6_371_000.0
        let p1 = lat1 * .pi / 180, p2 = lat2 * .pi / 180
        let dp = (lat2 - lat1) * .pi / 180, dl = (lon2 - lon1) * .pi / 180
        let a = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
        return 2 * r * asin(sqrt(a))
    }
    /// 0=북, 90=동
    static func bearing(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let p1 = lat1 * .pi / 180, p2 = lat2 * .pi / 180
        let dl = (lon2 - lon1) * .pi / 180
        let y = sin(dl) * cos(p2)
        let x = cos(p1) * sin(p2) - sin(p1) * cos(p2) * cos(dl)
        return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }
    static func angleDiff(_ a: Double, _ b: Double) -> Double {
        let d = abs(a - b).truncatingRemainder(dividingBy: 360)
        return d > 180 ? 360 - d : d
    }
}

// MARK: - 과속 단속 카메라 안내
//
// 카카오 단속 안내는 KakaoSafety.swift(KNSDK 안전운행 모드)가 담당한다.
// 네이티브 앱 키가 없거나 인증에 실패하면 이 OpenStreetMap speed_camera 조회로 대체한다.
// 국내 커버리지는 카카오보다 좁을 수 있다.

struct CameraAlert {
    var distanceM: Double
    var limitKmh: Int?
    var name: String
    var isOverSpeed: Bool
    var sectionAvgSpeedKmh: Int? = nil
    var sectionRemainM: Int? = nil
}

@MainActor
final class SpeedCameraService: ObservableObject {
    @Published var alert: CameraAlert?

    private struct Camera { var lat: Double; var lon: Double; var limitKmh: Int?; var name: String }
    private var cameras: [Camera] = []
    private var fetchLat = 0.0, fetchLon = 0.0
    private var lastFetch: Date = .distantPast
    private var prevLat: Double?, prevLon: Double?
    private var heading: Double?

    func update(lat: Double, lon: Double, speedKmh: Double?, roadLimitKmh: Int?,
                overSpeedFactor: Double = DriveSettings.overSpeedFactor) {
        if let pLat = prevLat, let pLon = prevLon,
           GeoMath.distanceM(lat1: pLat, lon1: pLon, lat2: lat, lon2: lon) > 15 {
            heading = GeoMath.bearing(lat1: pLat, lon1: pLon, lat2: lat, lon2: lon)
            prevLat = lat; prevLon = lon
        } else if prevLat == nil {
            prevLat = lat; prevLon = lon
        }

        let movedFromFetch = GeoMath.distanceM(lat1: fetchLat, lon1: fetchLon, lat2: lat, lon2: lon)
        if movedFromFetch > 1000 || Date().timeIntervalSince(lastFetch) > 180 {
            lastFetch = Date(); fetchLat = lat; fetchLon = lon
            fetchCameras(lat: lat, lon: lon)
        }
        recompute(lat: lat, lon: lon, speedKmh: speedKmh, roadLimitKmh: roadLimitKmh,
                  overSpeedFactor: overSpeedFactor)
    }

    private func fetchCameras(lat: Double, lon: Double) {
        Task {
            let query = "[out:json];node(around:2500,\(lat),\(lon))[highway=speed_camera];out tags 100;"
            guard let url = URL(string: "https://overpass-api.de/api/interpreter") else { return }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = "data=\(query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")".data(using: .utf8)
            request.timeoutInterval = 15
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let elements = json["elements"] as? [[String: Any]] else { return }
            self.cameras = elements.compactMap { element in
                guard let cLat = element["lat"] as? Double, let cLon = element["lon"] as? Double else { return nil }
                let tags = element["tags"] as? [String: String] ?? [:]
                let limit = tags["maxspeed"].flatMap { Int($0.filter(\.isNumber)) }
                return Camera(lat: cLat, lon: cLon, limitKmh: limit, name: tags["name"] ?? "과속 단속 카메라")
            }
        }
    }

    private func recompute(lat: Double, lon: Double, speedKmh: Double?, roadLimitKmh: Int?,
                           overSpeedFactor: Double) {
        var best: (Camera, Double)?
        for camera in cameras {
            let distance = GeoMath.distanceM(lat1: lat, lon1: lon, lat2: camera.lat, lon2: camera.lon)
            guard distance < 1000 else { continue }
            if let heading, distance > 60 {
                let toCamera = GeoMath.bearing(lat1: lat, lon1: lon, lat2: camera.lat, lon2: camera.lon)
                guard GeoMath.angleDiff(heading, toCamera) < 70 else { continue }
            }
            if best == nil || distance < best!.1 { best = (camera, distance) }
        }
        guard let (camera, distance) = best, distance < 800 else {
            if alert != nil { AlertSound.shared.cameraCleared() }
            alert = nil
            return
        }
        let limit = camera.limitKmh ?? roadLimitKmh
        let over = limit.map { (speedKmh ?? 0) > Double($0) * overSpeedFactor } ?? false
        alert = CameraAlert(distanceM: distance, limitKmh: limit, name: camera.name, isOverSpeed: over)
        AlertSound.shared.cameraApproach(name: camera.name, limitKmh: limit, distanceM: distance)
        if over, distance < 600 {
            AlertSound.shared.overSpeed(limitKmh: limit)
        }
    }
}

// MARK: - 카카오 길찾기 경로 안내 (TesDrive 팝업 형태)
//
// 자동차 길찾기 REST API는 기존 카카오 REST 키로 쓸 수 있다.
// guides에서 다음 안내 문구/지점을, summary에서 남은 거리/소요시간을 받는다.
// 차선 안내는 제휴 SDK(KNSDK) 전용이라 REST 응답에 없어 안내 문구+화살표로 대체한다.

struct RouteGuide {
    var destinationName: String
    var nextGuidance: String
    var nextDistanceM: Double
    var remainingM: Double
    var durationSec: Double
}

@MainActor
final class RouteGuideService: ObservableObject {
    @Published var guide: RouteGuide?

    private var lastFetch: Date = .distantPast
    private var fetchLat = 0.0, fetchLon = 0.0
    private var destinationKey = ""

    func update(lat: Double, lon: Double, destinationName: String,
                destLat: Double, destLon: Double, apiKey: String) {
        guard !apiKey.isEmpty else { return }
        let key = "\(destLat),\(destLon)"
        let moved = GeoMath.distanceM(lat1: fetchLat, lon1: fetchLon, lat2: lat, lon2: lon)
        guard key != destinationKey || moved > 250 || Date().timeIntervalSince(lastFetch) > 30 else { return }
        destinationKey = key
        lastFetch = Date(); fetchLat = lat; fetchLon = lon
        Task {
            var components = URLComponents(string: "https://apis-navi.kakaomobility.com/v1/directions")!
            components.queryItems = [
                URLQueryItem(name: "origin", value: "\(lon),\(lat)"),
                URLQueryItem(name: "destination", value: "\(destLon),\(destLat)"),
                URLQueryItem(name: "priority", value: "RECOMMEND"),
                URLQueryItem(name: "summary", value: "false"),
            ]
            guard let url = components.url else { return }
            var request = URLRequest(url: url)
            request.setValue("KakaoAK \(apiKey)", forHTTPHeaderField: "Authorization")
            request.timeoutInterval = 10
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let routes = json["routes"] as? [[String: Any]],
                  let route = routes.first,
                  (route["result_code"] as? Int) == 0,
                  let summary = route["summary"] as? [String: Any] else { return }
            let remaining = (summary["distance"] as? NSNumber)?.doubleValue ?? 0
            let duration = (summary["duration"] as? NSNumber)?.doubleValue ?? 0

            // 첫 안내(출발지)를 건너뛴 다음 안내 지점
            var nextGuidance = "목적지까지 직진"
            var nextDistance = remaining
            if let sections = route["sections"] as? [[String: Any]],
               let guides = sections.first?["guides"] as? [[String: Any]] {
                let upcoming = guides.dropFirst().first { ($0["type"] as? Int) != 100 }
                if let upcoming {
                    nextGuidance = upcoming["guidance"] as? String ?? nextGuidance
                    if let gx = (upcoming["x"] as? NSNumber)?.doubleValue,
                       let gy = (upcoming["y"] as? NSNumber)?.doubleValue {
                        nextDistance = GeoMath.distanceM(lat1: lat, lon1: lon, lat2: gy, lon2: gx)
                    }
                }
            }
            self.guide = RouteGuide(destinationName: destinationName, nextGuidance: nextGuidance,
                                    nextDistanceM: nextDistance, remainingM: remaining,
                                    durationSec: duration)
        }
    }

    func clear() {
        guide = nil
        destinationKey = ""
    }
}
