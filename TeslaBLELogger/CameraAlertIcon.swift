import SwiftUI

/// 과속단속/구간단속 알림 아이콘 (사용자 확정값, 2026-12-17).
///
/// 미리보기에서 직접 맞춘 확정값을 원 지름(diameter) 기준 비율로 환산했다.
/// 미리보기 원 지름 약 76pt 기준 오프셋(px)을 지름 비율로 바꿔
/// 어떤 크기로 그려도 같은 모양이 유지된다.
/// - 일반 숫자: 크기 91%, 가로 -1, 세로 -4
/// - 구간 글씨: 크기 96%, 가로 0, 세로 -4
/// - 구간 숫자: 크기 92%, 가로 0, 세로 -6
/// 현재 속도는 아이콘에 넣지 않는다.
struct CameraAlertIcon: View {
    let limitKmh: Int?
    /// 남은 거리(m). nil이면 아래 빨간 배지를 그리지 않는다(표지판만).
    var distanceM: Double? = nil
    var isSection: Bool = false
    var sectionAvgSpeedKmh: Int? = nil
    var diameter: CGFloat = 100
    /// 다이나믹 아일랜드처럼 공간이 작을 때 검은 평균속도 상단을 뺀다(원만 표시).
    var showsSectionHeader: Bool = true

    private var ringWidth: CGFloat { max(4, diameter * 0.15) }
    private var red: Color { Color(red: 0.949, green: 0.282, blue: 0.302) }

    /// 일반 단속 제한속도 숫자 크기: 기본 비율 × 확정 91%.
    private var generalNumberSize: CGFloat {
        let base: CGFloat
        switch String(limitKmh ?? 0).count {
        case 1: base = 0.56
        case 2: base = 0.48
        default: base = 0.40
        }
        return diameter * base * 0.91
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
                // 구간 글씨: 기본 0.24 × 확정 96%, 세로 오프셋 -4/76.
                Text("구간")
                    .font(.system(size: diameter * 0.24 * 0.96, weight: .semibold))
                    .foregroundStyle(Color.black)
                    .offset(x: 0, y: diameter * (-0.12 - 4.0 / 76.0))
                // 구간 숫자: 기본 0.41 × 확정 92%, 세로 오프셋 -6/76.
                Text(limitKmh.map { "\($0)" } ?? "-")
                    .font(.system(size: diameter * 0.41 * 0.92, weight: .semibold))
                    .foregroundStyle(Color.black)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(width: diameter * 0.66)
                    .offset(x: 0, y: diameter * (0.17 - 6.0 / 76.0))
            } else {
                // 일반 숫자: 확정 91%, 가로 -1/76, 세로 -4/76, 얇은 굵기(600).
                Text(limitKmh.map { "\($0)" } ?? "-")
                    .font(.system(size: generalNumberSize, weight: .semibold))
                    .foregroundStyle(Color.black)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(width: diameter * 0.66)
                    .offset(x: diameter * (-1.0 / 76.0), y: diameter * (-4.0 / 76.0))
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
