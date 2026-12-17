import SwiftUI
import UIKit

/// 설정 → "임시: 단속 아이콘 튜닝" 화면.
///
/// 일반 단속·구간 단속 아이콘을 어두운 배경에 나란히 크게 띄워 두고, 슬라이더로
/// 테두리 두께·숫자 크기·글자 크기·X/Y 위치·전체 지름을 실시간으로 맞춘다.
/// 값은 `CameraIconTuning` 키(AppStorage)에 바로 저장되므로 주행 화면(속도계 오른쪽 아래)과
/// PiP 아이콘에도 즉시 반영된다. 맞춘 수치는 "수치 복사"로 클립보드에 남길 수 있다.
struct CameraIconTuningView: View {
    @Environment(\.dismiss) private var dismiss

    // 일반 단속
    @AppStorage(CameraIconTuning.generalRingRatioKey)
    private var generalRingRatio = CameraIconTuning.generalRingRatio
    @AppStorage(CameraIconTuning.generalNumberScaleKey)
    private var generalNumberScale = CameraIconTuning.generalNumberScale
    @AppStorage(CameraIconTuning.generalNumberDXKey)
    private var generalNumberDX = CameraIconTuning.generalNumberDX
    @AppStorage(CameraIconTuning.generalNumberDYKey)
    private var generalNumberDY = CameraIconTuning.generalNumberDY
    @AppStorage(CameraIconTuning.generalDiameterKey)
    private var generalDiameter = CameraIconTuning.generalDiameter
    // 구간 단속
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
    @AppStorage(CameraIconTuning.sectionDiameterKey)
    private var sectionDiameter = CameraIconTuning.sectionDiameter

    /// false면 일반 단속, true면 구간 단속 슬라이더를 보여 준다.
    @State private var editingSection = false
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    previewCard
                    DriveSegmented(options: [(false, "일반 단속"), (true, "구간 단속")],
                                   tint: DriveTheme.blue,
                                   selection: $editingSection)
                    if editingSection {
                        sectionSliders
                    } else {
                        generalSliders
                    }
                    actionButtons
                    Text("값은 지름에 대한 비율로 저장돼서, 지름을 바꿔도 모양이 유지됩니다. 주행 화면(속도계 오른쪽 아래)에 바로 적용돼요.")
                        .font(.system(size: 12))
                        .foregroundStyle(DriveTheme.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 18)
                .padding(.top, 4)
                .padding(.bottom, 30)
            }
            .background(DriveTheme.background.ignoresSafeArea())
            .navigationTitle("단속 아이콘 튜닝")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("닫기") { dismiss() }
                        .font(.system(size: 15, weight: .bold))
                }
            }
        }
        .environment(\.colorScheme, .dark)
    }

    // MARK: - 미리보기

    private var previewCard: some View {
        VStack(spacing: 10) {
            HStack(alignment: .top, spacing: 14) {
                preview(title: "일반 단속", subtitle: "70 · 64m") {
                    CameraAlertIcon(limitKmh: 70, distanceM: 64,
                                    diameter: CGFloat(generalDiameter))
                }
                preview(title: "구간 단속", subtitle: "80 · 평균 76 · 850m") {
                    CameraAlertIcon(limitKmh: 80, distanceM: 850,
                                    isSection: true, sectionAvgSpeedKmh: 76,
                                    diameter: CGFloat(sectionDiameter))
                }
            }
            Text("미리보기는 위 수치 그대로 그려집니다 (지름 \(oneDecimal(generalDiameter)) / \(oneDecimal(sectionDiameter)))")
                .font(.system(size: 11))
                .foregroundStyle(Color.white.opacity(0.45))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
        .padding(.horizontal, 12)
        .background(Color.black)
        .clipShape(RoundedRectangle(cornerRadius: DriveTheme.radius, style: .continuous))
    }

    private func preview<Content: View>(title: String, subtitle: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 8) {
            content()
            VStack(spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.8))
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(Color.white.opacity(0.45))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 슬라이더

    private var generalSliders: some View {
        DriveCard(spacing: 14) {
            sliderRow("테두리 두께", value: $generalRingRatio, range: 0.03...0.30, step: 0.005,
                      readout: "\(oneDecimal(generalRingRatio * 100))%") {
                "지름 100일 때 \(oneDecimal($0 * 100))pt"
            }
            DriveHairline()
            sliderRow("숫자 크기", value: $generalNumberScale, range: 0.5...1.5, step: 0.01,
                      readout: "\(twoDecimals(generalNumberScale))×") {
                "기본 크기의 \(Int(($0 * 100).rounded()))%"
            }
            DriveHairline()
            sliderRow("숫자 가로 위치", value: $generalNumberDX, range: -0.15...0.15, step: 0.002,
                      readout: signedPercent(generalNumberDX)) { _ in
                "오른쪽 +, 왼쪽 − (지름 대비)"
            }
            DriveHairline()
            sliderRow("숫자 세로 위치", value: $generalNumberDY, range: -0.15...0.15, step: 0.002,
                      readout: signedPercent(generalNumberDY)) { _ in
                "아래 +, 위 − (지름 대비)"
            }
            DriveHairline()
            sliderRow("아이콘 지름", value: $generalDiameter, range: 50...140, step: 0.5,
                      readout: "\(oneDecimal(generalDiameter))pt") { _ in
                "주행 화면 속도계 옆 아이콘 크기"
            }
        }
    }

    private var sectionSliders: some View {
        DriveCard(spacing: 14) {
            sliderRow("테두리 두께", value: $sectionRingRatio, range: 0.03...0.30, step: 0.005,
                      readout: "\(oneDecimal(sectionRingRatio * 100))%") {
                "지름 100일 때 \(oneDecimal($0 * 100))pt"
            }
            DriveHairline()
            sliderRow("\"구간\" 글자 크기", value: $sectionLabelScale, range: 0.5...1.5, step: 0.01,
                      readout: "\(twoDecimals(sectionLabelScale))×") {
                "기본 크기의 \(Int(($0 * 100).rounded()))%"
            }
            DriveHairline()
            sliderRow("\"구간\" 세로 위치", value: $sectionLabelDY, range: -0.15...0.15, step: 0.002,
                      readout: signedPercent(sectionLabelDY)) { _ in
                "기준 −12%에 더해집니다 (아래 +, 위 −)"
            }
            DriveHairline()
            sliderRow("숫자 크기", value: $sectionNumberScale, range: 0.5...1.5, step: 0.01,
                      readout: "\(twoDecimals(sectionNumberScale))×") {
                "기본 크기의 \(Int(($0 * 100).rounded()))%"
            }
            DriveHairline()
            sliderRow("숫자 세로 위치", value: $sectionNumberDY, range: -0.15...0.15, step: 0.002,
                      readout: signedPercent(sectionNumberDY)) { _ in
                "기준 +17%에 더해집니다 (아래 +, 위 −)"
            }
            DriveHairline()
            sliderRow("아이콘 지름", value: $sectionDiameter, range: 50...140, step: 0.5,
                      readout: "\(oneDecimal(sectionDiameter))pt") { _ in
                "주행 화면 속도계 옆 아이콘 크기"
            }
        }
    }

    private func sliderRow(_ title: String, value: Binding<Double>,
                           range: ClosedRange<Double>, step: Double,
                           readout: String,
                           hint: (Double) -> String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DriveTheme.textPrimary)
                Spacer(minLength: 8)
                Text(readout)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(DriveTheme.blue)
                    .monospacedDigit()
            }
            Slider(value: value, in: range, step: step) {
                Text(title)
            } minimumValueLabel: {
                Text(numberLabel(range.lowerBound))
                    .font(.system(size: 9))
                    .foregroundStyle(DriveTheme.textTertiary)
            } maximumValueLabel: {
                Text(numberLabel(range.upperBound))
                    .font(.system(size: 9))
                    .foregroundStyle(DriveTheme.textTertiary)
            }
            .tint(DriveTheme.blue)
            Text(hint(value.wrappedValue))
                .font(.system(size: 11))
                .foregroundStyle(DriveTheme.textTertiary)
        }
    }

    // MARK: - 버튼

    private var actionButtons: some View {
        VStack(spacing: 10) {
            DrivePrimaryButton(title: copied ? "복사했어요" : "수치 복사",
                               tint: copied ? DriveTheme.green : DriveTheme.blue) {
                UIPasteboard.general.string = tuningSummary()
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
            }
            DriveTextButton(title: "기본값 초기화", tint: DriveTheme.textSecondary) {
                resetToDefaults()
            }
        }
    }

    /// 지금 조정된 값 전체를 텍스트로 만든다(클립보드 복사용).
    private func tuningSummary() -> String {
        var lines: [String] = []
        lines.append("드라이브로그 단속 아이콘 수치 (지름 대비 비율)")
        lines.append("[일반 단속]")
        lines.append("테두리 두께 \(threeDecimals(generalRingRatio))")
        lines.append("숫자 크기 배율 \(threeDecimals(generalNumberScale))")
        lines.append("숫자 가로 \(threeDecimals(generalNumberDX))")
        lines.append("숫자 세로 \(threeDecimals(generalNumberDY))")
        lines.append("아이콘 지름 \(oneDecimal(generalDiameter))")
        lines.append("[구간 단속]")
        lines.append("테두리 두께 \(threeDecimals(sectionRingRatio))")
        lines.append("\"구간\" 글자 크기 배율 \(threeDecimals(sectionLabelScale))")
        lines.append("\"구간\" 세로 \(threeDecimals(sectionLabelDY))")
        lines.append("숫자 크기 배율 \(threeDecimals(sectionNumberScale))")
        lines.append("숫자 세로 \(threeDecimals(sectionNumberDY))")
        lines.append("아이콘 지름 \(oneDecimal(sectionDiameter))")
        return lines.joined(separator: "\n")
    }

    private func resetToDefaults() {
        generalRingRatio = CameraIconTuning.generalRingRatio
        generalNumberScale = CameraIconTuning.generalNumberScale
        generalNumberDX = CameraIconTuning.generalNumberDX
        generalNumberDY = CameraIconTuning.generalNumberDY
        generalDiameter = CameraIconTuning.generalDiameter
        sectionRingRatio = CameraIconTuning.sectionRingRatio
        sectionLabelScale = CameraIconTuning.sectionLabelScale
        sectionLabelDY = CameraIconTuning.sectionLabelDY
        sectionNumberScale = CameraIconTuning.sectionNumberScale
        sectionNumberDY = CameraIconTuning.sectionNumberDY
        sectionDiameter = CameraIconTuning.sectionDiameter
    }

    // MARK: - 숫자 표기

    private func oneDecimal(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    private func twoDecimals(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    private func threeDecimals(_ value: Double) -> String {
        String(format: "%.3f", value)
    }

    private func signedPercent(_ value: Double) -> String {
        String(format: "%+.1f%%", value * 100)
    }

    /// 슬라이더 양 끝의 작은 숫자. 값이 작은 비율이면 %로 보여 준다.
    private func numberLabel(_ value: Double) -> String {
        abs(value) < 1 ? signedPercent(value) : oneDecimal(value)
    }
}
