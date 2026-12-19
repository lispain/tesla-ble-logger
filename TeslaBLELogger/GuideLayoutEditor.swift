import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 설정 화면: 선택한 정션뷰 비율의 위치·크기 조절 (0.7.113)

/// 정션뷰 비율 하나(가로형·세로형·정사각)에 저장된 위치 프리셋·오프셋·크기 배율을 편집한다.
/// 실제 주행 화면(`RouteGuideOverlayLayer`)과 배치 편집 화면이 같은 키를 공유한다.
struct JunctionAspectSettingsControls: View {
    let kind: JunctionAspectKind

    @AppStorage private var preset: String
    @AppStorage private var offsetX: Double
    @AppStorage private var offsetY: Double
    @AppStorage private var scale: Double

    init(kind: JunctionAspectKind) {
        self.kind = kind
        _preset = AppStorage(wrappedValue: "top", DriveSettingsKey.junctionGuidePresetKey(kind))
        _offsetX = AppStorage(wrappedValue: 0.0, DriveSettingsKey.junctionGuideOffsetXKey(kind))
        _offsetY = AppStorage(wrappedValue: 0.0, DriveSettingsKey.junctionGuideOffsetYKey(kind))
        _scale = AppStorage(wrappedValue: 1.0, DriveSettingsKey.junctionGuideScaleKey(kind))
    }

    private var presetOptions: [(value: String, label: String)] {
        RouteOverlayPreset.options.map { (value: $0, label: RouteOverlayPreset.label($0)) }
    }

    private var isDefault: Bool {
        preset == "top" && offsetX == 0 && offsetY == 0 && scale == 1.0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DriveSegmented(options: presetOptions, selection: $preset)
            GuideSliderRow(title: "\(kind.label) 좌우 위치",
                           range: RouteGuideMetrics.offsetXRange, step: 5, value: $offsetX)
            GuideSliderRow(title: "\(kind.label) 상하 위치",
                           range: RouteGuideMetrics.offsetYRange, step: 5, value: $offsetY)
            GuideSliderRow(title: "\(kind.label) 크기",
                           range: RouteGuideMetrics.scaleRange, step: 0.05, value: $scale, isScale: true)
            DriveTextButton(title: "\(kind.label) 기본값으로", enabled: !isDefault) {
                preset = "top"
                offsetX = 0
                offsetY = 0
                scale = 1.0
            }
        }
    }
}

// MARK: - 계기판을 보면서 직접 조절하는 배치 편집 화면

enum GuideLayoutElement: String {
    case junction, lane
    var label: String { self == .junction ? "정션뷰" : "차선" }
}

private enum GuideLayoutEditorSpace {
    static let name = "guideLayoutEditor"
}

private struct GuideDragBaseline {
    var preset: String
    var offsetX: Double
    var offsetY: Double
}

/// 설정 화면의 "계기판 보면서 직접 조절" 버튼으로 여는 전체 화면 편집기.
/// 실제 계기판 레이아웃(상단 상태·TBT 배너·원형 속도 게이지·배터리·구간 카드·하단 탭바)을
/// 배경으로 깔고, 그 위에 샘플 정션뷰와 샘플 4차선 안내를 실제 주행 화면과 같은 계산으로 띄운다.
/// 카드를 끌어서 옮기고, 두 손가락 핀치나 하단 슬라이더로 크기를 바꾼다. 변경은 즉시 저장된다.
struct GuideLayoutEditorView: View {
    @Environment(\.dismiss) private var dismiss

    @AppStorage(DriveSettingsKey.guideSampleAspect) private var aspectRaw = JunctionAspectKind.landscape.rawValue
    @AppStorage(DriveSettingsKey.junctionGuideEnabled) private var junctionEnabled = true
    @AppStorage(DriveSettingsKey.laneGuideEnabled) private var laneEnabled = true
    @AppStorage(DriveSettingsKey.laneGuidePreset) private var lanePreset = "bottom"
    @AppStorage(DriveSettingsKey.laneGuideOffsetX) private var laneOffsetX = 0.0
    @AppStorage(DriveSettingsKey.laneGuideOffsetY) private var laneOffsetY = 0.0
    @AppStorage(DriveSettingsKey.laneGuideScale) private var laneScale = 1.0

    // 선택된 정션뷰 비율의 값. 비율을 바꾸면 그 비율에 저장된 값을 다시 읽는다.
    @State private var junctionPreset = "top"
    @State private var junctionOffsetX = 0.0
    @State private var junctionOffsetY = 0.0
    @State private var junctionScale = 1.0

    @State private var selectedElement: GuideLayoutElement = .junction
    @State private var dragBaseline: GuideDragBaseline?
    @State private var pinchBaseline: Double?
    @State private var controlsCollapsed = false
    @State private var didLoadJunction = false

    private var aspectKind: JunctionAspectKind {
        JunctionAspectKind.normalized(aspectRaw)
    }

    private var aspectBinding: Binding<JunctionAspectKind> {
        Binding(get: { aspectKind }, set: { newKind in
            guard newKind != aspectKind else { return }
            aspectRaw = newKind.rawValue
            loadJunctionSettings(for: newKind)
        })
    }

    private var selectedScale: Double {
        selectedElement == .junction ? junctionScale : laneScale
    }

    private var selectedScaleBinding: Binding<Double> {
        switch selectedElement {
        case .junction:
            return Binding(get: { junctionScale },
                           set: { junctionScale = RouteGuideMetrics.clampScale($0); persistJunction() })
        case .lane:
            return Binding(get: { laneScale },
                           set: { laneScale = RouteGuideMetrics.clampScale($0) })
        }
    }

    var body: some View {
        GeometryReader { geo in
            let tabBarHeight: CGFloat = 49
            let previewSize = CGSize(width: geo.size.width,
                                     height: max(geo.size.height - tabBarHeight, 1))
            VStack(spacing: 0) {
                ZStack(alignment: .topLeading) {
                    GuideEditorDashboardBackdrop()
                        .frame(width: previewSize.width, height: previewSize.height)
                    overlayPreview(containerSize: previewSize)
                }
                .frame(width: previewSize.width, height: previewSize.height)
                .coordinateSpace(name: GuideLayoutEditorSpace.name)
                .clipped()
                GuideEditorTabBar()
                    .frame(height: tabBarHeight)
            }
            .overlay(alignment: .bottom) {
                controlBar
            }
        }
        .background(DriveTheme.background.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .onAppear {
            guard !didLoadJunction else { return }
            didLoadJunction = true
            // 0.7.112의 샘플 비율 값 "wide"도 새 값으로 정리한다.
            if aspectRaw != aspectKind.rawValue { aspectRaw = aspectKind.rawValue }
            loadJunctionSettings(for: aspectKind)
            if !junctionEnabled && laneEnabled { selectedElement = .lane }
        }
    }

    // MARK: 배경 위 샘플 오버레이

    @ViewBuilder
    private func overlayPreview(containerSize: CGSize) -> some View {
        ZStack {
            if junctionEnabled {
                junctionSample(containerSize: containerSize)
            }
            if laneEnabled {
                laneSample(containerSize: containerSize)
            }
        }
        .frame(width: containerSize.width, height: containerSize.height)
    }

    private func junctionSample(containerSize: CGSize) -> some View {
        let image = SampleGuideContent.junctionImage(aspect: aspectKind.rawValue)
        let width = RouteGuideMetrics.junctionWidth(containerSize: containerSize,
                                                    image: image,
                                                    scale: junctionScale)
        let isSelected = selectedElement == .junction
        return JunctionGuideCard(image: image, width: width, isSample: true)
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(DriveTheme.blue, style: StrokeStyle(lineWidth: 2.5, dash: [7, 5]))
                        .padding(-3)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .onTapGesture { selectedElement = .junction }
            .gesture(dragGesture(for: .junction, containerSize: containerSize))
            .simultaneousGesture(pinchGesture(for: .junction))
            .offset(x: RouteGuideMetrics.xOffset(junctionOffsetX),
                    y: RouteGuideMetrics.yOffset(containerSize: containerSize,
                                                 preset: junctionPreset,
                                                 offsetY: junctionOffsetY))
    }

    private func laneSample(containerSize: CGSize) -> some View {
        let isSelected = selectedElement == .lane
        return LaneGuideView(lanes: SampleGuideContent.sampleLaneInfos,
                             scale: CGFloat(RouteGuideMetrics.clampScale(laneScale)),
                             isSample: true)
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(DriveTheme.blue, style: StrokeStyle(lineWidth: 2.5, dash: [7, 5]))
                        .padding(-3)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .onTapGesture { selectedElement = .lane }
            .gesture(dragGesture(for: .lane, containerSize: containerSize))
            .simultaneousGesture(pinchGesture(for: .lane))
            .offset(x: RouteGuideMetrics.xOffset(laneOffsetX),
                    y: RouteGuideMetrics.yOffset(containerSize: containerSize,
                                                 preset: lanePreset,
                                                 offsetY: laneOffsetY))
    }

    // MARK: 손가락 드래그 · 핀치

    private func dragGesture(for element: GuideLayoutElement, containerSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named(GuideLayoutEditorSpace.name))
            .onChanged { value in
                if selectedElement != element { selectedElement = element }
                // 핀치 중에는 끌기 변화를 무시한다.
                guard pinchBaseline == nil else { return }
                if dragBaseline == nil {
                    dragBaseline = GuideDragBaseline(preset: currentPreset(element),
                                                     offsetX: currentOffsetX(element),
                                                     offsetY: currentOffsetY(element))
                }
                guard let base = dragBaseline else { return }
                let newOffsetX = Double(RouteGuideMetrics.xOffset(base.offsetX + Double(value.translation.width)))
                let baseY = containerSize.height * (RouteOverlayPreset.fraction(base.preset) - 0.5)
                    + CGFloat(base.offsetY)
                let targetY = baseY + value.translation.height
                let descriptor = RouteGuideMetrics.descriptor(forCenterYOffset: targetY,
                                                              containerHeight: containerSize.height)
                applyPosition(element,
                              preset: descriptor.preset,
                              offsetX: newOffsetX,
                              offsetY: descriptor.offsetY)
            }
            .onEnded { _ in
                dragBaseline = nil
            }
    }

    private func pinchGesture(for element: GuideLayoutElement) -> some Gesture {
        MagnificationGesture()
            .onChanged { value in
                if selectedElement != element { selectedElement = element }
                if pinchBaseline == nil {
                    pinchBaseline = currentScale(element)
                    dragBaseline = nil
                }
                guard let base = pinchBaseline else { return }
                applyScale(element, value: base * Double(value))
            }
            .onEnded { _ in
                pinchBaseline = nil
            }
    }

    private func currentPreset(_ element: GuideLayoutElement) -> String {
        element == .junction ? junctionPreset : lanePreset
    }

    private func currentOffsetX(_ element: GuideLayoutElement) -> Double {
        element == .junction ? junctionOffsetX : laneOffsetX
    }

    private func currentOffsetY(_ element: GuideLayoutElement) -> Double {
        element == .junction ? junctionOffsetY : laneOffsetY
    }

    private func currentScale(_ element: GuideLayoutElement) -> Double {
        RouteGuideMetrics.clampScale(element == .junction ? junctionScale : laneScale)
    }

    /// 드래그 결과를 저장한다. 세로 위치는 가장 가까운 프리셋(상단/중단/하단)과
    /// 남은 오프셋으로 나눠 저장해, 어느 프리셋에서 출발해도 화면 끝까지 옮길 수 있다.
    private func applyPosition(_ element: GuideLayoutElement, preset: String,
                               offsetX: Double, offsetY: Double) {
        switch element {
        case .junction:
            junctionPreset = preset
            junctionOffsetX = offsetX
            junctionOffsetY = offsetY
            persistJunction()
        case .lane:
            lanePreset = preset
            laneOffsetX = offsetX
            laneOffsetY = offsetY
        }
    }

    private func applyScale(_ element: GuideLayoutElement, value: Double) {
        let clamped = RouteGuideMetrics.clampScale(value)
        switch element {
        case .junction:
            junctionScale = clamped
            persistJunction()
        case .lane:
            laneScale = clamped
        }
    }

    // MARK: 저장 (선택된 정션뷰 비율의 키에 바로 반영)

    private func loadJunctionSettings(for kind: JunctionAspectKind) {
        let defaults = UserDefaults.standard
        junctionPreset = defaults.string(forKey: DriveSettingsKey.junctionGuidePresetKey(kind)) ?? "top"
        junctionOffsetX = (defaults.object(forKey: DriveSettingsKey.junctionGuideOffsetXKey(kind)) as? NSNumber)?.doubleValue ?? 0
        junctionOffsetY = (defaults.object(forKey: DriveSettingsKey.junctionGuideOffsetYKey(kind)) as? NSNumber)?.doubleValue ?? 0
        junctionScale = (defaults.object(forKey: DriveSettingsKey.junctionGuideScaleKey(kind)) as? NSNumber)?.doubleValue ?? 1.0
    }

    private func persistJunction() {
        let defaults = UserDefaults.standard
        let kind = aspectKind
        defaults.set(junctionPreset, forKey: DriveSettingsKey.junctionGuidePresetKey(kind))
        defaults.set(junctionOffsetX, forKey: DriveSettingsKey.junctionGuideOffsetXKey(kind))
        defaults.set(junctionOffsetY, forKey: DriveSettingsKey.junctionGuideOffsetYKey(kind))
        defaults.set(junctionScale, forKey: DriveSettingsKey.junctionGuideScaleKey(kind))
    }

    private func resetSelectedElement() {
        switch selectedElement {
        case .junction:
            junctionPreset = "top"
            junctionOffsetX = 0
            junctionOffsetY = 0
            junctionScale = 1.0
            persistJunction()
        case .lane:
            lanePreset = "bottom"
            laneOffsetX = 0
            laneOffsetY = 0
            laneScale = 1.0
        }
    }

    // MARK: 하단 컨트롤 바

    private var elementBinding: Binding<String> {
        Binding(get: { selectedElement.rawValue },
                set: { selectedElement = GuideLayoutElement(rawValue: $0) ?? .junction })
    }

    private var aspectValueBinding: Binding<String> {
        Binding(get: { aspectKind.rawValue },
                set: { raw in aspectBinding.wrappedValue = JunctionAspectKind.normalized(raw) })
    }

    @ViewBuilder
    private var controlBar: some View {
        if controlsCollapsed {
            HStack(spacing: 10) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { controlsCollapsed = false }
                } label: {
                    Label("조절 막대 펼치기", systemImage: "chevron.up")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(DriveTheme.blue)
                }
                .buttonStyle(.plain)
                Spacer(minLength: 8)
                Button("기본값") { resetSelectedElement() }
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(DriveTheme.textSecondary)
                    .buttonStyle(.plain)
                Button("완료") { dismiss() }
                    .font(.system(size: 14, weight: .heavy))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(DriveTheme.blue)
                    .clipShape(Capsule())
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(DriveTheme.card.opacity(0.96))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color.white.opacity(0.10), lineWidth: 1)
            )
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        } else {
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    GuideEditorSegmented(options: [(value: "junction", label: "정션뷰"), (value: "lane", label: "차선")],
                                         selection: elementBinding)
                    if selectedElement == .junction {
                        GuideEditorSegmented(options: JunctionAspectKind.options,
                                             selection: aspectValueBinding)
                    } else {
                        Text("차선 안내는 비율 공통")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(DriveTheme.textTertiary)
                            .frame(maxWidth: .infinity)
                    }
                }
                VStack(spacing: 4) {
                    HStack(spacing: 8) {
                        Text(selectedElement == .junction
                             ? "정션뷰 크기 · \(aspectKind.label)"
                             : "차선 안내 크기")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(DriveTheme.textPrimary)
                        Spacer(minLength: 8)
                        Text(String(format: "%.2fx", selectedScale))
                            .font(.system(size: 13, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(DriveTheme.blue)
                    }
                    Slider(value: selectedScaleBinding,
                           in: RouteGuideMetrics.scaleRange, step: 0.05)
                        .tint(DriveTheme.blue)
                }
                HStack(spacing: 12) {
                    Button("기본값") { resetSelectedElement() }
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(DriveTheme.textSecondary)
                        .buttonStyle(.plain)
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { controlsCollapsed = true }
                    } label: {
                        Label("막대 접기", systemImage: "chevron.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(DriveTheme.textTertiary)
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 8)
                    Button("완료") { dismiss() }
                        .font(.system(size: 14, weight: .heavy))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(DriveTheme.blue)
                        .clipShape(Capsule())
                        .buttonStyle(.plain)
                }
                Text("카드를 끌어서 옮기고, 두 손가락으로 집어 크기를 조절해요. 탭하면 크기 조절 대상이 돼요.")
                    .font(.system(size: 11))
                    .foregroundStyle(DriveTheme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .background(DriveTheme.card.opacity(0.97))
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(Color.white.opacity(0.10), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.4), radius: 12, x: 0, y: 4)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }
}

/// 편집기 하단 컨트롤 바의 작은 세그먼트.
private struct GuideEditorSegmented: View {
    let options: [(value: String, label: String)]
    @Binding var selection: String

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { selection = option.value }
                } label: {
                    Text(option.label)
                        .font(.system(size: 13, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .foregroundStyle(selection == option.value ? Color.white : DriveTheme.textSecondary)
                        .background(selection == option.value ? DriveTheme.blue : DriveTheme.cardRaised)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - 배경: 실제 계기판과 같은 레이아웃의 정적 목업

/// DashboardView의 계기판 구성(상단 상태·TBT 배너·원형 속도 게이지·배터리·구간 카드)을
/// 샘플 값으로 그대로 재현한 배경. 터치는 받지 않는다.
private struct GuideEditorDashboardBackdrop: View {
    var body: some View {
        VStack(spacing: 10) {
            statusLine
            destinationCard
            VStack(spacing: 10) {
                gauge
                batteryRow
                tripSummaryCard
                footer
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 4)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(DriveTheme.background)
        .allowsHitTesting(false)
    }

    private var statusLine: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(DriveTheme.green)
                .frame(width: 6, height: 6)
            Text("연결됨 · 기록 중")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DriveTheme.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Spacer(minLength: 8)
            Text("내비 모드")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(DriveTheme.blue)
                .clipShape(Capsule())
            Text("기록 중지")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(DriveTheme.red)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(DriveTheme.cardRaised)
                .clipShape(Capsule())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var destinationCard: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color.white.opacity(0.18))
                    TurnIcon(symbol: "arrow.turn.up.left", size: 38, weight: .bold)
                        .foregroundStyle(Color.white)
                }
                .frame(width: 72, height: 72)

                VStack(alignment: .leading, spacing: 2) {
                    Text("120m")
                        .font(.system(size: 47, weight: .heavy))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.55)
                    Text("좌회전")
                        .font(.system(size: 27, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.85))
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 8) {
                    TurnIcon(symbol: "arrow.up", size: 22, weight: .bold)
                        .foregroundStyle(Color.white)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("350m")
                            .font(.system(size: 24, weight: .heavy))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        Text("직진")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.8))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 9)
                .frame(maxWidth: 126, alignment: .leading)
                .background(Color.white.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(DriveTheme.blue)

            HStack(spacing: 8) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.65))
                Text("강남역")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text("상세")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.55))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("14:32 도착 · 8.4 km")
                    .font(.system(size: 20, weight: .heavy))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .layoutPriority(1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity)
            .background(DriveTheme.card)
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var gauge: some View {
        let driveFraction: Double = 0.42
        return ZStack {
            Circle()
                .stroke(Color.white.opacity(0.10), style: StrokeStyle(lineWidth: 13, lineCap: .round))
            Capsule()
                .fill(Color.white.opacity(0.30))
                .frame(width: 2, height: 9)
                .frame(maxHeight: .infinity, alignment: .top)
            Circle()
                .trim(from: 0, to: driveFraction * 0.46)
                .stroke(DriveTheme.blue, style: StrokeStyle(lineWidth: 13, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: 2) {
                HStack(spacing: 20) {
                    ForEach(["P", "R", "N", "D"], id: \.self) { gear in
                        Text(gear)
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(gear == "D" ? DriveTheme.green : Color.white.opacity(0.28))
                    }
                }
                Text("52")
                    .font(.system(size: 101, weight: .heavy))
                    .foregroundStyle(Color.white)
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                Text("km/h")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DriveTheme.textSecondary)
            }
            .padding(.horizontal, 24)

            CameraAlertIcon(limitKmh: 50, diameter: 100)
                .padding(.trailing, 2)
                .padding(.bottom, 2)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        }
        .aspectRatio(1, contentMode: .fit)
        .padding(.horizontal, 38)
    }

    private var batteryRow: some View {
        let percent = 78
        let barColor = DriveTheme.green
        return HStack(spacing: 0) {
            VStack(spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    Text("\(percent)%")
                        .font(.system(size: 38, weight: .heavy))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    HStack(spacing: 3) {
                        ForEach(0..<5, id: \.self) { index in
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(index < Int(ceil(Double(percent) / 20))
                                      ? barColor : Color.white.opacity(0.14))
                                .frame(width: 7, height: 26)
                        }
                    }
                }
                Text("배터리")
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textSecondary)
            }
            .frame(maxWidth: .infinity)

            Rectangle()
                .fill(DriveTheme.stroke)
                .frame(width: 1, height: 58)

            VStack(spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text("312")
                        .font(.system(size: 38, weight: .heavy))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text("km")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(DriveTheme.textSecondary)
                }
                Text("주행가능")
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textSecondary)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.vertical, 6)
    }

    private var tripSummaryCard: some View {
        HStack(spacing: 0) {
            summaryItem(value: "12.4 km", label: "이번 구간")
            Rectangle().fill(DriveTheme.stroke).frame(width: 1, height: 34)
            summaryItem(value: "00:18", label: "주행 시간")
            Rectangle().fill(DriveTheme.stroke).frame(width: 1, height: 34)
            summaryItem(value: "12,345 km", label: "누적거리")
        }
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .background(DriveTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func summaryItem(value: String, label: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.system(size: 15, weight: .heavy))
                .foregroundStyle(DriveTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(DriveTheme.textSecondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var footer: some View {
        Text("배치 편집 화면이에요. 아래 막대를 접으면 화면 맨 아래까지 옮길 수 있어요.")
            .font(.system(size: 12))
            .foregroundStyle(DriveTheme.textTertiary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
    }
}

/// 하단 탭바 영역 목업(주행·목적지·주행기록·설정).
private struct GuideEditorTabBar: View {
    var body: some View {
        HStack(spacing: 0) {
            tabItem("주행", icon: "car.fill", selected: true)
            tabItem("목적지", icon: "location.north.fill", selected: false)
            tabItem("주행기록", icon: "list.bullet", selected: false)
            tabItem("설정", icon: "key.fill", selected: false)
        }
        .padding(.top, 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.55))
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
        }
        .allowsHitTesting(false)
    }

    private func tabItem(_ title: String, icon: String, selected: Bool) -> some View {
        VStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
            Text(title)
                .font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(selected ? DriveTheme.blue : DriveTheme.textTertiary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
