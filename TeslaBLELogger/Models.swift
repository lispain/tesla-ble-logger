import Foundation

enum Gear: String, Codable {
    case park
    case reverse
    case neutral
    case drive
    case unknown

    var label: String {
        switch self {
        case .park: return "P"
        case .reverse: return "R"
        case .neutral: return "N"
        case .drive: return "D"
        case .unknown: return "-"
        }
    }

    var isDriving: Bool { self == .drive || self == .reverse }
}

/// 차량에서 한 번 읽은 값. 위치는 차량 위치가 있으면 그걸, 없으면 폰 GPS를 쓴다.
struct VehicleSample {
    var date: Date
    var gear: Gear
    /// km/h. BLE drive_state의 speed 단위는 proto에 명시가 없어 mph로 가정해 변환한다.
    /// TODO: 실차에서 계기판/GPS 속도와 비교해 단위를 확인할 것.
    var speedKmh: Double?
    var odometerKm: Double?
    var batteryPercent: Int?
    var latitude: Double?
    var longitude: Double?
}

struct TripLeg: Identifiable, Codable {
    var id: UUID
    var vehicleName: String
    var startAt: Date
    var endAt: Date
    var startLatitude: Double?
    var startLongitude: Double?
    var endLatitude: Double?
    var endLongitude: Double?
    var distanceKm: Double
    var startBattery: Int?
    var endBattery: Int?
    var energyKwh: Double?
    var rapidAccelCount: Int
    var rapidDecelCount: Int
    var speedingCount: Int

    var durationMinutes: Double {
        endAt.timeIntervalSince(startAt) / 60.0
    }

    var batteryChange: Int? {
        guard let startBattery, let endBattery else { return nil }
        return endBattery - startBattery
    }

    var efficiencyKmPerKwh: Double? {
        guard let energyKwh, energyKwh > 0 else { return nil }
        return distanceKm / energyKwh
    }
}

enum CSVExporter {
    /// TesDrive 내보내기와 같은 열 구성.
    static let header = "유형,차량,시작 일시,종료 일시,소요 시간(분),출발지,목적지,주차 위치,주행거리(km),사용 에너지(kWh),시작 배터리(%),종료 배터리(%),배터리 변화(%),전비(km/kWh),급가속,급감속,과속"

    static func makeCSV(legs: [TripLeg]) -> String {
        var lines = [header]
        for leg in legs.sorted(by: { $0.startAt < $1.startAt }) {
            let fields: [String] = [
                "주행",
                leg.vehicleName,
                formatDate(leg.startAt),
                formatDate(leg.endAt),
                format(leg.durationMinutes, digits: 1),
                coordinateString(latitude: leg.startLatitude, longitude: leg.startLongitude),
                coordinateString(latitude: leg.endLatitude, longitude: leg.endLongitude),
                "",
                format(leg.distanceKm, digits: 3),
                leg.energyKwh.map { format($0, digits: 3) } ?? "",
                leg.startBattery.map(String.init) ?? "",
                leg.endBattery.map(String.init) ?? "",
                leg.batteryChange.map(String.init) ?? "",
                leg.efficiencyKmPerKwh.map { format($0, digits: 2) } ?? "",
                String(leg.rapidAccelCount),
                String(leg.rapidDecelCount),
                String(leg.speedingCount),
            ]
            lines.append(fields.map(escape).joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// TesDrive처럼 좌표를 소수점 2자리로 잘라서 남긴다.
    private static func coordinateString(latitude: Double?, longitude: Double?) -> String {
        guard let latitude, let longitude else { return "" }
        return String(format: "%.2f, %.2f", latitude, longitude)
    }

    private static func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    private static func format(_ value: Double, digits: Int) -> String {
        String(format: "%.\(digits)f", value)
    }

    private static func escape(_ field: String) -> String {
        if field.contains(",") || field.contains("\"") || field.contains("\n") {
            return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return field
    }
}
