import Foundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 카카오내비 KNSDK 안전운행 안내
//
// 카카오내비 길찾기 SDK(KNSDK-UI, SPM https://github.com/kakaomob/KNSDK-UI.git)의
// 안전운행 모드를 쓴다. 목적지 없이 startWithTrip(nil)로 시작하면 현재 위치 기준
// 단속카메라·구간단속·제한속도 정보가 safetyGuideDelegate로 전달된다.
// 초기화에는 REST API 키가 아니라 같은 카카오 앱의 "네이티브 앱 키"가 필요하고,
// 카카오디벨로퍼스에 iOS 번들 ID(com.lispain.teslablelogger) 등록이 필요하다.
// 안내 세션 시작마다 /safety 사용량이 1건 차감되므로 시작/중지를 반복하지 않는다.

#if canImport(KNSDK)
import KNSDK

@MainActor
final class KakaoSafetyService: NSObject, ObservableObject,
    KNGuidance_SafetyGuideDelegate, KNGuidance_LocationGuideDelegate,
    KNGuidance_VoiceGuideDelegate {
    /// PiP 타이머·AppModel이 대시보드 뷰 없이 직접 읽고 구동할 수 있게 공유한다.
    static let shared = KakaoSafetyService()
    @Published var alert: CameraAlert?
    @Published var statusText = ""
    /// 카카오 단속 안내가 실제로 돌고 있는지. 주행 화면 맨 윗줄 표시에 쓴다.
    @Published var isGuiding = false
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
        // 경로(방향) 안내 음성은 최소 빈도로, 단속·안전운행 안내는 전부 유지한다.
        // (Rare를 안전운행에도 걸면 단속 안내 지점이 줄어들므로 방향에만 건다)
        guidance.directionFreqModeNormalWay = .rare
        guidance.safetyFreqModeNormalWay = .always
        // 목적지 없는 안전운행 모드
        guidance.start(with: nil, priority: .recommand, avoidOptions: 0)
        statusText = "카카오 단속 안내 중"
        isGuiding = true
    }

    // MARK: KNGuidance_LocationGuideDelegate

    nonisolated func guidance(_ aGuidance: KNGuidance, didUpdate aLocationGuide: KNGuide_Location) {
        let pos = aLocationGuide.gpsMatched.pos
        let roadType = aLocationGuide.location?.roadType
            ?? aLocationGuide.locationForPrimaryRoute?.roadType
        Task { @MainActor in
            self.lastKatec = (pos.x, pos.y)
            if let roadType { self.currentRoadType = roadType }
        }
    }

    // MARK: KNGuidance_SafetyGuideDelegate

    nonisolated func guidance(_ aGuidance: KNGuidance, didUpdateSafetyGuide aSafetyGuide: KNGuide_Safety) {
        let safeties = aSafetyGuide.safetiesOnGuide
        Task { @MainActor in
            self.guideSafeties = safeties
            self.updateAlert()
        }
    }

    nonisolated func guidance(_ aGuidance: KNGuidance, didUpdateAroundSafeties aSafeties: [KNSafety]?) {
        let safeties = aSafeties ?? []
        Task { @MainActor in
            self.aroundSafeties = safeties
            self.updateAlert()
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
    // 안전운행 빈도는 .always라 단속 안내 지점이 줄지 않는다.

    nonisolated func guidance(_ aGuidance: KNGuidance, shouldPlayVoiceGuide aVoiceGuide: KNGuide_Voice,
                              replaceSndData aNewData: AutoreleasingUnsafeMutablePointer<NSData?>?) -> Bool {
        // 통화 중에는 내비 음성 안내를 내지 않는다(통화가 끝나면 바로 다시 들린다).
        guard !CallState.isOnCall else { return false }
        // 재생 여부를 먼저 판단한다(단속 스위치 통합·항목별 설정 규칙 그대로).
        let allowed: Bool
        if aVoiceGuide.voiceCode == .alert {
            // 단속 카메라·과속 경고는 '과속 단속 경고'(cameraAlerts)에 통합됐다.
            // 음성 안내 멘트나 상세 항목이 꺼져 있어도, 통합 스위치가 켜져 있으면
            // 단속 음성은 재생하고 꺼져 있으면 재생하지 않는다.
            allowed = DriveSettings.cameraAlerts
        } else if aVoiceGuide.voiceCode == .safety || aVoiceGuide.voiceCode == .alram {
            if let safety = aVoiceGuide.guideObj as? KNSafety {
                if safety is KNSafety_Camera, !Self.isFacilityCode(safety.code) {
                    allowed = DriveSettings.cameraAlerts
                } else {
                    allowed = Self.detailedVoiceAllowed(aVoiceGuide)
                }
            } else {
                allowed = DriveSettings.cameraAlerts
            }
        } else {
            allowed = Self.detailedVoiceAllowed(aVoiceGuide)
        }
        guard allowed else { return false }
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

    nonisolated func guidance(_ aGuidance: KNGuidance, willPlayVoiceGuide aVoiceGuide: KNGuide_Voice) {}

    nonisolated func guidance(_ aGuidance: KNGuidance, didFinishPlayVoiceGuide aVoiceGuide: KNGuide_Voice) {}

    // MARK: 변환

    private func updateAlert() {
        // 두 목록을 합치고 같은 카메라(코드+좌표)는 한 번만 센다.
        var seen = Set<String>()
        let safeties = (guideSafeties + aroundSafeties).filter { safety in
            let key = "\(safety.code)|\(Int(safety.location.pos.x))|\(Int(safety.location.pos.y))"
            return seen.insert(key).inserted
        }
        // 승용차 단속 카메라만 화면에 띄운다. 높이제한·중량제한·과적·적재불량·노후경유차·
        // 주정차·정보수집 카메라는 주행 중 알릴 내용이 아니라서 배지로도 띄우지 않는다.
        let cameras = safeties.compactMap { $0 as? KNSafety_Camera }
            .filter { !$0.passed && Self.isDrivingCameraCode($0.code) }
        // 현재 도로가 고속도로·자동차전용도로인지. 경로상 도로 종별(KNRoadType_Highway == 0,
        // 도시고속도로 포함)이거나, 지금 도로의 제한속도가 90km/h 이상이면 고속도로로 본다.
        let roadIsHighway = (currentRoadType?.rawValue ?? -1) == 0
            || (SpeedLimitService.shared.limitKmh ?? 0) >= CameraAlertDistance.highwaySpeedLimitKmh
        var picked: (camera: KNSafety_Camera, distance: Double, sectionAvg: Int?,
                     sectionRemain: Int?, isSection: Bool)?
        for camera in cameras {
            // KATEC 좌표는 미터 단위라 직선거리로 카메라까지 남은 거리를 근사한다.
            var toCamera = 0.0
            if let lastKatec {
                let dx = camera.location.pos.x - lastKatec.x
                let dy = camera.location.pos.y - lastKatec.y
                toCamera = (dx * dx + dy * dy).squareRoot()
            }
            var sectionAvg: Int?
            var sectionRemain: Int?
            var isSection = false
            if let section = camera as? KNSafety_Section {
                isSection = true
                sectionAvg = section.sectionAvrSpeed > 0 ? Int(section.sectionAvrSpeed) : nil
                sectionRemain = section.remainDist > 0 ? Int(section.remainDist) : nil
            }
            let limit = camera.speedLimit > 0 ? Int(camera.speedLimit) : nil
            let isHighway = CameraAlertDistance.isHighway(limitKmh: limit, roadIsHighway: roadIsHighway)
            guard toCamera <= CameraAlertDistance.maxDistance(isHighway: isHighway) else { continue }
            // 구간 단속은 화면에 구간 내 남은 거리(remainDist)를 보여 준다.
            let distance = sectionRemain.map { Double($0) } ?? toCamera
            // 목록 순서가 거리순이라는 보장이 없어 가장 가까운 카메라를 고른다.
            if picked == nil || distance < picked!.distance {
                picked = (camera, distance, sectionAvg, sectionRemain, isSection)
            }
        }
        guard let picked else {
            if alert != nil { AlertSound.shared.cameraCleared() }
            alert = nil
            logDiag("카카오 단속 없음: 경로상 \(guideSafeties.count)개·주변 \(aroundSafeties.count)개, 카메라 후보 \(cameras.count)개, 현위치 \(lastKatec == nil ? "없음" : "있음")")
            return
        }
        logDiag("카카오 단속 선택: \(Self.name(for: picked.camera.code, isSection: picked.isSection)) \(Int(picked.distance))m, 후보 \(cameras.count)개")
        let camera = picked.camera
        // 후면 단속: 뒤에서 찍는 카메라. 구간 단속으로 인식된 카메라(isSection)는
        // 구간 아이콘이 우선이라 후면 표시를 켜지 않는다.
        let isBackward = !picked.isSection && Self.isBackwardCode(camera.code)
        alert = CameraAlert(
            distanceM: picked.distance,
            limitKmh: camera.speedLimit > 0 ? Int(camera.speedLimit) : nil,
            name: Self.name(for: camera.code, isSection: picked.isSection),
            isOverSpeed: camera.onViolation,
            isSection: picked.isSection,
            sectionAvgSpeedKmh: picked.sectionAvg,
            sectionRemainM: picked.sectionRemain,
            isBackward: isBackward
        )
        // 멘트/경고음은 카카오 SDK 음성 안내가 담당하므로 앱 비프/TTS는 울리지 않는다.
        // (카카오 키가 없어 OSM으로 대체될 때만 AlertSound가 동작한다)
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
    /// 과속·신호·구간·후면·끼어들기·버스전용차로 같은 승용차 단속만 남긴다.
    nonisolated static func isDrivingCameraCode(_ code: KNSafetyCode) -> Bool {
        switch code {
        case .heightLimitPos,
             .weightLimitPos,
             .overloadViolationCamera,
             .cargoViolationCamera,
             .oldDieselCamera,
             .parkingViolationCamera,
             .trafficColectionCamera:
            return false
        default:
            return true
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
    var onLog: ((String) -> Void)?
    func startIfNeeded(nativeKey: String) {}
    func stop() {}
}
#endif
