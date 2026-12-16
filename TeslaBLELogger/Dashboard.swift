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

// MARK: - 주행 탭 (시안 3: 속도 게이지 · 목적지 안내 · 배터리)

struct DashboardView: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var speedLimit = SpeedLimitService()
    @StateObject private var speedCamera = SpeedCameraService()
    @StateObject private var kakaoSafety = KakaoSafetyService()
    @StateObject private var routeGuide = RouteGuideService()
    #if canImport(ActivityKit)
    private let liveActivity = LiveActivityManager()
    #endif
    @AppStorage(DriveSettingsKey.cameraAlerts) private var cameraAlerts = true
    @AppStorage(DriveSettingsKey.overSpeedPercent) private var overSpeedPercent = 10
    @AppStorage(DriveSettingsKey.dataGoKrKey) private var dataGoKrKey = ""
    /// 파란 안내 박스를 펼쳐 경로상 분기점·휴게소 목록을 보는 중인지.
    @State private var routePanelExpanded = false
    /// P로 바꾼 시각. 5분이 지나면 경로 안내를 지운다(앱 재실행 뒤에도 이어지게 저장).
    @AppStorage("guidanceParkedAt") private var guidanceParkedAt = 0.0
    /// 5분 경과로 안내를 지운 전송 그룹. 다시 출발하면 이어서 안내할지 묻는다.
    @AppStorage("guidanceExpiredGroupId") private var guidanceExpiredGroupId = ""
    @State private var resumePrompt: SendRecord?
    @AppStorage("guidanceResumeDismissedGroupId") private var guidanceResumeDismissedGroupId = ""

    var body: some View {
        ZStack {
            DriveTheme.background.ignoresSafeArea()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 16) {
                        statusLine
                        if cameraAlerts, let camera = kakaoSafety.alert ?? speedCamera.alert {
                            cameraCard(camera)
                        }
                        destinationCard
                        gauge(sample: model.lastSample)
                        if let sample = model.lastSample {
                            batteryRow(sample)
                            tripSummaryCard(sample)
                        } else {
                            emptyCard
                        }
                        loggingButton
                        footer
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 6)
                    .padding(.bottom, 28)
                }
                .onChange(of: routePanelExpanded) { expanded in
                    guard expanded else { return }
                    // 펼친 다음 프레임에 스크롤해야 목록 위로 부드럽게 내려간다.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        withAnimation(.easeInOut(duration: 0.35)) {
                            proxy.scrollTo("routeDetail", anchor: .top)
                        }
                    }
                }
            }
        }
        .environment(\.colorScheme, .dark)
        .toolbar(.hidden, for: .navigationBar)
        .alert(item: $resumePrompt) { destination in
            Alert(title: Text("이어서 안내할까요?"),
                  message: Text("\(destination.placeName) 경로 안내가 5분 주차로 종료됐어요."),
                  primaryButton: .default(Text("이어서 안내")) {
                      guidanceExpiredGroupId = ""
                      resumePrompt = nil
                      if let sample = model.lastSample,
                         let lat = sample.latitude, let lon = sample.longitude {
                          routeGuide.update(lat: lat, lon: lon, destinationName: destination.placeName,
                                            destLat: destination.latitude, destLon: destination.longitude,
                                            apiKey: model.kakaoKey, dataGoKrKey: dataGoKrKey)
                      }
                  },
                  secondaryButton: .cancel(Text("안내 종료")) {
                      guidanceResumeDismissedGroupId = destination.groupId.uuidString
                      resumePrompt = nil
                  })
        }
        .onChange(of: routeGuide.guide == nil) { isNil in
            // 경로 안내가 끊기면 펼친 상세도 같이 접는다.
            if isNil { routePanelExpanded = false }
        }
        .onChange(of: model.lastSample?.date) { _ in
            guard let sample = model.lastSample else { return }
            updateGuidanceExpiry(sample: sample)
            if let lat = sample.latitude, let lon = sample.longitude {
                kakaoSafety.startIfNeeded(nativeKey: model.kakaoNativeKey)
                speedLimit.update(lat: lat, lon: lon)
                speedCamera.update(lat: lat, lon: lon, speedKmh: sample.speedKmh,
                                   roadLimitKmh: speedLimit.limitKmh,
                                   overSpeedFactor: overSpeedFactorValue)
                if let destination = latestDestination(),
                   guidanceExpiredGroupId != destination.groupId.uuidString,
                   resumePrompt == nil {
                    routeGuide.update(lat: lat, lon: lon, destinationName: destination.placeName,
                                      destLat: destination.latitude, destLon: destination.longitude,
                                      apiKey: model.kakaoKey, dataGoKrKey: dataGoKrKey)
                } else {
                    routeGuide.clear()
                }
            }
            #if canImport(ActivityKit)
            liveActivity.update(sample: sample, speedLimit: speedLimit.limitKmh,
                                guide: routeGuide.guide,
                                camera: cameraAlerts ? (kakaoSafety.alert ?? speedCamera.alert) : nil)
            #endif
        }
    }

    // MARK: 상단 상태

    private var statusLine: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(model.lastSample != nil ? DriveTheme.green : Color.white.opacity(0.25))
                .frame(width: 6, height: 6)
            Text("\(model.statusText) · \(model.isRecordingTrip ? "구간 기록 중" : "대기 중")")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DriveTheme.textSecondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            if let limit = speedLimit.limitKmh {
                Text("제한 \(limit)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DriveTheme.textTertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 목적지 / 경로 안내 카드

    @ViewBuilder
    private var destinationCard: some View {
        if let guide = routeGuide.guide {
            guideDestinationCard(guide)
        } else if guidanceExpiredGroupId.isEmpty,
                  let sample = model.lastSample, let destination = sample.routeDestination {
            routeDestinationCard(destination, sample: sample)
        } else {
            emptyDestinationCard
        }
    }

    private func guideDestinationCard(_ guide: RouteGuide) -> some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.28)) {
                    routePanelExpanded.toggle()
                }
                if routePanelExpanded {
                    routeGuide.refreshRestStatus(dataGoKrKey: dataGoKrKey)
                }
            } label: {
                VStack(spacing: 0) {
                    HStack(alignment: .center, spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .fill(Color.white.opacity(0.18))
                            Image(systemName: guidanceIcon(guide.nextGuidance))
                                .font(.system(size: 24, weight: .bold))
                                .foregroundStyle(Color.white)
                        }
                        .frame(width: 51, height: 51)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(distanceText(guide.nextDistanceM))
                                .font(.system(size: 29, weight: .heavy))
                                .foregroundStyle(Color.white)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                            Text(guide.nextGuidance)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Color.white.opacity(0.85))
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }

                        Spacer(minLength: 4)

                        if !guide.secondGuidance.isEmpty {
                            secondTurnBlock(guide)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 18)
                    .frame(maxWidth: .infinity)
                    .background(DriveTheme.blue)

                    HStack(spacing: 8) {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.65))
                            .rotationEffect(.degrees(routePanelExpanded ? 180 : 0))
                        Text(guide.destinationName)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Text(routePanelExpanded ? "접기" : "상세")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.55))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text("\(arrivalText(guide.durationSec / 60)) 도착 · \(String(format: "%.1f km", guide.remainingM / 1000))")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .layoutPriority(1)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)
                    .frame(maxWidth: .infinity)
                    .background(DriveTheme.card)
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)

            if routePanelExpanded {
                routeDetailPanel(guide)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    /// 파란 박스 오른쪽에 한 단계 작게 붙는 그다음 안내.
    private func secondTurnBlock(_ guide: RouteGuide) -> some View {
        HStack(spacing: 7) {
            Image(systemName: guidanceIcon(guide.secondGuidance))
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(Color.white)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 0) {
                Text(distanceText(guide.secondDistanceM))
                    .font(.system(size: 15, weight: .heavy))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                Text(guide.secondGuidance)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.8))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .frame(maxWidth: 148, alignment: .leading)
        .background(Color.white.opacity(0.14))
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    // MARK: 경로 상세 (분기 지점 · 휴게소 · 충전기)
    /// 휴게소 안내는 그대로 두고, 그 외에는 실제로 방향 선택이 필요한
    /// 분기 지점만 남겨 목록이 너무 길어지지 않게 한다.
    /// 같은 지점의 중복 안내는 첫 항목만 보여 준다.
    private func detailTimelineItems(_ guide: RouteGuide) -> [RouteTimelineItem] {
        let branchWords = ["분기", "JC", "IC", "나들목", "갈림", "진출", "출구",
                           "교차로", "삼거리", "사거리", "오거리",
                           "좌회전", "우회전", "유턴", "로터리"]
        var seenTitles = Set<String>()
        return guide.timeline.filter { item in
            let text = item.title + " " + item.subtitle
            // 휴게소는 충전기 정보까지 기존 표시 그대로 유지한다.
            if item.kind != .restArea {
                guard item.kind == .junction else { return false }
                guard branchWords.contains(where: { text.contains($0) }) else { return false }
            }
            let key = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard seenTitles.insert(key).inserted else { return false }
            return true
        }
    }

    private func routeDetailPanel(_ guide: RouteGuide) -> some View {
        let items = detailTimelineItems(guide)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("경로 상세")
                    .font(.system(size: 13, weight: .heavy))
                    .foregroundStyle(DriveTheme.textPrimary)
                Spacer(minLength: 8)
                if !guide.restInfoNote.isEmpty {
                    Text(guide.restInfoNote)
                        .font(.system(size: 10))
                        .foregroundStyle(DriveTheme.textTertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 8)

            if items.isEmpty {
                Text("경로를 받아오면 분기점과 휴게소가 여기에 보여요")
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textSecondary)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
            } else {
                VStack(spacing: 0) {
                    ForEach(items) { item in
                        routeTimelineRow(item)
                        if item.id != items.last?.id {
                            Rectangle()
                                .fill(DriveTheme.stroke)
                                .frame(height: 1)
                                .padding(.leading, 56)
                        }
                    }
                }
                .padding(.bottom, 4)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    HStack(spacing: 3) {
                        ChargerTypeBadge(connector: .nacs, count: nil)
                        Text("NACS")
                    }
                    HStack(spacing: 3) {
                        ChargerTypeBadge(connector: .combo, count: nil)
                        Text("DC콤보")
                    }
                    Text("사용가능/전체")
                    Spacer(minLength: 0)
                }
                if dataGoKrKey.trimmingCharacters(in: .whitespaces).isEmpty {
                    Text("설정에서 공공데이터포털 키를 넣으면 휴게소별 실시간 충전 기수가 나와요")
                }
            }
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(DriveTheme.textTertiary)
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 14)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DriveTheme.card)
        .id("routeDetail")
    }

    private func routeTimelineRow(_ item: RouteTimelineItem) -> some View {
        let isRestArea = item.kind == .restArea
        return HStack(alignment: .center, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isRestArea ? DriveTheme.green.opacity(0.16) : Color.white.opacity(0.06))
                Image(systemName: isRestArea ? "cup.and.saucer.fill"
                                             : guidanceIcon(item.title + " " + item.subtitle))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(isRestArea ? DriveTheme.green : DriveTheme.textSecondary)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(item.title)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(DriveTheme.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(distanceText(item.distanceM))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DriveTheme.textSecondary)
                        .lineLimit(1)
                }
                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(DriveTheme.textSecondary)
                        .lineLimit(1)
                }
                if let area = item.restArea {
                    RestAreaChargerBadges(chargers: area.chargers)
                        .padding(.top, 1)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func routeDestinationCard(_ destination: String, sample: VehicleSample) -> some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(Color.white.opacity(0.18))
                Image(systemName: "location.north.fill")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Color.white)
            }
            .frame(width: 46, height: 46)
            VStack(alignment: .leading, spacing: 2) {
                Text(destination)
                    .font(.system(size: 19, weight: .heavy))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    if let km = sample.routeKmToArrival {
                        Text(String(format: "%.1f km 남음", km))
                    }
                    if let minutes = sample.routeMinutesToArrival {
                        Text("\(arrivalText(minutes)) 도착")
                    }
                    if let energy = sample.routeEnergyAtArrival {
                        Text(String(format: "도착 배터리 %.0f%%", energy))
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(Color.white.opacity(0.8))
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DriveTheme.blue)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var emptyDestinationCard: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(DriveTheme.cardRaised)
                Image(systemName: "location.north.fill")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(DriveTheme.textTertiary)
            }
            .frame(width: 42, height: 42)
            VStack(alignment: .leading, spacing: 2) {
                Text("목적지 없음")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(DriveTheme.textPrimary)
                Text("목적지 탭에서 보내면 안내가 여기에 떠요")
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DriveTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // MARK: 속도 게이지 — TesDrive 스타일 파워·회생제동
    //
    // 12시 방향에서 출발해 가속은 시계방향 파란 호, 회생제동은 반시계방향 초록 호로 찬다.
    // powerKw가 없으면(차량 미연결·미지원) 예전처럼 속도만으로 파란 호를 채운다.

    /// 한쪽으로 차오르는 호의 최대 비율 (원의 30%). 기준을 더 키우면 살짝 넘어갈 수 있다.
    private var gaugeSweep: Double { 0.30 }

    private func gauge(sample: VehicleSample?) -> some View {
        let speed = sample?.speedKmh ?? 0
        let over = sample.map(isOverLimit) ?? false
        let power = sample?.powerKw
        let driveFraction: Double
        let regenFraction: Double
        if let power {
            driveFraction = power > 0 ? min(Double(power) / 200.0, 1) : 0
            regenFraction = power < 0 ? min(Double(-power) / 80.0, 1) : 0
        } else {
            driveFraction = min(max(speed / 200.0, 0), 1)
            regenFraction = 0
        }
        return ZStack {
            Circle()
                .stroke(Color.white.opacity(0.10), style: StrokeStyle(lineWidth: 13, lineCap: .round))
            // 12시 기준 눈금
            Capsule()
                .fill(Color.white.opacity(0.30))
                .frame(width: 2, height: 9)
                .frame(maxHeight: .infinity, alignment: .top)
            // 가속: 12시에서 시계방향 (과속이면 빨강)
            if driveFraction > 0 {
                Circle()
                    .trim(from: 0, to: max(driveFraction * gaugeSweep, 0.012))
                    .stroke(over ? DriveTheme.red : DriveTheme.blue,
                            style: StrokeStyle(lineWidth: 13, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            // 회생제동: 12시에서 반시계방향 (좌우를 뒤집어 같은 기준점에서 반대로 차오른다)
            if regenFraction > 0 {
                Circle()
                    .trim(from: 0, to: max(regenFraction * gaugeSweep, 0.012))
                    .stroke(DriveTheme.green, style: StrokeStyle(lineWidth: 13, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .scaleEffect(x: -1, y: 1)
            }
            VStack(spacing: 2) {
                HStack(spacing: 20) {
                    ForEach(["P", "R", "N", "D"], id: \.self) { gear in
                        Text(gear)
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(gearLabel(sample) == gear ? DriveTheme.green : Color.white.opacity(0.28))
                    }
                }
                Text("\(Int(speed))")
                    .font(.system(size: 101, weight: .heavy))
                    .foregroundStyle(over ? DriveTheme.red : Color.white)
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                Text("km/h")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DriveTheme.textSecondary)
                if let power, sample != nil {
                    powerBadge(power, over: over)
                        .padding(.top, 3)
                }
            }
            .padding(.horizontal, 24)
            // 제한속도 표시는 단속 구간에 들어갔을 때만 속도 우측 하단에 붙인다.
            if cameraAlerts,
               let camera = kakaoSafety.alert ?? speedCamera.alert,
               let limit = camera.limitKmh {
                VStack(spacing: 0) {
                    Text("\(limit)").font(.system(size: 20, weight: .heavy))
                    Text("제한").font(.system(size: 10, weight: .bold))
                }
                .foregroundStyle(Color.white)
                .frame(width: 49, height: 49)
                .background(Circle().fill(DriveTheme.red))
                .overlay(Circle().stroke(Color.white, lineWidth: 2.5))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(.trailing, 16).padding(.bottom, 30)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        // 속도계 지름을 약 10% 줄여 상단 경로 안내에 공간을 넘긴다.
        .padding(.horizontal, 27)
    }

    /// 속도 아래에 붙는 작은 파워 배지. 회생제동은 초록 -kW, 가속은 파랑 +kW.
    private func powerBadge(_ power: Int, over: Bool) -> some View {
        let color: Color
        let label: String
        let value: String
        if power < 0 {
            color = DriveTheme.green
            label = "회생"
            value = "\(power) kW"
        } else if power > 0 {
            color = over ? DriveTheme.red : DriveTheme.blue
            label = "가속"
            value = "+\(power) kW"
        } else {
            color = DriveTheme.textSecondary
            label = "주행"
            value = "0 kW"
        }
        return HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 5, height: 5)
            Text(value)
                .font(.system(size: 12, weight: .heavy))
                .foregroundStyle(color)
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(DriveTheme.textTertiary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.14))
        .clipShape(Capsule())
    }

    // MARK: 배터리 · 주행가능

    private func batteryRow(_ sample: VehicleSample) -> some View {
        let percent = sample.batteryPercent ?? 0
        let low = percent <= 20
        let barColor = low ? DriveTheme.orange : DriveTheme.green
        return HStack(spacing: 0) {
            VStack(spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    Text(sample.batteryPercent.map { "\($0)%" } ?? "-")
                        .font(.system(size: 38, weight: .heavy))
                        .foregroundStyle(low ? DriveTheme.orange : Color.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    HStack(spacing: 3) {
                        ForEach(0..<5, id: \.self) { index in
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(index < Int(ceil(Double(percent) / 20))
                                      ? barColor : Color.white.opacity(0.14))
                                .frame(width: 7, height: 26)
                        }
                    }
                }
                Text("배터리")
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textSecondary)
            }
            .frame(maxWidth: .infinity)

            Rectangle()
                .fill(DriveTheme.stroke)
                .frame(width: 1, height: 58)

            VStack(spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(sample.rangeKm.map { String(format: "%.0f", $0) } ?? "-")
                        .font(.system(size: 38, weight: .heavy))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text("km")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(DriveTheme.textSecondary)
                }
                Text("주행가능")
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textSecondary)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.vertical, 6)
    }

    // MARK: 이번 구간 · 주행 시간 · 누적거리

    private func tripSummaryCard(_ sample: VehicleSample) -> some View {
        HStack(spacing: 0) {
            summaryItem(value: lastTripDistance, label: "이번 구간")
            Rectangle().fill(DriveTheme.stroke).frame(width: 1, height: 34)
            summaryItem(value: lastTripDuration, label: "주행 시간")
            Rectangle().fill(DriveTheme.stroke).frame(width: 1, height: 34)
            summaryItem(value: odometerText(sample), label: "누적거리")
        }
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .background(DriveTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func summaryItem(value: String, label: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.system(size: 15, weight: .heavy))
                .foregroundStyle(DriveTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(DriveTheme.textSecondary)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: 단속 카메라 카드

    private func cameraCard(_ camera: CameraAlert) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(Color.white.opacity(0.2))
                Image(systemName: "camera.fill")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(Color.white)
            }
            .frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(camera.name) \(distanceText(camera.distanceM)) 앞")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                if let limit = camera.limitKmh {
                    Text(camera.isOverSpeed ? "제한속도 \(limit) 초과 — 속도를 줄이세요" : "제한속도 \(limit)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.85))
                }
                if let avg = camera.sectionAvgSpeedKmh {
                    Text("구간 평균속도 \(avg) km/h")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.white.opacity(0.85))
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(camera.isOverSpeed ? DriveTheme.red : DriveTheme.orange)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: 기록 시작/중지

    private var loggingButton: some View {
        let disabled = model.vin.isEmpty && !model.isLogging
        return Button {
            model.toggleLogging()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: model.isLogging ? "stop.circle.fill" : "play.circle.fill")
                    .font(.system(size: 16, weight: .bold))
                Text(model.isLogging ? "기록 중지" : "기록 시작")
                    .font(.system(size: 15, weight: .bold))
            }
            .foregroundStyle(model.isLogging ? DriveTheme.red : Color.white)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(DriveTheme.cardRaised)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
    }

    private var emptyCard: some View {
        VStack(spacing: 6) {
            Text("아직 차량 데이터가 없습니다")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(DriveTheme.textSecondary)
            Text("설정에서 VIN과 키를 등록하고 기록을 시작하면 속도·배터리가 표시돼요")
                .font(.system(size: 12))
                .foregroundStyle(DriveTheme.textTertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
        .background(DriveTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var footer: some View {
        VStack(spacing: 4) {
            if model.vin.isEmpty {
                Text("설정 탭에서 VIN과 키를 등록하면 기록이 시작돼요")
            } else if !kakaoSafety.statusText.isEmpty {
                Text(kakaoSafety.statusText)
            } else if model.kakaoNativeKey.isEmpty {
                Text("카카오 단속 안내는 설정에서 네이티브 앱 키를 넣으면 켜져요. 지금은 지도 데이터로 안내 중이에요.")
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(DriveTheme.textTertiary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    // MARK: 값 계산

    private var overSpeedFactorValue: Double {
        1 + Double(max(0, overSpeedPercent)) / 100
    }

    private var lastLeg: TripLeg? {
        model.legs.max { $0.startAt < $1.startAt }
    }

    private var lastTripDistance: String {
        guard let leg = lastLeg else { return "-" }
        return String(format: "%.1f km", leg.distanceKm)
    }

    private var lastTripDuration: String {
        guard let leg = lastLeg else { return "-" }
        let seconds = max(0, Int(leg.endAt.timeIntervalSince(leg.startAt)))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private func odometerText(_ sample: VehicleSample) -> String {
        guard let km = sample.odometerKm else { return "-" }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 1
        formatter.maximumFractionDigits = 1
        formatter.locale = Locale(identifier: "ko_KR")
        return formatter.string(from: NSNumber(value: km)) ?? String(format: "%.1f", km)
    }

    private func gearLabel(_ sample: VehicleSample?) -> String {
        sample?.gear.label ?? "-"
    }

    /// P 상태가 5분 이상 이어지면 경로 안내를 지우고, 다시 출발할 때 이어서 안내할지 묻는다.
    private func updateGuidanceExpiry(sample: VehicleSample) {
        let destination = latestDestination()
        if sample.gear == .park {
            if guidanceParkedAt == 0 { guidanceParkedAt = sample.date.timeIntervalSince1970 }
            if sample.date.timeIntervalSince1970 - guidanceParkedAt >= 300,
               let destination,
               guidanceExpiredGroupId != destination.groupId.uuidString {
                guidanceExpiredGroupId = destination.groupId.uuidString
                routeGuide.clear()
            }
        } else if sample.gear.isDriving {
            let parkedLongEnough = guidanceParkedAt > 0 &&
                sample.date.timeIntervalSince1970 - guidanceParkedAt >= 300
            if parkedLongEnough, let destination,
               guidanceExpiredGroupId == destination.groupId.uuidString,
               guidanceResumeDismissedGroupId != destination.groupId.uuidString,
               resumePrompt == nil {
                resumePrompt = destination
            }
            guidanceParkedAt = 0
        }
        // 새 목적지를 보내면 이전 만료 상태는 적용하지 않는다.
        if let destination, !guidanceExpiredGroupId.isEmpty,
           guidanceExpiredGroupId != destination.groupId.uuidString {
            guidanceExpiredGroupId = ""
            guidanceResumeDismissedGroupId = ""
            resumePrompt = nil
        }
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
        return speed > Double(limit) * overSpeedFactorValue
    }

    private func arrivalText(_ minutes: Double) -> String {
        let date = Date().addingTimeInterval(minutes * 60)
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}
