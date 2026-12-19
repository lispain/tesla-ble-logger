import SwiftUI

@main
struct TeslaBLELoggerApp: App {
    init() {
        // 미니멀 컨셉 제거(0.7.77): 예전 미니멀 선택을 원형으로 마이그레이션.
        DriveSettings.migrateLegacyDriveUIStyle()
        // 정션뷰 비율별 설정(0.7.113): 0.7.112 공용 키 값을 비율별 키로 한 번 복사.
        DriveSettings.migrateJunctionAspectSettingsIfNeeded()
    }

    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                // 단축어·자동화에서 drivelog://start 를 열면 기록을 시작한다.
                .onOpenURL { url in
                    model.handleOpenURL(url)
                }
                // 앱을 열거나 포그라운드로 올라올 때, 설정이 켜져 있으면 알아서 연결·기록을 시작한다.
                // PiP는 주행 중(D·R 또는 기록 중)일 때만 준비·표시한다(PiPManager가 판단).
                .onChange(of: scenePhase) { phase in
                    if phase == .active {
                        model.autoStartLogging()
                        PiPManager.shared.prepareIfEnabled()
                    } else if phase == .inactive {
                        // 홈·다른 앱으로 나가는 순간 PiP를 띄운다(자동 시작 보조, 주행 중에만).
                        PiPManager.shared.appWillResignActive()
                    }
                }
        }
    }
}
