import CoreLocation
import Foundation

/// 기어 전환으로 구간을 나누는 기록 상태 기계.
/// P -> D/R : 구간 시작, D/R -> P : 60초 이상 주차가 이어지면 구간 종료.
/// 주차 후 60초 안에 다시 출발하면 같은 구간으로 이어 붙인다(주차 기동 중 P를 거치는 경우).
final class TripRecorder {
    private(set) var legs: [TripLeg] = []
    private(set) var isRecording = false

    var vehicleName: String = "모델Y"
    /// 사용 에너지(kWh) 추정에 쓰는 배터리 용량. 0이면 에너지를 비워 둔다.
    var batteryCapacityKwh: Double = 0

    private var lastParkedSample: VehicleSample?
    private var tripStart: VehicleSample?
    private var parkedSince: Date?
    private var lastSample: VehicleSample?
    private var gpsDistanceKm: Double = 0
    private var lastLocation: CLLocation?
    private var rapidAccel = 0
    private var rapidDecel = 0
    private var speeding = 0
    private var lastAccelEventAt: Date?
    private var lastSpeedingEventAt: Date?

    private let legsFileURL: URL

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        legsFileURL = documents.appendingPathComponent("trip-legs.json")
        loadLegs()
    }

    /// 샘플 하나를 처리한다. 구간이 새로 확정되면 그 구간을 반환한다.
    @discardableResult
    func handle(_ sample: VehicleSample) -> TripLeg? {
        defer { lastSample = sample }

        if sample.gear == .park {
            if isRecording {
                if parkedSince == nil { parkedSince = sample.date }
                if let parkedSince, sample.date.timeIntervalSince(parkedSince) >= 60 {
                    return finishTrip(endSample: sample, endDate: parkedSince)
                }
            } else {
                lastParkedSample = sample
            }
            return nil
        }

        if sample.gear == .unknown {
            if isRecording { accumulate(sample) }
            return nil
        }
        guard sample.gear.isDriving else { return nil }

        if !isRecording {
            startTrip(firstDrivingSample: sample)
        } else {
            // 주차 대기 중 다시 출발하면 같은 구간으로 계속 기록한다.
            parkedSince = nil
        }
        accumulate(sample)
        return nil
    }

    /// 연결이 끊기거나 앱이 종료될 때 진행 중 구간을 확정한다.
    @discardableResult
    func finishCurrentTrip() -> TripLeg? {
        guard isRecording, let lastSample else { return nil }
        return finishTrip(endSample: lastSample)
    }

    func deleteLegs(at offsets: IndexSet, sortedDescending: [TripLeg]) {
        let ids = Set(offsets.map { sortedDescending[$0].id })
        legs.removeAll { ids.contains($0.id) }
        saveLegs()
    }

    // MARK: - 내부

    private func startTrip(firstDrivingSample sample: VehicleSample) {
        isRecording = true
        parkedSince = nil
        gpsDistanceKm = 0
        rapidAccel = 0
        rapidDecel = 0
        speeding = 0
        lastAccelEventAt = nil
        lastSpeedingEventAt = nil
        lastLocation = location(from: sample)
        // 출발 직전 주차 샘플이 있으면 그 시각/누적거리/배터리를 시작점으로 쓴다.
        if let parked = lastParkedSample,
           sample.date.timeIntervalSince(parked.date) < 300 {
            tripStart = parked
        } else {
            tripStart = sample
        }
    }

    private func accumulate(_ sample: VehicleSample) {
        if let location = location(from: sample) {
            if let lastLocation {
                let delta = location.distance(from: lastLocation) / 1000.0
                // GPS 튐으로 보이는 큰 점프는 버린다.
                if delta < 1.0 {
                    gpsDistanceKm += delta
                }
            }
            lastLocation = location
        }

        guard let speed = sample.speedKmh else { return }
        if let previous = lastSample, let previousSpeed = previous.speedKmh {
            let dt = sample.date.timeIntervalSince(previous.date)
            if dt > 0.2, dt < 10 {
                let accel = (speed - previousSpeed) / dt // km/h per second
                let cooledDown = lastAccelEventAt.map { sample.date.timeIntervalSince($0) > 3 } ?? true
                if cooledDown, accel >= 10 {
                    rapidAccel += 1
                    lastAccelEventAt = sample.date
                } else if cooledDown, accel <= -12 {
                    rapidDecel += 1
                    lastAccelEventAt = sample.date
                }
            }
        }
        if speed > 110 {
            let cooledDown = lastSpeedingEventAt.map { sample.date.timeIntervalSince($0) > 30 } ?? true
            if cooledDown {
                speeding += 1
                lastSpeedingEventAt = sample.date
            }
        }
    }

    private func finishTrip(endSample: VehicleSample, endDate: Date? = nil) -> TripLeg? {
        guard let start = tripStart else {
            isRecording = false
            return nil
        }
        isRecording = false
        parkedSince = nil
        tripStart = nil
        lastParkedSample = endSample

        let endAt = endDate ?? endSample.date
        let duration = endAt.timeIntervalSince(start.date)
        var distanceKm = gpsDistanceKm
        if let startOdo = start.odometerKm, let endOdo = endSample.odometerKm,
           endOdo >= startOdo {
            distanceKm = endOdo - startOdo
        }
        // 주차 기동 같은 짧은 이동은 구간으로 남기지 않는다.
        guard duration >= 30, distanceKm >= 0.1 else { return nil }

        var energy: Double?
        if batteryCapacityKwh > 0,
           let startBattery = start.batteryPercent,
           let endBattery = endSample.batteryPercent,
           startBattery > endBattery {
            energy = Double(startBattery - endBattery) / 100.0 * batteryCapacityKwh
        }

        let leg = TripLeg(
            id: UUID(),
            vehicleName: vehicleName,
            startAt: start.date,
            endAt: endAt,
            startLatitude: start.latitude,
            startLongitude: start.longitude,
            endLatitude: endSample.latitude,
            endLongitude: endSample.longitude,
            distanceKm: distanceKm,
            startBattery: start.batteryPercent,
            endBattery: endSample.batteryPercent,
            energyKwh: energy,
            rapidAccelCount: rapidAccel,
            rapidDecelCount: rapidDecel,
            speedingCount: speeding
        )
        legs.append(leg)
        saveLegs()
        return leg
    }

    private func location(from sample: VehicleSample) -> CLLocation? {
        guard let latitude = sample.latitude, let longitude = sample.longitude else { return nil }
        return CLLocation(latitude: latitude, longitude: longitude)
    }

    private func loadLegs() {
        guard let data = try? Data(contentsOf: legsFileURL),
              let decoded = try? JSONDecoder().decode([TripLeg].self, from: data) else { return }
        legs = decoded
    }

    private func saveLegs() {
        guard let data = try? JSONEncoder().encode(legs) else { return }
        try? data.write(to: legsFileURL, options: .atomic)
    }
}
