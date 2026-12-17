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
    private(set) var isRunning = false
    private var initializedKey = ""
    private var lastKatec: (x: Double, y: Double)?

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
        alert = nil
        statusText = ""
    }

    private func startSafetyGuide() {
        guard let guidance = KNSDK.sharedInstance()?.sharedGuidance() else {
            isRunning = false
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
    }

    // MARK: KNGuidance_LocationGuideDelegate

    nonisolated func guidance(_ aGuidance: KNGuidance, didUpdate aLocationGuide: KNGuide_Location) {
        let pos = aLocationGuide.gpsMatched.pos
        Task { @MainActor in self.lastKatec = (pos.x, pos.y) }
    }

    // MARK: KNGuidance_SafetyGuideDelegate

    nonisolated func guidance(_ aGuidance: KNGuidance, didUpdateSafetyGuide aSafetyGuide: KNGuide_Safety) {
        let safeties = aSafetyGuide.safetiesOnGuide
        Task { @MainActor in self.updateAlert(safeties: safeties) }
    }

    nonisolated func guidance(_ aGuidance: KNGuidance, didUpdateAroundSafeties aSafeties: [KNSafety]?) {}

    // MARK: KNGuidance_VoiceGuideDelegate
    // 과속단속·안전운행 안내는 그대로 유지하고, 그 외 경로안내 멘트만 최소로 줄인다.
    // shouldPlayVoiceGuide에서 true를 반환하면 SDK가 기본 음성을 재생한다.
    // 그래서 카카오 안내 중에는 앱 자체 비프/TTS(AlertSound)를 울리지 않는다.
    //
    // 유지: 단속·안전운행(.safety), 단속 지점 경고음(.alram), 과속 경고(.alert),
    //       어린이보호구역(.schoolZone), 버스전용차로(.busLaneGuide)
    // 최소: 방향 안내는 가장 가까운 지점(.atPos)에서만, 경로 이탈·경로 변경만 추가
    // 끔:   시작/종료, 상세 차선, 다중 경로, 하이패스, 직진, 교통 확인, 경로 유지,
    //       GPS 연결, 링크 음성 등 나머지 경로 멘트
    // 방향 안내 빈도 자체도 directionFreqModeNormalWay=.rare로 줄여 두었다.
    // 안전운행 빈도는 .always라 단속 안내 지점이 줄지 않는다.

    nonisolated func guidance(_ aGuidance: KNGuidance, shouldPlayVoiceGuide aVoiceGuide: KNGuide_Voice,
                              replaceSndData aNewData: AutoreleasingUnsafeMutablePointer<NSData?>?) -> Bool {
        // 설정에서 음성 안내 멘트를 끄면 SDK 음성 안내를 재생하지 않는다.
        guard DriveSettings.voiceGuide else { return false }
        switch aVoiceGuide.voiceCode {
        case .safety, .alram, .alert, .schoolZone, .busLaneGuide:
            return true
        case .turn:
            return aVoiceGuide.voiceDist == .atPos
        case .outOfRoute, .routeChanged:
            return true
        default:
            return false
        }
    }

    nonisolated func guidance(_ aGuidance: KNGuidance, willPlayVoiceGuide aVoiceGuide: KNGuide_Voice) {}

    nonisolated func guidance(_ aGuidance: KNGuidance, didFinishPlayVoiceGuide aVoiceGuide: KNGuide_Voice) {}

    // MARK: 변환

    private func updateAlert(safeties: [KNSafety]) {
        let cameras = safeties.compactMap { $0 as? KNSafety_Camera }.filter { !$0.passed }
        guard let camera = cameras.first else {
            if alert != nil { AlertSound.shared.cameraCleared() }
            alert = nil
            return
        }
        // KATEC 좌표는 미터 단위라 직선거리로 남은 거리를 근사한다.
        var distance = 0.0
        if let lastKatec {
            let dx = camera.location.pos.x - lastKatec.x
            let dy = camera.location.pos.y - lastKatec.y
            distance = (dx * dx + dy * dy).squareRoot()
        }
        var sectionAvg: Int?
        var sectionRemain: Int?
        var isSection = false
        if let section = camera as? KNSafety_Section {
            isSection = true
            sectionAvg = section.sectionAvrSpeed > 0 ? Int(section.sectionAvrSpeed) : nil
            sectionRemain = section.remainDist > 0 ? Int(section.remainDist) : nil
            if sectionRemain != nil { distance = Double(sectionRemain!) }
        }
        // 후면 단속: 뒤에서 찍는 카메라. 구간 단속으로 인식된 카메라(isSection)는
        // 구간 아이콘이 우선이라 후면 표시를 켜지 않는다.
        let isBackward = !isSection && Self.isBackwardCode(camera.code)
        alert = CameraAlert(
            distanceM: distance,
            limitKmh: camera.speedLimit > 0 ? Int(camera.speedLimit) : nil,
            name: Self.name(for: camera.code, isSection: isSection),
            isOverSpeed: camera.onViolation,
            isSection: isSection,
            sectionAvgSpeedKmh: sectionAvg,
            sectionRemainM: sectionRemain,
            isBackward: isBackward
        )
        // 멘트/경고음은 카카오 SDK 음성 안내가 담당하므로 앱 비프/TTS는 울리지 않는다.
        // (카카오 키가 없어 OSM으로 대체될 때만 AlertSound가 동작한다)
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
    func startIfNeeded(nativeKey: String) {}
    func stop() {}
}
#endif
