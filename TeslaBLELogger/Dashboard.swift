import SwiftUI
import UIKit
#if canImport(ActivityKit)
import ActivityKit
#endif

/// 현재 도로 제한속도 조회 (OpenStreetMap Overpass, 무료).
/// 단속 카메라 안내는 Guidance.swift의 SpeedCameraService가 담당한다.
@MainActor
final class SpeedLimitService: ObservableObject {
    /// PiP 타이머가 대시보드 뷰 없이 직접 읽을 수 있게 공유한다.
    static let shared = SpeedLimitService()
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
/// 다른 앱 위 표시(Live Activity) 관리자.
/// 예전에는 DashboardView 구조체 안에 있어서 화면이 다시 그려질 때마다
/// activity 참조가 끊길 수 있었고, P에서는 시작 자체를 안 했으며,
/// 시작 실패를 try?로 조용히 버려서 이유를 알 수 없었다.
/// 이제 싱글턴으로 두고 목적지 전송 성공/주행 시작 양쪽에서 시작을 시도하며,
/// 실패 이유는 로그와 설정 화면 상태에 남긴다.
@MainActor
final class LiveActivityManager: ObservableObject {
    static let shared = LiveActivityManager()
    @Published private(set) var statusText = "아직 시작 안 함"
    var onLog: ((String) -> Void)?

    private var activity: Activity<DriveLogActivityAttributes>?
    private var lastUpdate: Date = .distantPast
    private var lastAlertKey = ""
    private var lastState: DriveLogActivityAttributes.ContentState?
    private var destinationName = ""
    private var parkedSince: Date?
    /// 차가 마지막으로 목적지를 들고 있던 시각. 차에서 목적지가 사라졌는지(도착·안내 종료)를
    /// 판단해 잠금화면 목적지를 지우는 데 쓴다. 앱 화면이 다른 탭·백그라운드에 있어도
    /// AppModel이 매 샘플마다 update를 불러 주므로 여기서 스스로 맞춘다.
    private var carDestinationSeenAt: Date?
    /// 차 목적지가 비어 보이기 시작한 시각(한두 샘플만 비는 경우를 넘기려고).
    private var carDestinationMissingSince: Date?
    /// 목적지를 보낸 시각. 보낸 직후에는 차가 아직 이전 목적지를 들고 있을 수 있어,
    /// 잠금화면 목적지 이름을 차 값으로 바로 덮어쓰지 않는다.
    private var sentAt: Date?
    private var lastLoggedBlock = ""

    /// 잠금화면에 목적지(또는 안내 문구)가 떠 있는지. 불필요한 갱신·정리를 건너뛰는 데 쓴다.
    var hasDestination: Bool {
        !destinationName.isEmpty
            || !(lastState?.destination ?? "").isEmpty
            || !(lastState?.nextGuidance ?? "").isEmpty
    }

    private func log(_ message: String) { onLog?(message) }
    private func logBlockOnce(_ key: String, _ message: String) {
        statusText = message
        guard lastLoggedBlock != key else { return }
        lastLoggedBlock = key
        log("라이브 액티비티: \(message)")
    }

    /// 목적지 전송 성공·설정 테스트처럼 앱이 앞에 있을 때 시작한다.
    /// Live Activity는 백그라운드에서 새로 시작할 수 없어서 이 시점이 중요하다.
    func start(destination: String, sample: VehicleSample?, reason: String) {
        if !destination.isEmpty { destinationName = destination }
        parkedSince = nil
        // 새 목적지를 보냈으니 차 목적지 관측도 새로 시작한다.
        carDestinationSeenAt = nil
        carDestinationMissingSince = nil
        sentAt = Date()
        var state = lastState ?? DriveLogActivityAttributes.ContentState(
            speedKmh: 0, gear: "-", batteryPercent: 0, rangeKm: 0,
            destination: destinationName, minutesToArrival: 0, kmToArrival: 0,
            speedLimitKmh: 0)
        if let sample { state = merged(state: state, sample: sample) }
        if !destinationName.isEmpty { state.destination = destinationName }
        ensure(state: state, reason: reason, force: true)
    }

    func update(sample: VehicleSample, speedLimit: Int?, guide: RouteGuide?, camera: CameraAlert?) {
        // 차가 목적지를 들고 있으면 잠금화면 목적지는 차 기준으로 맞춘다.
        // (앱이 보낸 이름과 달라도, 지금 실제로 안내 중인 목적지가 맞다)
        if let guide, !guide.destinationName.isEmpty {
            destinationName = guide.destinationName
        } else if let route = sample.routeDestination,
                  !route.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  sentAt.map({ Date().timeIntervalSince($0) >= Self.destinationAdoptGrace }) ?? true {
            destinationName = route
        }
        // 차가 목적지를 들고 있다가(한 번이라도 확인) 유예 뒤에 사라졌으면(도착·안내 종료)
        // 잠금화면에 남은 목적지·안내 문구도 바로 지운다. 앱 화면이 떠 있지 않아도
        // 여기서 매 샘플 확인하므로, 예전 목적지가 잠금화면에 남지 않는다.
        if updateCarDestinationObservation(sample: sample) {
            clearDestination(reason: "차 목적지 사라짐")
            return
        }
        var state = merged(state: lastState, sample: sample)
        if let speedLimit { state.speedLimitKmh = speedLimit }
        if let guide {
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            state.destination = guide.destinationName
            state.minutesToArrival = Int(guide.durationSec / 60)
            state.kmToArrival = guide.remainingM / 1000
            state.nextGuidance = guide.nextGuidance
            state.nextDistanceM = Int(guide.nextDistanceM)
            state.arrivalTimeText = f.string(from: Date().addingTimeInterval(guide.durationSec))
        }
        if let camera {
            state.cameraName = camera.name
            state.cameraDistanceM = Int(camera.distanceM)
            state.cameraLimitKmh = camera.limitKmh ?? 0
            state.cameraOverSpeed = camera.isOverSpeed
            state.cameraIsSection = camera.isSection
            state.cameraIsBackward = camera.isBackward
            state.cameraSectionAvgKmh = camera.sectionAvgSpeedKmh ?? 0
            state.cameraSectionRemainM = camera.sectionRemainM ?? 0
        } else if camera == nil, guide != nil {
            state.cameraName = ""; state.cameraDistanceM = 0
            state.cameraLimitKmh = 0; state.cameraOverSpeed = false
            state.cameraIsSection = false; state.cameraIsBackward = false
            state.cameraSectionAvgKmh = 0
            state.cameraSectionRemainM = 0
        }
        if !destinationName.isEmpty, state.destination.isEmpty {
            state.destination = destinationName
        }
        // 방어: 앱 쪽 안내가 끝났거나(만료·안내 종료) 목적지가 없는데 예전 안내 문구·
        // 도착 시각·남은 거리가 lastState에 남아 잠금화면에 계속 보이는 일을 막는다.
        // 차가 알려 주는 목적지(routeDestination)가 있으면 destinationName이 채워지므로
        // 여기서는 지우지 않는다.
        if guide == nil, destinationName.isEmpty {
            state.nextGuidance = ""
            state.nextDistanceM = 0
            state.arrivalTimeText = ""
            state.minutesToArrival = 0
            state.kmToArrival = 0
        }

        if sample.gear == .park {
            // 목적지가 있으면 P에서도 바로 지우지 않는다. 전송 직후 홈으로 나가도
            // 떠 있어야 하고, 5분 이상 주차하면 그때 종료한다.
            if destinationName.isEmpty {
                end(reason: "P·목적지 없음")
            } else {
                if parkedSince == nil { parkedSince = Date() }
                if let parkedSince, Date().timeIntervalSince(parkedSince) >= 300 {
                    destinationName = ""
                    end(reason: "P 5분 경과")
                    return
                }
                ensure(state: state, reason: "목적지 유지 중", force: false)
            }
            return
        }
        if sample.gear.isDriving { parkedSince = nil }
        // Live Activity 갱신 예산 보호: 평소 4초 간격, 단속 경고 변화는 즉시.
        let alertKey = "\(state.cameraName)|\(state.cameraOverSpeed)|\(state.cameraIsSection)|\(state.cameraIsBackward)|\(state.cameraSectionAvgKmh)|\(state.nextGuidance)"
        let urgent = alertKey != lastAlertKey
        guard activity == nil || urgent || Date().timeIntervalSince(lastUpdate) >= 4 else { return }
        lastAlertKey = alertKey
        ensure(state: state, reason: sample.gear.isDriving ? "주행 중" : "차량 데이터", force: activity == nil)
    }

    private func merged(state: DriveLogActivityAttributes.ContentState?,
                        sample: VehicleSample) -> DriveLogActivityAttributes.ContentState {
        var state = state ?? DriveLogActivityAttributes.ContentState(
            speedKmh: 0, gear: "-", batteryPercent: 0, rangeKm: 0,
            destination: "", minutesToArrival: 0, kmToArrival: 0, speedLimitKmh: 0)
        state.speedKmh = Int(DriveLiveState.shared.displaySpeedKmh ?? sample.speedKmh
                             ?? Double(state.speedKmh))
        state.gear = sample.gear.label
        if let battery = sample.batteryPercent { state.batteryPercent = battery }
        if let range = sample.rangeKm { state.rangeKm = Int(range) }
        if state.destination.isEmpty, let route = sample.routeDestination {
            state.destination = route
        }
        if let minutes = sample.routeMinutesToArrival { state.minutesToArrival = Int(minutes) }
        if let km = sample.routeKmToArrival { state.kmToArrival = km }
        return state
    }

    /// 차 목적지 관측을 갱신하고, 차에서 목적지가 사라져 잠금화면 목적지를 지워야 하면 true.
    /// 차가 activeRouteDestination을 아예 주지 않는 경우(한 번도 확인 못 함)와
    /// 주행 데이터를 못 받은 샘플(기어 unknown)로는 끄지 않는다.
    private func updateCarDestinationObservation(sample: VehicleSample) -> Bool {
        let now = Date()
        if let route = sample.routeDestination,
           !route.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            carDestinationSeenAt = now
            carDestinationMissingSince = nil
            return false
        }
        guard sample.gear != .unknown, let seenAt = carDestinationSeenAt, hasDestination else {
            return false
        }
        if carDestinationMissingSince == nil { carDestinationMissingSince = now }
        guard now.timeIntervalSince(seenAt) >= Self.carDestinationGrace,
              let missingSince = carDestinationMissingSince,
              now.timeIntervalSince(missingSince) >= Self.carDestinationMissingGrace else {
            return false
        }
        carDestinationSeenAt = nil
        carDestinationMissingSince = nil
        return true
    }

    /// 차 목적지가 사라졌다고 보기까지 기다리는 시간(목적지를 보낸 직후 반영 지연 고려).
    private static let carDestinationGrace: TimeInterval = 30
    /// 목적지를 보낸 직후 이 시간 동안은 잠금화면 목적지 이름을 앱이 보낸 이름으로 둔다
    /// (차가 아직 이전 목적지를 들고 있어도 방금 보낸 목적지가 보이게).
    private static let destinationAdoptGrace: TimeInterval = 30
    /// 차 목적지가 비어 보여도 이 시간까지는 기다린다(한두 샘플 공백으로 끄지 않기).
    private static let carDestinationMissingGrace: TimeInterval = 10

    private func ensure(state: DriveLogActivityAttributes.ContentState, reason: String, force: Bool) {
        guard #available(iOS 16.1, *) else {
            logBlockOnce("ios", "iOS 16.1 이상에서만 표시돼요")
            return
        }
        // 앱 재실행·화면 재생성 뒤에도 이미 떠 있는 활동을 이어받는다.
        if activity == nil {
            activity = Activity<DriveLogActivityAttributes>.activities.first {
                $0.activityState == .active || $0.activityState == .stale
            }
            if activity != nil { log("라이브 액티비티: 기존 표시 이어받음") }
        }
        lastState = state
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(15 * 60))
        if let activity {
            lastUpdate = Date()
            Task { await activity.update(content) }
            statusText = "표시 중 (\(reason))"
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            logBlockOnce("disabled", "실시간 현황이 꺼져 있어요. 설정 > 드라이브로그 > 실시간 현황을 허용해 주세요")
            return
        }
        guard UIApplication.shared.applicationState == .active else {
            logBlockOnce("background", "백그라운드에서는 새로 시작할 수 없어요. 앱을 연 상태에서 목적지를 보내면 시작돼요")
            return
        }
        do {
            activity = try Activity.request(
                attributes: DriveLogActivityAttributes(title: "드라이브로그"),
                content: content)
            lastUpdate = Date()
            lastLoggedBlock = ""
            statusText = "표시 중 (\(reason))"
            log("라이브 액티비티: 시작 성공 (\(reason))")
        } catch {
            logBlockOnce("request-\(error.localizedDescription)",
                         "시작 실패: \(error.localizedDescription)")
        }
    }

    /// 앱 화면에서 목적지 안내를 접거나 끝냈을 때 잠금화면 표시에 남은 목적지 흔적을
    /// 함께 지운다. 화면은 안내를 지웠는데 라이브 액티비티에만 예전 목적지·안내 문구가
    /// 남아 엇갈리던 문제를 막는다.
    /// 주차(P) 중이거나 목적지 없이 유지할 필요가 없으면 활동 자체를 바로 종료한다.
    /// 이미 지워진 상태로 다시 불러도(매 샘플 정리) 같은 갱신을 되풀이하지 않는다.
    func clearDestination(reason: String = "목적지 안내 종료") {
        let wasParked = lastState?.gear == "P" || parkedSince != nil
        let hadDestination = hasDestination
        destinationName = ""
        parkedSince = nil
        lastAlertKey = ""
        guard var state = lastState else {
            // 표시 중인데 기억한 상태가 없으면 어중간하게 두지 않고 종료한다.
            if activity != nil { end(reason: reason) }
            return
        }
        // 지울 목적지가 없고 활동도 이미 없으면 아무 일도 하지 않는다.
        guard hadDestination || activity != nil else { return }
        state.destination = ""
        state.nextGuidance = ""
        state.nextDistanceM = 0
        state.arrivalTimeText = ""
        state.minutesToArrival = 0
        state.kmToArrival = 0
        lastState = state
        guard activity != nil else { return }
        if wasParked {
            end(reason: reason)
        } else {
            // 주행 중이면 속도·배터리는 계속 보여 주되 목적지 안내만 비운다.
            ensure(state: state, reason: reason, force: true)
        }
    }

    private func end(reason: String) {
        guard let activity else { return }
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
        self.activity = nil
        lastState = nil
        parkedSince = nil
        statusText = "종료됨 (\(reason))"
        log("라이브 액티비티: 종료 (\(reason))")
    }
}
#endif

// MARK: - 주행 탭 (시안 3: 속도 게이지 · 목적지 안내 · 배터리)

/// 주행 화면을 보는 동안 아이폰 자동 잠금으로 화면이 어두워지지 않게 한다.
/// 0.7.40까지는 isIdleTimerDisabled를 두는 곳이 없어, 아이폰 자동 잠금 시간이
/// 지나면 주행 중에 화면이 꺼졌다. 대시보드가 화면에 떠 있고 앱이 포그라운드일
/// 때만 켜고, 다른 탭·화면으로 옮겨 가거나 백그라운드로 내려가면 바로 되돌린다.
@MainActor
final class ScreenAwakeController {
    static let shared = ScreenAwakeController()

    private var dashboardVisible = false
    private var foreground = true

    func setDashboardVisible(_ visible: Bool) {
        dashboardVisible = visible
        apply()
    }

    func setForeground(_ isForeground: Bool) {
        foreground = isForeground
        apply()
    }

    private func apply() {
        #if canImport(UIKit)
        let disable = dashboardVisible && foreground
        guard UIApplication.shared.isIdleTimerDisabled != disable else { return }
        UIApplication.shared.isIdleTimerDisabled = disable
        #endif
    }
}

struct DashboardView: View {
    @EnvironmentObject var model: AppModel
    /// 앱이 앞에 있는 동안만 자동 잠금을 막기 위해 본다.
    @Environment(\.scenePhase) private var scenePhase
    // 단속·제한속도 서비스는 AppModel이 샘플마다 구동하는 공유 인스턴스를 본다.
    // (백그라운드 PiP 갱신이 대시보드 뷰에 의존하지 않게 하기 위함)
    @ObservedObject private var speedLimit = SpeedLimitService.shared
    @ObservedObject private var speedCamera = SpeedCameraService.shared
    @ObservedObject private var kakaoSafety = KakaoSafetyService.shared
    /// 속도계도 PiP와 같은 공유 상태(GPS 우선 속도)를 본다.
    @ObservedObject private var liveState = DriveLiveState.shared
    /// PiP도 같은 경로 안내를 읽어야 해서 공유 인스턴스를 본다(Guidance.swift).
    @ObservedObject private var routeGuide = RouteGuideService.shared
    #if canImport(ActivityKit)
    private let liveActivity = LiveActivityManager.shared
    #endif
    @AppStorage(DriveSettingsKey.cameraAlerts) private var cameraAlerts = true
    @AppStorage(DriveSettingsKey.overSpeedPercent) private var overSpeedPercent = 10
    @AppStorage(DriveSettingsKey.dataGoKrKey) private var dataGoKrKey = ""
    /// 단속 아이콘 지름은 `CameraIconStyle`의 확정값을 그대로 쓴다(일반 94.2 / 구간 94.0 — 2026-12-17 확정).
    ///
    /// 파란 안내 박스를 펼쳐 경로상 분기점·휴게소 목록을 보는 중인지.
    @State private var routePanelExpanded = false
    /// 단속 경고 깜빡임의 켜짐/꺼짐 토글(애니메이션 반복용).
    @State private var cameraPulseOn = false
    /// 펼친 경로 상세 패널의 목록 영역 최대 높이. 화면 높이의 절반으로 잡아
    /// 하단 탭바 위까지 들어오게 하고, 넘치는 항목은 패널 안에서 스크롤한다.
    /// (펼쳐도 아래 속도계·배터리·하단 카드는 제자리에 있고 그 위를 덮는다)
    private func routeDetailListHeight(_ containerHeight: CGFloat) -> CGFloat {
        min(max(containerHeight * 0.50, 220), 420)
    }
    /// P로 바꾼 시각. 5분이 지나면 경로 안내 표시를 접는다
    /// (앱 재실행 뒤에도 이어지게 저장).
    @AppStorage("guidanceParkedAt") private var guidanceParkedAt = 0.0
    /// 안내 표시를 접어 둔 전송 그룹. 2026-12-18 확정 규칙을 담는다.
    /// - 차에 같은 목적지가 살아 있는 채로 다시 달리면 '이어서 안내할까요?' 팝업 없이
    ///   묻지 않고 바로 이어서 안내한다.
    /// - 차에서 목적지가 사라졌으면(도착·안내 종료) 앱 안내도 끝난 상태로 두고 되살리지 않는다.
    /// 0.7.54까지 쓰던 `guidanceExpiredGroupId`·`guidanceResumeDismissedGroupId`와
    /// '이어서 안내할까요?' 팝업을 이 값 하나로 대신한다.
    @AppStorage("guidanceHeldGroupId") private var guidanceHeldGroupId = ""
    /// 차가 이 그룹의 목적지를 실제로 들고 있는 것을 한 번이라도 확인한 그룹.
    /// 차가 activeRouteDestination을 아예 주지 않는 경우까지 '목적지 소실'로 오판해
    /// 앱 안내를 끄지 않도록, 확인된 그룹에만 소실 규칙을 적용한다.
    @AppStorage("guidanceCarConfirmedGroupId") private var guidanceCarConfirmedGroupId = ""
    /// 차 목적지가 비어 보이기 시작한 시각. 한두 샘플만 비어 오는 경우에
    /// 바로 안내를 끄지 않으려고 잠깐 센다.
    @State private var carDestinationMissingSince: Date?
    /// 안내를 마지막으로 갱신한 시각과 그 전송 그룹. 앱이 꺼진 사이에도
    /// 오래된 안내인지 판단하려고 저장한다.
    @AppStorage("guidanceUpdatedAt") private var guidanceUpdatedAt = 0.0
    @AppStorage("guidanceGroupId") private var guidanceGroupId = ""
    /// 사용자가 '안내 종료'를 눌러 끝낸 전송 그룹. 차에 같은 목적지가 살아 있어도
    /// 새 목적지를 보낼 때까지 다시 이어서 안내하지 않는다.
    @AppStorage("guidanceEndedGroupId") private var guidanceEndedGroupId = ""
    /// 계기판 화면 ↔ 내비 모드. 주행 탭을 열면 마지막에 보던 화면으로 시작한다.
    @AppStorage("naviMode") private var naviMode = false
    /// 주행 화면 스타일: 원형 게이지(classic) ↔ 미니멀(minimal).
    @AppStorage(DriveSettingsKey.driveUIStyle) private var driveUIStyleRaw = DriveUIStyle.classic.rawValue
    /// 미니멀 UI 단속 아이콘 확정값(0.7.69): 지름 94pt, 오프셋 (0, 0), 이동 애니메이션 0.45초.
    private let minimalCameraDiameter: CGFloat = 94
    private let minimalCameraOffsetX: CGFloat = 0
    private let minimalCameraOffsetY: CGFloat = 0
    private let minimalCameraAnimDuration: Double = 0.45

    private var isMinimalStyle: Bool {
        driveUIStyleRaw == DriveUIStyle.minimal.rawValue
    }

    var body: some View {
        ZStack {
            DriveTheme.background.ignoresSafeArea()
            if naviMode {
                naviModeContent
            } else {
                dashboardContent
            }
        }
        .environment(\.colorScheme, .dark)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            // 주행 화면을 보는 동안에는 자동 잠금으로 화면이 어두워지지 않게 한다.
            ScreenAwakeController.shared.setForeground(scenePhase == .active)
            ScreenAwakeController.shared.setDashboardVisible(true)
            // 앱을 새로 켰을 때 밤사이 남은 안내부터 정리한다. 차량 연결을
            // 기다리지 않으므로 어제 목적지가 상단에 다시 뜨지 않는다.
            expireStaleGuidanceIfNeeded(now: Date(), gear: model.lastSample?.gear)
        }
        .onDisappear {
            // 다른 탭·화면으로 옮겨 가면 배터리를 아끼도록 바로 되돌린다.
            ScreenAwakeController.shared.setDashboardVisible(false)
        }
        .onChange(of: scenePhase) { phase in
            // 백그라운드로 내려가면 끄고, 다시 앞으로 나오면 다시 켠다.
            ScreenAwakeController.shared.setForeground(phase == .active)
        }
        .onChange(of: routeGuide.guide == nil) { isNil in
            // 경로 안내가 끊기면 펼친 상세도 같이 접는다.
            if isNil { routePanelExpanded = false }
        }
        .onChange(of: model.lastPhoneLocation?.timestamp) { _ in
            // BLE 샘플이 멈춰도 폰 GPS로 경로안내가 계속 전진하게 한다.
            // 목적지 판정(차 목적지 대조·접힘)은 마지막 샘플 기준 그대로 쓴다.
            guard let location = model.lastPhoneLocation,
                  location.horizontalAccuracy >= 0, location.horizontalAccuracy <= 100,
                  let destination = guidedDestination(sample: model.lastSample),
                  guidanceHeldGroupId != destination.groupId.uuidString else { return }
            routeGuide.update(lat: location.coordinate.latitude,
                              lon: location.coordinate.longitude,
                              destinationName: destination.placeName,
                              destLat: destination.latitude, destLon: destination.longitude,
                              apiKey: model.kakaoKey, dataGoKrKey: dataGoKrKey)
            guidanceGroupId = destination.groupId.uuidString
            guidanceUpdatedAt = location.timestamp.timeIntervalSince1970
        }
        .onChange(of: model.lastSample?.date) { _ in
            guard let sample = model.lastSample else { return }
            updateGuidanceExpiry(sample: sample)
            if let lat = sample.latitude, let lon = sample.longitude {
                // 카카오 단속·제한속도·OSM 카메라는 AppModel.onSample이 구동한다.
                // 차가 다른 목적지를 들고 있으면 guidedDestination이 nil을 돌려준다(정리).
                // 접어 둔 그룹은 updateGuidanceExpiry가 차 목적지 생존을 확인해 풀어 준 뒤에만
                // 다시 안내한다(팝업 없이 이어서).
                if let destination = guidedDestination(sample: sample),
                   guidanceHeldGroupId != destination.groupId.uuidString {
                    routeGuide.update(lat: lat, lon: lon, destinationName: destination.placeName,
                                      destLat: destination.latitude, destLon: destination.longitude,
                                      apiKey: model.kakaoKey, dataGoKrKey: dataGoKrKey)
                    guidanceGroupId = destination.groupId.uuidString
                    guidanceUpdatedAt = sample.date.timeIntervalSince1970
                } else if routeGuide.guide != nil {
                    routeGuide.clear()
                }
            }
            #if canImport(ActivityKit)
            liveActivity.update(sample: sample, speedLimit: speedLimit.limitKmh,
                                guide: routeGuide.guide,
                                camera: activeCamera)
            #endif
        }
    }

    // MARK: 계기판 ↔ 내비 모드

    /// 내비 모드 화면(지도 + HUD + 하단 콤팩트 바). 상단 상태줄은 계기판과 같은 것을 쓴다.
    private var naviModeContent: some View {
        let sample = model.lastSample
        let guide = routeGuide.guide
        let destination = latestDestination()
        return VStack(spacing: 8) {
            statusLine
                .padding(.horizontal, 18)
                .padding(.top, 6)
            NaviModeView(
                guide: guide,
                destinationName: guide?.destinationName
                    ?? (sample?.routeDestination ?? destination?.placeName ?? ""),
                destinationLatitude: destination?.latitude,
                destinationLongitude: destination?.longitude,
                currentLatitude: model.lastPhoneLocation?.coordinate.latitude ?? sample?.latitude,
                currentLongitude: model.lastPhoneLocation?.coordinate.longitude ?? sample?.longitude,
                camera: activeCamera,
                limitKmh: limitSignKmh,
                cameraAheadM: activeCamera.map {
                    $0.isSection
                        ? Double($0.sectionRemainM ?? Int($0.distanceM))
                        : $0.distanceM
                },
                speedKmh: displayedSpeed(sample),
                powerKw: sample?.powerKw,
                batteryPercent: sample?.batteryPercent,
                rangeKm: sample?.rangeKm,
                tripDistanceText: lastTripDistance,
                cameraWarning: cameraWarningActive,
                cameraWarningStrong: cameraWarningStrong,
                onShowDashboard: {
                    withAnimation(.easeInOut(duration: 0.22)) { naviMode = false }
                },
                onEndGuidance: { endGuidance() })
        }
        .padding(.bottom, 8)
    }

    /// 내비 모드의 '안내 종료'. 앱 경로 안내와 잠금화면 안내를 함께 끝내고,
    /// 차에 같은 목적지가 살아 있어도 새 목적지를 보낼 때까지 다시 이어서 안내하지 않는다.
    private func endGuidance() {
        if let destination = latestDestination() {
            guidanceEndedGroupId = destination.groupId.uuidString
            holdGuidance(destination, reason: "안내 종료")
        } else {
            if routeGuide.guide != nil { routeGuide.clear() }
            #if canImport(ActivityKit)
            liveActivity.clearDestination(reason: "안내 종료")
            #endif
        }
        withAnimation(.easeInOut(duration: 0.22)) { naviMode = false }
    }

    /// 계기판 화면(2026-12-17 시안 그대로).
    /// 안내 글자를 키운 만큼 상하 여백과 속도계 원을 살짝 줄여, 하단
    /// [이번 구간·주행 시간·누적거리] 카드와 탭바까지 스크롤 없이 한 화면에 들어오게 한다.
    private var dashboardContent: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 10) {
                    statusLine
                    // 상단 단속 카메라 배너는 없앴다. 카메라 안내는 속도계 오른쪽 아래
                    // 제한속도 표지판 밑의 거리 배지로만 보여 준다.
                    destinationCard
                    // 경로 상세는 아래 [속도계·배터리·하단 카드]를 밀어내지 않고
                    // 그 위로 겹쳐 펼친다. 아래 UI는 제자리에 고정된다.
                    ZStack(alignment: .top) {
                        if isMinimalStyle {
                            minimalDashboard(sample: model.lastSample)
                        } else {
                            VStack(spacing: 10) {
                                gauge(sample: model.lastSample)
                                if let sample = model.lastSample {
                                    batteryRow(sample)
                                    tripSummaryCard(sample)
                                } else {
                                    emptyCard
                                }
                                footer
                            }
                        }
                        if routePanelExpanded, let guide = routeGuide.guide {
                            routeDetailPanel(guide, listMaxHeight: routeDetailListHeight(geo.size.height))
                                .transition(.opacity.combined(with: .move(edge: .top)))
                                .zIndex(1)
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 4)
                .padding(.bottom, 16)
            }
            // 경로 상세를 펼치면 바깥 ScrollView의 스크롤을 끈다. 바깥·안쪽이 모두
            // 세로 ScrollView라 그대로 두면 제스처가 서로 막혀 패널 목록이 스크롤되지 않는다.
            .scrollDisabled(routePanelExpanded)
        }
    }

    // MARK: 상단 상태

    private var statusLine: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(model.lastSample != nil ? DriveTheme.green : Color.white.opacity(0.25))
                .frame(width: 6, height: 6)
            Text(statusLineText)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DriveTheme.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .layoutPriority(1)
            Spacer(minLength: 8)
            // 계기판 ↔ 내비 모드 전환은 기록 중지 왼쪽의 작은 알약 버튼으로 한다.
            naviModeButton
            // 기록 중지는 맨 윗줄 오른쪽 끝의 작은 버튼으로만 둔다(화면에 카드가 다 들어오게).
            recordingButton
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 상단 상태줄의 `내비 모드` / `계기판` 전환 알약 버튼.
    private var naviModeButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.22)) { naviMode.toggle() }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: naviMode ? "speedometer" : "map.fill")
                    .font(.system(size: 10, weight: .bold))
                Text(naviMode ? "계기판" : "내비 모드")
                    .font(.system(size: 11, weight: .bold))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(DriveTheme.blue)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    /// `● 연결됨 · 기록 중 · 카카오 단속 안내 중`처럼 한 줄로 이어 붙이는 상태 문구.
    /// statusText가 "연결됨, 기록 중"이면 '기록 중'이 두 번 겹치지 않도록
    /// 기록 상태 문구는 맨 뒤에 한 번만 붙인다.
    private var statusLineText: String {
        let tripWords = ["기록 중", "대기 중"]
        var parts: [String] = []
        for raw in model.statusText.split(whereSeparator: { $0 == "," || $0 == "·" }) {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty || tripWords.contains(text) { continue }
            if !parts.contains(text) { parts.append(text) }
        }
        parts.append(model.isRecordingTrip ? "기록 중" : "대기 중")
        if kakaoSafety.isGuiding { parts.append("카카오 단속 안내 중") }
        return parts.joined(separator: " · ")
    }

    /// 상태 줄 오른쪽 끝의 작은 기록 시작/중지 버튼.
    private var recordingButton: some View {
        let disabled = model.vin.isEmpty && !model.isLogging
        return Button {
            model.toggleLogging()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: model.isLogging ? "stop.fill" : "record.circle")
                    .font(.system(size: 10, weight: .bold))
                Text(model.isLogging ? "기록 중지" : "기록 시작")
                    .font(.system(size: 11, weight: .bold))
                    .lineLimit(1)
            }
            .foregroundStyle(model.isLogging ? DriveTheme.red : DriveTheme.textSecondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(DriveTheme.cardRaised)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .fixedSize()
    }

    // MARK: 목적지 / 경로 안내 카드

    @ViewBuilder
    private var destinationCard: some View {
        if let guide = routeGuide.guide {
            guideDestinationCard(guide)
        } else if let sample = model.lastSample, let destination = sample.routeDestination {
            // 안내를 접어 둔 상태(주차 5분·도착)여도 차가 아직 목적지를 들고 있으면 그 목적지를
            // 카드로 보여 준다. 안내를 다시 켜는 것은 차가 달리기 시작할 때다.
            routeDestinationCard(destination, sample: sample)
        } else {
            emptyDestinationCard
        }
    }

    private func guideDestinationCard(_ guide: RouteGuide) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.28)) {
                routePanelExpanded.toggle()
            }
            if routePanelExpanded {
                routeGuide.refreshRestStatus(dataGoKrKey: dataGoKrKey)
            }
        } label: {
            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color.white.opacity(0.18))
                        Image(systemName: guidanceIcon(guide.nextGuidance))
                            .font(.system(size: 38, weight: .bold))
                            .foregroundStyle(Color.white)
                    }
                    .frame(width: 72, height: 72)

                    // 안내 영역 글자를 키운 만큼 왼쪽 블록이 남는 폭을 다 쓴다.
                    VStack(alignment: .leading, spacing: 2) {
                        Text(distanceText(guide.nextDistanceM))
                            .font(.system(size: 47, weight: .heavy))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.55)
                        Text(guide.nextGuidance)
                            .font(.system(size: 27, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.85))
                            .lineLimit(2)
                            .minimumScaleFactor(0.8)
                            .multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if !guide.secondGuidance.isEmpty {
                        secondTurnBlock(guide)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .background(DriveTheme.blue)

                HStack(spacing: 8) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.65))
                        .rotationEffect(.degrees(routePanelExpanded ? 180 : 0))
                    Text(guide.destinationName)
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(routePanelExpanded ? "접기" : "상세")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.55))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text("\(arrivalText(guide.durationSec / 60)) 도착 · \(String(format: "%.1f km", guide.remainingM / 1000))")
                        .font(.system(size: 20, weight: .heavy))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .layoutPriority(1)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .frame(maxWidth: .infinity)
                .background(DriveTheme.card)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    /// 파란 박스 오른쪽에 한 단계 작게 붙는 그다음 안내. 폭이 모자라면 안내문구만 말줄임한다.
    private func secondTurnBlock(_ guide: RouteGuide) -> some View {
        HStack(spacing: 8) {
            Image(systemName: guidanceIcon(guide.secondGuidance))
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(Color.white)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(distanceText(guide.secondDistanceM))
                    .font(.system(size: 24, weight: .heavy))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(guide.secondGuidance)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.8))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 9)
        .frame(maxWidth: 126, alignment: .leading)
        .background(Color.white.opacity(0.14))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: 경로 상세 (분기 지점 · 휴게소 · 충전기)
    /// 휴게소 안내는 그대로 두고, 그 외에는 실제로 방향 선택이 필요한
    /// 분기 지점만 남겨 목록이 너무 길어지지 않게 한다.
    /// 같은 지점의 중복 안내는 첫 항목만 보여 준다.
    private func detailTimelineItems(_ guide: RouteGuide) -> [RouteTimelineItem] {
        // 도심 안내 문구(옆길·방면·지하차도 등)도 방향 선택 지점이라 함께 남긴다.
        // 이 목록이 좁으면 안내 중인데도 경로 상세가 통째로 비어 버린다.
        let branchWords = ["분기", "JC", "IC", "나들목", "갈림", "진출", "출구",
                           "교차로", "삼거리", "사거리", "오거리",
                           "좌회전", "우회전", "유턴", "로터리",
                           "방면", "방향", "옆길", "지하차도", "고가", "터널",
                           "다리", "합류", "진입", "램프", "고속도로", "국도"]
        var seen: [(title: String, distanceM: Double)] = []
        func isNearDuplicate(_ item: RouteTimelineItem) -> Bool {
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            // 같은 이름이라도 멀리 떨어진 지점은 별개 분기점이라 지우지 않는다.
            if seen.contains(where: { $0.title == title && abs($0.distanceM - item.distanceM) < 150 }) {
                return true
            }
            seen.append((title, item.distanceM))
            return false
        }
        let filtered = guide.timeline.filter { item in
            let text = item.title + " " + item.subtitle
            // 휴게소는 충전기 정보까지 기존 표시 그대로 유지한다.
            if item.kind != .restArea {
                guard item.kind == .junction else { return false }
                guard branchWords.contains(where: { text.contains($0) }) else { return false }
            }
            return !isNearDuplicate(item)
        }
        // 안내 중인데 분기점 단어로 걸러져 목록이 비면, 다음 안내 지점들을
        // 그대로 보여 준다. 경로 상세가 빈 채로 뜨는 일이 없어야 한다.
        if !filtered.contains(where: { $0.kind == .junction }),
           !guide.upcomingSteps.isEmpty {
            seen = filtered.map { ($0.title.trimmingCharacters(in: .whitespacesAndNewlines), $0.distanceM) }
            let fallback = guide.timeline
                .filter { $0.kind == .junction && !isNearDuplicate($0) }
                .prefix(8)
            return (filtered + fallback).sorted { $0.distanceM < $1.distanceM }
        }
        return filtered
    }

    /// 경로 상세 목록의 휴게소 카드에 충전기(NACS·DC콤보) 아이콘이나 기수 타일이
    /// 하나라도 그려지는지. 휴게소가 없거나 충전기 표시가 하나도 없으면
    /// 하단 범례(NACS · DC콤보 · 사용가능/전체)를 숨긴다.
    private func showsRestChargerLegend(_ items: [RouteTimelineItem]) -> Bool {
        items.contains { item in
            guard item.kind == .restArea,
                  let chargers = item.restArea?.chargers else { return false }
            if !chargers.brands.isEmpty { return true }
            if chargers.dataAvailable { return chargers.hasAnyConnector }
            // 데이터를 못 받은 휴게소는 NACS·DC콤보 자리표시 타일을 그린다.
            return true
        }
    }

    private func routeDetailPanel(_ guide: RouteGuide, listMaxHeight: CGFloat) -> some View {
        let items = detailTimelineItems(guide)
        let showChargerLegend = showsRestChargerLegend(items)
        return VStack(alignment: .leading, spacing: 0) {
            // 헤더를 누르면 바로 접힌다(상단 목적지 카드의 '접기'와 같은 동작).
            Button {
                withAnimation(.easeInOut(duration: 0.25)) { routePanelExpanded = false }
            } label: {
                HStack(spacing: 8) {
                    Text("경로 상세")
                        .font(.system(size: 22, weight: .heavy))
                        .foregroundStyle(DriveTheme.textPrimary)
                    Spacer(minLength: 8)
                    if !guide.restInfoNote.isEmpty {
                        Text(guide.restInfoNote)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(DriveTheme.textTertiary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    Image(systemName: "chevron.up")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(DriveTheme.textSecondary)
                    Text("접기")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(DriveTheme.textSecondary)
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if items.isEmpty {
                Text(guide.upcomingSteps.isEmpty && guide.restAreas.isEmpty
                     ? "남은 분기점과 휴게소가 없어요"
                     : "경로를 받아오면 분기점과 휴게소가 여기에 보여요")
                    .font(.system(size: 17))
                    .foregroundStyle(DriveTheme.textSecondary)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
            } else {
                // 패널 안에서만 스크롤한다. 펼쳐진 패널은 아래 속도계·하단 카드를 밀어내지 않고
                // 그 위를 덮으므로, 바깥 화면은 제자리에 그대로 있다.
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 10) {
                        ForEach(items) { item in
                            routeTimelineCard(item)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 2)
                    .padding(.bottom, 10)
                }
                // 최대 높이 제한 안에서 내용이 넘치면 패널 안에서 스크롤된다.
                // 바깥 ScrollView는 패널이 펼쳐진 동안 비활성화(.scrollDisabled)된다.
                .frame(maxHeight: listMaxHeight)
                .clipped()
            }

            if showChargerLegend {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 14) {
                        HStack(spacing: 6) {
                            RestChargerIconView(icon: .nacs, size: 30)
                            Text("NACS")
                        }
                        HStack(spacing: 6) {
                            RestChargerIconView(icon: .dcCombo, size: 30)
                            Text("DC콤보")
                        }
                        Text("사용가능/전체")
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 15, weight: .semibold))
                    if dataGoKrKey.trimmingCharacters(in: .whitespaces).isEmpty {
                        Text("설정에서 공공데이터포털 키를 넣으면 휴게소별 실시간 충전 기수가 나와요")
                            .font(.system(size: 13, weight: .semibold))
                    }
                }
                .foregroundStyle(DriveTheme.textTertiary)
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 14)
            } else if !items.isEmpty {
                // 범례를 숨긴 패널도 목록 카드가 카드 하단에 붙지 않게 여백만 둔다.
                Color.clear.frame(height: 10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // 불투명 다크 카드 + 은은한 테두리·그림자로 아래 속도계 글자와 겹쳐도 잘 읽히게 한다.
        .background(DriveTheme.cardRaised)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.white.opacity(0.13), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.65), radius: 20, x: 0, y: 12)
    }

    /// A 카드형: 휴게소·분기점마다 큰 카드. 이름은 휴게소와 분기점 모두 같은 크기로 크게.
    /// 휴게소 카드는 상단 [휴게소 아이콘 + 이름 + 거리] 아래 구분선을 두고,
    /// 그 밑에 운영사(브랜드)별로 한 줄씩 [브랜드명] + [NACS 타일][DC콤보 타일]을 놓는다.
    private func routeTimelineCard(_ item: RouteTimelineItem) -> some View {
        let isRestArea = item.kind == .restArea
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                if isRestArea {
                    RestChargerIconView(icon: .restArea, size: 52)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.white.opacity(0.07))
                        Image(systemName: guidanceIcon(item.title + " " + item.subtitle))
                            .font(.system(size: 26, weight: .bold))
                            .foregroundStyle(DriveTheme.textSecondary)
                    }
                    .frame(width: 54, height: 54)
                }

                Text(item.title)
                    .font(.system(size: 23, weight: .heavy))
                    .foregroundStyle(DriveTheme.textPrimary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)

                Spacer(minLength: 8)

                Text(distanceText(item.distanceM))
                    .font(.system(size: 22, weight: .heavy))
                    .foregroundStyle(DriveTheme.textPrimary)
                    .lineLimit(1)
            }

            if isRestArea {
                Rectangle()
                    .fill(Color.white.opacity(0.12))
                    .frame(height: 1)
                    .padding(.top, 10)
                restChargerBrandRows(item.restArea?.chargers ?? .unknown)
                    .padding(.top, 8)
            } else if !item.subtitle.isEmpty {
                HStack(spacing: 8) {
                    Text(item.subtitle)
                        .font(.system(size: 17))
                        .foregroundStyle(DriveTheme.textSecondary)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                }
                .padding(.top, 6)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(isRestArea ? 0.06 : 0.035))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(isRestArea ? DriveTheme.green.opacity(0.35) : DriveTheme.stroke,
                        lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .contentShape(Rectangle())
    }

    /// 휴게소 카드의 브랜드별 줄. 브랜드마다 NACS → DC콤보 순서 고정.
    /// 브랜드 정보가 없으면 기존처럼 안내 문구나 자리표시 타일을 보여 준다.
    @ViewBuilder
    private func restChargerBrandRows(_ chargers: RestAreaChargers) -> some View {
        if chargers.brands.isEmpty {
            HStack(spacing: 8) {
                if chargers.dataAvailable {
                    if chargers.hasAnyConnector {
                        if let nacs = chargers.nacs {
                            chargerTile(icon: .nacs, label: "NACS", count: nacs)
                        }
                        if let combo = chargers.combo {
                            chargerTile(icon: .dcCombo, label: "DC콤보", count: combo)
                        }
                    } else {
                        Text("NACS·DC콤보 없음")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(DriveTheme.textTertiary)
                    }
                } else {
                    chargerTile(icon: .nacs, label: "NACS", count: nil, placeholder: true)
                    chargerTile(icon: .dcCombo, label: "DC콤보", count: nil, placeholder: true)
                }
                Spacer(minLength: 0)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(chargers.brands) { group in
                    HStack(spacing: 8) {
                        Text(group.brand)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(DriveTheme.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Spacer(minLength: 8)
                        if let nacs = group.nacs {
                            chargerTile(icon: .nacs, label: "NACS", count: nacs)
                        }
                        if let combo = group.combo {
                            chargerTile(icon: .dcCombo, label: "DC콤보", count: combo)
                        }
                    }
                }
            }
        }
    }

    /// 운영사 한 곳이 가진 NACS·DC콤보 타일 (아이콘 + 사용가능/전체).
    /// 가용 대수 색상: 여유 초록, 1~2기 주황, 없음 빨강.
    private func chargerTile(icon: RestChargerIcon, label: String, count: ChargerCount?,
                             placeholder: Bool = false) -> some View {
        let available = count?.available
        let countColor: Color = {
            guard let available else {
                return placeholder ? DriveTheme.textTertiary : DriveTheme.textSecondary
            }
            if available <= 0 { return DriveTheme.red }
            if available <= 2 { return DriveTheme.orange }
            return DriveTheme.green
        }()
        let tint: Color = {
            switch icon {
            case .nacs: return DriveTheme.red
            case .dcCombo: return DriveTheme.blue
            case .restArea: return DriveTheme.green
            }
        }()
        return HStack(spacing: 6) {
            RestChargerIconView(icon: icon, size: 38)
            Text(count?.text ?? "?")
                .font(.system(size: 17, weight: .heavy))
                .foregroundStyle(countColor)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .padding(.leading, 5)
        .padding(.trailing, 12)
        .frame(height: 44)
        .background(tint.opacity(placeholder ? 0.07 : 0.16))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(tint.opacity(placeholder ? 0.22 : 0.55), lineWidth: 0.9)
        )
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .opacity(placeholder ? 0.8 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) \(count?.text ?? "확인 전")")
    }

    private func routeDestinationCard(_ destination: String, sample: VehicleSample) -> some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white.opacity(0.18))
                Image(systemName: "location.north.fill")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(Color.white)
            }
            .frame(width: 54, height: 54)
            VStack(alignment: .leading, spacing: 2) {
                Text(destination)
                    .font(.system(size: 24, weight: .heavy))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                HStack(spacing: 10) {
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
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.85))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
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

    /// 단속 경고가 울리는 조건(0.7.69 통합): 과속 단속 경고 설정이 켜져 있고
    /// 전방에 단속 카메라가 잡혔을 때. 이때 속도계 원 안쪽 빨간 번쩍임과
    /// 앱 자체 경고음이 함께 동작한다.
    private var cameraWarningActive: Bool {
        cameraAlerts && activeCamera != nil
    }

    /// 과속 경고 기준까지 넘었으면 더 빠르고 진하게 번쩍인다.
    private var cameraWarningStrong: Bool {
        guard cameraWarningActive else { return false }
        if activeCamera?.isOverSpeed == true { return true }
        return model.lastSample.map(isOverLimit) ?? false
    }

    /// 표시할 속도. PiP와 같은 GPS 우선 기준(폰 GPS가 없거나 10초 지났을 때만 차량 BLE).
    private func displayedSpeed(_ sample: VehicleSample?) -> Double {
        liveState.displaySpeedKmh ?? sample?.speedKmh ?? 0
    }

    private func gauge(sample: VehicleSample?) -> some View {
        let speed = displayedSpeed(sample)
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
            // 단속 경고음이 울리는 조건이면 원 안쪽을 빨갛게 천천히 번쩍인다.
            // 설정이 꺼지거나 경고가 끝나면 곧바로 원래 배경으로 돌아간다.
            if cameraWarningActive {
                Circle()
                    .fill(DriveTheme.red.opacity(cameraWarningStrong ? 0.55 : 0.35))
                    .scaleEffect(0.88)
                    .opacity(cameraPulseOn ? 1 : 0.15)
                    .animation(.easeInOut(duration: cameraWarningStrong ? 0.55 : 0.85)
                        .repeatForever(autoreverses: true), value: cameraPulseOn)
                    .onAppear { cameraPulseOn = true }
                    .onDisappear { cameraPulseOn = false }
                    .allowsHitTesting(false)
            }
            // 12시 기준 눈금
            Capsule()
                .fill(Color.white.opacity(0.30))
                .frame(width: 2, height: 9)
                .frame(maxHeight: .infinity, alignment: .top)
            // 가속: 12시에서 시계방향 (과속이면 빨강). 샘플마다 값이 바뀌어도 끊기지 않게 부드럽게 움직인다.
            Circle()
                .trim(from: 0, to: driveFraction > 0 ? max(driveFraction * gaugeSweep, 0.012) : 0)
                .stroke(over ? DriveTheme.red : DriveTheme.blue,
                        style: StrokeStyle(lineWidth: 13, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.28), value: driveFraction)
            // 회생제동: 12시에서 반시계방향 (좌우를 뒤집어 같은 기준점에서 반대로 차오른다)
            Circle()
                .trim(from: 0, to: regenFraction > 0 ? max(regenFraction * gaugeSweep, 0.012) : 0)
                .stroke(DriveTheme.green, style: StrokeStyle(lineWidth: 13, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .scaleEffect(x: -1, y: 1)
                .animation(.easeOut(duration: 0.28), value: regenFraction)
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
            }
            .padding(.horizontal, 24)
            // 제한속도는 내비처럼 표지판으로 우측 하단에 크게 띄우고,
            // 앞에 단속 카메라가 잡혀 있으면 표지판 바로 아래에 남은 거리 배지를 붙인다.
            // 표지판 값(카메라·도로 제한속도)이 없어도 카메라가 잡히면 배지만은 보여 준다.
            if limitSignKmh != nil || activeCamera != nil {
                Group {
                    if let camera = activeCamera {
                        // 단속 중: 확정 아이콘(일반/구간 + 남은 거리 배지).
                        // 위쪽 단속 카드는 두지 않고 속도 게이지 오른쪽 아래에만 표시한다.
                        // 확정값(2026-12-17): 일반 지름 94.2·trailing 5, 구간·후면 지름 94.0·trailing 4, bottom 18.
                        CameraAlertIcon(
                            limitKmh: camera.limitKmh ?? limitSignKmh,
                            distanceM: camera.isSection
                                ? Double(camera.sectionRemainM ?? Int(camera.distanceM))
                                : camera.distanceM,
                            isSection: camera.isSection,
                            isBackward: camera.isBackward,
                            sectionAvgSpeedKmh: camera.sectionAvgSpeedKmh,
                            diameter: camera.isSection || camera.isBackward
                                ? CameraIconStyle.sectionDiameter : CameraIconStyle.generalDiameter)
                            .padding(.trailing, camera.isSection ? 4 : 5)
                            .padding(.bottom, 18)
                    } else if let limit = limitSignKmh {
                        // 단속이 아닐 때는 도로 제한속도 표지판만(기존 크기·위치 유지).
                        CameraAlertIcon(limitKmh: limit, diameter: 100)
                            .padding(.trailing, 2).padding(.bottom, 2)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        // 안내 글자를 키운 만큼 속도계 지름을 조금 줄여, 하단 카드와 탭바까지
        // 스크롤 없이 한 화면에 들어오게 한다.
        .padding(.horizontal, 38)
    }

    /// 속도 아래에 붙던 작은 파워 배지는 2026-12-18 요청으로 없앴다.
    /// (속도계 안은 속도·기어만 남기고, 가속·회생 정도는 원형 호로만 보여 준다)

    // MARK: 미니멀 UI (2026-12-18 요청)
    //
    // 상단 상태줄·TBT 카드는 기존과 같고, 그 아래를 리니어(미니멀) 레이아웃으로 바꾼다.
    // 1) 기어(PRND) & 배터리 줄  2) 중앙 속도 — 단속 시 왼쪽 절반 중앙으로 부드럽게 이동하고
    //    오른쪽 절반 중앙에 단속 아이콘 등장  3) 가로 파워/회생 바  4) TPMS·온도·누적거리
    //    3칸 카드  5) 이번 구간·주행 시간·평균 전비 3칸 카드.
    // 카드는 아래 카드와 같은 컨셉(둥근 다크 카드 · CornerRadius 22 · 얇은 테두리 · 세로 구분선).

    private let minimalCardRadius: CGFloat = 22

    /// 미니멀 UI 과속 번쩍임 조건: 단속구간 안에서 현재 속도가 설정 퍼센테이지
    /// 이상일 때. 단속 경고음 옵션과는 연동하지 않아 경고음이 꺼져 있어도 번쩍인다.
    private var minimalOverSpeedFlashActive: Bool {
        guard let camera = activeCamera,
              let limit = camera.limitKmh ?? speedLimit.limitKmh else { return false }
        return displayedSpeed(model.lastSample) >= Double(limit) * overSpeedFactorValue
    }

    /// 차량 미연결(sample == nil) 상태에서도 5단 레이아웃을 항상 렌더링한다.
    /// 각 영역은 옵셔널 샘플을 받아 값이 없을 때 자리표시자(--, 0, 0.0 km, 00:00 등)를 보여 준다.
    private func minimalDashboard(sample: VehicleSample?) -> some View {
        VStack(spacing: 12) {
            // 기어·배터리 줄부터 속도, 회생/가속 바까지의 사각형 구간 전체가
            // 과속 조건에서 빨갛게 번쩍인다(레이아웃은 그대로, 배경만 깜빡임).
            VStack(spacing: 12) {
                minimalGearBatteryRow(sample)
                minimalSpeedArea(sample)
                minimalPowerBar(sample)
            }
            .background {
                if minimalOverSpeedFlashActive {
                    RoundedRectangle(cornerRadius: minimalCardRadius, style: .continuous)
                        .fill(DriveTheme.red.opacity(0.50))
                        .overlay(
                            RoundedRectangle(cornerRadius: minimalCardRadius, style: .continuous)
                                .strokeBorder(DriveTheme.red, lineWidth: 3)
                        )
                        .padding(-10)
                        .opacity(cameraPulseOn ? 1 : 0.15)
                        .animation(.easeInOut(duration: 0.45)
                            .repeatForever(autoreverses: true), value: cameraPulseOn)
                        .onAppear { cameraPulseOn = true }
                        .onDisappear { cameraPulseOn = false }
                        .allowsHitTesting(false)
                }
            }
            minimalInfoCard(sample)
            minimalTripSummaryCard(sample)
            footer
        }
    }

    /// 미니멀 UI에서 지금 띄울 단속 아이콘. 과속 단속 경고 설정이 꺼져 있으면 nil이다.
    private var minimalCameraAlert: CameraAlert? {
        activeCamera
    }

    private func minimalGearBatteryRow(_ sample: VehicleSample?) -> some View {
        let connected = sample != nil
        let percent = sample?.batteryPercent ?? 0
        let low = percent <= 20
        // 미연결이면 기어는 모두 비활성 회색, 배터리 아이콘·글자도 회색 자리표시자로 둔다.
        let batteryColor = connected ? (low ? DriveTheme.orange : DriveTheme.green) : Color.white.opacity(0.28)
        let batteryTextColor = connected ? Color.white : Color.white.opacity(0.45)
        return HStack(alignment: .center, spacing: 10) {
            HStack(spacing: 16) {
                ForEach(["P", "R", "N", "D"], id: \.self) { gear in
                    Text(gear)
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(gearLabel(sample) == gear ? DriveTheme.green : Color.white.opacity(0.28))
                }
            }
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                minimalBatteryGlyph(percent: percent, color: batteryColor)
                Text(minimalBatteryText(sample))
                    .font(.system(size: 21, weight: .semibold).monospacedDigit())
                    .foregroundStyle(batteryTextColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 4)
    }

    private func minimalBatteryGlyph(percent: Int, color: Color) -> some View {
        let clamped = min(max(percent, 0), 100)
        return HStack(spacing: 2) {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .stroke(Color.white.opacity(0.6), lineWidth: 1.5)
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(color)
                    .frame(width: max(2, 30.0 * CGFloat(clamped) / 100.0), height: 13)
                    .offset(x: 3.5)
            }
            .frame(width: 38, height: 19)
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(Color.white.opacity(0.6))
                .frame(width: 2.5, height: 8)
        }
    }

    private func minimalBatteryText(_ sample: VehicleSample?) -> String {
        guard let sample else { return "--% · -- km" }
        var parts: [String] = [sample.batteryPercent.map { "\($0)%" } ?? "-"]
        if let range = sample.rangeKm {
            parts.append(String(format: "%.0f km", range))
        }
        return parts.joined(separator: " · ")
    }

    /// 중앙 속도 + 단속 아이콘. 단속구간 진입 시 GeometryReader 안에서
    /// 속도 블록의 X 중심을 width*0.50 ↔ width*0.25로 직접 배치하고 easeInOut(0.45초)으로 연속
    /// 보간 이동한다. 단속 아이콘(지름 94pt, 오프셋 0,0)도 같은 시간으로 오른쪽 절반 중앙(width*0.75)에
    /// opacity+scale로 나타난다.
    private func minimalSpeedArea(_ sample: VehicleSample?) -> some View {
        let camera = minimalCameraAlert
        let hasCamera = camera != nil
        let over = sample.map(isOverLimit) ?? false
        // 미연결이면 0 km/h. 단속 아이콘 이동은 샘플 없이도 그대로 동작한다.
        let speed: Double = sample == nil ? 0 : displayedSpeed(sample)
        return GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let speedX: CGFloat = hasCamera ? w * 0.25 : w * 0.50
            ZStack {
                VStack(spacing: 0) {
                    Text("\(Int(speed))")
                        .font(.system(size: 112, weight: .heavy))
                        .foregroundStyle(over ? DriveTheme.red : Color.white)
                        .monospacedDigit()
                        .minimumScaleFactor(0.45)
                        .lineLimit(1)
                    Text("km/h")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(DriveTheme.textSecondary)
                }
                .frame(width: 190)
                .position(x: speedX, y: h / 2)

                if let camera {
                    CameraAlertIcon(
                        limitKmh: camera.limitKmh ?? limitSignKmh,
                        distanceM: camera.isSection
                            ? Double(camera.sectionRemainM ?? Int(camera.distanceM))
                            : camera.distanceM,
                        isSection: camera.isSection,
                        isBackward: camera.isBackward,
                        sectionAvgSpeedKmh: camera.sectionAvgSpeedKmh,
                        diameter: minimalCameraDiameter)
                        .position(x: w * 0.75 + minimalCameraOffsetX, y: h / 2 + minimalCameraOffsetY)
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }
            }
            .frame(width: w, height: h)
            .animation(.easeInOut(duration: minimalCameraAnimDuration), value: hasCamera)
        }
        .frame(height: 168)
    }

    /// 가운데 0kW 기준으로 왼쪽은 회생(초록), 오른쪽은 가속(파랑, 과속·단속 경고 시 빨강)으로 차오르는 가로 바.
    private func minimalPowerBar(_ sample: VehicleSample?) -> some View {
        // 미연결이면 0 kW 중앙 상태(좌우 어느 쪽도 차오르지 않고 가운데 기준선만).
        let speed: Double = sample == nil ? 0 : displayedSpeed(sample)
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
        let driveColor = over ? DriveTheme.red : DriveTheme.blue
        return GeometryReader { geo in
            let w = geo.size.width
            let half = w / 2
            ZStack {
                Capsule()
                    .fill(Color.white.opacity(0.14))
                    .frame(width: w, height: 5)
                HStack(spacing: 0) {
                    ZStack(alignment: .trailing) {
                        Color.clear
                        Capsule()
                            .fill(DriveTheme.green)
                            .frame(width: max(0, half * CGFloat(regenFraction)), height: 6)
                    }
                    ZStack(alignment: .leading) {
                        Color.clear
                        Capsule()
                            .fill(driveColor)
                            .frame(width: max(0, half * CGFloat(driveFraction)), height: 6)
                    }
                }
                .frame(width: w, height: 6)
                .animation(.easeOut(duration: 0.28), value: regenFraction)
                .animation(.easeOut(duration: 0.28), value: driveFraction)
                RoundedRectangle(cornerRadius: 1.2, style: .continuous)
                    .fill(Color.white)
                    .frame(width: 2.5, height: 16)
            }
            .frame(width: w, height: geo.size.height)
        }
        .frame(height: 18)
    }

    /// 미니멀 UI 공통 카드 배경: 둥근 다크 카드(CornerRadius 22) + 얇은 테두리.
    private func minimalCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity)
            .background(DriveTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: minimalCardRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: minimalCardRadius, style: .continuous)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1)
            )
    }

    private func minimalCardDivider(_ height: CGFloat) -> some View {
        Rectangle()
            .fill(DriveTheme.stroke)
            .frame(width: 1, height: height)
    }

    /// 3칸 정보 카드: 왼쪽 TPMS 4바퀴(psi, 명칭 없이) · 가운데 실외/실내 온도 · 오른쪽 누적거리(정수 km).
    private func minimalInfoCard(_ sample: VehicleSample?) -> some View {
        minimalCard {
            HStack(spacing: 0) {
                minimalTireCell(sample)
                    .frame(maxWidth: .infinity)
                minimalCardDivider(46)
                minimalTemperatureCell(sample)
                    .frame(maxWidth: .infinity)
                minimalCardDivider(46)
                minimalOdometerCell(sample)
                    .frame(maxWidth: .infinity)
            }
            .padding(.vertical, 14)
        }
    }

    /// 앞좌/앞우 · 뒤좌/뒤우 2×2 공기압 숫자만 표시(단위 psi 글자 없음, 2026-12-18 요청). 값이 없으면 "-".
    private func minimalTireCell(_ sample: VehicleSample?) -> some View {
        let valueFont = Font.system(size: 21, weight: .semibold).monospacedDigit()
        let placeholder = sample == nil ? "--" : "-"
        let fl = sample?.tirePressureFLPsi.map { "\($0)" } ?? placeholder
        let fr = sample?.tirePressureFRPsi.map { "\($0)" } ?? placeholder
        let rl = sample?.tirePressureRLPsi.map { "\($0)" } ?? placeholder
        let rr = sample?.tirePressureRRPsi.map { "\($0)" } ?? placeholder
        return VStack(spacing: 6) {
            HStack(spacing: 16) {
                Text(fl)
                    .frame(width: 34)
                Text(fr)
                    .frame(width: 34)
            }
            .font(valueFont)
            HStack(spacing: 16) {
                Text(rl)
                    .frame(width: 34)
                Text(rr)
                    .frame(width: 34)
            }
            .font(valueFont)
        }
        .foregroundStyle(DriveTheme.textPrimary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("공기압 앞좌 \(fl) 앞우 \(fr) 뒤좌 \(rl) 뒤우 \(rr) psi")
    }

    private func minimalTemperatureCell(_ sample: VehicleSample?) -> some View {
        let placeholder = sample == nil ? "--°C" : "-"
        return VStack(spacing: 6) {
            minimalTemperatureLine(label: "실외",
                                   text: sample?.outsideTempC.map { String(format: "%.0f°C", $0) } ?? placeholder)
            minimalTemperatureLine(label: "실내",
                                   text: sample?.insideTempC.map { String(format: "%.0f°C", $0) } ?? placeholder)
        }
    }

    private func minimalTemperatureLine(label: String, text: String) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(DriveTheme.textSecondary)
            Text(text)
                .font(.system(size: 19, weight: .semibold).monospacedDigit())
                .foregroundStyle(DriveTheme.textPrimary)
        }
    }

    /// 누적거리: 아래 카드와 같은 순서로 위에 큰 숫자(소수점 없는 정수 km, 예: 167,070 km),
    /// 아래에 작은 회색 라벨 '누적거리'.
    private func minimalOdometerCell(_ sample: VehicleSample?) -> some View {
        VStack(spacing: 4) {
            Text(minimalOdometerText(sample))
                .font(.system(size: 20, weight: .bold).monospacedDigit())
                .foregroundStyle(DriveTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.55)
            Text("누적거리")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(DriveTheme.textSecondary)
        }
        .padding(.horizontal, 4)
    }

    /// 누적거리: 소수점 없이 정수 km (예: 167,070 km).
    private func minimalOdometerText(_ sample: VehicleSample?) -> String {
        guard let sample else { return "-- km" }
        guard let km = sample.odometerKm else { return "-" }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 0
        formatter.locale = Locale(identifier: "ko_KR")
        let number = formatter.string(from: NSNumber(value: km.rounded())) ?? String(format: "%.0f", km)
        return "\(number) km"
    }

    /// 하단 3칸 카드: 이번 구간 · 주행 시간 · 평균 전비(이번 주행 실시간 Wh/km).
    private func minimalTripSummaryCard(_ sample: VehicleSample?) -> some View {
        // 미연결이면 0.0 km · 00:00 · - Wh/km 자리표시자로 둔다.
        let distance = sample == nil ? "0.0 km" : lastTripDistance
        let duration = sample == nil ? "00:00" : lastTripDuration
        let consumption = sample == nil ? "- Wh/km" : averageConsumptionText
        return minimalCard {
            HStack(spacing: 0) {
                minimalSummaryItem(value: distance, label: "이번 구간")
                minimalCardDivider(42)
                minimalSummaryItem(value: duration, label: "주행 시간")
                minimalCardDivider(42)
                minimalSummaryItem(value: consumption, label: "평균 전비")
            }
            .padding(.vertical, 16)
        }
    }

    private func minimalSummaryItem(value: String, label: String) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.system(size: 20, weight: .bold).monospacedDigit())
                .foregroundStyle(DriveTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.55)
            Text(label)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(DriveTheme.textSecondary)
        }
        .frame(maxWidth: .infinity)
    }

    /// 이번 주행 평균 전비(Wh/km). 주행 중에는 TripRecorder가 실시간 적분한 값,
    /// 거리가 0.05km 미만이거나 power 데이터가 없으면 "- Wh/km".
    /// 주행이 끝난 뒤에는 마지막 구간에 배터리 용량 기반 에너지 추정값이 있으면 그 값으로 보여 준다.
    private var averageConsumptionText: String {
        if model.isRecordingTrip, let wh = model.activeTripAverageWhPerKm {
            return String(format: "%.0f Wh/km", wh)
        }
        if !model.isRecordingTrip, let leg = lastLeg, let kwh = leg.energyKwh, leg.distanceKm >= 0.05 {
            return String(format: "%.0f Wh/km", kwh * 1000 / leg.distanceKm)
        }
        return "- Wh/km"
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

    // MARK: 기록 시작/중지 (맨 윗줄 오른쪽 끝 작은 버튼)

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
            } else if !kakaoSafety.statusText.isEmpty, !kakaoSafety.isGuiding {
                // '카카오 단속 안내 중'은 맨 윗줄에 붙고, 연결/오류 안내만 여기에 남긴다.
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

    /// 지금 화면에 띄울 단속 카메라 안내 (설정이 꺼져 있으면 nil).
    private var activeCamera: CameraAlert? {
        guard cameraAlerts else { return nil }
        return kakaoSafety.alert ?? speedCamera.alert
    }

    /// 제한속도 표지판에 쓸 값. 단속 구간이면 카메라 제한속도, 아니면 도로 제한속도.
    private var limitSignKmh: Int? {
        if let limit = activeCamera?.limitKmh { return limit }
        return speedLimit.limitKmh
    }

    private var lastLeg: TripLeg? {
        model.legs.max { $0.startAt < $1.startAt }
    }

    private var lastTripDistance: String {
        // 구간이 끝나기 전에도 이번 구간 거리가 바로 보이게 한다.
        if model.isRecordingTrip {
            return String(format: "%.1f km", model.activeTripDistanceKm)
        }
        guard let leg = lastLeg else { return "-" }
        return String(format: "%.1f km", leg.distanceKm)
    }

    private var lastTripDuration: String {
        let seconds: Int
        if model.isRecordingTrip {
            seconds = max(0, Int(model.activeTripDurationSeconds))
        } else if let leg = lastLeg {
            seconds = max(0, Int(leg.endAt.timeIntervalSince(leg.startAt)))
        } else {
            return "-"
        }
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let rest = seconds % 60
        // 한 시간이 넘는 주행은 시:분:초로 보여 준다.
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, rest) }
        return String(format: "%02d:%02d", minutes, rest)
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

    /// 경로 안내 표시를 접는다(2026-12-18 확정 규칙).
    /// - 차에 같은 목적지가 살아 있는 채로 다시 달리면 팝업 없이 바로 이어서 안내한다.
    /// - 차 목적지가 사라졌으면(도착·안내 종료) 이 상태 그대로 두어 되살아나지 않게 한다.
    /// 화면 안내와 함께 잠금화면 표시의 목적지·안내 문구도 지운다.
    private func holdGuidance(_ destination: SendRecord, reason: String) {
        let groupId = destination.groupId.uuidString
        // 이미 접혀 있고 지울 안내도 없으면 같은 정리를 매 샘플 되풀이하지 않는다.
        let hadDisplay = guidanceHeldGroupId != groupId
            || routeGuide.guide != nil || routePanelExpanded
        if guidanceHeldGroupId != groupId { guidanceHeldGroupId = groupId }
        if routePanelExpanded { routePanelExpanded = false }
        if routeGuide.guide != nil { routeGuide.clear() }
        guard hadDisplay else { return }
        #if canImport(ActivityKit)
        // 화면에서 안내를 접었으면 잠금화면 표시에서도 목적지·안내 문구를 지운다.
        liveActivity.clearDestination(reason: reason)
        #endif
    }

    /// 앱 시작·차량 연결 시점에 남아 있는 안내를 정리한다.
    /// - 날짜가 바뀐 전송
    /// - P 진입 후 5분 경과 (앱이 꺼져 있던 시간 포함)
    /// - 마지막 안내 갱신 후 5분 경과 (주행 중이 아닐 때)
    /// 중 하나면 안내 표시를 접는다. 주행 중이면 안내를 끊지 않고 갱신 시각만 새로 잡는다.
    /// 접기만 하고 안내 자체를 끝내지는 않으므로, 차에 목적지가 살아 있으면 다시 달릴 때 이어진다.
    private func expireStaleGuidanceIfNeeded(now: Date, gear: Gear?) {
        guard let destination = latestDestination() else {
            // 12시간 지난 전송은 안내 대상이 아니다. 차에 남은 목적지 카드는
            // destinationCard가 차량 목적지로 그대로 보여 준다.
            if routeGuide.guide != nil { routeGuide.clear() }
            return
        }
        let groupId = destination.groupId.uuidString
        // 새 목적지를 보내면 이전 그룹의 접힘·소실 상태는 의미가 없다.
        if !guidanceGroupId.isEmpty, guidanceGroupId != groupId {
            guidanceHeldGroupId = ""
            guidanceCarConfirmedGroupId = ""
            guidanceEndedGroupId = ""
            carDestinationMissingSince = nil
            guidanceParkedAt = 0
            guidanceUpdatedAt = 0
        }
        if guidanceHeldGroupId == groupId { return }
        if gear?.isDriving == true { return }

        let nowTs = now.timeIntervalSince1970
        let sentAnotherDay = !Calendar.current.isDate(destination.sentAt, inSameDayAs: now)
        let parkedLong = guidanceParkedAt > 0 && nowTs - guidanceParkedAt >= 300
        // 구버전에서 올라온 경우 갱신 시각이 없으므로 전송 시각을 기준으로 본다.
        let lastUpdated = guidanceUpdatedAt > 0 && guidanceGroupId == groupId
            ? guidanceUpdatedAt
            : destination.sentAt.timeIntervalSince1970
        let staleLong = nowTs - lastUpdated >= 300
        if sentAnotherDay || parkedLong || staleLong {
            holdGuidance(destination, reason: "오래된 안내 접힘")
        }
    }

    /// 차 목적지와 앱 안내를 매 샘플마다 맞춘다(2026-12-18 확정 규칙).
    /// 1) 차 목적지가 전송 유예(30초) 뒤에도 10초 이상 비어 있으면(도착·안내 종료)
    ///    앱 안내와 잠금화면 안내를 함께 끝낸다. 예전에 차 목적지를 한 번 확인한 그룹인지는
    ///    따지지 않는다(앱 재실행·반영 지연으로 확인 기록이 없어도 남지 않게).
    /// 2) 경로 안내가 목적지 도착 상태(남은 거리 50m 이하·0m)인데 차에 목적지가 없거나
    ///    P단이면 유예 없이 바로 끝낸다.
    /// 3) 차가 들고 있는 목적지와 명백히 다르면 앱 안내만 조용히 정리한다.
    /// 4) P 5분은 표시만 접고, 다시 달리면 차에 같은 목적지가 살아 있을 때 묻지 않고 이어서 안내한다.
    private func updateGuidanceExpiry(sample: VehicleSample) {
        // 연결 직후 첫 샘플에서도 밤사이 안내가 되살아나지 않게 먼저 정리한다.
        expireStaleGuidanceIfNeeded(now: sample.date, gear: sample.gear)
        guard let destination = latestDestination() else {
            if routeGuide.guide != nil { routeGuide.clear() }
            return
        }
        let groupId = destination.groupId.uuidString
        // 주행 데이터를 못 받은 샘플(기어 unknown)로는 차 목적지 유무를 판정하지 않는다.
        let carStateKnown = sample.gear != .unknown
        let carHasDestination = carStateKnown && carDestinationIsSet(sample)
        let gracePassed = sample.date.timeIntervalSince(destination.sentAt) >= Self.guidanceSwitchGrace

        // 목적지 도착 상태(남은 거리 50m 이하 또는 0m)에서 차에 목적지가 없거나 P단이면
        // 유예를 기다리지 않고 안내를 바로 끝낸다. (차는 목적지를 껐는데 화면에
        // `0 m 목적지까지 직진`이 남아 있던 문제)
        if let guide = routeGuide.guide,
           guide.remainingM <= Self.arrivalEndDistanceM,
           !carHasDestination || sample.gear == .park {
            holdGuidance(destination, reason: "목적지 도착")
            return
        }

        if carHasDestination {
            // 차가 이 목적지를 실제로 들고 있는 것을 확인했다.
            if guidanceCarConfirmedGroupId != groupId { guidanceCarConfirmedGroupId = groupId }
            if carDestinationMissingSince != nil { carDestinationMissingSince = nil }
        } else if carStateKnown, !gracePassed {
            // 전송 직후 유예 동안은 차에 목적지가 아직 반영되지 않았을 수 있어 세지 않는다.
            if carDestinationMissingSince != nil { carDestinationMissingSince = nil }
        } else if carStateKnown, gracePassed {
            // 차에서 목적지가 사라졌다(도착·안내 종료). 예전에는 차가 목적지를 들고 있는 것을
            // 한 번 확인한 그룹에만 적용했지만, 앱 재실행 등으로 확인 기록이 없어도
            // 전송 유예 뒤 10초 이상 차에 목적지가 없으면 앱 안내와 잠금화면 안내를 끝낸다.
            if carDestinationMissingSince == nil { carDestinationMissingSince = sample.date }
            if let since = carDestinationMissingSince,
               sample.date.timeIntervalSince(since) >= Self.carDestinationMissingGrace {
                holdGuidance(destination, reason: "차 목적지 사라짐")
                return
            }
        }

        // 차가 들고 있는 목적지와 앱이 안내할 목적지가 명백히 다르면 앱 안내를 바로 정리한다.
        // (차에서 직접 다른 곳을 찍었거나, 어젯밤 테스트 기록이 최신 기록으로 남아 있을 때)
        if sample.gear.isDriving, carHasDestination, gracePassed,
           !destinationMatches(car: sample.routeDestination ?? "", record: destination) {
            clearMismatchedGuidance(destination)
        }

        if sample.gear == .park {
            if guidanceParkedAt == 0 { guidanceParkedAt = sample.date.timeIntervalSince1970 }
            if sample.date.timeIntervalSince1970 - guidanceParkedAt >= 300 {
                holdGuidance(destination, reason: "P 5분 경과")
            }
        } else if sample.gear.isDriving {
            if guidanceParkedAt != 0 { guidanceParkedAt = 0 }
            // 접어 둔 안내라도 차에 같은 목적지가 살아 있으면 묻지 않고 바로 이어서 안내한다.
            // 단, 사용자가 '안내 종료'를 누른 그룹은 새 목적지를 보낼 때까지 되살리지 않는다.
            if guidanceHeldGroupId == groupId, guidanceEndedGroupId != groupId,
               carHasDestination,
               destinationMatches(car: sample.routeDestination ?? "", record: destination) {
                guidanceHeldGroupId = ""
            }
        }
    }

    /// 오래된 안내를 만료 처리한다. 12시간 지난 전송은 안내 대상이 아니다.
    private func latestDestination() -> SendRecord? {
        guard let latest = model.sendRecordsDescending.first,
              Date().timeIntervalSince(latest.sentAt) < 12 * 3600 else { return nil }
        return model.sendRecords
            .filter { $0.groupId == latest.groupId }
            .max { $0.stopIndex < $1.stopIndex }
    }

    /// 목적지를 보낸 직후에는 차의 routeDestination이 아직 이전 값일 수 있어
    /// 이 시간 동안은 불일치로 지우지 않는다.
    private static let guidanceSwitchGrace: TimeInterval = 30
    /// 차 목적지가 비어 보여도 이 시간까지는 기다린다. 차가 목적지를 다시 싣기까지의
    /// 한두 샘플 공백으로 안내를 끄지 않기 위함이다.
    private static let carDestinationMissingGrace: TimeInterval = 10
    /// 목적지 도착으로 보고 안내를 즉시 끝내는 남은 거리(m).
    private static let arrivalEndDistanceM: Double = 50

    /// 앱이 지금 안내해도 되는 목적지. 차가 다른 목적지를 들고 있으면 nil을 돌려준다.
    /// 차에서 직접 다른 곳을 찍었거나 이전 테스트 기록이 남아 있을 때
    /// 오래된 기록으로 엉뚱한 경로를 안내하는 것을 막는다.
    private func guidedDestination(sample: VehicleSample?) -> SendRecord? {
        guard let destination = latestDestination() else { return nil }
        guard let sample, carDestinationIsSet(sample) else { return destination }
        guard sample.date.timeIntervalSince(destination.sentAt) >= Self.guidanceSwitchGrace else {
            return destination
        }
        return destinationMatches(car: sample.routeDestination ?? "", record: destination)
            ? destination : nil
    }

    /// 차 목적지와 앱 안내 목적지가 다를 때 앱 안내만 조용히 정리한다.
    /// 안내를 끝난 것으로 표시하지도(guidanceHeldGroupId를 건드리지 않는다), 팝업을 띄우지도
    /// 않는다. 나중에 차에서 같은 목적지를 다시 잡으면 그대로 이어서 안내한다.
    private func clearMismatchedGuidance(_ destination: SendRecord) {
        guidanceParkedAt = 0
        carDestinationMissingSince = nil
        // 화면에 떠 있는 앱 안내만 정리한다. 잠금화면은 차가 들고 있는 목적지를 그대로
        // 보여 주므로(update가 차 기준으로 맞춘다) 여기서 되풀이해 지우지 않는다.
        guard routeGuide.guide != nil || routePanelExpanded else { return }
        routePanelExpanded = false
        if routeGuide.guide != nil { routeGuide.clear() }
        #if canImport(ActivityKit)
        // 방금까지 앱 안내로 떠 있던 잠금화면 목적지·안내 문구도 같이 지운다.
        liveActivity.clearDestination(reason: "안내 목적지 불일치")
        #endif
    }

    /// 차가 알려 주는 목적지 문자열과 앱이 안내할 목적지가 같은 곳을 가리키는지 느슨하게 본다.
    ///
    /// 차는 "회사"처럼 짧은 이름을 주고, 앱은 검색 결과의 정식 이름("발산역 5호선")을 갖는다.
    /// 그래서 공백·괄호·가운뎃점 같은 표기 차이를 걷어 낸 뒤 이름·도로명·지번 주소를 대조하고,
    /// 이름의 두 글자 이상 단어가 겹쳐도 같은 곳으로 본다. (차가 주소 형태로 줄 때 대비)
    private func destinationMatches(car rawCar: String, record: SendRecord) -> Bool {
        let car = Self.normalizedPlaceName(rawCar)
        // 차가 아무것도 주지 않으면 판단하지 않는다(기존 상동 유지).
        guard !car.isEmpty else { return true }
        let candidates = [record.placeName, record.roadAddress, record.lotAddress, record.clientName]
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let normalized = candidates.map(Self.normalizedPlaceName).filter { !$0.isEmpty }
        for text in normalized where text == car || text.contains(car) || car.contains(text) {
            return true
        }
        // 차가 "서울 강서구 공항대로 지하 267" 같은 주소를 줄 때를 위해
        // 이름·주소의 의미 있는 단어도 본다(주소 단어는 네 글자 이상만 — '서울·강서구' 같은
        // 행정구역 단어로 엉뚱하게 맞아 떨어지지 않게).
        let carTokens = Self.placeTokens(rawCar)
        let nameWords = [record.placeName, record.clientName]
            .flatMap { Self.placeTokens($0) }
        let addressWords = [record.roadAddress, record.lotAddress]
            .flatMap { Self.placeTokens($0) }
            .filter { $0.count >= 4 }
        for token in carTokens {
            if nameWords.contains(where: { $0.contains(token) || token.contains($0) }) { return true }
            if addressWords.contains(where: { $0.contains(token) || token.contains($0) }) { return true }
        }
        return false
    }

    /// 표기 차이를 걷어 낸 목적지 이름. 괄호 안은 지우고 공백·가운뎃점·마침표를 없앤다.
    private static func normalizedPlaceName(_ text: String) -> String {
        var result = ""
        var depth = 0
        for ch in text.lowercased() {
            if ch == "(" || ch == "[" || ch == "{" { depth += 1; continue }
            if ch == ")" || ch == "]" || ch == "}" { depth = max(0, depth - 1); continue }
            if depth > 0 { continue }
            if ch.isWhitespace || "·.,-/\\'".contains(ch) { continue }
            result.append(ch)
        }
        return result
    }

    /// 띄어쓰기·구두점으로 나눈 두 글자 이상 단어.
    private static func placeTokens(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace || "·,./()[]{}\"'".contains($0) })
            .map(String.init)
            .filter { $0.count >= 2 }
    }

    /// 차량이 지금 목적지를 들고 있는지. 비어 있는 문자열은 없는 것으로 본다.
    private func carDestinationIsSet(_ sample: VehicleSample) -> Bool {
        !(sample.routeDestination ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
        guard let limit = speedLimit.limitKmh else { return false }
        return displayedSpeed(sample) > Double(limit) * overSpeedFactorValue
    }

    private func arrivalText(_ minutes: Double) -> String {
        let date = Date().addingTimeInterval(minutes * 60)
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}
