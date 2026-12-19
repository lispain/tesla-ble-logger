import SwiftUI

// MARK: - 시안 공통 테마
//
// 2026-12-16 사용자가 보낸 5장 시안(주행·목적지·차계부·설정)에 맞춘 다크 테마.
// 색/간격/컴포넌트만 모아 두고, 화면 로직은 각 뷰 파일에 그대로 둔다.

enum DriveTheme {
    // 배경/카드 (시안의 거의 검정 배경 + 살짝 밝은 카드)
    static let background = Color(red: 0.035, green: 0.039, blue: 0.051)
    static let card = Color(red: 0.086, green: 0.094, blue: 0.113)
    static let cardRaised = Color(red: 0.125, green: 0.137, blue: 0.161)
    static let field = Color(red: 0.106, green: 0.114, blue: 0.133)

    // 포인트 색
    static let blue = Color(red: 0.180, green: 0.427, blue: 0.980)
    static let blueDeep = Color(red: 0.098, green: 0.239, blue: 0.608)
    static let green = Color(red: 0.133, green: 0.780, blue: 0.427)
    static let greenDeep = Color(red: 0.071, green: 0.412, blue: 0.243)
    static let red = Color(red: 0.949, green: 0.282, blue: 0.302)
    static let orange = Color(red: 1.000, green: 0.620, blue: 0.098)

    // 글자
    static let textPrimary = Color.white
    static let textSecondary = Color.white.opacity(0.56)
    static let textTertiary = Color.white.opacity(0.34)

    static let stroke = Color.white.opacity(0.07)
    static let radius: CGFloat = 18
}

// MARK: - 앱 설정 키 (설정 탭 ↔ 주행 화면 공유)
//
// @AppStorage로 저장하고, 뷰 밖(알림음·카메라 안내)에서는 DriveSettings로 읽는다.
// 기본값은 지금까지의 동작과 같게 두어, 설정을 건드리지 않으면 체감이 바뀌지 않는다.

enum DriveSettingsKey {
    static let cameraAlerts = "settings.cameraAlerts"
    static let voiceGuide = "settings.voiceGuide"
    static let overSpeedPercent = "settings.overSpeedPercent"
    static let googleDriveAutoBackup = "settings.googleDriveAutoBackup"
    /// 공공데이터포털 인증키 (휴게소 충전기 조회). 비어 있으면 커넥터 아이콘만 보여 준다.
    static let dataGoKrKey = "settings.dataGoKrKey"
    /// 한국도로공사 고속도로 공공데이터 인증키 (휴게소 코드·노선·방면 확인). data.go.kr 키와 별개다.
    static let exDataKey = "settings.exDataKey"
    /// 앱을 열거나 포그라운드로 올라올 때 VIN이 있으면 알아서 연결·기록 시작.
    /// 단축어(drivelog://start)는 이 설정과 상관없이 항상 시작한다.
    static let autoConnectOnLaunch = "settings.autoConnectOnLaunch"
    /// 다른 앱 위에 속도·단속 아이콘을 PiP로 띄울지. 기본값 true.
    static let pipEnabled = "settings.pipEnabled"
    /// 내비 모드 지도를 위성지도로 볼지. 기본값 false(카카오 일반지도).
    /// KNSDK(KNMapView)는 위성사진을 제공하지 않아, 켜면 애플 위성지도(MKMapView hybrid)로 전환한다.
    static let naviMapSatellite = "settings.naviMapSatellite"
    /// 예전 주행 화면 스타일 키(0.7.77에서 미니멀 컨셉 제거).
    /// 저장돼 있던 "minimal" 선택을 원형으로 마이그레이션할 때만 쓴다.
    static let driveUIStyle = "settings.driveUIStyle"

    /// 고속도로 단속 안내 거리(m). 기본값 1,200m.
    static let highwayCameraAlertDistance = "settings.highwayCameraAlertDistance"
    /// 국도·시내 단속 안내 거리(m). 기본값 600m.
    static let localCameraAlertDistance = "settings.localCameraAlertDistance"

    /// 경유지 자동 전환 거리(km). 경유지까지 이 거리 안으로 들어오면 다음 목적지를 자동 전송한다.
    /// 기본값 2km, 범위 2~10km.
    static let waypointAutoSwitchKm = "settings.waypointAutoSwitchKm"

    // 정션뷰(교차로 확대도) · 차선 안내 오버레이 (0.7.112 → 0.7.113 비율별 설정)
    /// 정션뷰(교차로 확대 이미지) 표시. 기본값 true.
    static let junctionGuideEnabled = "settings.junctionGuideEnabled"
    /// 0.7.112까지 쓰던 정션뷰 공용 키. 0.7.113부터 비율별 키로 나뉘었고,
    /// 예전에 저장해 둔 값은 `DriveSettings.migrateJunctionAspectSettingsIfNeeded()`가 한 번 복사한다.
    static let junctionGuidePreset = "settings.junctionGuidePreset"
    static let junctionGuideOffsetX = "settings.junctionGuideOffsetX"
    static let junctionGuideOffsetY = "settings.junctionGuideOffsetY"
    static let junctionGuideScale = "settings.junctionGuideScale"
    /// 정션뷰 비율별 설정 마이그레이션 완료 표시.
    static let junctionAspectMigrationMarker = "settings.junctionAspectSettingsMigrated"
    /// 비율별 정션뷰 세로 위치 프리셋("top"·"middle"·"bottom"). 기본값 "top".
    static func junctionGuidePresetKey(_ kind: JunctionAspectKind) -> String {
        "settings.junctionGuide.\(kind.rawValue).preset"
    }
    /// 비율별 정션뷰 좌우 오프셋(pt).
    static func junctionGuideOffsetXKey(_ kind: JunctionAspectKind) -> String {
        "settings.junctionGuide.\(kind.rawValue).offsetX"
    }
    /// 비율별 정션뷰 상하 오프셋(pt).
    static func junctionGuideOffsetYKey(_ kind: JunctionAspectKind) -> String {
        "settings.junctionGuide.\(kind.rawValue).offsetY"
    }
    /// 비율별 정션뷰 배율. 0.55~1.35, 기본값 1.0.
    static func junctionGuideScaleKey(_ kind: JunctionAspectKind) -> String {
        "settings.junctionGuide.\(kind.rawValue).scale"
    }
    /// 차선 안내 표시. 기본값 true.
    static let laneGuideEnabled = "settings.laneGuideEnabled"
    /// 차선 안내 세로 위치 프리셋("top"·"middle"·"bottom"). 기본값 "bottom".
    static let laneGuidePreset = "settings.laneGuidePreset"
    /// 차선 안내 좌우 오프셋(pt). -160~160, 기본값 0.
    static let laneGuideOffsetX = "settings.laneGuideOffsetX"
    /// 차선 안내 상하 오프셋(pt). -260~260, 기본값 0.
    static let laneGuideOffsetY = "settings.laneGuideOffsetY"
    /// 차선 안내 배율. 0.55~1.35, 기본값 1.0.
    static let laneGuideScale = "settings.laneGuideScale"
    /// 샘플 미리보기(실차 주행 전 비율·위치·크기 확인). 기본값 false.
    static let guideSamplePreview = "settings.guideSamplePreview"
    /// 샘플 정션뷰 비율("wide"·"portrait"·"square"). 기본값 "wide".
    static let guideSampleAspect = "settings.guideSampleAspect"

    // 카카오내비 설정처럼 음성 안내를 항목별로 켜고 끈다(마스터는 voiceGuide).
    /// 과속·신호·구간·후면 단속 카메라 안내. 기본값 true.
    static let voiceCamera = "settings.voiceCamera"
    /// 제한속도 초과 경고음·멘트. 기본값 true.
    static let voiceOverSpeed = "settings.voiceOverSpeed"
    /// 어린이보호구역 안내. 기본값 true.
    static let voiceSchoolZone = "settings.voiceSchoolZone"
    /// 버스전용차로 안내. 기본값 true.
    static let voiceBusLane = "settings.voiceBusLane"
    /// 교차로·방향 전환 안내. 기본값 true.
    static let voiceTurn = "settings.voiceTurn"
    /// 경로 이탈·경로 변경 안내. 기본값 true.
    static let voiceRoute = "settings.voiceRoute"
    /// 높이제한·중량제한·터널·휴게소 등 기타 시설·주의 안내. 기본값 false.
    static let voiceFacility = "settings.voiceFacility"

    /// 내비 안내 멘트 볼륨(0.0~1.0). 기본값 1.0.
    static let voiceVolume = "settings.voiceVolume"
    /// 경고음(단속·과속 경고) 볼륨(0.0~1.0). 기본값 1.0.
    static let alertVolume = "settings.alertVolume"
}

/// 정션뷰 이미지의 가로/세로 비율 분류. 위치·오프셋·크기 설정을 비율별로 따로 저장한다.
/// aspect = width / height 기준: 가로형 > 1.15, 세로형 < 0.85, 그 사이는 정사각.
enum JunctionAspectKind: String, CaseIterable, Hashable {
    case landscape, portrait, square

    var label: String {
        switch self {
        case .landscape: return "가로형"
        case .portrait: return "세로형"
        case .square: return "정사각"
        }
    }

    /// 이미지 크기에서 비율 타입을 판별한다.
    static func kind(for size: CGSize) -> JunctionAspectKind {
        guard size.width > 0, size.height > 0 else { return .landscape }
        let aspect = size.width / size.height
        if aspect > 1.15 { return .landscape }
        if aspect < 0.85 { return .portrait }
        return .square
    }

    /// 저장된 문자열을 분류로 바꾼다(0.7.112의 샘플 비율 값 "wide" 포함).
    static func normalized(_ raw: String) -> JunctionAspectKind {
        switch raw {
        case "portrait": return .portrait
        case "square": return .square
        case "landscape", "wide": return .landscape
        default: return .landscape
        }
    }

    /// 세그먼트 등에 쓰는 (값, 표시 이름) 목록.
    static var options: [(value: String, label: String)] {
        allCases.map { (value: $0.rawValue, label: $0.label) }
    }
}

enum DriveSettings {
    static var cameraAlerts: Bool {
        UserDefaults.standard.object(forKey: DriveSettingsKey.cameraAlerts) as? Bool ?? true
    }
    static var voiceGuide: Bool {
        UserDefaults.standard.object(forKey: DriveSettingsKey.voiceGuide) as? Bool ?? true
    }
    /// 단속 경고음은 `cameraAlerts`(과속 단속 경고)에 통합됐다(0.7.69).
    static var alertSound: Bool {
        cameraAlerts
    }
    /// 제한속도 대비 초과 비율(%). 기본 10%.
    static var overSpeedPercent: Int {
        UserDefaults.standard.object(forKey: DriveSettingsKey.overSpeedPercent) as? Int ?? 10
    }
    /// 주행이 확정될 때 구글 드라이브로 CSV를 자동 백업할지. 기본값 true.
    static var googleDriveAutoBackup: Bool {
        UserDefaults.standard.object(forKey: DriveSettingsKey.googleDriveAutoBackup) as? Bool ?? true
    }
    /// 공공데이터포털 인증키. 없으면 빈 문자열.
    static var dataGoKrKey: String {
        UserDefaults.standard.string(forKey: DriveSettingsKey.dataGoKrKey) ?? ""
    }
    /// 한국도로공사 인증키. 없으면 빈 문자열.
    static var exDataKey: String {
        UserDefaults.standard.string(forKey: DriveSettingsKey.exDataKey) ?? ""
    }
    /// 앱을 열 때 자동으로 연결·기록을 시작할지. 기본값 true.
    static var autoConnectOnLaunch: Bool {
        UserDefaults.standard.object(forKey: DriveSettingsKey.autoConnectOnLaunch) as? Bool ?? true
    }
    /// PiP 플로팅 표시를 켤지. 기본값 true.
    static var pipEnabled: Bool {
        UserDefaults.standard.object(forKey: DriveSettingsKey.pipEnabled) as? Bool ?? true
    }
    /// 미니멀 컨셉 제거(0.7.77) 마이그레이션: 예전에 "minimal"을 골라 둔
    /// 사용자는 원형 게이지로 되돌린다. 주행 화면은 이제 원형만 있다.
    static func migrateLegacyDriveUIStyle() {
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: DriveSettingsKey.driveUIStyle),
           saved != "classic" {
            defaults.set("classic", forKey: DriveSettingsKey.driveUIStyle)
        }
    }
    /// 0.7.113 마이그레이션: 0.7.112까지 정션뷰 공용 키 하나에 저장하던 위치·크기를
    /// 비율별(가로형·세로형·정사각) 키로 한 번 복사하고, 샘플 비율 값 "wide"를 "landscape"로 옮긴다.
    static func migrateJunctionAspectSettingsIfNeeded() {
        let defaults = UserDefaults.standard
        let marker = DriveSettingsKey.junctionAspectMigrationMarker
        if let raw = defaults.string(forKey: DriveSettingsKey.guideSampleAspect), raw == "wide" {
            defaults.set(JunctionAspectKind.landscape.rawValue, forKey: DriveSettingsKey.guideSampleAspect)
        }
        guard defaults.object(forKey: marker) == nil else { return }
        let oldPreset = defaults.string(forKey: DriveSettingsKey.junctionGuidePreset)
        let oldOffsetX = (defaults.object(forKey: DriveSettingsKey.junctionGuideOffsetX) as? NSNumber)?.doubleValue
        let oldOffsetY = (defaults.object(forKey: DriveSettingsKey.junctionGuideOffsetY) as? NSNumber)?.doubleValue
        let oldScale = (defaults.object(forKey: DriveSettingsKey.junctionGuideScale) as? NSNumber)?.doubleValue
        for kind in JunctionAspectKind.allCases {
            let presetKey = DriveSettingsKey.junctionGuidePresetKey(kind)
            let offsetXKey = DriveSettingsKey.junctionGuideOffsetXKey(kind)
            let offsetYKey = DriveSettingsKey.junctionGuideOffsetYKey(kind)
            let scaleKey = DriveSettingsKey.junctionGuideScaleKey(kind)
            if defaults.object(forKey: presetKey) == nil, let oldPreset {
                defaults.set(oldPreset, forKey: presetKey)
            }
            if defaults.object(forKey: offsetXKey) == nil, let oldOffsetX {
                defaults.set(oldOffsetX, forKey: offsetXKey)
            }
            if defaults.object(forKey: offsetYKey) == nil, let oldOffsetY {
                defaults.set(oldOffsetY, forKey: offsetYKey)
            }
            if defaults.object(forKey: scaleKey) == nil, let oldScale {
                defaults.set(oldScale, forKey: scaleKey)
            }
        }
        defaults.set(true, forKey: marker)
    }
    /// 0.7.113: 정션뷰 비율 하나의 위치·크기를 기본값으로 되돌린다.
    static func resetJunctionAspect(_ kind: JunctionAspectKind) {
        let defaults = UserDefaults.standard
        defaults.set("top", forKey: DriveSettingsKey.junctionGuidePresetKey(kind))
        defaults.set(0.0, forKey: DriveSettingsKey.junctionGuideOffsetXKey(kind))
        defaults.set(0.0, forKey: DriveSettingsKey.junctionGuideOffsetYKey(kind))
        defaults.set(1.0, forKey: DriveSettingsKey.junctionGuideScaleKey(kind))
    }
    /// 0.7.113: 정션뷰(모든 비율)와 차선 안내의 위치·크기를 기본값으로 되돌린다.
    static func resetAllGuideLayout() {
        let defaults = UserDefaults.standard
        for kind in JunctionAspectKind.allCases { resetJunctionAspect(kind) }
        defaults.set("bottom", forKey: DriveSettingsKey.laneGuidePreset)
        defaults.set(0.0, forKey: DriveSettingsKey.laneGuideOffsetX)
        defaults.set(0.0, forKey: DriveSettingsKey.laneGuideOffsetY)
        defaults.set(1.0, forKey: DriveSettingsKey.laneGuideScale)
    }
    /// 고속도로 단속 안내 거리(m). 기본값 1,200m.
    static var highwayCameraAlertDistance: Int {
        UserDefaults.standard.object(forKey: DriveSettingsKey.highwayCameraAlertDistance) as? Int
            ?? CameraAlertDistance.highwayDefault
    }
    /// 국도·시내 단속 안내 거리(m). 기본값 600m.
    static var localCameraAlertDistance: Int {
        UserDefaults.standard.object(forKey: DriveSettingsKey.localCameraAlertDistance) as? Int
            ?? CameraAlertDistance.localDefault
    }
    /// 경유지 자동 전환 거리(km). 2~10km로 클램핑해 반환하고, 값이 없으면 2km.
    static var waypointAutoSwitchKm: Double {
        let saved = UserDefaults.standard.object(forKey: DriveSettingsKey.waypointAutoSwitchKm) as? Double
        return min(max(saved ?? 2, 2), 10)
    }
    /// 음성 안내 세부 항목. 마스터(`voiceGuide`)가 켜져 있을 때만 의미가 있다.
    static var voiceCamera: Bool {
        UserDefaults.standard.object(forKey: DriveSettingsKey.voiceCamera) as? Bool ?? true
    }
    static var voiceOverSpeed: Bool {
        UserDefaults.standard.object(forKey: DriveSettingsKey.voiceOverSpeed) as? Bool ?? true
    }
    static var voiceSchoolZone: Bool {
        UserDefaults.standard.object(forKey: DriveSettingsKey.voiceSchoolZone) as? Bool ?? true
    }
    static var voiceBusLane: Bool {
        UserDefaults.standard.object(forKey: DriveSettingsKey.voiceBusLane) as? Bool ?? true
    }
    static var voiceTurn: Bool {
        UserDefaults.standard.object(forKey: DriveSettingsKey.voiceTurn) as? Bool ?? true
    }
    static var voiceRoute: Bool {
        UserDefaults.standard.object(forKey: DriveSettingsKey.voiceRoute) as? Bool ?? true
    }
    /// 높이제한·중량제한·터널·휴게소 같은 시설·주의 안내는 기본으로 끈다.
    static var voiceFacility: Bool {
        UserDefaults.standard.object(forKey: DriveSettingsKey.voiceFacility) as? Bool ?? false
    }
    /// 내비 안내 멘트 볼륨. 0.0~1.0으로 클램핑해 반환하고, 값이 없으면 1.0.
    static var voiceVolume: Double {
        clampedVolume(DriveSettingsKey.voiceVolume)
    }
    /// 경고음 볼륨. 0.0~1.0으로 클램핑해 반환하고, 값이 없으면 1.0.
    static var alertVolume: Double {
        clampedVolume(DriveSettingsKey.alertVolume)
    }
    /// 저장된 볼륨 값을 0.0...1.0으로 클램핑해 읽는다. 저장 값이 없으면 기본 1.0.
    private static func clampedVolume(_ key: String) -> Double {
        guard let number = UserDefaults.standard.object(forKey: key) as? NSNumber else { return 1.0 }
        return min(1.0, max(0.0, number.doubleValue))
    }
    /// 제한속도에 곱하는 초과 허용 배율. 예) 10% → 1.10
    static var overSpeedFactor: Double {
        1 + Double(max(0, overSpeedPercent)) / 100
    }
}

// MARK: - 단속 안내 거리 기준 (2026-12-18 요청)
//
// 고속도로·자동차전용도로(카메라 제한속도 90km/h 이상 포함)는 길게, 국도·시내는 짧게
// 앞에서 단속 카메라를 띄운다. 거리는 설정 탭에서 고른다.

enum CameraAlertDistance {
    static let highwayChoices = [800, 1000, 1200, 1500]
    static let localChoices = [400, 600, 800, 1000]
    static let highwayDefault = 1200
    static let localDefault = 600
    /// 고속도로 기준으로 볼 제한속도(km/h).
    static let highwaySpeedLimitKmh = 90

    /// 카메라 제한속도가 90km/h 이상이거나, 현재 도로가 고속도로·자동차전용도로이면 고속도로 기준.
    static func isHighway(limitKmh: Int?, roadIsHighway: Bool = false) -> Bool {
        roadIsHighway || (limitKmh ?? 0) >= highwaySpeedLimitKmh
    }

    /// 고속도로/국도·시내 설정에 따른 최대 안내 거리(m).
    static func maxDistance(isHighway: Bool) -> Double {
        Double(isHighway ? DriveSettings.highwayCameraAlertDistance : DriveSettings.localCameraAlertDistance)
    }

    /// "1,200m" 같은 선택지 표시.
    static func label(_ meters: Int) -> String {
        if meters >= 1000 {
            return "\(meters / 1000),\(String(format: "%03d", meters % 1000))m"
        }
        return "\(meters)m"
    }
}

// MARK: - 공통 컴포넌트

/// 화면 위쪽 큰 제목 + 한 줄 설명.
struct DriveScreenHeader: View {
    let title: String
    var subtitle: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 32, weight: .heavy))
                .foregroundStyle(DriveTheme.textPrimary)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(DriveTheme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 카드 묶음 위 작은 회색 섹션 제목.
struct DriveSectionTitle: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(DriveTheme.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 2)
    }
}

/// 둥근 카드. 시안의 회색 카드 묶음.
struct DriveCard<Content: View>: View {
    var spacing: CGFloat = 12
    var padding: CGFloat = 16
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(padding)
        .background(DriveTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: DriveTheme.radius, style: .continuous))
    }
}

struct DriveHairline: View {
    var body: some View {
        Rectangle()
            .fill(DriveTheme.stroke)
            .frame(height: 1)
    }
}

/// 제목/설명 + 오른쪽 상태값 한 줄. (카드 안 구분선과 함께 쓴다)
struct DriveInfoRow<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(DriveTheme.textPrimary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(DriveTheme.textSecondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 제목/설명 + 초록 토글. 시안의 설정 토글 줄.
struct DriveToggleRow: View {
    let title: String
    var subtitle: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(DriveTheme.textPrimary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(DriveTheme.textSecondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .tint(DriveTheme.green)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 눌러서 펼치는 줄 (제목 + 오른쪽 화살표).
struct DriveDisclosureRow: View {
    let title: String
    var subtitle: String? = nil
    let isExpanded: Bool

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DriveTheme.textPrimary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(DriveTheme.textSecondary)
                }
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.down")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(DriveTheme.textTertiary)
                .rotationEffect(.degrees(isExpanded ? 180 : 0))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// 작은 라벨 배지 (업무용/개인용/준비 중 등).
struct DriveBadge: View {
    let text: String
    var background: Color = DriveTheme.cardRaised
    var foreground: Color = .white

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(background)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

/// 숫자 + 설명 타일 (차계부 상단 요약).
struct DriveStatTile: View {
    let value: String
    let label: String

    var body: some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.system(size: 19, weight: .heavy))
                .foregroundStyle(DriveTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(DriveTheme.textSecondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, minHeight: 64)
        .background(DriveTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// 두세 개 중 하나를 고르는 큰 세그먼트. 선택된 쪽만 색이 채워진다.
struct DriveSegmented<Value: Hashable>: View {
    let options: [(value: Value, label: String)]
    var tint: Color = DriveTheme.blue
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { selection = option.value }
                } label: {
                    Text(option.label)
                        .font(.system(size: 16, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .foregroundStyle(selection == option.value ? Color.white : DriveTheme.textSecondary)
                        .background(selection == option.value ? tint : DriveTheme.cardRaised)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// 카드 안 강조 버튼 (파랑/초록/빨강).
struct DrivePrimaryButton: View {
    let title: String
    var tint: Color = DriveTheme.blue
    var enabled: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 17, weight: .heavy))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(tint)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }
}

/// 글자만 있는 작은 버튼 줄.
struct DriveTextButton: View {
    let title: String
    var tint: Color = DriveTheme.blue
    var enabled: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(enabled ? tint : DriveTheme.textTertiary)
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

/// 내비 스타일 제한속도 표지판. 모양은 CameraAlertIcon(사용자 확정값)을 따른다.
struct SpeedLimitSign: View {
    let limitKmh: Int
    var diameter: CGFloat = 100

    var body: some View {
        CameraAlertIcon(limitKmh: limitKmh, diameter: diameter)
    }
}

/// 제한속도 표지판 아래에 붙는 단속 카메라 거리 배지 (빨간 배지 + 남은 거리).
struct CameraDistanceBadge: View {
    let distanceText: String
    var height: CGFloat = 34

    var body: some View {
        Text(distanceText)
            .font(.system(size: height * 0.62, weight: .heavy))
            .foregroundStyle(Color.white)
            .monospacedDigit()
            .lineLimit(1)
            .padding(.horizontal, height * 0.42)
            .frame(height: height)
            .background(DriveTheme.red)
            .clipShape(RoundedRectangle(cornerRadius: height * 0.26, style: .continuous))
            .fixedSize()
            .shadow(color: Color.black.opacity(0.3), radius: 4, x: 0, y: 2)
    }
}

/// 다크 입력칸 스타일.
struct DriveFieldStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.system(size: 15))
            .foregroundStyle(DriveTheme.textPrimary)
            .tint(DriveTheme.blue)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(DriveTheme.field)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

extension View {
    func driveField() -> some View {
        modifier(DriveFieldStyle())
    }
}
