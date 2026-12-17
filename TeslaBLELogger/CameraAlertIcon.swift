import SwiftUI

/// 단속 아이콘의 시각 파라미터. 설정 → "임시: 단속 아이콘 튜닝"에서 슬라이더로 직접 맞춘다.
///
/// 값은 모두 **원 지름(diameter)에 대한 비율**이라 어떤 크기로 그려도 같은 모양이 유지된다.
/// 저장 위치는 UserDefaults.standard이고, 기본값은 2026-12-17 미리보기에서 확정한 값이라
/// 아무것도 건드리지 않으면 이전과 똑같이 그려진다.
/// (위젯은 앱과 UserDefaults를 공유하지 않으므로 위젯 안에서는 항상 기본값으로 그려진다.)
enum CameraIconTuning {
    // 일반 단속
    static let generalRingRatioKey = "cameraIcon.general.ringRatio"
    static let generalNumberScaleKey = "cameraIcon.general.numberScale"
    static let generalNumberDXKey = "cameraIcon.general.numberDX"
    static let generalNumberDYKey = "cameraIcon.general.numberDY"
    static let generalDiameterKey = "cameraIcon.general.diameter"
    // 구간 단속
    static let sectionRingRatioKey = "cameraIcon.section.ringRatio"
    static let sectionLabelScaleKey = "cameraIcon.section.labelScale"
    static let sectionLabelDYKey = "cameraIcon.section.labelDY"
    static let sectionNumberScaleKey = "cameraIcon.section.numberScale"
    static let sectionNumberDYKey = "cameraIcon.section.numberDY"
    static let sectionDiameterKey = "cameraIcon.section.diameter"

    /// 테두리 두께(지름 대비). 0.15 = 지름 100일 때 15pt.
    static let generalRingRatio = 0.15
    /// 일반 단속 숫자 크기 배율. 기준 크기(1자리 0.56·2자리 0.48·3자리 0.40)에 곱한다.
    static let generalNumberScale = 0.91
    /// 일반 단속 숫자 가로/세로 오프셋(지름 대비). 확정값 -1pt, -4pt(지름 76 기준).
    static let generalNumberDX = -1.0 / 76.0
    static let generalNumberDY = -4.0 / 76.0
    /// 주행 화면(속도계 오른쪽 아래)에서 쓰는 일반 단속 아이콘 지름.
    static let generalDiameter = 94.2

    static let sectionRingRatio = 0.15
    /// "구간" 글자 크기 배율. 기준 0.24에 곱한다.
    static let sectionLabelScale = 0.96
    /// "구간" 글자 세로 오프셋(지름 대비). 기준 -0.12에 더한다.
    static let sectionLabelDY = -4.0 / 76.0
    /// 구간 제한속도 숫자 크기 배율. 기준 0.41에 곱한다.
    static let sectionNumberScale = 0.92
    /// 구간 제한속도 숫자 세로 오프셋(지름 대비). 기준 0.17에 더한다.
    static let sectionNumberDY = -6.0 / 76.0
    /// 주행 화면에서 쓰는 구간 단속 아이콘 지름.
    static let sectionDiameter = 82.8

    static let allKeys = [
        generalRingRatioKey, generalNumberScaleKey, generalNumberDXKey,
        generalNumberDYKey, generalDiameterKey,
        sectionRingRatioKey, sectionLabelScaleKey, sectionLabelDYKey,
        sectionNumberScaleKey, sectionNumberDYKey, sectionDiameterKey,
    ]
}

/// 과속단속/구간단속 알림 아이콘 (사용자 확정값, 2026-12-17).
///
/// 미리보기에서 직접 맞춘 확정값을 원 지름(diameter) 기준 비율로 환산했다.
/// 미리보기 원 지름 약 76pt 기준 오프셋(px)을 지름 비율로 바꿔
/// 어떤 크기로 그려도 같은 모양이 유지된다.
/// - 일반 숫자: 크기 91%, 가로 -1, 세로 -4
/// - 구간 글씨: 크기 96%, 가로 0, 세로 -4
/// - 구간 숫자: 크기 92%, 가로 0, 세로 -6
/// 현재 속도는 아이콘에 넣지 않는다.
/// 위 값들은 이제 `CameraIconTuning`(AppStorage)에서 읽으므로 앱 안에서 바로 조절된다.
struct CameraAlertIcon: View {
    let limitKmh: Int?
    /// 남은 거리(m). nil이면 아래 빨간 배지를 그리지 않는다(표지판만).
    var distanceM: Double? = nil
    var isSection: Bool = false
    var sectionAvgSpeedKmh: Int? = nil
    var diameter: CGFloat = 100
    /// 다이나믹 아일랜드처럼 공간이 작을 때 검은 평균속도 상단을 뺀다(원만 표시).
    var showsSectionHeader: Bool = true

    // 설정 → 임시: 단속 아이콘 튜닝에서 바꾸는 값. 슬라이더를 움직이면 즉시 다시 그려진다.
    @AppStorage(CameraIconTuning.generalRingRatioKey)
    private var generalRingRatio = CameraIconTuning.generalRingRatio
    @AppStorage(CameraIconTuning.generalNumberScaleKey)
    private var generalNumberScale = CameraIconTuning.generalNumberScale
    @AppStorage(CameraIconTuning.generalNumberDXKey)
    private var generalNumberDX = CameraIconTuning.generalNumberDX
    @AppStorage(CameraIconTuning.generalNumberDYKey)
    private var generalNumberDY = CameraIconTuning.generalNumberDY
    @AppStorage(CameraIconTuning.sectionRingRatioKey)
    private var sectionRingRatio = CameraIconTuning.sectionRingRatio
    @AppStorage(CameraIconTuning.sectionLabelScaleKey)
    private var sectionLabelScale = CameraIconTuning.sectionLabelScale
    @AppStorage(CameraIconTuning.sectionLabelDYKey)
    private var sectionLabelDY = CameraIconTuning.sectionLabelDY
    @AppStorage(CameraIconTuning.sectionNumberScaleKey)
    private var sectionNumberScale = CameraIconTuning.sectionNumberScale
    @AppStorage(CameraIconTuning.sectionNumberDYKey)
    private var sectionNumberDY = CameraIconTuning.sectionNumberDY

    private var ringWidth: CGFloat {
        // 진단 24 이전과 같은 하한(4pt)을 둔다. 튜닝에서 얇게 줄여도 4pt 밑으로는 안 내려간다.
        max(4, diameter * CGFloat(isSection ? sectionRingRatio : generalRingRatio))
    }
    private var red: Color { Color(red: 0.949, green: 0.282, blue: 0.302) }

    /// 일반 단속 제한속도 숫자 크기: 기본 비율 × 배율(기본 91%).
    private var generalNumberSize: CGFloat {
        let base: CGFloat
        switch String(limitKmh ?? 0).count {
        case 1: base = 0.56
        case 2: base = 0.48
        default: base = 0.40
        }
        return diameter * base * CGFloat(generalNumberScale)
    }

    var body: some View {
        VStack(spacing: 0) {
            if isSection && showsSectionHeader {
                sectionHeader
                    .padding(.bottom, -diameter * 0.18)
                    .zIndex(0)
            }
            sign
                .zIndex(1)
            if let distanceM {
                distanceBadge(distanceM)
                    .padding(.top, -diameter * 0.13)
                    .zIndex(2)
            }
        }
        .fixedSize()
    }

    /// 구간단속 검은 상단: 평균속도 글자 + 노란 평균 숫자.
    private var sectionHeader: some View {
        VStack(spacing: diameter * 0.01) {
            Text("평균속도")
                .font(.system(size: diameter * 0.20, weight: .bold))
                .foregroundStyle(Color.white)
            Text(sectionAvgSpeedKmh.map { "\($0)" } ?? "-")
                .font(.system(size: diameter * 0.34, weight: .heavy))
                .foregroundStyle(Color.yellow)
                .monospacedDigit()
        }
        .lineLimit(1)
        .padding(.top, diameter * 0.08)
        .padding(.bottom, diameter * 0.22)
        .frame(width: diameter * 1.04)
        .background(Color.black)
        .clipShape(RoundedRectangle(cornerRadius: diameter * 0.10, style: .continuous))
    }

    /// 흰 원 + 빨간 테두리 표지판.
    private var sign: some View {
        ZStack {
            Circle().fill(Color.white)
            Circle().strokeBorder(red, lineWidth: ringWidth)
            if isSection {
                // 구간 글씨: 기본 0.24 × 배율(기본 96%), 세로 -0.12 + 오프셋(기본 -4/76).
                Text("구간")
                    .font(.system(size: diameter * 0.24 * CGFloat(sectionLabelScale), weight: .semibold))
                    .foregroundStyle(Color.black)
                    .offset(x: 0, y: diameter * (-0.12 + CGFloat(sectionLabelDY)))
                // 구간 숫자: 기본 0.41 × 배율(기본 92%), 세로 0.17 + 오프셋(기본 -6/76).
                Text(limitKmh.map { "\($0)" } ?? "-")
                    .font(.system(size: diameter * 0.41 * CGFloat(sectionNumberScale), weight: .semibold))
                    .foregroundStyle(Color.black)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(width: diameter * 0.66)
                    .offset(x: 0, y: diameter * (0.17 + CGFloat(sectionNumberDY)))
            } else {
                // 일반 숫자: 배율(기본 91%), 가로·세로 오프셋(기본 -1pt, -4pt), 얇은 굵기(600).
                Text(limitKmh.map { "\($0)" } ?? "-")
                    .font(.system(size: generalNumberSize, weight: .semibold))
                    .foregroundStyle(Color.black)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(width: diameter * 0.66)
                    .offset(x: diameter * CGFloat(generalNumberDX),
                            y: diameter * CGFloat(generalNumberDY))
            }
        }
        .frame(width: diameter, height: diameter)
        .shadow(color: Color.black.opacity(0.35), radius: 6, x: 0, y: 2)
    }

    /// 아래 빨간 배지: 남은 거리 (예: 13m, 4.6km).
    private func distanceBadge(_ meters: Double) -> some View {
        Text(Self.distanceText(meters))
            .font(.system(size: diameter * 0.24, weight: .heavy))
            .foregroundStyle(Color.white)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, diameter * 0.14)
            .frame(minWidth: diameter * 1.08, minHeight: diameter * 0.38)
            .background(red)
            .clipShape(RoundedRectangle(cornerRadius: diameter * 0.09, style: .continuous))
            .shadow(color: Color.black.opacity(0.3), radius: 4, x: 0, y: 2)
    }

    static func distanceText(_ meters: Double) -> String {
        meters >= 1000
            ? String(format: "%.1fkm", meters / 1000)
            : "\(Int(meters.rounded()))m"
    }
}
