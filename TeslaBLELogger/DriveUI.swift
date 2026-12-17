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
    static let alertSound = "settings.alertSound"
    static let overSpeedPercent = "settings.overSpeedPercent"
    static let googleDriveAutoBackup = "settings.googleDriveAutoBackup"
    /// 공공데이터포털 인증키 (휴게소 충전기 조회). 비어 있으면 커넥터 아이콘만 보여 준다.
    static let dataGoKrKey = "settings.dataGoKrKey"
    /// Google Places API 키의 옛 저장 자리(UserDefaults). 0.7.32부터는 Keychain에
    /// 두고(`AppModel.googlePlacesKey`), 앱을 열 때 여기 남은 값을 한 번 옮긴다.
    static let googlePlacesKey = "settings.googlePlacesKey"
    /// 앱을 열거나 포그라운드로 올라올 때 VIN이 있으면 알아서 연결·기록 시작.
    /// 단축어(drivelog://start)는 이 설정과 상관없이 항상 시작한다.
    static let autoConnectOnLaunch = "settings.autoConnectOnLaunch"
}

enum DriveSettings {
    static var cameraAlerts: Bool {
        UserDefaults.standard.object(forKey: DriveSettingsKey.cameraAlerts) as? Bool ?? true
    }
    static var voiceGuide: Bool {
        UserDefaults.standard.object(forKey: DriveSettingsKey.voiceGuide) as? Bool ?? true
    }
    static var alertSound: Bool {
        UserDefaults.standard.object(forKey: DriveSettingsKey.alertSound) as? Bool ?? true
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
    /// 앱을 열 때 자동으로 연결·기록을 시작할지. 기본값 true.
    static var autoConnectOnLaunch: Bool {
        UserDefaults.standard.object(forKey: DriveSettingsKey.autoConnectOnLaunch) as? Bool ?? true
    }
    /// 제한속도에 곱하는 초과 허용 배율. 예) 10% → 1.10
    static var overSpeedFactor: Double {
        1 + Double(max(0, overSpeedPercent)) / 100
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

/// 내비 스타일 제한속도 표지판 (흰 원 + 두꺼운 빨간 테두리 + 굵은 검은 숫자).
struct SpeedLimitSign: View {
    let limitKmh: Int
    var diameter: CGFloat = 100

    /// 테두리 두께: 지름의 17%. 30 표지판처럼 숫자 자리를 넉넉히 남긴다.
    private var ringWidth: CGFloat { max(6, diameter * 0.17) }

    /// 자릿수에 맞춰 숫자 크기를 줄여 세 자리(예: 110)도 표지판 안에 들어가게 한다.
    private var numberSize: CGFloat {
        switch String(limitKmh).count {
        case 1: return diameter * 0.56
        case 2: return diameter * 0.50
        default: return diameter * 0.36
        }
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.white)
            Circle()
                .strokeBorder(DriveTheme.red, lineWidth: ringWidth)
            Text("\(limitKmh)")
                .font(.system(size: numberSize, weight: .heavy))
                .foregroundStyle(Color.black)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                // 흰 바탕(테두리 안쪽) 폭에 맞춰 세 자리도 잘리지 않게 한다.
                .frame(width: diameter * 0.66)
        }
        .frame(width: diameter, height: diameter)
        .shadow(color: Color.black.opacity(0.35), radius: 6, x: 0, y: 2)
    }
}

/// 제한속도 표지판 아래에 붙는 단속 카메라 거리 배지 (빨간 캡슐 + 카메라 아이콘 + 남은 거리).
struct CameraDistanceBadge: View {
    let distanceText: String
    var height: CGFloat = 34

    var body: some View {
        HStack(spacing: height * 0.18) {
            Image(systemName: "camera.fill")
                .font(.system(size: height * 0.46, weight: .bold))
            Text(distanceText)
                .font(.system(size: height * 0.56, weight: .heavy))
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(Color.white)
        .padding(.horizontal, height * 0.42)
        .frame(height: height)
        .background(DriveTheme.red)
        .clipShape(Capsule())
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
