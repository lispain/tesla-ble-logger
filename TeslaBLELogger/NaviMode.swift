import SwiftUI
import UIKit

#if canImport(KNSDK)
import KNSDK
#endif

// MARK: - 내비 모드 (0.7.114: 카카오내비 풀 UI — KNNaviView)
//
// 계기판 화면 ↔ 내비 모드를 버튼 하나로 오간다.
// - 상단: 드라이브로그 얇은 상태바(연결 상태 점·문구 + 배터리%·주행가능km, 계기판 전환, 기록 중지).
// - 나머지 전체: 카카오내비 SDK(KNSDK-UI)의 KNNaviView. TBT·단속/속도 표지·정션뷰·차선 안내·
//   3D 주행 지도·하단 현재 속도/도착시간/안내 종료 버튼을 SDK가 그대로 그린다.
// - KNNaviView는 KNGuidance의 델리게이트 콜백을 그대로 받아 화면을 갱신하므로,
//   KakaoSafetyService가 콜백을 받을 때마다 attachedNaviView(이 화면)에도 그대로 전달한다.

#if canImport(KNSDK)

// MARK: - KNNaviView 래퍼 (UIViewRepresentable)

/// KNNaviView를 담는 UIViewRepresentable.
/// KNSDK 초기화·안내 시작이 끝나면 컨테이너 안에 KNNaviView를 붙이고,
/// 안내 종료(X·도착)는 guideStateDelegate로 받아 앱의 목적지 안내도 함께 끝낸다.
struct KNNaviViewRepresentable: UIViewRepresentable {
    /// 지금 안내 중인 KNTrip. 바뀌면(새 목적지) 내비 뷰를 새 여정으로 다시 만든다.
    var trip: KNTrip?
    /// KNNaviView 안의 안내 종료(X·길안내 종료·도착 결과 창 닫기) 시 앱 안내도 함께 끝낸다.
    var onEndGuidance: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = UIColor(red: 0.035, green: 0.039, blue: 0.051, alpha: 1)
        context.coordinator.attachIfNeeded(to: container)
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.attachIfNeeded(to: container)
        context.coordinator.sync()
    }

    static func dismantleUIView(_ container: UIView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject, KNNaviView_GuideStateDelegate {
        var parent: KNNaviViewRepresentable
        private weak var container: UIView?
        private weak var naviView: KNNaviView?
        private var attachedTripId: ObjectIdentifier?
        private var appliedVolume: Float = -1
        private var retryCount = 0
        private var retryScheduled = false

        init(_ parent: KNNaviViewRepresentable) {
            self.parent = parent
            super.init()
        }

        // MARK: KNNaviView_GuideStateDelegate

        /// KNNaviView에서 길안내 종료(X·길안내 종료 메뉴·도착 결과 창 닫기)가 호출되면
        /// 앱의 목적지 안내도 함께 끝내고 계기판 화면으로 돌아간다.
        nonisolated func naviViewGuideEnded(_ aNaviView: KNNaviView) {
            Task { @MainActor in self.parent.onEndGuidance() }
        }

        nonisolated func naviViewGuideState(_ aGuideState: KNGuideState) {}

        // MARK: 붙이기 / 떼기

        /// KNSDK 초기화와 안내 시작이 끝났으면 KNNaviView를 만들어 붙인다. 아직이면 잠깐 뒤 다시 시도한다.
        func attachIfNeeded(to container: UIView) {
            self.container = container
            guard naviView == nil else { return }
            let service = KakaoSafetyService.shared
            if !service.isGuiding {
                // 앱이 아직 카카오 SDK를 초기화하지 않았으면 저장된 네이티브 앱 키로 초기화를 시작한다.
                if !service.isRunning,
                   let data = KeychainStore.load(account: "kakao-native-key"),
                   let key = String(data: data, encoding: .utf8), !key.isEmpty {
                    service.startIfNeeded(nativeKey: key)
                }
                scheduleRetry(for: container)
                return
            }
            guard let guidance = KNSDK.sharedInstance()?.sharedGuidance() else {
                scheduleRetry(for: container)
                return
            }
            let trip = service.currentTrip
            let view = KNNaviView(guidance: guidance, trip: trip,
                                  routeOption: .recommand, avoidOption: 0)
            view.useDarkMode(true)
            let volume = Float(DriveSettings.voiceVolume)
            view.sndVolume(volume)
            appliedVolume = volume
            view.frame = container.bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.guideStateDelegate = self
            container.addSubview(view)
            naviView = view
            attachedTripId = trip.map { ObjectIdentifier($0) }
            // 내비 모드는 안내가 이미 시작된 뒤에 열리므로, 지금까지의 안내 상태를 내비 뷰에 바로 채운다.
            service.attachNaviView(view)
        }

        /// 새 목적지로 여정(KNTrip)이 바뀌면 새 여정으로 내비 뷰를 다시 만들고, 볼륨 변경도 반영한다.
        func sync() {
            guard let container, let naviView else { return }
            let volume = Float(DriveSettings.voiceVolume)
            if volume != appliedVolume {
                appliedVolume = volume
                naviView.sndVolume(volume)
            }
            let tripId = parent.trip.map { ObjectIdentifier($0) }
            if tripId != attachedTripId {
                detach()
                attachIfNeeded(to: container)
            }
        }

        func detach() {
            if let view = naviView {
                KakaoSafetyService.shared.detachNaviView(view)
                view.guideStateDelegate = nil
                view.removeFromSuperview()
            }
            naviView = nil
            attachedTripId = nil
        }

        private func scheduleRetry(for container: UIView) {
            guard !retryScheduled, retryCount < 120 else { return }
            retryScheduled = true
            retryCount += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak container] in
                guard let self else { return }
                self.retryScheduled = false
                guard let container, container.window != nil else { return }
                self.attachIfNeeded(to: container)
            }
        }
    }
}

#endif

// MARK: - 내비 모드 화면

struct NaviModeView: View {
    /// 상단 상태바: 연결 상태 점 색과 `연결됨 · 기록 중` 문구.
    var statusDotColor: Color
    var statusText: String
    var batteryPercent: Int?
    var rangeKm: Double?
    var isLogging: Bool
    var recordingDisabled: Bool
    var onToggleRecording: () -> Void
    var onShowDashboard: () -> Void
    var onEndGuidance: () -> Void

    /// 내비 뷰가 쓰는 현재 여정(KNTrip)이 바뀌면 다시 그리도록 관찰한다.
    @ObservedObject private var kakaoSafety = KakaoSafetyService.shared

    var body: some View {
        VStack(spacing: 0) {
            statusBar
            naviViewArea
        }
    }

    // MARK: 상단 드라이브로그 상태바

    private var statusBar: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 6, height: 6)
            Text(statusText)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DriveTheme.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .layoutPriority(1)
            if let batteryText {
                Text("· \(batteryText)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DriveTheme.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            Spacer(minLength: 8)
            // 계기판 ↔ 내비 모드 전환 알약 버튼.
            Button(action: onShowDashboard) {
                HStack(spacing: 4) {
                    Image(systemName: "speedometer")
                        .font(.system(size: 10, weight: .bold))
                    Text("계기판")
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
            // 기록 시작/중지 버튼.
            Button(action: onToggleRecording) {
                HStack(spacing: 4) {
                    Image(systemName: isLogging ? "stop.fill" : "record.circle")
                        .font(.system(size: 10, weight: .bold))
                    Text(isLogging ? "기록 중지" : "기록 시작")
                        .font(.system(size: 11, weight: .bold))
                        .lineLimit(1)
                }
                .foregroundStyle(isLogging ? DriveTheme.red : DriveTheme.textSecondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(DriveTheme.cardRaised)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(recordingDisabled)
            .opacity(recordingDisabled ? 0.45 : 1)
            .fixedSize()
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .padding(.bottom, 6)
    }

    /// "44% · 312km" (주행가능거리가 있을 때만 뒤에 붙인다).
    private var batteryText: String? {
        guard let batteryPercent else { return nil }
        guard let rangeKm else { return "\(batteryPercent)%" }
        return "\(batteryPercent)% · \(String(format: "%.0fkm", rangeKm))"
    }

    // MARK: KNNaviView (나머지 전체 화면)

    @ViewBuilder
    private var naviViewArea: some View {
        #if canImport(KNSDK)
        KNNaviViewRepresentable(trip: kakaoSafety.currentTrip, onEndGuidance: onEndGuidance)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea(edges: .bottom)
        #else
        // KNSDK를 못 불러오는 빌드용 안내 스텁.
        VStack(spacing: 10) {
            Image(systemName: "map")
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(DriveTheme.textSecondary)
            Text("이 빌드에서는 카카오내비 화면(KNNaviView)을 사용할 수 없어요")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(DriveTheme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #endif
    }
}
