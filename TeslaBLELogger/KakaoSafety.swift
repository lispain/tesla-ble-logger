import Foundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 실제 주행 경로 기준 단속 카메라 필터
//
// 카카오 안전운행 모드는 목적지 없이 돌아서 실제 주행 경로를 모른 채 주변/예측 경로의
// 단속 카메라까지 화면과 음성으로 안내한다. 그래서 고속도로 본선 주행 중에도 진출 램프·
// 옆길(빠지는 길) 카메라 멘트가 그대로 나왔다.
// shouldPlayVoiceGuide는 카카오 SDK 백그라운드 스레드에서 동기로 불리므로 @MainActor 상태를
// 직접 읽을 수 없다. NSLock으로 보호되는 스냅샷을 두고 양쪽이 같은 값을 본다.
//  - route: RouteGuideService(카카오 길찾기 REST)의 실제 안내 경로선(routePoints)
//  - lastKatec: KNSDK가 알려 준 현위치 KATEC 좌표
//  - currentLatLon: 그 현위치에 대응하는 폰 GPS의 WGS84 좌표
//  - roadIsHighway / roadLimitKmh: 지금 달리는 도로가 고속도로·자동차전용도로인지
//  - hasActiveAlert: 화면·PiP에 표시 중인 단속 배지(alert)가 있는지
final class ActiveRouteSafetyFilter {
    static let shared = ActiveRouteSafetyFilter()

    struct Snapshot {
        var route: RoutePolyline
        var lastKatec: (x: Double, y: Double)?
        var currentLatLon: (lat: Double, lon: Double)?
        var roadIsHighway: Bool
        var roadLimitKmh: Int?
        var hasActiveAlert: Bool
        /// 지금 경로상 안내 목록(guideSafeties)에 들어 있는 카메라 키.
        /// 음성 필터가 화면처럼 '주변 목록에만 있는 카메라(!inGuide)'를 구분할 수 있게 한다.
        var guideSafetyKeys: Set<String>
    }

    /// 경로선에서 이 거리(m)를 넘으면 실제 경로가 아닌 빠지는 길·옆길 카메라로 본다.
    static let offRouteThresholdM = 75.0
    /// 현위치에서 이 거리(m) 이상 먼 카메라는 정밀 대조 대상에서 뺀다.
    static let preciseRangeM = 3_000.0

    private let lock = NSLock()
    private var route = RoutePolyline()
    private var lastKatec: (x: Double, y: Double)?
    private var currentLatLon: (lat: Double, lon: Double)?
    private var roadIsHighway = false
    private var roadLimitKmh: Int?
    private var hasActiveAlert = false
    private var guideSafetyKeys: Set<String> = []

    private init() {}

    /// 안내 경로가 설정·갱신·해제(nil)될 때마다 동기화한다. 경로가 없으면 빈 경로선.
    func setRoute(_ points: [RoutePoint]) {
        let polyline = points.count >= 2 ? RoutePolyline(points: points) : RoutePolyline()
        lock.lock(); defer { lock.unlock() }
        route = polyline
    }

    func updateLastKatec(x: Double, y: Double) {
        lock.lock(); defer { lock.unlock() }
        lastKatec = (x, y)
    }

    func updatePosition(lat: Double, lon: Double) {
        lock.lock(); defer { lock.unlock() }
        currentLatLon = (lat, lon)
    }

    func updateRoad(isHighway: Bool, limitKmh: Int?) {
        lock.lock(); defer { lock.unlock() }
        roadIsHighway = isHighway
        roadLimitKmh = limitKmh
    }

    func setHasActiveAlert(_ has: Bool) {
        lock.lock(); defer { lock.unlock() }
        hasActiveAlert = has
    }

    /// 경로상 안내 목록(guideSafeties)에 들어 있는 카메라 키를 맞춘다.
    func updateGuideSafetyKeys(_ keys: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        guideSafetyKeys = keys
    }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return Snapshot(route: route, lastKatec: lastKatec, currentLatLon: currentLatLon,
                        roadIsHighway: roadIsHighway, roadLimitKmh: roadLimitKmh,
                        hasActiveAlert: hasActiveAlert, guideSafetyKeys: guideSafetyKeys)
    }

    /// KATEC 좌표(x, y)의 단속 카메라가 지금 안내 중인 경로선에서 75m 넘게 벗어났는지.
    /// 경로선·KATEC 기준점·폰 GPS 위치 중 하나라도 없으면 판단하지 않는다(false).
    /// 현위치에서 3km 이상 먼 카메라도 정밀 대조 대상이 아니라 false.
    func isOffRoute(katecX: Double, katecY: Double) -> Bool {
        let snap = snapshot()
        guard snap.route.points.count >= 2,
              let katec = snap.lastKatec,
              let here = snap.currentLatLon else { return false }
        let dx = katecX - katec.x
        let dy = katecY - katec.y
        guard dx * dx + dy * dy < Self.preciseRangeM * Self.preciseRangeM else { return false }
        // KATEC은 미터 단위 평면 좌표라 현위치로부터의 오프셋을 위경도로 환산한다.
        let safetyLat = here.lat + dy / 111_320.0
        let safetyLon = here.lon + dx / (111_320.0 * cos(here.lat * .pi / 180.0))
        let offset = snap.route.project(lat: safetyLat, lon: safetyLon).offsetM
        return offset > Self.offRouteThresholdM
    }
}

/// KNSDK 경로 주행(KNTrip) 모드로 안내할 목적지.
struct KakaoTripDestination: Equatable {
    var name: String
    var latitude: Double
    var longitude: Double
    /// 목적지 동일 판단 키(소수점 5자리 ≈ 1m).
    var key: String { String(format: "%.5f,%.5f", latitude, longitude) }
}

// MARK: - 카카오내비 KNSDK 안전운행 안내
//
// 카카오내비 길찾기 SDK(KNSDK-UI, SPM https://github.com/kakaomob/KNSDK-UI.git)로
// 단속카메라·구간단속·제한속도 안내를 받는다.
// - 목적지가 있으면: 같은 목적지로 KNTrip을 만들어 start(with: trip) 경로 주행 모드를 쓴다.
//   그러면 KNSDK가 실제 주행 경로 위의 단속·안전 정보만 안내한다.
// - 목적지가 없거나 KNTrip 생성에 실패하면: start(with: nil) 목적지 없는 안전운행 모드로
//   돌고, ActiveRouteSafetyFilter 경로선 필터가 안전장치로 빠지는 길 카메라를 거른다.
// 초기화에는 REST API 키가 아니라 같은 카카오 앱의 "네이티브 앱 키"가 필요하고,
// 카카오디벨로퍼스에 iOS 번들 ID(com.lispain.teslablelogger) 등록이 필요하다.
// 안내 세션 시작마다 /safety 사용량이 1건 차감되므로 시작/중지를 반복하지 않는다.

#if canImport(KNSDK)
import KNSDK

@MainActor
final class KakaoSafetyService: NSObject, ObservableObject,
    KNGuidance_SafetyGuideDelegate, KNGuidance_LocationGuideDelegate,
    KNGuidance_VoiceGuideDelegate, KNGuidance_RouteGuideDelegate,
    KNGuidance_GuideStateDelegate, KNGuidance_CitsGuideDelegate {
    /// PiP 타이머·AppModel이 대시보드 뷰 없이 직접 읽고 구동할 수 있게 공유한다.
    static let shared = KakaoSafetyService()
    /// 지금 경로 주행(KNTrip) 모드로 안내 중인 여정. 내비 모드(KNNaviView)를 만들 때 넘긴다.
    /// 목적지가 없거나 안전운행 모드로 돌아가면 nil.
    @Published private(set) var currentTrip: KNTrip?
    /// 내비 모드(KNNaviView)가 떠 있으면 델리게이트 콜백을 그대로 전달한다(0.7.114).
    /// nonisolated 델리게이트 메서드에서도 닿도록 스레드 안전 상자에 weak로 둔다.
    private final class NaviViewBox: @unchecked Sendable {
        weak var view: KNNaviView?
    }
    nonisolated private let naviViewBox = NaviViewBox()
    @Published var alert: CameraAlert?
    @Published var statusText = ""
    /// 카카오 단속 안내가 실제로 돌고 있는지. 주행 화면 맨 윗줄 표시에 쓴다.
    @Published var isGuiding = false
    /// 정션뷰(교차로 확대 이미지). KNGuidance_RouteGuideDelegate의 imgDirection.directionImg를 그대로 발행한다.
    /// 이미지가 없거나 안내가 끝나면 nil.
    @Published var junctionImage: UIImage?
    /// 차선 안내(좌→우 차로별 정보). KNGuide_Route.lane.laneInfos를 경량 모델로 옮겨 발행한다.
    @Published var laneInfos: [RouteLaneInfo] = []
    private(set) var isRunning = false
    private var initializedKey = ""
    private var lastKatec: (x: Double, y: Double)?
    /// 경로상 안전정보와 주변 안전정보를 따로 보관해 합친다. 목적지 없는
    /// 안전운행 모드에서는 카메라가 주변 목록으로만 오는 경우가 있어,
    /// 한쪽만 보면 아이콘이 아예 안 뜰 수 있다.
    private var guideSafeties: [KNSafety] = []
    private var aroundSafeties: [KNSafety] = []
    var onLog: ((String) -> Void)?
    private var lastDiagText = ""
    private var lastDiagAt = Date.distantPast
    /// 지금 달리고 있는 도로 종별(경로 안내가 있을 때만 KNSDK가 알려 준다).
    private var currentRoadType: KNRoadType?
    /// 직전 구간 시점 카메라의 제한속도 캐시. KNSafety_Section에 제한속도가 비어 있을 때 쓴다.
    private var lastSectionLimitKmh: Int?
    /// 구간단속 진행 중 여부. 구간 안내 객체(KNSafety_Section)가 들어오면 켜고 구간이 끝나면 끈다.
    private var sectionActive = false
    /// 구간단속 남은 거리 실시간 보간 상태(0.7.108).
    /// didUpdateSafetyGuide가 준 (remainDist, 현위치 KATEC)를 기준점으로 저장하고,
    /// 위치 안내(didUpdate aLocationGuide)가 올 때마다 이동 거리만큼 차감해
    /// KNSafety_Section.remainDist가 고정돼 있는 사이에도 거리가 매초 부드럽게 줄어들게 한다.
    private var sectionProgress: SectionProgress?
    /// 같은 구간 안에서 원본 remainDist가 이만큼 넘게 바뀌면 재측정으로 보고 기준점을 다시 잡는다.
    private static let sectionProgressRebaseM: Double = 120

    /// 구간단속 남은 거리 보간 상태.
    private struct SectionProgress {
        /// 추적 중인 구간 안내 객체의 키(코드+좌표).
        var key: String
        /// 마지막으로 받은 원본 remainDist(m).
        var rawRemainM: Double
        /// 기준점의 남은 거리(m).
        var anchorRemainM: Double
        /// 기준점이 된 현위치 KATEC 좌표.
        var anchorKatec: (x: Double, y: Double)?
        /// 기준점 이후 누적 이동 거리(m).
        var traveledM: Double
        /// 화면에 쓸 현재 남은 거리(m).
        var remainM: Double { max(0, anchorRemainM - traveledM) }
    }
    /// 단속 거리 0.2초(5Hz) 표시 보간 상태(0.7.109).
    private var alertTicker: Timer?
    private var alertTickAt = Date()
    /// 마지막 기준점(위치·SDK 갱신) 이후 속도로 차감한 누적 거리(m).
    private var alertDecrementM: Double = 0
    /// 보간 기준점이 된 단속 후보의 키.
    private var alertCandidateKey = ""
    /// 기준점 후보의 차감 전 거리(m)·구간 남은 거리(m).
    private var alertBaseDistanceM: Double = 0
    private var alertBaseSectionRemainM: Int?

    /// updateAlert를 부른 계기. 위치·SDK 값이 새로 온 경우에만 표시 보간의 기준을 다시 잡는다.
    private enum AlertResync {
        /// 주변 목록 갱신 등 — 지금 표시 보간을 유지한다.
        case none
        /// didUpdate aLocationGuide — 실제 위치 기준으로 다시 잡는다.
        case position
        /// didUpdateSafetyGuide — SDK 값(구간 remainDist)이 새로 바뀐 경우에만 다시 잡는다.
        case sdk
    }
    /// KNTrip 경로 주행 모드로 안내할 목적지. nil이면 안전운행 모드다.
    private var tripDestination: KakaoTripDestination?
    /// 지금 KNSDK가 경로 주행(KNTrip) 모드로 안내 중인 목적지 키.
    private var tripKeyActive: String?
    /// makeTrip 요청 중인 목적지 키(중복 요청 방지).
    private var tripMakingKey: String?
    /// 마지막 makeTrip 시도 목적지 키와 시각(같은 목적지 실패 시 재시도 간격 제한).
    private var tripLastAttemptKey: String?
    private var tripLastAttemptAt = Date.distantPast
    /// makeTrip 응답 세대. 목적지 변경·안전운행 복귀 때 올라가 늦은 응답을 버린다.
    private var tripGeneration = 0
    /// KNSDK 안내가 한 번이라도 시작됐는지(초기 makeTrip 실패 시 안전운행 시작 판단).
    private var guidanceActive = false
    /// 같은 목적지 makeTrip 실패 시 재시도 간격(초).
    private static let tripRetryInterval: TimeInterval = 15

    /// 네이티브 앱 키가 있으면 SDK 초기화 후 안전운행 모드를 시작한다.
    /// 이미 실행 중이면 아무것도 하지 않는다(세션 재시작 시 사용량 추가 차감 방지).
    func startIfNeeded(nativeKey: String) {
        let key = nativeKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !isRunning else { return }
        isRunning = true
        if initializedKey == key {
            startSafetyGuide()
            return
        }
        statusText = "카카오 단속 안내 연결 중..."
        KNSDK.sharedInstance()?.initialize(
            withAppKey: key,
            clientVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.7.4"
        ) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.isRunning = false
                    self.isGuiding = false
                    self.statusText = "카카오 단속 안내 인증 실패(\(error.code)). 네이티브 앱 키와 번들 ID 등록을 확인하세요."
                    return
                }
                self.initializedKey = key
                self.startSafetyGuide()
            }
        }
    }

    func stop() {
        guard isRunning else { return }
        KNSDK.sharedInstance()?.sharedGuidance()?.stop()
        isRunning = false
        isGuiding = false
        alert = nil
        statusText = ""
        sectionActive = false
        lastSectionLimitKmh = nil
        sectionProgress = nil
        stopAlertTicker()
        alertCandidateKey = ""
        alertBaseSectionRemainM = nil
        clearRouteGuideDisplay()
        guideSafeties = []
        aroundSafeties = []
        ActiveRouteSafetyFilter.shared.updateGuideSafetyKeys([])
        tripGeneration += 1
        tripKeyActive = nil
        tripMakingKey = nil
        guidanceActive = false
        currentTrip = nil
        ActiveRouteSafetyFilter.shared.setHasActiveAlert(false)
    }

    private func startSafetyGuide() {
        guard let guidance = KNSDK.sharedInstance()?.sharedGuidance() else {
            isRunning = false
            isGuiding = false
            statusText = "카카오 단속 안내를 시작하지 못했습니다."
            return
        }
        guidance.safetyGuideDelegate = self
        guidance.locationGuideDelegate = self
        guidance.voiceGuideDelegate = self
        guidance.routeGuideDelegate = self
        // 내비 모드(KNNaviView)에 전달할 안내 상태·C-ITS 콜백도 받는다(0.7.114).
        guidance.guideStateDelegate = self
        guidance.citsGuideDelegate = self
        // 경로(방향) 안내 음성은 최소 빈도로, 단속·안전운행 안내는 전부 유지한다.
        // (Rare를 안전운행에도 걸면 단속 안내 지점이 줄어들므로 방향에만 건다)
        guidance.directionFreqModeNormalWay = .rare
        // 안전운행 빈도는 .often — 원거리(.far, 약 1.1km) 반복 멘트를 줄이고
        // 중거리(550m)·안내지점(0m) 위주로만 안내한다.
        guidance.safetyFreqModeNormalWay = .often
        isGuiding = true
        tripKeyActive = nil
        tripMakingKey = nil
        tripLastAttemptKey = nil
        tripLastAttemptAt = .distantPast
        guidanceActive = false
        currentTrip = nil
        // 목적지가 있으면 같은 목적지로 KNTrip을 만들어 경로 주행 모드로 시작한다.
        // 목적지가 없거나 출발 위치가 아직 없으면 목적지 없는 안전운행 모드로 시작한다
        // (위치가 생기면 syncTripMode가 경로 주행 모드로 다시 전환한다).
        if let destination = tripDestination, startTrip(to: destination) {
            return
        }
        startSafetyMode()
    }

    // MARK: 목적지 경로 주행(KNTrip) 모드

    /// 앱이 안내 중인 실제 목적지를 넘긴다. KNSDK가 목적지 없는 안전운행 모드 대신
    /// 같은 목적지로 만든 KNTrip 경로를 따라 단속·안전 정보를 주도록 전환한다.
    func setTripDestination(name: String, latitude: Double, longitude: Double) {
        let destination = KakaoTripDestination(name: name, latitude: latitude, longitude: longitude)
        tripDestination = destination
        syncTripMode()
    }

    /// 목적지 안내가 끝나면(도착·취소·경로 없음) 안전운행 모드로 복귀한다.
    func clearTripDestination() {
        guard tripDestination != nil else { return }
        tripDestination = nil
        syncTripMode()
    }

    /// 현재 목적지(tripDestination)와 KNSDK 안내 모드를 맞춘다.
    /// - 목적지가 있으면: KNTrip을 만들어 경로 주행 모드(start(with: trip))로 전환
    /// - 목적지가 없어지면: 즉시 안전운행 모드(start(with: nil))로 복귀
    /// - makeTrip 실패·위치 없음: 안전운행 모드를 유지(경로선 필터가 안전장치로 동작)
    private func syncTripMode() {
        guard isGuiding, let guidance = KNSDK.sharedInstance()?.sharedGuidance() else { return }
        guard let destination = tripDestination else {
            tripGeneration += 1
            tripMakingKey = nil
            guard tripKeyActive != nil else { return }
            // 목적지가 없어지거나 도착·경로 취소됨 → 즉시 안전운행 모드로 복귀한다.
            tripKeyActive = nil
            currentTrip = nil
            guidance.start(with: nil, priority: .recommand, avoidOptions: 0)
            guidanceActive = true
            clearRouteGuideDisplay()
            statusText = "카카오 단속 안내 중"
            onLog?("진단: 카카오 안내 목적지 없음 → 안전운행 모드")
            return
        }
        if tripKeyActive == destination.key || tripMakingKey == destination.key { return }
        // 같은 목적지로 방금 실패했으면 잠시 뒤에 다시 시도한다(매 표본 재요청 방지).
        if tripLastAttemptKey == destination.key,
           Date().timeIntervalSince(tripLastAttemptAt) < Self.tripRetryInterval { return }
        startTrip(to: destination)
    }

    /// KNTrip 경로 주행 모드 시작을 요청한다. 출발지 좌표가 없으면 false.
    @discardableResult
    private func startTrip(to destination: KakaoTripDestination) -> Bool {
        guard let sdk = KNSDK.sharedInstance(), let startKatec = currentStartKatec(sdk) else {
            return false
        }
        let goalKatec = sdk.convertWGS84ToKATEC(withLongitude: destination.longitude,
                                               latitude: destination.latitude)
        let start = KNPOI(name: "현재 위치", x: startKatec.x, y: startKatec.y)
        let goal = KNPOI(name: destination.name, x: goalKatec.x, y: goalKatec.y)
        tripGeneration += 1
        let generation = tripGeneration
        tripMakingKey = destination.key
        tripLastAttemptKey = destination.key
        tripLastAttemptAt = Date()
        statusText = "카카오 경로 안내 준비 중..."
        onLog?("진단: 카카오 경로 여정 생성 요청 · \(destination.name) (\(destination.key))")
        sdk.makeTrip(withStart: start, goal: goal, vias: nil) { [weak self] error, trip in
            Task { @MainActor in
                guard let self, generation == self.tripGeneration else { return }
                self.tripMakingKey = nil
                if let error {
                    self.onLog?("진단: 카카오 경로 여정 생성 실패(\(error.code)) · 안전운행 모드 유지")
                    self.revertToSafetyModeIfNeeded()
                    return
                }
                guard let trip, let guidance = KNSDK.sharedInstance()?.sharedGuidance() else {
                    self.revertToSafetyModeIfNeeded()
                    return
                }
                // 내비 모드(KNNaviView)가 쓰는 현재 여정. 내비 뷰는 이 값이 바뀌면 새 여정으로 다시 만든다.
                self.currentTrip = trip
                guidance.start(with: trip, priority: .recommand, avoidOptions: 0)
                self.tripKeyActive = destination.key
                self.guidanceActive = true
                self.statusText = "카카오 경로 안내 중 · \(destination.name)"
                self.onLog?("진단: 카카오 경로 주행 모드 시작 · \(destination.name)")
            }
        }
        return true
    }

    /// 안내가 아직 시작 전이거나 옛 목적지 경로가 돌고 있을 때 안전운행 모드로 돌려놓는다.
    private func revertToSafetyModeIfNeeded() {
        guard isGuiding else { return }
        guard tripKeyActive != nil || !guidanceActive else { return }
        startSafetyMode()
    }

    /// 목적지 없는 안전운행 모드로 안내를 시작한다(start(with: nil)).
    private func startSafetyMode() {
        guard let guidance = KNSDK.sharedInstance()?.sharedGuidance() else { return }
        tripGeneration += 1
        tripMakingKey = nil
        tripKeyActive = nil
        currentTrip = nil
        clearRouteGuideDisplay()
        guidance.start(with: nil, priority: .recommand, avoidOptions: 0)
        guidanceActive = true
        statusText = "카카오 단속 안내 중"
    }

    /// KNTrip 출발지 KATEC 좌표. 폰 GPS 최신 위치를 우선하고, 없으면 KNSDK 최근 GPS를 쓴다.
    private func currentStartKatec(_ sdk: KNSDK) -> IntPoint? {
        if let here = ActiveRouteSafetyFilter.shared.snapshot().currentLatLon {
            return sdk.convertWGS84ToKATEC(withLongitude: here.lon, latitude: here.lat)
        }
        let recent = sdk.sharedGpsManager().recentGpsData
        if recent.valid {
            return IntPoint(x: Int32(recent.pos.x.rounded()), y: Int32(recent.pos.y.rounded()))
        }
        return nil
    }

    // MARK: 내비 모드(KNNaviView) 연동 (0.7.114)

    /// 내비 모드 화면(KNNaviView)을 델리게이트 콜백에 연결하고, 지금까지의 안내 상태를 한 번 밀어 넣는다.
    /// 내비 모드는 안내가 이미 시작된 뒤에 열리므로 시작·경로·위치·안전·C-ITS 정보를 바로 채워 준다.
    func attachNaviView(_ view: KNNaviView) {
        naviViewBox.view = view
        guard isGuiding, let guidance = KNSDK.sharedInstance()?.sharedGuidance() else { return }
        view.guidanceGuideStarted(guidance)
        if let routes = guidance.routesOnGuide {
            view.guidance(guidance, didUpdateRoutes: routes, multiRouteInfo: guidance.multiRouteInfo)
        }
        if let location = guidance.locationGuide {
            view.guidance(guidance, didUpdate: location)
        }
        if let route = guidance.routeGuide {
            view.guidance(guidance, didUpdateRouteGuide: route)
        }
        if let safety = guidance.safetyGuide {
            view.guidance(guidance, didUpdateSafetyGuide: safety)
        }
        if let safeties = guidance.aroundSafeties {
            view.guidance(guidance, didUpdateAroundSafeties: safeties)
        }
        if let cits = guidance.citsGuide {
            view.guidance(guidance, didUpdateCitsGuide: cits)
        }
    }

    /// 내비 모드 화면이 닫히면 델리게이트 전달을 멈춘다.
    func detachNaviView(_ view: KNNaviView) {
        if naviViewBox.view === view { naviViewBox.view = nil }
    }

    /// 델리게이트 콜백을 지금 떠 있는 KNNaviView에도 그대로 전달한다.
    /// KNSDK는 모든 콜백을 메인스레드로 보내므로 assumeIsolated로 메인 액터에 올라 호출하고,
    /// 혹시 다른 스레드에서 오면 메인 큐로 넘긴다.
    nonisolated private func forwardToNaviView(_ body: @MainActor @escaping (KNNaviView) -> Void) {
        guard let view = naviViewBox.view else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { body(view) }
        } else {
            Task { @MainActor in body(view) }
        }
    }

    // MARK: KNGuidance_GuideStateDelegate

    nonisolated func guidanceGuideStarted(_ aGuidance: KNGuidance) {
        forwardToNaviView { $0.guidanceGuideStarted(aGuidance) }
    }

    nonisolated func guidanceCheckingRouteChange(_ aGuidance: KNGuidance) {
        forwardToNaviView { $0.guidanceCheckingRouteChange(aGuidance) }
    }

    nonisolated func guidanceOutOfRoute(_ aGuidance: KNGuidance) {
        forwardToNaviView { $0.guidanceOutOfRoute(aGuidance) }
    }

    nonisolated func guidanceRouteUnchanged(_ aGuidance: KNGuidance) {
        forwardToNaviView { $0.guidanceRouteUnchanged(aGuidance) }
    }

    nonisolated func guidance(_ aGuidance: KNGuidance, routeUnchangedWithError aError: KNError) {
        forwardToNaviView { $0.guidance(aGuidance, routeUnchangedWithError: aError) }
    }

    nonisolated func guidanceRouteChanged(_ aGuidance: KNGuidance, fromRoute aFromRoute: KNRoute,
                                          fromLocation aFromLocation: KNLocation, toRoute aToRoute: KNRoute,
                                          toLocation aToLocation: KNLocation, reason aChangeReason: KNGuideRouteChangeReason) {
        // KNNaviView의 경로 변경 UI 갱신 핸들러는 guidance 하나만 받는다.
        forwardToNaviView { $0.guidanceRouteChanged(aGuidance) }
    }

    nonisolated func guidanceGuideEnded(_ aGuidance: KNGuidance) {
        // 안내 종료 시 KNNaviView에는 주행 결과 창을 띄우게 한다(앱 안내 종료는 naviViewGuideEnded에서).
        forwardToNaviView { $0.guidanceGuideEnded(aGuidance, isShowDriveResultDialog: true) }
    }

    nonisolated func guidance(_ aGuidance: KNGuidance, didUpdateRoutes aRoutes: [KNRoute],
                              multiRouteInfo aMultiRouteInfo: KNMultiRouteInfo?) {
        forwardToNaviView {
            $0.guidance(aGuidance, didUpdateRoutes: aRoutes, multiRouteInfo: aMultiRouteInfo)
        }
    }

    nonisolated func guidance(_ aGuidance: KNGuidance, didUpdateIndoorRoute aRoute: KNRoute?) {
        forwardToNaviView { $0.guidance(aGuidance, didUpdateIndoor: aRoute) }
    }

    // MARK: KNGuidance_CitsGuideDelegate

    nonisolated func guidance(_ aGuidance: KNGuidance, didUpdateCitsGuide aCitsGuide: KNGuide_Cits) {
        forwardToNaviView { $0.guidance(aGuidance, didUpdateCitsGuide: aCitsGuide) }
    }

    // MARK: KNGuidance_LocationGuideDelegate

    nonisolated func guidance(_ aGuidance: KNGuidance, didUpdate aLocationGuide: KNGuide_Location) {
        // 내비 모드(KNNaviView)에도 위치 갱신을 그대로 전달한다.
        forwardToNaviView { $0.guidance(aGuidance, didUpdate: aLocationGuide) }
        let pos = aLocationGuide.gpsMatched.pos
        let roadType = aLocationGuide.location?.roadType
            ?? aLocationGuide.locationForPrimaryRoute?.roadType
        // 배경 스레드 음성 필터가 쓰는 현위치 KATEC 기준점을 받는 즉시 맞춘다.
        ActiveRouteSafetyFilter.shared.updateLastKatec(x: pos.x, y: pos.y)
        Task { @MainActor in
            let previous = self.lastKatec
            self.lastKatec = (pos.x, pos.y)
            // 구간단속 중이면 이동 거리만큼 남은 거리를 바로 줄인다.
            if let previous {
                self.advanceSectionProgress(from: previous, to: (pos.x, pos.y))
            }
            if let roadType { self.currentRoadType = roadType }
            self.refreshRoadSnapshot()
            // 위치가 갱신될 때마다 단속 배지·남은 거리를 바로 다시 계산하고
            // 5Hz 보간 기준을 실제 위치 기준으로 다시 맞춘다.
            self.updateAlert(resync: .position)
        }
    }

    // MARK: KNGuidance_RouteGuideDelegate

    /// KNTrip 경로 주행 모드에서 경로 안내 정보가 갱신될 때 호출된다.
    /// 경로 이탈 자동 재탐색(useAutoReroute 기본 켜짐)은 KNSDK가 내부적으로 처리한다.
    /// 화면 TBT·네비 모드는 기존 RouteGuideService가 맡고, 음성은 shouldPlayVoiceGuide 규칙을 따른다.
    /// 여기서는 정션뷰(교차로 확대 이미지)와 차선 안내(laneInfos)만 발행한다.
    nonisolated func guidance(_ aGuidance: KNGuidance, didUpdateRouteGuide aRouteGuide: KNGuide_Route) {
        // 내비 모드(KNNaviView)에도 경로 안내 갱신을 그대로 전달한다.
        forwardToNaviView { $0.guidance(aGuidance, didUpdateRouteGuide: aRouteGuide) }
        // aRouteGuide의 세부 항목 중 바뀐 것만 새 객체로 오고, 안 바뀐 항목은 이전과 같은 객체로 온다.
        let image = aRouteGuide.imgDirection?.directionImg
        let lanes: [RouteLaneInfo] = (aRouteGuide.lane?.laneInfos ?? []).map { info in
            RouteLaneInfo(turnType: Int(info.turnType),
                          highlightType: Int(info.highlightType),
                          suggest: Int(info.suggest),
                          pocketType: Int(info.pocketType),
                          busType: Int(info.busType),
                          facilityType: Int(info.facilityType),
                          colorType: Int(info.colorType))
        }
        Task { @MainActor in
            // UIImage는 내용 비교가 불가능해 참조 동일성으로만 중복 발행을 거른다.
            if self.junctionImage !== image { self.junctionImage = image }
            if self.laneInfos != lanes { self.laneInfos = lanes }
        }
    }

    /// 정션뷰·차선 안내 표시를 비운다(안내 중지·안전운행 모드 복귀 시).
    private func clearRouteGuideDisplay() {
        if junctionImage != nil { junctionImage = nil }
        if !laneInfos.isEmpty { laneInfos = [] }
    }

    // MARK: KNGuidance_SafetyGuideDelegate

    nonisolated func guidance(_ aGuidance: KNGuidance, didUpdateSafetyGuide aSafetyGuide: KNGuide_Safety) {
        // 내비 모드(KNNaviView)에도 안전운행 갱신을 그대로 전달한다.
        forwardToNaviView { $0.guidance(aGuidance, didUpdateSafetyGuide: aSafetyGuide) }
        let safeties = aSafetyGuide.safetiesOnGuide
        // 배경 스레드 음성 필터가 같은 목록을 보도록 즉시 스냅샷 키를 맞춘다.
        let keys = Set(safeties.map { Self.safetyKey($0) })
        ActiveRouteSafetyFilter.shared.updateGuideSafetyKeys(keys)
        Task { @MainActor in
            self.guideSafeties = safeties
            // SDK 값이 새로 들어오면 5Hz 보간 기준을 다시 맞춘다.
            self.updateAlert(resync: .sdk)
        }
    }

    nonisolated func guidance(_ aGuidance: KNGuidance, didUpdateAroundSafeties aSafeties: [KNSafety]?) {
        // 내비 모드(KNNaviView)에도 주변 안전운행 정보를 그대로 전달한다.
        forwardToNaviView { $0.guidance(aGuidance, didUpdateAroundSafeties: aSafeties) }
        let safeties = aSafeties ?? []
        Task { @MainActor in
            self.aroundSafeties = safeties
            // 주변 목록 갱신은 지금 보간 중인 거리를 되돌리지 않는다.
            self.updateAlert(resync: .none)
        }
    }

    // MARK: KNGuidance_VoiceGuideDelegate
    // 음성 안내는 카카오내비 설정처럼 항목별로 켜고 끈다(설정 탭 > 네비 · 단속 안내).
    // shouldPlayVoiceGuide에서 true를 반환하면 SDK가 기본 음성을 재생한다.
    // 그래서 카카오 안내 중에는 앱 자체 비프/TTS(AlertSound)를 울리지 않는다.
    //
    // 마스터: 음성 안내 멘트(voiceGuide)
    // 항목:  단속 카메라(voiceCamera) · 과속 경고(voiceOverSpeed) · 어린이보호구역(voiceSchoolZone)
    //        버스전용차로(voiceBusLane) · 방향 안내(voiceTurn) · 경로 안내(voiceRoute)
    //        기타 주의/시설 안내(voiceFacility — 높이제한·중량제한·터널·휴게소 등, 기본 꺼짐)
    // 끔:   시작/종료, 상세 차선, 다중 경로, 하이패스, 직진, 교통 확인, 경로 유지,
    //       GPS 연결, 링크 음성 등 나머지 경로 멘트
    // 방향 안내 빈도 자체도 directionFreqModeNormalWay=.rare로 줄여 두었다.
    // 안전운행 빈도는 .often으로 줄이고(원거리 반복 멘트 제거), safety·alram 계열은
    // 속도단속·구간단속 코드만 재생한다(사고다발·과속방지턱 등 주의 지점 멘트는 끈다).

    nonisolated func guidance(_ aGuidance: KNGuidance, shouldPlayVoiceGuide aVoiceGuide: KNGuide_Voice,
                              replaceSndData aNewData: AutoreleasingUnsafeMutablePointer<NSData?>?) -> Bool {
        // 통화 중에는 내비 음성 안내를 내지 않는다(통화가 끝나면 바로 다시 들린다).
        guard !CallState.isOnCall else { return false }
        // 재생 여부를 먼저 판단한다(단속 스위치 통합·항목별 설정 규칙 그대로).
        // 배경 스레드에서 불리므로 NSLock 스냅샷(경로선·도로 종별·표시 중 단속)을 읽는다.
        let roadSnapshot = ActiveRouteSafetyFilter.shared.snapshot()
        let allowed: Bool
        if aVoiceGuide.voiceCode == .alert {
            // 단속 카메라·과속 경고는 '과속 단속 경고'(cameraAlerts)에 통합됐다.
            // 음성 안내 멘트나 상세 항목이 꺼져 있어도, 통합 스위치가 켜져 있으면
            // 단속 음성은 재생하고 꺼져 있으면 재생하지 않는다.
            // 화면에 띄울 단속 배지(alert)가 없으면 경고음도 울리지 않는다
            // (빠지는 길·옆길·저속 램프 카메라로 걸러져 배지가 비었는데 소리만 나는 것 방지).
            allowed = DriveSettings.cameraAlerts && roadSnapshot.hasActiveAlert
        } else if aVoiceGuide.voiceCode == .safety || aVoiceGuide.voiceCode == .alram {
            if let safety = aVoiceGuide.guideObj as? KNSafety {
                // 화면 단속 배지에서도 뺀 카메라(끼어들기·진로변경 구간단속 등)는 멘트도 내지 않는다.
                guard Self.isDrivingCameraCode(safety.code) else { return false }
                // safety·alram 계열은 속도단속·구간단속만 안내한다.
                // 사고다발·과속방지턱·졸음쉼터 등 주의 지점과 버스전용차로·갓길·지정차로·안전벨트·
                // 단순 신호위반·어린이보호구역 코드는 조용히 넘긴다(속도단속 외 멘트 최소화).
                guard Self.isSpeedEnforcementCode(safety.code) else { return false }
                // 실제 주행 경로선에서 75m 넘게 벗어난 카메라(진출 램프·옆길)는 멘트를 내지 않는다.
                if Self.isOffRouteSafety(safety) { return false }
                // 아래 기준은 화면 단속 배지(updateAlert)의 makeCandidate와 1:1로 맞춘다.
                let roadIsHighway = roadSnapshot.roadIsHighway
                let mainRoad = roadIsHighway || (roadSnapshot.roadLimitKmh ?? 0) >= 70
                let inGuide = roadSnapshot.guideSafetyKeys.contains(Self.safetyKey(safety))
                let camera = safety as? KNSafety_Camera
                let rawLimit = Int(camera?.speedLimit ?? 0)
                let cameraLimit = rawLimit > 0 ? rawLimit : nil
                // 옆 도로 저속 카메라 멘트 차단:
                // 고속도로·자동차전용도로 또는 국도(제한 70km/h 이상) 본선 주행 중
                // 경로상 목록에 없는 주변 카메라(!inGuide)이거나 고속도로 주행일 때
                // 60km/h 이하·어린이보호구역 카메라는 본선 카메라가 아니라고 보고 멘트를 내지 않는다.
                if camera != nil, mainRoad {
                    let slowSide = (cameraLimit.map { $0 <= 60 } ?? false)
                        || safety.code == .childrenProtectionZone
                    if slowSide && (!inGuide || roadIsHighway) { return false }
                }
                // 화면 배지와 같은 최대 표시 거리: 일반 단속 카메라는 현위치에서 직선거리가
                // CameraAlertDistance.maxDistance를 넘으면 아직 배지가 안 뜬 상태라 멘트를 내지 않는다.
                let isSection = Self.isSectionCode(safety.code) || safety is KNSafety_Section
                if !isSection, let lastKatec = roadSnapshot.lastKatec {
                    let isHighway = CameraAlertDistance.isHighway(limitKmh: cameraLimit,
                                                                   roadIsHighway: roadIsHighway)
                    let dx = safety.location.pos.x - lastKatec.x
                    let dy = safety.location.pos.y - lastKatec.y
                    let toCamera = (dx * dx + dy * dy).squareRoot()
                    if toCamera > CameraAlertDistance.maxDistance(isHighway: isHighway) { return false }
                }
                if safety is KNSafety_Camera || safety is KNSafety_Section {
                    allowed = DriveSettings.cameraAlerts
                } else {
                    allowed = false
                }
            } else {
                // 지점 정보(guideObj)가 없는 알람은 화면 단속 배지가 떠 있을 때만 허용한다.
                // 화면에 단속 배지가 없는 상태에서 멘트만 나오는 것을 막는 안전장치.
                allowed = DriveSettings.cameraAlerts && roadSnapshot.hasActiveAlert
            }
        } else {
            allowed = Self.detailedVoiceAllowed(aVoiceGuide)
        }
        guard allowed else { return false }
        // KNNaviView에도 재생 여부를 그대로 전달한다(내비 화면의 음성 안내 표시 갱신).
        // aNewData 포인터는 이 호출 동안만 유효하므로 메인스레드에서 바로 전달한다.
        if Thread.isMainThread, let naviView = naviViewBox.view {
            MainActor.assumeIsolated {
                _ = naviView.guidance(aGuidance, shouldPlayVoiceGuide: aVoiceGuide, replaceSndData: aNewData)
            }
        }
        // 빈도를 .often으로 줄여도 남는 원거리(.far, 약 1.1km) 안전운행 멘트는 한 번 더 거른다.
        if aVoiceGuide.voiceCode == .safety && aVoiceGuide.voiceDist == .far { return false }
        // 재생을 허용하기 전에 볼륨을 적용한다. 경고(.alert)는 경고음 볼륨,
        // 그 밖의 안내 멘트(.safety·.alram·.turn·.route 등)는 안내 멘트 볼륨이다.
        let volume = aVoiceGuide.voiceCode == .alert ? DriveSettings.alertVolume : DriveSettings.voiceVolume
        aVoiceGuide.setVolume(Float(volume))
        return true
    }

    /// 음성 안내 멘트 마스터(voiceGuide)와 항목별 스위치에 따른 재생 여부.
    /// 예전에 델리게이트 안에 있던 판단을 그대로 옮긴 것이다.
    nonisolated private static func detailedVoiceAllowed(_ aVoiceGuide: KNGuide_Voice) -> Bool {
        // 그 밖의 안내는 설정에서 음성 안내 멘트를 끄면 재생하지 않는다.
        guard DriveSettings.voiceGuide else { return false }
        switch aVoiceGuide.voiceCode {
        case .safety, .alram:
            // 안전운행 안내는 어떤 지점인지(guideObj)에 따라 항목이 갈린다.
            guard let safety = aVoiceGuide.guideObj as? KNSafety else {
                // 알람(통과 안내)처럼 지점 정보가 없으면 단속 안내로 본다.
                return DriveSettings.voiceCamera
            }
            // 높이제한·중량제한·과적 같은 시설/화물 제한 안내는 기타 주의 항목(기본 꺼짐).
            if Self.isFacilityCode(safety.code) { return DriveSettings.voiceFacility }
            if safety.code == .childrenProtectionZone { return DriveSettings.voiceSchoolZone }
            if safety is KNSafety_Camera { return DriveSettings.voiceCamera }
            // 그 밖의 주의 지점(사고다발·안개·과속방지턱·졸음쉼터 등)은 시설/주의 항목을 따른다.
            return DriveSettings.voiceFacility
        case .alert:
            return DriveSettings.voiceOverSpeed
        case .schoolZone:
            return DriveSettings.voiceSchoolZone
        case .busLaneGuide:
            return DriveSettings.voiceBusLane
        case .turn:
            // 방향 안내는 가장 가까운 지점에서만(빈도는 위에서 .rare로 줄여 두었다).
            return DriveSettings.voiceTurn && aVoiceGuide.voiceDist == .atPos
        case .outOfRoute, .routeChanged:
            return DriveSettings.voiceRoute
        default:
            return false
        }
    }

    nonisolated func guidance(_ aGuidance: KNGuidance, willPlayVoiceGuide aVoiceGuide: KNGuide_Voice) {
        forwardToNaviView { $0.guidance(aGuidance, willPlayVoiceGuide: aVoiceGuide) }
    }

    nonisolated func guidance(_ aGuidance: KNGuidance, didFinishPlayVoiceGuide aVoiceGuide: KNGuide_Voice) {
        forwardToNaviView { $0.guidance(aGuidance, didFinishPlayVoiceGuide: aVoiceGuide) }
    }

    // MARK: 변환

    private func updateAlert(resync: AlertResync = .none) {
        struct SafetyEntry {
            let safety: KNSafety
            var inGuide: Bool
            var inAround: Bool
        }
        struct Candidate {
            let safety: KNSafety
            let distance: Double
            let sectionAvg: Int?
            let sectionRemain: Int?
            let isSection: Bool
            let limitKmh: Int?
            let cameraLimitKmh: Int?
            let onViolation: Bool
        }
        // 두 목록을 합치고 같은 카메라(코드+좌표)는 한 번만 센다. 경로상 목록에 있으면 그쪽 표시를 남긴다.
        var byKey: [String: SafetyEntry] = [:]
        var keyOrder: [String] = []
        for safety in guideSafeties {
            let k = Self.safetyKey(safety)
            if var entry = byKey[k] {
                entry.inGuide = true
                byKey[k] = entry
            } else {
                keyOrder.append(k)
                byKey[k] = SafetyEntry(safety: safety, inGuide: true, inAround: false)
            }
        }
        for safety in aroundSafeties {
            let k = Self.safetyKey(safety)
            if var entry = byKey[k] {
                entry.inAround = true
                byKey[k] = entry
            } else {
                keyOrder.append(k)
                byKey[k] = SafetyEntry(safety: safety, inGuide: false, inAround: true)
            }
        }
        let entries = keyOrder.compactMap { byKey[$0] }

        // KNSafety_Section이 목록에서 사라졌다면 구간 보간 캐시도 버린다.
        if !entries.contains(where: { $0.safety is KNSafety_Section }) {
            sectionProgress = nil
        }

        // 현재 도로가 고속도로·자동차전용도로인지. 경로상 도로 종별(KNRoadType_Highway == 0,
        // 도시고속도로 포함)이거나, 지금 도로의 제한속도가 90km/h 이상이면 고속도로로 본다.
        let roadLimit = SpeedLimitService.shared.limitKmh
        let roadIsHighway = (currentRoadType?.rawValue ?? -1) == 0
            || (roadLimit ?? 0) >= CameraAlertDistance.highwaySpeedLimitKmh
        // 배경 스레드의 음성 필터가 같은 도로 종별을 보도록 스냅샷에 남긴다.
        ActiveRouteSafetyFilter.shared.updateRoad(isHighway: roadIsHighway, limitKmh: roadLimit)

        // 구간 진행 중(KNSafety_Section 또는 구간 코드)이면 구간 상태를 켠다.
        let hasSectionProgress = entries.contains { entry in
            entry.safety is KNSafety_Section
                || entry.safety.code == .speedViolationSection
                || entry.safety.code == .speedViolationSectionHalf
        }
        if hasSectionProgress { sectionActive = true }
        let inSection = sectionActive || hasSectionProgress

        func makeCandidate(_ entry: SafetyEntry) -> Candidate? {
            let safety = entry.safety
            let isSectionInstance = safety is KNSafety_Section
            let isSection = isSectionInstance || Self.isSectionCode(safety.code)
            // 승용차 단속 카메라·구간단속만 화면에 띄운다. 높이제한·주정차·정보수집·끼어들기 단속은 뺀다.
            // (KNSafety_Section은 KNSafety_Camera가 아닌 빌드가 있어 KNSafety_Section도 직접 후보에 넣는다)
            guard (safety is KNSafety_Camera) || isSectionInstance,
                  Self.isDrivingCameraCode(safety.code) else { return nil }
            // 실제 주행 경로선에서 75m 넘게 벗어난 카메라(진출 램프·옆길)는 뺀다.
            // 구간단속(시점·종점·구간)은 대표 좌표가 달라 isOffRouteSafety가 제외한다.
            if Self.isOffRouteSafety(safety) { return nil }
            // 지나간 카메라는 띄우지 않는다. 다만 구간 진행 객체(KNSafety_Section)는 초입 카메라를 지난 뒤
            // 들어오는 안내라 passed 여부와 상관없이 통과시킨다.
            if !isSectionInstance && safety.passed { return nil }
            let camera = safety as? KNSafety_Camera
            var sectionAvg: Int?
            var sectionRemain: Int?
            if let section = safety as? KNSafety_Section {
                sectionAvg = section.sectionAvrSpeed > 0 ? Int(section.sectionAvrSpeed) : nil
                let rawRemain = Double(section.remainDist)
                if rawRemain > 0 {
                    // 원본 remainDist에 지금 위치 기준점을 잡고, 위치 갱신으로 보간한 값을 쓴다.
                    let remain = syncSectionProgress(key: Self.safetyKey(safety), rawRemainM: rawRemain)
                    sectionRemain = max(0, Int(remain.rounded()))
                }
            }
            let rawLimit = Int(camera?.speedLimit ?? 0)
            let cameraLimit = rawLimit > 0 ? rawLimit : nil
            // KNSafety_Section에 제한속도가 없을 수 있어 직전 구간 시점 카메라 제한속도, 없으면 도로 제한속도로 폴백.
            let limit = cameraLimit ?? (isSection ? (lastSectionLimitKmh ?? roadLimit) : nil)
            let isHighway = CameraAlertDistance.isHighway(limitKmh: limit, roadIsHighway: roadIsHighway)

            // 옆 도로 저속 이면도로 카메라 오인식 방지:
            // 고속도로·자동차전용도로(또는 본선 제한속도 70km/h 이상)인데 주변 목록에만 있고
            // 제한속도가 60km/h 이하(진출 램프 포함, 어린이보호구역 코드 포함)면 본선 카메라가 아니라고 보고 뺀다.
            // 제한속도를 모르는(0/nil) 카메라는 거르지 않는다(nil을 0으로 치환하면 <=60에 걸려 버린다).
            if entry.inAround && !entry.inGuide {
                let mainRoad = roadIsHighway || (roadLimit ?? 0) >= 70
                let slowSide = (limit.map { $0 <= 60 } ?? false)
                    || safety.code == .childrenProtectionZone
                if mainRoad && slowSide { return nil }
            }

            // KATEC 좌표는 미터 단위라 직선거리로 카메라까지 남은 거리를 근사한다.
            var toCamera = 0.0
            if let lastKatec {
                let dx = safety.location.pos.x - lastKatec.x
                let dy = safety.location.pos.y - lastKatec.y
                toCamera = (dx * dx + dy * dy).squareRoot()
            }
            // 구간 진행 중에는 구간 길이가 안내 거리보다 길어도 사라지지 않게 직선거리 컷을 건너뛴다.
            let sectionInProgress = isSectionInstance || sectionRemain != nil || sectionAvg != nil
                || (isSection && inSection)
            if !sectionInProgress {
                guard toCamera <= CameraAlertDistance.maxDistance(isHighway: isHighway) else { return nil }
            }
            // 구간 단속은 화면에 구간 내 남은 거리(remainDist)를 보여 준다.
            let distance = sectionRemain.map { Double($0) } ?? toCamera
            return Candidate(safety: safety, distance: distance, sectionAvg: sectionAvg,
                             sectionRemain: sectionRemain, isSection: isSection,
                             limitKmh: limit, cameraLimitKmh: cameraLimit,
                             onViolation: camera?.onViolation ?? false)
        }

        let guideCandidates = entries.filter { $0.inGuide }.compactMap(makeCandidate)
        let aroundCandidates = entries.filter { !$0.inGuide }.compactMap(makeCandidate)
        // 경로상 목록에 유효한 단속 후보가 있으면 그것을 우선한다.
        // 주변 목록(aroundSafeties)이 본선 안내를 덮어쓰지 않게 한다.
        let candidates = guideCandidates.isEmpty ? aroundCandidates : guideCandidates
        // 목록 순서가 거리순이라는 보장이 없어 가장 가까운 카메라를 고른다.
        // 다만 구간단속 진행 객체(KNSafety_Section)가 있으면 구간 안의 다른 카메라보다 그 후보의
        // 남은 거리를 우선 유지해, 짧은 거리의 카메라 쪽으로 배지가 튀지 않게 한다.
        let sectionCandidates = candidates.filter { $0.safety is KNSafety_Section }
        let picked = sectionCandidates.min { $0.distance < $1.distance }
            ?? candidates.min { $0.distance < $1.distance }

        guard let picked else {
            // 구간 진행 중이었다면 구간이 끝난 것이므로 제한속도 캐시를 비운다.
            // 초입 카메라를 막 지나 구간 객체가 아직 오기 전의 짧은 공백에서는 캐시를 유지한다.
            if sectionActive {
                sectionActive = false
                lastSectionLimitKmh = nil
                sectionProgress = nil
            }
            if alert != nil { AlertSound.shared.cameraCleared() }
            alert = nil
            alertCandidateKey = ""
            alertDecrementM = 0
            alertBaseSectionRemainM = nil
            stopAlertTicker()
            ActiveRouteSafetyFilter.shared.setHasActiveAlert(false)
            logDiag("카카오 단속 없음: 경로상 \(guideSafeties.count)개·주변 \(aroundSafeties.count)개, 후보 경로 \(guideCandidates.count)·주변 \(aroundCandidates.count)개, 현위치 \(lastKatec == nil ? "없음" : "있음")")
            return
        }
        if picked.isSection {
            if let limit = picked.cameraLimitKmh { lastSectionLimitKmh = limit }
        } else {
            sectionActive = false
            lastSectionLimitKmh = nil
            sectionProgress = nil
        }
        logDiag("카카오 단속 선택: \(Self.name(for: picked.safety.code, isSection: picked.isSection)) \(Int(picked.distance))m, 후보 경로 \(guideCandidates.count)·주변 \(aroundCandidates.count)개")
        // 후면 단속: 뒤에서 찍는 카메라. 구간 단속으로 인식된 카메라(isSection)는
        // 구간 아이콘이 우선이라 후면 표시를 켜지 않는다.
        let isBackward = !picked.isSection && Self.isBackwardCode(picked.safety.code)
        // 5Hz 속도 기반 보간 기준 맞춤(0.7.109).
        let pickedKey = "\(Self.safetyKey(picked.safety))|\(picked.isSection ? "section" : "camera")"
        if pickedKey != alertCandidateKey {
            // 다른 카메라·구간으로 바뀌면 차감을 새로 시작한다.
            alertCandidateKey = pickedKey
            alertDecrementM = 0
        } else {
            switch resync {
            case .position:
                alertDecrementM = 0
            case .sdk:
                // 구간단속은 SDK가 새 remainDist를 줘서 기준 거리가 실제로 바뀐 경우에만 다시 잡는다.
                if picked.safety is KNSafety_Section, picked.distance != alertBaseDistanceM {
                    alertDecrementM = 0
                }
            case .none:
                break
            }
        }
        alertBaseDistanceM = picked.distance
        alertBaseSectionRemainM = picked.sectionRemain
        let displayDistance = max(0, picked.distance - alertDecrementM)
        let displaySectionRemain = picked.sectionRemain.map {
            max(0, Int((Double($0) - alertDecrementM).rounded()))
        }
        alert = CameraAlert(
            distanceM: displayDistance,
            limitKmh: picked.limitKmh,
            name: Self.name(for: picked.safety.code, isSection: picked.isSection),
            isOverSpeed: picked.onViolation,
            isSection: picked.isSection,
            sectionAvgSpeedKmh: picked.sectionAvg,
            sectionRemainM: displaySectionRemain,
            isBackward: isBackward
        )
        startAlertTickerIfNeeded()
        ActiveRouteSafetyFilter.shared.setHasActiveAlert(true)
        // 멘트/경고음은 카카오 SDK 음성 안내가 담당하므로 앱 비프/TTS는 울리지 않는다.
        // (카카오 키가 없어 OSM으로 대체될 때만 AlertSound가 동작한다)
    }

    /// 구간단속 원본 남은 거리(didUpdateSafetyGuide)를 보간 상태와 맞춘다.
    /// - 새 구간(키 변경)이면 현재 위치를 기준점으로 남은 거리를 새로 잡는다.
    /// - 같은 구간이면 원본이 크게 바뀐 경우에만 기준점을 다시 잡고,
    ///   그 밖에는 남은 거리가 늘어나지(역주행) 않도록 내려가는 쪽만 반영한다.
    private func syncSectionProgress(key: String, rawRemainM: Double) -> Double {
        if var progress = sectionProgress, progress.key == key {
            if abs(rawRemainM - progress.rawRemainM) >= Self.sectionProgressRebaseM {
                progress.rawRemainM = rawRemainM
                progress.anchorRemainM = rawRemainM
                progress.anchorKatec = lastKatec
                progress.traveledM = 0
            } else {
                progress.rawRemainM = rawRemainM
                if progress.anchorKatec == nil { progress.anchorKatec = lastKatec }
                // 지금 표시값(anchorRemainM - traveledM)이 새 원본보다 커지지 않게만 맞춘다.
                progress.anchorRemainM = min(progress.anchorRemainM, rawRemainM + progress.traveledM)
            }
            sectionProgress = progress
            return progress.remainM
        }
        sectionProgress = SectionProgress(key: key, rawRemainM: rawRemainM,
                                          anchorRemainM: rawRemainM,
                                          anchorKatec: lastKatec, traveledM: 0)
        return rawRemainM
    }

    /// 위치 안내(didUpdate aLocationGuide)가 올 때마다 이동 거리를 구간단속 남은 거리에서 차감한다.
    private func advanceSectionProgress(from previous: (x: Double, y: Double),
                                        to current: (x: Double, y: Double)) {
        guard var progress = sectionProgress else { return }
        let moved = hypot(current.x - previous.x, current.y - previous.y)
        guard moved > 0 else { return }
        progress.traveledM = min(progress.anchorRemainM, progress.traveledM + moved)
        sectionProgress = progress
    }

    // MARK: 단속 거리 0.2초(5Hz) 표시 보간

    /// alert가 떠 있는 동안 0.2초마다 표시 거리를 줄이는 타이머를 시작한다.
    private func startAlertTickerIfNeeded() {
        guard alertTicker == nil else { return }
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickAlertDisplay() }
        }
        RunLoop.main.add(timer, forMode: .common)
        alertTicker = timer
        alertTickAt = Date()
    }

    private func stopAlertTicker() {
        alertTicker?.invalidate()
        alertTicker = nil
        alertDecrementM = 0
    }

    /// 최신 속도(테슬라 BLE 연결 시 차량 실시간 속도 우선, 미연결 시 폰 GPS 속도)로
    /// 0.2초 동안 이동한 거리만큼 화면 표시용 단속 거리·구간단속 남은 거리를 줄인다.
    /// 1km/h 이하 정차 중에는 줄이지 않는다.
    private func tickAlertDisplay() {
        let now = Date()
        let dt = min(max(now.timeIntervalSince(alertTickAt), 0), 0.5)
        alertTickAt = now
        guard var next = alert else {
            stopAlertTicker()
            return
        }
        let speed = DriveLiveState.shared.interpolationSpeedKmh ?? 0
        guard speed > 1 else { return }
        let delta = dt * speed / 3.6
        guard delta > 0 else { return }
        alertDecrementM += delta
        next.distanceM = max(0, alertBaseDistanceM - alertDecrementM)
        if let baseRemain = alertBaseSectionRemainM {
            next.sectionRemainM = max(0, Int((Double(baseRemain) - alertDecrementM).rounded()))
        }
        alert = next
    }

    /// 현재 도로 종별·제한속도를 단속 필터 스냅샷에 반영한다.
    private func refreshRoadSnapshot() {
        let roadLimit = SpeedLimitService.shared.limitKmh
        let roadIsHighway = (currentRoadType?.rawValue ?? -1) == 0
            || (roadLimit ?? 0) >= CameraAlertDistance.highwaySpeedLimitKmh
        ActiveRouteSafetyFilter.shared.updateRoad(isHighway: roadIsHighway, limitKmh: roadLimit)
    }

    /// 화면 단속 목록과 음성 필터가 같은 카메라를 같은 키로 맞추기 위한 키(코드+좌표).
    nonisolated static func safetyKey(_ safety: KNSafety) -> String {
        "\(safety.code)|\(Int(safety.location.pos.x))|\(Int(safety.location.pos.y))"
    }

    /// 실제 주행 경로선(routePoints)에서 75m 넘게 벗어난 단속 카메라인지.
    /// 목적지 없는 안전운행 모드가 진출 램프·옆길 카메라를 본선 단속으로 안내하지 않게 한다.
    /// 구간단속(시점·종점·구간 객체)은 진행 중 대표 좌표가 실제 위치와 달라 제외한다.
    nonisolated static func isOffRouteSafety(_ safety: KNSafety) -> Bool {
        if safety is KNSafety_Section { return false }
        if isSectionCode(safety.code) { return false }
        let pos = safety.location.pos
        return ActiveRouteSafetyFilter.shared.isOffRoute(katecX: pos.x, katecY: pos.y)
    }

    /// 같은 진단이 반복되면 30초에 한 번만 남긴다.
    private func logDiag(_ text: String) {
        let now = Date()
        guard text != lastDiagText || now.timeIntervalSince(lastDiagAt) > 30 else { return }
        lastDiagText = text
        lastDiagAt = now
        onLog?("진단: \(text)")
    }

    // MARK: 코드 구분

    /// 시설·화물 제한 안내 코드(높이제한·중량제한·과적·적재불량·노후경유차 운행제한).
    /// 승용차 주행과 상관없는 안내라 `voiceFacility`(기본 꺼짐) 항목으로 따로 분리한다.
    nonisolated static func isFacilityCode(_ code: KNSafetyCode) -> Bool {
        switch code {
        case .heightLimitPos,
             .weightLimitPos,
             .overloadViolationCamera,
             .cargoViolationCamera,
             .oldDieselCamera:
            return true
        default:
            return false
        }
    }

    /// 주행 중 화면 단속 배지로 띄울 카메라인지.
    /// 과속·신호·구간·후면·버스전용차로 같은 승용차 단속만 남긴다.
    /// 끼어들기 단속(.cutInViolationCamera)과 진로변경 구간단속(landChange…)은 띄우지 않는다.
    nonisolated static func isDrivingCameraCode(_ code: KNSafetyCode) -> Bool {
        switch code {
        case .heightLimitPos,
             .weightLimitPos,
             .overloadViolationCamera,
             .cargoViolationCamera,
             .oldDieselCamera,
             .parkingViolationCamera,
             .trafficColectionCamera,
             .cutInViolationCamera,
             .landChangeViolationSectionInCamera,
             .landChangeViolationSectionOutCamera:
            return false
        default:
            return true
        }
    }

    /// 구간단속 관련 코드(시점·종점·구간 전체).
    nonisolated static func isSectionCode(_ code: KNSafetyCode) -> Bool {
        switch code {
        case .speedViolationSectionInCamera,
             .speedViolationSectionOutCamera,
             .speedViolationSection,
             .speedViolationSectionInBackwardCamera,
             .speedViolationSectionOutBackwardCamera,
             .speedViolationSectionInOnlyCamera,
             .speedViolationSectionOutOnlyCamera,
             .speedViolationSectionHalf,
             .speedViolationSectionInOnlyBackwardCamera,
             .speedViolationSectionOutOnlyBackwardCamera:
            return true
        default:
            return false
        }
    }

    /// 속도단속·구간단속 코드인지. safety·alram 음성 안내를 속도단속만 남기는 데 쓴다.
    /// 고정/이동식/박스형/후면/신호+과속/차로+과속/버스전용차로+과속과 구간단속 전체가 해당한다.
    nonisolated static func isSpeedEnforcementCode(_ code: KNSafetyCode) -> Bool {
        switch code {
        case .speedViolationCamera,
             .movableSpeedViolationCamera,
             .boxedSpeedViolationCamera,
             .speedViolationBackwardCamera,
             .signalAndSpeedViolationCamera,
             .signalAndSpeedViolationBackwardCamera,
             .laneAndSpeedViolationCamera,
             .buslaneAndSpeedViolationCamera,
             .violationCamera:
            return true
        default:
            return isSectionCode(code)
        }
    }

    /// 뒤에서 찍는(후면) 단속 카메라 코드.
    private static func isBackwardCode(_ code: KNSafetyCode) -> Bool {
        switch code {
        case .speedViolationBackwardCamera,
             .signalAndSpeedViolationBackwardCamera,
             .speedViolationSectionInBackwardCamera,
             .speedViolationSectionInOnlyBackwardCamera,
             .speedViolationSectionOutBackwardCamera,
             .speedViolationSectionOutOnlyBackwardCamera:
            return true
        default:
            return false
        }
    }

    /// 안내 이름. 구간 단속으로 인식된 카메라(isSection)는 구간 이름을 우선한다.
    private static func name(for code: KNSafetyCode, isSection: Bool) -> String {
        if isSection {
            switch code {
            case .speedViolationSectionOutCamera, .speedViolationSectionOutBackwardCamera,
                 .speedViolationSectionOutOnlyCamera, .speedViolationSectionOutOnlyBackwardCamera,
                 .landChangeViolationSectionOutCamera:
                return "구간단속 종료"
            case .speedViolationSection, .speedViolationSectionHalf:
                return "구간단속 구간"
            default:
                return "구간단속 시작"
            }
        }
        let backward = isBackwardCode(code)
        switch code {
        case .movableSpeedViolationCamera:
            return "이동식 과속단속 카메라"
        case .signalAndSpeedViolationCamera, .laneAndSpeedViolationCamera,
             .signalAndSpeedViolationBackwardCamera:
            return backward ? "후면 신호·과속단속 카메라" : "신호·과속단속 카메라"
        case .speedViolationCamera, .boxedSpeedViolationCamera,
             .speedViolationBackwardCamera,
             .speedViolationSectionInCamera, .speedViolationSectionInBackwardCamera,
             .speedViolationSectionInOnlyCamera, .speedViolationSectionInOnlyBackwardCamera,
             .speedViolationSectionOutCamera, .speedViolationSectionOutBackwardCamera,
             .speedViolationSectionOutOnlyCamera, .speedViolationSectionOutOnlyBackwardCamera,
             .landChangeViolationSectionInCamera, .landChangeViolationSectionOutCamera,
             .speedViolationSection, .speedViolationSectionHalf:
            return backward ? "후면 과속단속 카메라" : "과속단속 카메라"
        default:
            return backward ? "후면 단속 카메라" : "단속 카메라"
        }
    }
}
#else
/// KNSDK를 못 불러온 빌드용 스텁. OSM 안내로 대체된다.
@MainActor
final class KakaoSafetyService: ObservableObject {
    static let shared = KakaoSafetyService()
    @Published var alert: CameraAlert?
    @Published var statusText = ""
    @Published var isGuiding = false
    @Published var junctionImage: UIImage?
    @Published var laneInfos: [RouteLaneInfo] = []
    var onLog: ((String) -> Void)?
    func startIfNeeded(nativeKey: String) {}
    func stop() {}
    func setTripDestination(name: String, latitude: Double, longitude: Double) {}
    func clearTripDestination() {}
}
#endif
