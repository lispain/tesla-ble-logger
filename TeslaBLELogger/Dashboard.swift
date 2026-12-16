import SwiftUI
#if canImport(ActivityKit)
import ActivityKit
#endif

/// 현재 도로 제한속도 조회 (OpenStreetMap Overpass, 무료).
/// 단속 카메라 안내는 Guidance.swift의 SpeedCameraService가 담당한다.
@MainActor
final class SpeedLimitService: ObservableObject {
    @Published var limitKmh: Int?
    private var lastFetch: Date = .distantPast
    private var lastLat = 0.0, lastLon = 0.0

    func update(lat: Double, lon: Double) {
        let moved = abs(lat - lastLat) + abs(lon - lastLon)
        guard Date().timeIntervalSince(lastFetch) > 20, moved > 0.002 || limitKmh == nil else { return }
        lastFetch = Date(); lastLat = lat; lastLon = lon
        Task {
            let query = "[out:json];way(around:60,\(lat),\(lon))[maxspeed];out tags 5;"
            guard let url = URL(string: "https://overpass-api.de/api/interpreter") else { return }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = "data=\(query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")".data(using: .utf8)
            request.timeoutInterval = 10
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let elements = json["elements"] as? [[String: Any]] else { return }
            for element in elements {
                if let tags = element["tags"] as? [String: String],
                   let raw = tags["maxspeed"], let value = Int(raw.filter(\.isNumber)), value > 0 {
                    self.limitKmh = value
                    return
                }
            }
        }
    }
}

#if canImport(ActivityKit)
@MainActor
final class LiveActivityManager {
    private var activity: Activity<DriveLogActivityAttributes>?
    private var lastUpdate: Date = .distantPast
    private var lastAlertKey = ""
    func update(sample: VehicleSample, speedLimit: Int?, guide: RouteGuide?, camera: CameraAlert?) {
        guard #available(iOS 16.1, *), ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let arrival: String
        if let guide {
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            arrival = f.string(from: Date().addingTimeInterval(guide.durationSec))
        } else { arrival = "" }
        let state = DriveLogActivityAttributes.ContentState(
            speedKmh: Int(sample.speedKmh ?? 0), gear: sample.gear.label,
            batteryPercent: sample.batteryPercent ?? 0, rangeKm: Int(sample.rangeKm ?? 0),
            destination: guide?.destinationName ?? sample.routeDestination ?? "",
            minutesToArrival: guide.map { Int($0.durationSec / 60) } ?? Int(sample.routeMinutesToArrival ?? 0),
            kmToArrival: guide.map { $0.remainingM / 1000 } ?? sample.routeKmToArrival ?? 0,
            speedLimitKmh: speedLimit ?? 0,
            nextGuidance: guide?.nextGuidance ?? "",
            nextDistanceM: guide.map { Int($0.nextDistanceM) } ?? 0,
            arrivalTimeText: arrival,
            cameraName: camera?.name ?? "",
            cameraDistanceM: camera.map { Int($0.distanceM) } ?? 0,
            cameraLimitKmh: camera?.limitKmh ?? 0,
            cameraOverSpeed: camera?.isOverSpeed ?? false)
        if sample.gear == .park {
            if let activity {
                Task { await activity.end(nil, dismissalPolicy: .immediate) }
                self.activity = nil
            }
            return
        }
        // Live Activity 갱신 예산 보호: 평소 4초 간격, 단속 경고 변화는 즉시.
        let alertKey = "\(state.cameraName)|\(state.cameraOverSpeed)|\(state.nextGuidance)"
        let urgent = alertKey != lastAlertKey
        guard urgent || Date().timeIntervalSince(lastUpdate) >= 4 else { return }
        lastUpdate = Date(); lastAlertKey = alertKey
        if let activity {
            Task { await activity.update(ActivityContent(state: state, staleDate: nil)) }
        } else if sample.gear.isDriving {
            activity = try? Activity.request(
                attributes: DriveLogActivityAttributes(title: "드라이브로그"),
                content: ActivityContent(state: state, staleDate: nil))
        }
    }
}
#endif

struct DashboardView: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var speedLimit = SpeedLimitService()
    @StateObject private var speedCamera = SpeedCameraService()
    @StateObject private var kakaoSafety = KakaoSafetyService()
    @StateObject private var routeGuide = RouteGuideService()
    #if canImport(ActivityKit)
    private let liveActivity = LiveActivityManager()
    #endif

    private let bg = Color(red: 0.04, green: 0.06, blue: 0.09)
    private let green = Color(red: 0.1, green: 0.85, blue: 0.45)
    private let orange = Color(red: 1.0, green: 0.65, blue: 0.1)

    var body: some View {
        ZStack {
            bg.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18) {
                    topBar
                    if let camera = kakaoSafety.alert ?? speedCamera.alert {
                        cameraCard(camera)
                    }
                    gauge(sample: model.lastSample)
                    if let sample = model.lastSample {
                        batteryRow(sample)
                        if let guide = routeGuide.guide {
                            guideCard(guide, sample: sample)
                        } else if let destination = sample.routeDestination {
                            routeCard(destination, sample: sample)
                        }
                        HStack {
                            Text("누적거리 \(sample.odometerKm.map { String(format: "%.1f km", $0) } ?? "-")")
                            Spacer()
                            Text(model.isRecordingTrip ? "구간 기록 중" : "주차/대기")
                            if let power = sample.powerKw { Text("· \(power) kW") }
                        }
                        .font(.footnote).foregroundStyle(.white.opacity(0.55))
                    } else {
                        Text("아직 차량 데이터가 없습니다")
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    Text(model.statusText).font(.footnote).foregroundStyle(.white.opacity(0.55))
                        .multilineTextAlignment(.center)
                    if !kakaoSafety.statusText.isEmpty {
                        Text(kakaoSafety.statusText).font(.footnote).foregroundStyle(.white.opacity(0.55))
                    } else if model.kakaoNativeKey.isEmpty {
                        Text("카카오 단속 안내는 목적지 설정에서 네이티브 앱 키를 넣으면 켜져요. 지금은 지도 데이터로 안내 중이에요.")
                            .font(.footnote).foregroundStyle(.white.opacity(0.55))
                            .multilineTextAlignment(.center)
                    }
                    Button(model.isLogging ? "기록 중지" : "기록 시작") { model.toggleLogging() }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(model.vin.isEmpty && !model.isLogging)
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
            }
        }
        .environment(\.colorScheme, .dark)
        .toolbar(.hidden, for: .navigationBar)
        .onChange(of: model.lastSample?.date) { _ in
            guard let sample = model.lastSample else { return }
            if let lat = sample.latitude, let lon = sample.longitude {
                kakaoSafety.startIfNeeded(nativeKey: model.kakaoNativeKey)
                speedLimit.update(lat: lat, lon: lon)
                speedCamera.update(lat: lat, lon: lon, speedKmh: sample.speedKmh,
                                   roadLimitKmh: speedLimit.limitKmh)
                if let destination = latestDestination() {
                    routeGuide.update(lat: lat, lon: lon, destinationName: destination.placeName,
                                      destLat: destination.latitude, destLon: destination.longitude,
                                      apiKey: model.kakaoKey)
                } else {
                    routeGuide.clear()
                }
            }
            #if canImport(ActivityKit)
            liveActivity.update(sample: sample, speedLimit: speedLimit.limitKmh,
                                guide: routeGuide.guide, camera: kakaoSafety.alert ?? speedCamera.alert)
            #endif
        }
    }

    private var topBar: some View {
        HStack {
            HStack(spacing: 8) {
                Text("모델Y").font(.headline.bold()).foregroundStyle(.white)
                Text("·").foregroundStyle(.white.opacity(0.5))
                HStack(alignment: .bottom, spacing: 2) {
                    ForEach(0..<4, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(model.lastSample != nil ? green : Color.white.opacity(0.25))
                            .frame(width: 4, height: CGFloat(6 + i * 4))
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .overlay(Capsule().stroke(Color.white.opacity(0.25)))
            Spacer()
            if model.isLogging {
                HStack(spacing: 6) {
                    Circle().fill(green).frame(width: 8, height: 8)
                    Text("기록 중").font(.subheadline).foregroundStyle(.white.opacity(0.8))
                }
            }
        }
    }

    private func gauge(sample: VehicleSample?) -> some View {
        let speed = sample?.speedKmh ?? 0
        let over = sample.map(isOverLimit) ?? false
        return ZStack {
            Circle().stroke(Color.white.opacity(0.12), lineWidth: 10)
            Circle()
                .trim(from: 0, to: min(max(speed / 200, 0.004), 1))
                .stroke(over ? Color.red : Color.blue,
                        style: StrokeStyle(lineWidth: 10, lineCap: .round))
                .rotationEffect(.degrees(90))
            VStack(spacing: 6) {
                HStack(spacing: 22) {
                    ForEach(["P", "R", "N", "D"], id: \.self) { gear in
                        Text(gear)
                            .font(.system(size: 30, weight: .semibold))
                            .foregroundStyle(sample?.gear.label == gear ? green : Color.white.opacity(0.35))
                    }
                }
                Text("\(Int(speed))")
                    .font(.system(size: 130, weight: .bold))
                    .foregroundStyle(over ? .red : .white)
                    .minimumScaleFactor(0.6).lineLimit(1)
                Text("km/h").font(.title3).foregroundStyle(.white.opacity(0.5))
            }
            .padding(30)
            // 제한속도 빨간 원은 단속 구간에 진입했을 때만 속도 우측 하단에 표시
            if let camera = kakaoSafety.alert ?? speedCamera.alert,
               let limit = camera.limitKmh {
                VStack(spacing: 0) {
                    Text("\(limit)").font(.system(size: 22, weight: .bold))
                    Text("제한").font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(width: 58, height: 58)
                .background(Circle().fill(Color.red))
                .overlay(Circle().stroke(Color.white, lineWidth: 3))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(.trailing, 18).padding(.bottom, 18)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .padding(.horizontal, 6)
    }

    private func batteryRow(_ sample: VehicleSample) -> some View {
        let percent = sample.batteryPercent ?? 0
        let low = percent <= 20
        return HStack(alignment: .center, spacing: 0) {
            VStack(spacing: 4) {
                HStack(alignment: .center, spacing: 10) {
                    Text(sample.batteryPercent.map { "\($0)%" } ?? "-")
                        .font(.system(size: 44, weight: .bold))
                        .foregroundStyle(low ? orange : .white)
                    HStack(spacing: 3) {
                        ForEach(0..<5, id: \.self) { i in
                            RoundedRectangle(cornerRadius: 3)
                                .fill(i < Int(ceil(Double(percent) / 20)) ? (low ? orange : green) : Color.white.opacity(0.15))
                                .frame(width: 9, height: 30)
                        }
                    }
                }
                Text("배터리").foregroundStyle(.white.opacity(0.55))
            }
            .frame(maxWidth: .infinity)
            Rectangle().fill(Color.white.opacity(0.2)).frame(width: 1, height: 64)
            VStack(spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(sample.rangeKm.map { String(format: "%.0f", $0) } ?? "-")
                        .font(.system(size: 44, weight: .bold)).foregroundStyle(.white)
                    Text("km").font(.title3).foregroundStyle(.white.opacity(0.6))
                }
                Text("주행가능").foregroundStyle(.white.opacity(0.55))
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func cameraCard(_ camera: CameraAlert) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "camera.fill").font(.title)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(camera.name) \(distanceText(camera.distanceM)) 앞")
                    .font(.headline).lineLimit(1)
                if let limit = camera.limitKmh {
                    Text(camera.isOverSpeed ? "제한속도 \(limit) 초과 — 속도를 줄이세요" : "제한속도 \(limit)")
                        .font(.subheadline)
                }
                if let avg = camera.sectionAvgSpeedKmh {
                    Text("구간 평균속도 \(avg) km/h").font(.subheadline)
                }
            }
            Spacer()
        }
        .foregroundStyle(.white).padding()
        .background(camera.isOverSpeed ? Color.red : Color.orange)
        .cornerRadius(20)
    }

    private func guideCard(_ guide: RouteGuide, sample: VehicleSample) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: guidanceIcon(guide.nextGuidance))
                    .font(.system(size: 40, weight: .bold))
                VStack(alignment: .leading, spacing: 2) {
                    Text(distanceText(guide.nextDistanceM))
                        .font(.system(size: 40, weight: .bold, design: .rounded))
                    Text(guide.nextGuidance).font(.headline).lineLimit(1)
                }
                Spacer()
            }
            .foregroundStyle(.white).padding().background(Color.blue)
            HStack {
                Text("\(arrivalText(guide.durationSec / 60)) 도착 · \(String(format: "%.1f km", guide.remainingM / 1000))")
                    .font(.subheadline.bold())
                Spacer()
                Text(guide.destinationName).font(.subheadline).lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal).padding(.vertical, 10)
            .background(Color.white.opacity(0.08))
        }
        .cornerRadius(20).clipped()
    }

    private func routeCard(_ destination: String, sample: VehicleSample) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(destination).font(.title3.bold()).foregroundStyle(.white).lineLimit(1)
            HStack {
                if let km = sample.routeKmToArrival { Text(String(format: "남은 거리 %.1f km", km)) }
                if let minutes = sample.routeMinutesToArrival { Text("도착 \(arrivalText(minutes))") }
                if let energy = sample.routeEnergyAtArrival { Text(String(format: "도착 배터리 %.0f%%", energy)) }
            }.font(.subheadline).foregroundStyle(.white.opacity(0.65))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding().background(Color.white.opacity(0.08)).cornerRadius(20)
    }

    private func latestDestination() -> SendRecord? {
        guard let latest = model.sendRecordsDescending.first,
              Date().timeIntervalSince(latest.sentAt) < 12 * 3600 else { return nil }
        return model.sendRecords
            .filter { $0.groupId == latest.groupId }
            .max { $0.stopIndex < $1.stopIndex }
    }
    private func distanceText(_ meters: Double) -> String {
        meters >= 1000 ? String(format: "%.1f km", meters / 1000) : "\(Int(meters.rounded())) m"
    }
    private func guidanceIcon(_ guidance: String) -> String {
        if guidance.contains("유턴") { return "arrow.uturn.left" }
        if guidance.contains("좌회전") || guidance.contains("왼쪽") { return "arrow.turn.up.left" }
        if guidance.contains("우회전") || guidance.contains("오른쪽") { return "arrow.turn.up.right" }
        if guidance.contains("목적지") { return "mappin.and.ellipse" }
        return "arrow.up"
    }
    private func isOverLimit(_ sample: VehicleSample) -> Bool {
        guard let limit = speedLimit.limitKmh, let speed = sample.speedKmh else { return false }
        return speed > Double(limit) + 3
    }
    private func arrivalText(_ minutes: Double) -> String {
        let date = Date().addingTimeInterval(minutes * 60)
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}
