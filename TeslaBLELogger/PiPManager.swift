import AVFoundation
import AVKit
import CoreMedia
import SwiftUI
import UIKit

// MARK: - 공유 주행 상태 (대시보드 뷰와 무관하게 유지)
//
// PiP·라이브 액티비티처럼 화면 밖 표시가 읽는 값은 여기 모아 둔다.
// 차량 속도(BLE 샘플)와 폰 GPS 속도를 각각 받아, GPS를 우선으로 보여 준다
// (2026-12-18 사용자 확정: "gps우선으로").
// 단속 카메라는 카카오 안전운행(KakaoSafetyService.shared)을 우선하고
// 없으면 OSM(SpeedCameraService.shared), 도로 제한속도는
// SpeedLimitService.shared에서 PiP 타이머가 직접 읽는다.

@MainActor
final class DriveLiveState: ObservableObject {
    static let shared = DriveLiveState()

    @Published private(set) var vehicleSpeedKmh: Double?
    @Published private(set) var vehicleUpdatedAt: Date = .distantPast
    @Published private(set) var gpsSpeedKmh: Double?
    @Published private(set) var gpsUpdatedAt: Date = .distantPast

    private init() {}

    func updateVehicleSpeed(_ kmh: Double?) {
        guard let kmh else { return }
        vehicleSpeedKmh = max(0, kmh)
        vehicleUpdatedAt = Date()
    }

    /// CLLocation.speed(m/s). 음수면 측정 불가라 무시한다.
    func updateGPSSpeed(metersPerSecond: Double) {
        guard metersPerSecond >= 0 else { return }
        gpsSpeedKmh = metersPerSecond * 3.6
        gpsUpdatedAt = Date()
    }

    /// 표시할 속도 — **GPS 우선**(2026-12-18 확정).
    /// 10초 안에 갱신된 폰 GPS 속도를 가장 먼저 쓰고, GPS가 없거나 10초를 넘겼을
    /// 때만(터널·지하차도 등) 차량 BLE 속도를 대신 쓴다. 둘 다 오래됐으면 nil
    /// (오래된 속도를 현재 속도처럼 보여 주지 않는다).
    var displaySpeedKmh: Double? {
        let now = Date()
        if let gpsSpeedKmh, now.timeIntervalSince(gpsUpdatedAt) < 10 {
            return gpsSpeedKmh
        }
        if let vehicleSpeedKmh, now.timeIntervalSince(vehicleUpdatedAt) < 10 {
            return vehicleSpeedKmh
        }
        return nil
    }
}

// MARK: - PiP A 미니멀 (속도 크게 + 단속 아이콘 옆)
//
// 사용자 확정값(미리보기 상대값, 2026-12-17)을 기준 레이아웃에 환산해 적용한다.
// - 속도 숫자 121% · 가로 0 · 세로 0   (기준 112pt → 135.5pt)
// - km/h 단위 100% · 가로 +19 · 세로 0 (기준 28pt, 오른쪽으로 19pt)
// - 단속 아이콘 151% · 가로 -13 · 세로 0 (기준 지름 72 → 108.7, 왼쪽으로 13pt)
// 구간단속 아이콘도 같은 자리에 같은 방식으로 표시한다(평균속도 상단 포함이라
// 전체 높이를 맞추려고 지름만 0.86배로 줄인다. 대시보드와 같은 처리).
// 흰 원 안 확정값(일반 91%/-1/-4, 구간 글씨 96%/0/-4, 구간 숫자 92%/0/-6)은
// CameraAlertIcon이 그대로 담당한다.

struct PiPFrameState: Equatable {
    var speedText: String
    var isOverSpeed: Bool
    var cameraLimitKmh: Int?
    var cameraDistanceM: Double?
    var isSection: Bool
    var isBackward: Bool
    var sectionAvgSpeedKmh: Int?
    var roadLimitKmh: Int?
}

struct PiPMinimalView: View {
    let state: PiPFrameState

    /// 렌더 캔버스. PiP 창 가로세로 비율이 이 비율(16:9)을 따른다.
    static let canvasSize = CGSize(width: 480, height: 270)

    private var iconDiameter: CGFloat { 72 * 1.51 }
    private var hasCamera: Bool { state.cameraDistanceM != nil }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                Text(state.speedText)
                    .font(.system(size: 112 * 1.21, weight: .heavy))
                    .foregroundStyle(state.isOverSpeed ? DriveTheme.red : Color.white)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .offset(x: 0, y: 0)
                Text("km/h")
                    .font(.system(size: 28 * 1.00, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.56))
                    .offset(x: 19, y: 0)
            }
            .frame(width: 300)
            iconSlot
                .frame(width: 180)
        }
        .frame(width: Self.canvasSize.width, height: Self.canvasSize.height)
        .background(Color.black)
    }

    @ViewBuilder
    private var iconSlot: some View {
        if hasCamera {
            CameraAlertIcon(
                limitKmh: state.cameraLimitKmh ?? state.roadLimitKmh,
                distanceM: state.cameraDistanceM,
                isSection: state.isSection,
                isBackward: state.isBackward,
                sectionAvgSpeedKmh: state.sectionAvgSpeedKmh,
                // 구간은 검은 평균속도 상단이 붙어 전체 높이가 커지므로 지름을 줄인다.
                // 후면은 상단이 라벨뿐이라 구간과 같은 비율을 유지한다(지름 0.86배).
                diameter: state.isSection || state.isBackward
                    ? iconDiameter * 0.86 : iconDiameter)
                .offset(x: -13, y: 0)
        } else if let limit = state.roadLimitKmh {
            // 단속이 아닐 때는 도로 제한속도 표지판만 같은 자리에 둔다.
            CameraAlertIcon(limitKmh: limit, diameter: iconDiameter)
                .offset(x: -13, y: 0)
        } else {
            // 아이콘이 없을 때도 속도 위치가 흔들리지 않게 빈 자리를 유지한다.
            Color.clear.frame(width: iconDiameter, height: iconDiameter)
        }
    }
}

/// AVSampleBufferDisplayLayer를 레이어로 갖는 호스트 뷰.
/// PiP 자동 시작(canStartPictureInPictureAutomaticallyFromInline)은
/// 인라인 콘텐츠가 화면에 있어야 동작하므로, 켜진 동안 키 윈도우에 붙여 둔다.
final class PiPHostView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var sampleBufferDisplayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }
}

// MARK: - PiP 매니저
//
// AVPictureInPictureController + AVSampleBufferDisplayLayer에
// SwiftUI 뷰(PiPMinimalView)를 ImageRenderer로 그려 4fps 프레임으로 넣는다.
// 타이머가 공유 상태(DriveLiveState·카카오/OSM 단속·제한속도)를 직접 읽으므로
// 대시보드 뷰가 떠 있지 않거나 앱이 백그라운드여도 갱신된다.
// 오디오 세션은 .playback + .mixWithOthers라 재생 중인 음악이 줄거나 끊기지 않는다.
// 재생 컨트롤은 requiresLinearPlayback + 비공개 키 controlsStyle=1로 숨기기를
// 시도한다(닫기·복원 버튼은 남긴다). 키가 없는 OS에서는 건너뛰고 PiP는 그대로 동작한다.

@MainActor
final class PiPManager: NSObject, ObservableObject,
    AVPictureInPictureControllerDelegate,
    AVPictureInPictureSampleBufferPlaybackDelegate {
    static let shared = PiPManager()

    @Published private(set) var statusText = "꺼짐"
    @Published private(set) var isActive = false
    @Published private(set) var isEnabled: Bool
    /// 주행 중인지(차량 기어 D·R 또는 구간 기록 중). AppModel이 샘플마다 갱신한다.
    /// 자동 PiP는 주행 중일 때만 준비·표시하고, 주차(P)로 돌아오면 자동으로 내린다.
    @Published private(set) var isDriving = false
    /// 설정의 '지금 표시해 보기'로 직접 띄운 경우. 주차 중에도 유지한다.
    private var manualSession = false

    private var controller: AVPictureInPictureController?
    private var hostView: PiPHostView?
    private var timer: Timer?
    private var lastFrameState: PiPFrameState?
    private var lastFrameAt: Date = .distantPast
    private var possibleCheckWork: DispatchWorkItem?

    private override init() {
        isEnabled = DriveSettings.pipEnabled
        super.init()
    }

    // MARK: 켜기/끄기

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: DriveSettingsKey.pipEnabled)
        manualSession = false
        if enabled {
            // 주차 중에는 인라인 호스트를 붙이지 않는다(자동 시작 조건이 생기지 않게).
            if isDriving {
                prepare()
            } else {
                statusText = "켜짐 · 주행을 시작하면 표시해요"
            }
        } else {
            teardown()
        }
    }

    /// 주행 여부가 바뀔 때 AppModel이 부른다(기어 D·R 또는 구간 기록 중).
    /// 주행이 시작되면 미리 무장하고, 주차로 돌아오면 자동 PiP를 내린다.
    func updateDriving(_ driving: Bool) {
        guard isDriving != driving else { return }
        isDriving = driving
        if driving {
            // 주행이 시작되면 수동 테스트 세션은 끝난 것으로 본다(주차 시 자동으로 내려가게).
            manualSession = false
            // 앱이 앞에 있을 때만 준비한다(백그라운드에서 오디오 세션을 새로 잡지 않도록).
            if UIApplication.shared.applicationState == .active {
                prepareIfEnabled()
            }
        } else {
            stopForParked()
        }
    }

    /// 앱이 앞에 올라올 때(PiP 복원)·목적지 전송 성공 때 불러 PiP를 무장 상태로 둔다.
    /// 주행 중이 아니면 아무것도 하지 않는다 — 집·주차 중에 PiP가 뜨지 않게.
    func prepareIfEnabled() {
        guard isEnabled, isDriving || manualSession else { return }
        prepare()
    }

    /// 설정의 "지금 표시해 보기". 꺼져 있으면 켜고 바로 띄운다(주차 중 테스트용).
    func showNow() {
        if !isEnabled { setEnabled(true) }
        manualSession = true
        prepare()
        renderFrame(force: true)
        guard let controller else { return }
        if controller.isPictureInPictureActive {
            statusText = "표시 중"
            return
        }
        if controller.isPictureInPicturePossible {
            controller.startPictureInPicture()
            statusText = "표시 시작 중..."
        } else {
            statusText = "아직 표시할 수 없어요. 잠시 뒤 다시 눌러 주세요"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.isEnabled,
                      let controller = self.controller,
                      !controller.isPictureInPictureActive,
                      controller.isPictureInPicturePossible else { return }
                self.renderFrame(force: true)
                controller.startPictureInPicture()
            }
        }
    }

    /// 홈·다른 앱으로 나갈 때. 자동 시작(canStart...FromInline)이 기본 경로이고,
    /// 여기서 한 번 더 직접 시작을 시도해 자동 시작이 안 걸리는 경우를 받친다.
    func appWillResignActive() {
        // 주행 중일 때만 자동으로 띄운다.
        guard isEnabled, isDriving || manualSession,
              let controller, !controller.isPictureInPictureActive else { return }
        renderFrame(force: true)
        if controller.isPictureInPicturePossible {
            controller.startPictureInPicture()
        }
    }

    // MARK: 준비

    private func prepare() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            statusText = "이 기기에서는 PiP를 쓸 수 없어요"
            return
        }
        configureAudioSession()
        guard let host = attachHostViewIfNeeded() else {
            statusText = "화면 준비 중이에요. 앱을 다시 열면 표시돼요"
            return
        }
        if controller == nil {
            let layer = host.sampleBufferDisplayLayer
            layer.videoGravity = .resizeAspect
            layer.backgroundColor = UIColor.black.cgColor
            if let timebase = makeHostTimebase() {
                layer.controlTimebase = timebase
            }
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: layer, playbackDelegate: self)
            let pip = AVPictureInPictureController(contentSource: source)
            pip.delegate = self
            pip.canStartPictureInPictureAutomaticallyFromInline = true
            pip.requiresLinearPlayback = true
            // 재생/일시정지·탐색·진행바 숨김 시도(비공개 키). 닫기·복원은 남는다.
            // 키가 없는 OS에서 KVC 예외로 죽지 않게 응답 여부부터 확인한다.
            if pip.responds(to: NSSelectorFromString("controlsStyle")) {
                pip.setValue(1, forKey: "controlsStyle")
            }
            controller = pip
        }
        startTimer()
        renderFrame(force: true)
        if !isActive {
            statusText = "켜짐 · 홈·다른 앱으로 나가면 자동으로 떠요"
        }
        schedulePossibleCheck()
    }

    private func teardown() {
        possibleCheckWork?.cancel()
        timer?.invalidate()
        timer = nil
        if let controller, controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
        }
        controller = nil
        hostView?.removeFromSuperview()
        hostView = nil
        lastFrameState = nil
        isActive = false
        statusText = "꺼짐"
    }

    /// 주행이 끝났을 때(P·기록 종료) 자동 PiP를 내리고 무장을 푼다.
    /// 설정(켜짐)은 그대로 두어 다음 주행에서 다시 준비된다.
    private func stopForParked() {
        guard !manualSession else { return }
        guard controller != nil || hostView != nil || isActive else { return }
        teardown()
        if isEnabled { statusText = "대기 중 · 주행을 시작하면 표시해요" }
    }

    private func configureAudioSession() {
        // 음악 유지: .mixWithOthers라 다른 앱 소리를 줄이지(ducking) 않는다.
        // 경고음(AlertSound)도 같은 카테고리를 써서 서로 세션을 뺏지 않는다.
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    private func attachHostViewIfNeeded() -> PiPHostView? {
        if let hostView, hostView.window != nil { return hostView }
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        guard let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first else {
            return nil
        }
        let host = hostView ?? PiPHostView()
        // 인라인 미리보기가 화면을 가리지 않게 거의 투명하게 둔다.
        // 이 상태로 PiP 시작이 불가능하면 아래 점검에서 실제로 보이게 올린다.
        host.alpha = 0.01
        host.isUserInteractionEnabled = false
        host.backgroundColor = .black
        host.layer.cornerRadius = 12
        host.layer.masksToBounds = true
        let size = CGSize(width: 160, height: 90)
        host.frame = CGRect(x: window.bounds.width - size.width - 12,
                            y: window.bounds.height - size.height - 96,
                            width: size.width, height: size.height)
        host.autoresizingMask = [.flexibleLeftMargin, .flexibleTopMargin]
        window.addSubview(host)
        hostView = host
        return host
    }

    /// 투명한 호스트로 PiP 시작이 안 되면 미리보기를 실제로 보이게 올려
    /// 자동 시작 조건(인라인 콘텐츠가 화면에 있음)을 만족시킨다.
    private func schedulePossibleCheck() {
        possibleCheckWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isEnabled, !self.isActive,
                  let controller = self.controller else { return }
            if !controller.isPictureInPicturePossible, let host = self.hostView,
               host.alpha < 1 {
                host.alpha = 1
                self.renderFrame(force: true)
                self.statusText = "켜짐 · 오른쪽 아래 미리보기가 홈으로 나가면 PiP로 떠요"
            }
        }
        possibleCheckWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    private func makeHostTimebase() -> CMTimebase? {
        var timebase: CMTimebase?
        let status = CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase)
        guard status == noErr, let timebase else { return nil }
        // 타임베이스의 현재 시각을 호스트 클록과 맞춘다. 이걸 빼면 타임베이스가
        // 0초에서 시작하는데 샘플 PTS는 호스트 클록(수만 초)이라, 레이어가
        // "아직 올 때가 아닌 프레임"으로 보고 영원히 검게만 남는다.
        CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
        CMTimebaseSetRate(timebase, rate: 1.0)
        return timebase
    }

    // MARK: 프레임 렌더링 (타이머가 공유 상태를 직접 읽는다)

    private func startTimer() {
        guard timer == nil else { return }
        // 4fps. 백그라운드에서도 돌게 common 모드에 넣는다.
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.renderFrame(force: false) }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func currentFrameState() -> PiPFrameState {
        let speed = DriveLiveState.shared.displaySpeedKmh
        let camera: CameraAlert? = DriveSettings.cameraAlerts
            ? (KakaoSafetyService.shared.alert ?? SpeedCameraService.shared.alert)
            : nil
        let roadLimit = SpeedLimitService.shared.limitKmh
        let limit = camera?.limitKmh ?? roadLimit
        let over = camera?.isOverSpeed
            ?? limit.map { (speed ?? 0) > Double($0) * DriveSettings.overSpeedFactor }
            ?? false
        return PiPFrameState(
            speedText: speed.map { "\(Int($0.rounded()))" } ?? "-",
            isOverSpeed: over,
            cameraLimitKmh: camera?.limitKmh,
            cameraDistanceM: camera.map {
                $0.isSection ? Double($0.sectionRemainM ?? Int($0.distanceM)) : $0.distanceM
            },
            isSection: camera?.isSection ?? false,
            isBackward: camera?.isBackward ?? false,
            sectionAvgSpeedKmh: camera?.sectionAvgSpeedKmh,
            roadLimitKmh: roadLimit)
    }

    private func renderFrame(force: Bool) {
        guard isEnabled, let host = hostView else { return }
        let state = currentFrameState()
        // 값이 그대로면 다시 그리지 않는다. 다만 레이어가 비지 않게 2초마다 한 번은 넣는다.
        if !force, state == lastFrameState,
           Date().timeIntervalSince(lastFrameAt) < 2 {
            return
        }
        let renderer = ImageRenderer(content: PiPMinimalView(state: state))
        renderer.proposedSize = ProposedViewSize(PiPMinimalView.canvasSize)
        renderer.scale = 1
        guard let image = renderer.uiImage, let cgImage = image.cgImage,
              let buffer = makeSampleBuffer(cgImage: cgImage) else { return }
        let layer = host.sampleBufferDisplayLayer
        if layer.status == .failed {
            layer.flush()
        }
        layer.enqueue(buffer)
        lastFrameState = state
        lastFrameAt = Date()
    }

    private func makeSampleBuffer(cgImage: CGImage) -> CMSampleBuffer? {
        let width = cgImage.width
        let height = cgImage.height
        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            // 실기기 PiP는 하드웨어 합성 경로를 타므로 IOSurface 백킹이 없으면
            // 픽셀을 못 받아 검은 화면만 나온다. (빈 딕셔너리 = 기본 IOSurface 속성)
            kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                  kCVPixelFormatType_32BGRA,
                                  attrs as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(pixelBuffer),
            width: width, height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var formatDescription: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription) == noErr,
            let formatDescription else { return nil }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 4),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
            formatDescription: formatDescription, sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer) == noErr,
            let sampleBuffer else { return nil }
        // PTS가 호스트 클록 현재 시각이고 타임베이스도 같은 시각에서 1배속으로 흐르므로
        // 바로 표시된다. 표시 시점을 OS에 맡기지 않고 즉시 그리도록 표시 속성을 단다.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer,
                                                                    createIfNecessary: true),
           CFArrayGetCount(attachments) > 0,
           let raw = CFArrayGetValueAtIndex(attachments, 0) {
            // 배열 안의 첨부 딕셔너리는 CFMutableDictionary라 그 자리에서 고쳐야 한다.
            let attachment = unsafeBitCast(raw, to: CFMutableDictionary.self)
            CFDictionarySetValue(
                attachment,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sampleBuffer
    }

    // MARK: AVPictureInPictureControllerDelegate

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in PiPManager.shared.statusText = "표시 시작 중..." }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            PiPManager.shared.isActive = true
            PiPManager.shared.statusText = "표시 중"
            PiPManager.shared.renderFrame(force: true)
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error) {
        let message = error.localizedDescription
        Task { @MainActor in
            PiPManager.shared.isActive = false
            PiPManager.shared.statusText = "표시 실패: \(message)"
        }
    }

    nonisolated func pictureInPictureControllerWillStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in PiPManager.shared.isActive = false }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            PiPManager.shared.isActive = false
            // 수동 테스트로 띄운 PiP가 닫히면 무장을 풀고, 주차 중이면 인라인도 정리한다.
            if PiPManager.shared.manualSession {
                PiPManager.shared.manualSession = false
                if !PiPManager.shared.isDriving {
                    PiPManager.shared.teardown()
                    if PiPManager.shared.isEnabled {
                        PiPManager.shared.statusText = "대기 중 · 주행을 시작하면 표시해요"
                    }
                    return
                }
            }
            if PiPManager.shared.isEnabled, PiPManager.shared.isDriving {
                PiPManager.shared.statusText = "켜짐 · 홈·다른 앱으로 나가면 다시 떠요"
                PiPManager.shared.renderFrame(force: true)
            }
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }

    // MARK: AVPictureInPictureSampleBufferPlaybackDelegate
    // 실시간 표시라 항상 재생 중·라이브 구간으로 답한다.

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool) {
        // 속도 표시는 멈추지 않는다. 상태만 다시 알린다.
        Task { @MainActor in
            PiPManager.shared.controller?.invalidatePlaybackState()
            PiPManager.shared.renderFrame(force: true)
        }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    nonisolated func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(
        _ pictureInPictureController: AVPictureInPictureController) -> Bool {
        // 음악 등 다른 앱 소리를 막지 않는다.
        false
    }
}
