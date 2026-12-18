import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        TabView {
            NavigationStack { DashboardView() }
                .tabItem { Label("주행", systemImage: "car.fill") }
            DestinationView()
                .tabItem { Label("목적지", systemImage: "location.north.fill") }
            LogbookView()
                .tabItem { Label("주행기록", systemImage: "list.bullet") }
            SettingsView()
                .tabItem { Label("설정", systemImage: "key.fill") }
        }
        .tint(DriveTheme.blue)
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - 설정 탭 (시안: 설정 상단·하단)
//
// 연결 상태와 안내 방식을 한 화면에서 정한다.
// - 구간 자동 기록 = 실제 기록 시작/중지와 연결
// - 과속 단속 경고 · 음성 안내 멘트 · 과속 경고 기준 = 저장되는 설정으로,
//   주행 화면/단속 안내가 이 값을 읽는다. 기본값은 기존 동작과 같다.
//   (단속 경고음은 과속 단속 경고에 통합: 켜져 있으면 빨간 경고·앱 경고음이 함께 동작)
// - 플로팅 팝업은 PiP(다른 앱 위 속도·단속 아이콘)를 쓴다.

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @AppStorage(DriveSettingsKey.cameraAlerts) private var cameraAlerts = true
    @AppStorage(DriveSettingsKey.voiceGuide) private var voiceGuide = true
    @AppStorage(DriveSettingsKey.voiceCamera) private var voiceCamera = true
    @AppStorage(DriveSettingsKey.voiceOverSpeed) private var voiceOverSpeed = true
    @AppStorage(DriveSettingsKey.voiceSchoolZone) private var voiceSchoolZone = true
    @AppStorage(DriveSettingsKey.voiceBusLane) private var voiceBusLane = true
    @AppStorage(DriveSettingsKey.voiceTurn) private var voiceTurn = true
    @AppStorage(DriveSettingsKey.voiceRoute) private var voiceRoute = true
    @AppStorage(DriveSettingsKey.voiceFacility) private var voiceFacility = false
    @AppStorage(DriveSettingsKey.overSpeedPercent) private var overSpeedPercent = 10
    @AppStorage(DriveSettingsKey.highwayCameraAlertDistance)
    private var highwayCameraAlertDistance = CameraAlertDistance.highwayDefault
    @AppStorage(DriveSettingsKey.localCameraAlertDistance)
    private var localCameraAlertDistance = CameraAlertDistance.localDefault
    @AppStorage(DriveSettingsKey.googleDriveAutoBackup) private var googleDriveAutoBackup = true
    @AppStorage(DriveSettingsKey.dataGoKrKey) private var dataGoKrKey = ""
    @AppStorage(DriveSettingsKey.autoConnectOnLaunch) private var autoConnectOnLaunch = true
    /// 주행 화면 스타일(원형 게이지 ↔ 미니멀).
    @AppStorage(DriveSettingsKey.driveUIStyle) private var driveUIStyleRaw = DriveUIStyle.classic.rawValue
    @ObservedObject private var pip = PiPManager.shared

    @State private var logFile: IdentifiableURL?
    @State private var showPairing = false
    @State private var showApiKeys = false
    @State private var showVoiceGuideItems = false
    @State private var showPipHelp = false
    @State private var showPlaces = false

    private let overSpeedChoices = [0, 5, 10, 15, 20]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    DriveScreenHeader(title: "설정", subtitle: "연결과 안내 방식을 정해요")
                    vehicleSection
                    driveStyleSection
                    apiKeySection
                    navigationSection
                    floatingSection
                    logbookSection
                    appSection
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(DriveTheme.background.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .sheet(item: $logFile) { file in ShareSheet(items: [file.url]) }
        }
        .environment(\.colorScheme, .dark)
    }

    // MARK: 차량 연결

    private var vehicleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DriveSectionTitle(text: "차량 연결")
            DriveCard(spacing: 14) {
                DriveInfoRow(title: "블루투스 (\(model.vehicleName))",
                             subtitle: model.vin.isEmpty ? "VIN을 넣고 키를 등록하세요" : "키 등록 완료 · 자동 연결") {
                    Text(bluetoothState.text)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(bluetoothState.color)
                }
                DriveHairline()
                DriveToggleRow(title: "구간 자동 기록",
                               subtitle: "기어 D/R에서 시작, P에서 저장",
                               isOn: bindingForLogging)
                DriveHairline()
                DriveToggleRow(title: "앱 열면 자동 연결",
                               subtitle: "VIN이 등록돼 있으면 앱을 열 때 기록을 시작해요 (중지 버튼을 누른 직후엔 쉬어요)",
                               isOn: $autoConnectOnLaunch)
                if autoConnectOnLaunch {
                    Text("앱을 열거나 포그라운드로 올라오면 VIN으로 알아서 연결해요.")
                        .font(.system(size: 12))
                        .foregroundStyle(DriveTheme.textTertiary)
                }
                Text("단축어 앱의 'URL 열기'에 drivelog://start를 넣으면 이 설정과 상관없이 앱을 열면서 바로 기록을 시작해요.")
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textTertiary)
                DriveHairline()
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showPairing.toggle() }
                } label: {
                    DriveDisclosureRow(title: "차량 등록 · 페어링",
                                       subtitle: "VIN, 차량 이름, 키 등록",
                                       isExpanded: showPairing)
                }
                .buttonStyle(.plain)
                if showPairing {
                    pairingFields
                }
            }
        }
    }

    private var pairingFields: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("VIN (17자리)", text: $model.vin)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .driveField()
            TextField("차량 이름 (CSV용)", text: $model.vehicleName)
                .autocorrectionDisabled()
                .driveField()
            TextField("배터리 용량 kWh (선택, 에너지 계산용)", text: $model.batteryCapacityText)
                .keyboardType(.decimalPad)
                .driveField()
            Toggle("소유자 권한으로 등록", isOn: $model.pairAsOwner)
                .tint(DriveTheme.green)
                .font(.system(size: 14))
                .foregroundStyle(DriveTheme.textSecondary)
            DrivePrimaryButton(title: "차량에 키 등록 요청",
                               tint: DriveTheme.blue,
                               enabled: !model.vin.isEmpty) {
                model.requestPairing()
            }
            Text("1. 차량 근처에서 위 버튼을 누르세요.\n2. 차량 화면에 키 추가 안내가 뜨면 카드키를 센터콘솔에 대고 승인하세요.\n3. 승인 후 설정에서 구간 자동 기록을 켜면 기록이 시작됩니다.")
                .font(.system(size: 12))
                .foregroundStyle(DriveTheme.textSecondary)
            Text(model.statusText)
                .font(.system(size: 12))
                .foregroundStyle(DriveTheme.textTertiary)
            Button(role: .destructive) {
                model.resetKey()
            } label: {
                Text("저장된 키 삭제")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(DriveTheme.red)
            }
            .buttonStyle(.plain)
            Text("키를 지우면 차량 설정에서도 이 키를 삭제해야 합니다.")
                .font(.system(size: 12))
                .foregroundStyle(DriveTheme.textTertiary)
        }
        .padding(.top, 4)
    }

    // MARK: 주행 화면 스타일 (원형 게이지 ↔ 미니멀 UI)

    private var driveStyleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DriveSectionTitle(text: "주행 화면 스타일")
            DriveCard(spacing: 12) {
                DriveSegmented(
                    options: [
                        (value: DriveUIStyle.classic.rawValue, label: DriveUIStyle.classic.label),
                        (value: DriveUIStyle.minimal.rawValue, label: DriveUIStyle.minimal.label)
                    ],
                    selection: $driveUIStyleRaw)
                HStack(spacing: 10) {
                    ForEach(DriveUIStyle.allCases, id: \.self) { style in
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) { driveUIStyleRaw = style.rawValue }
                        } label: {
                            VStack(spacing: 6) {
                                stylePreview(style)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 118)
                                    .background(DriveTheme.background)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .stroke(driveUIStyleRaw == style.rawValue ? DriveTheme.blue : DriveTheme.stroke,
                                                    lineWidth: driveUIStyleRaw == style.rawValue ? 2 : 1)
                                    )
                                Text(style.label)
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(driveUIStyleRaw == style.rawValue ? DriveTheme.blue : DriveTheme.textSecondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                Text(driveUIStyleRaw == DriveUIStyle.minimal.rawValue
                     ? "미니멀 UI: 가운데 속도 · 가로 파워/회생 바 · TPMS·온도·누적거리 · 이번 구간·주행 시간·평균 전비"
                     : "원형 게이지: 원형 속도계(파워·회생 호) · 배터리·주행가능 · 이번 구간·주행 시간·누적거리")
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textTertiary)
            }
        }
    }

    /// 주행 화면 스타일 선택 카드에 붙는 작은 미리보기 목업.
    /// 원형 게이지(파워·회생 호 + 우하단 제한속도 표지판) vs 미니멀(가운데 속도 + 가로 바 + 3칸 카드).
    @ViewBuilder
    private func stylePreview(_ style: DriveUIStyle) -> some View {
        switch style {
        case .classic:
            VStack(spacing: 6) {
                ZStack {
                    Circle()
                        .stroke(Color.white.opacity(0.12), lineWidth: 5)
                    Circle()
                        .trim(from: 0, to: 0.20)
                        .stroke(DriveTheme.blue, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Circle()
                        .trim(from: 0, to: 0.09)
                        .stroke(DriveTheme.green, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .scaleEffect(x: -1, y: 1)
                    VStack(spacing: 0) {
                        Text("68")
                            .font(.system(size: 25, weight: .heavy))
                            .foregroundStyle(Color.white)
                            .monospacedDigit()
                        Text("km/h")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(DriveTheme.textSecondary)
                    }
                }
                .frame(width: 70, height: 70)
                .overlay(alignment: .bottomTrailing) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(DriveTheme.red.opacity(0.88))
                        .frame(width: 20, height: 9)
                        .overlay(
                            Text("60")
                                .font(.system(size: 6, weight: .heavy))
                                .foregroundStyle(Color.white)
                        )
                        .padding(.trailing, 1)
                        .padding(.bottom, 2)
                }
                HStack(spacing: 4) {
                    previewTile()
                    previewTile()
                }
                .padding(.horizontal, 8)
            }
        case .minimal:
            VStack(spacing: 5) {
                HStack(spacing: 0) {
                    Text("P  R  N  D")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(DriveTheme.green)
                    Spacer(minLength: 4)
                    Text("78% · 312 km")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                Text("68")
                    .font(.system(size: 29, weight: .heavy))
                    .foregroundStyle(Color.white)
                    .monospacedDigit()
                    .frame(maxWidth: .infinity)
                GeometryReader { geo in
                    let w = geo.size.width
                    ZStack {
                        Capsule()
                            .fill(Color.white.opacity(0.14))
                            .frame(width: w, height: 3)
                        HStack(spacing: 0) {
                            Spacer(minLength: 0)
                            Capsule()
                                .fill(DriveTheme.green)
                                .frame(width: w * 0.12, height: 4)
                            Rectangle()
                                .fill(Color.white)
                                .frame(width: 1.5, height: 8)
                            Capsule()
                                .fill(DriveTheme.blue)
                                .frame(width: w * 0.22, height: 4)
                            Spacer(minLength: 0)
                        }
                    }
                    .frame(width: w, height: geo.size.height)
                }
                .frame(height: 9)
                HStack(spacing: 4) {
                    previewTile(text: "38 38\n38 38")
                    previewTile(text: "12° 21°")
                    previewTile(text: "167k")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    /// 스타일 미리보기 안의 작은 다크 카드 타일.
    private func previewTile(text: String? = nil) -> some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(DriveTheme.card)
            .frame(maxWidth: .infinity)
            .frame(height: text == nil ? 14 : 22)
            .overlay(
                Group {
                    if let text {
                        Text(text)
                            .font(.system(size: 6, weight: .semibold))
                            .foregroundStyle(DriveTheme.textSecondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .minimumScaleFactor(0.6)
                    } else {
                        Capsule()
                            .fill(Color.white.opacity(0.22))
                            .frame(width: 22, height: 3)
                    }
                }
            )
    }

    // MARK: API · 외부 키 설정

    /// 카카오 REST·네이티브 앱 키와 공공데이터포털 인증키를 한 카드에 모아 평소에는 접어 둔다.
    /// 접힌 줄의 부제에 연동 상태를 요약해 두고, 펼치면 상태 배지와 입력칸을 보여 준다.
    private var apiKeySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DriveSectionTitle(text: "API · 외부 키 설정")
            DriveCard(spacing: 14) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showApiKeys.toggle() }
                } label: {
                    DriveDisclosureRow(title: "API · 외부 키 설정",
                                       subtitle: "카카오 \(kakaoState.text) · 공공데이터포털 \(dataGoKrState.text)",
                                       isExpanded: showApiKeys)
                }
                .buttonStyle(.plain)
                if showApiKeys {
                    DriveInfoRow(title: "카카오내비 연동",
                                 subtitle: model.kakaoNativeKey.isEmpty
                                    ? "네이티브 앱 키를 넣으면 경로·단속 안내가 켜져요"
                                    : "네이티브 앱 키 입력됨 · 경로/단속 수신") {
                        Text(kakaoState.text)
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(kakaoState.color)
                    }
                    SecureField("Kakao REST API 키", text: $model.kakaoKey)
                        .autocorrectionDisabled()
                        .driveField()
                    Text("목적지 검색·경로 안내에 쓰는 키예요. 키는 이 폰에만 저장됩니다.")
                        .font(.system(size: 12))
                        .foregroundStyle(DriveTheme.textSecondary)
                    SecureField("카카오 네이티브 앱 키 (단속 안내용)", text: $model.kakaoNativeKey)
                        .autocorrectionDisabled()
                        .driveField()
                    Text("카카오디벨로퍼스 같은 앱의 네이티브 앱 키를 넣고, iOS 번들 ID에 com.lispain.teslablelogger를 등록해야 단속카메라·구간단속 안내가 켜져요.")
                        .font(.system(size: 12))
                        .foregroundStyle(DriveTheme.textSecondary)
                    DriveHairline()
                    DriveInfoRow(title: "공공데이터포털 인증키",
                                 subtitle: dataGoKrKey.trimmingCharacters(in: .whitespaces).isEmpty
                                    ? "키를 넣으면 휴게소별 NACS·DC콤보 사용 가능 기수를 보여줘요"
                                    : "등록됨 · 고속도로 휴게소 충전기 조회") {
                        Text(dataGoKrState.text)
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(dataGoKrState.color)
                    }
                    SecureField("공공데이터포털 인증키 (data.go.kr)", text: $dataGoKrKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .driveField()
                    Text("한국환경공단_전기자동차 충전소 정보(data.go.kr 15076352) 활용 신청 뒤 받은 인증키를 넣으세요. 인코딩·디코딩 키 모두 쓸 수 있고, 키는 이 폰에만 저장됩니다.")
                        .font(.system(size: 12))
                        .foregroundStyle(DriveTheme.textSecondary)
                }
            }
        }
    }

    // MARK: 네비 · 단속 안내

    private var navigationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DriveSectionTitle(text: "네비 · 단속 안내")
            DriveCard(spacing: 14) {
                // 과속 단속 경고 마스터 스위치. 단속 시 화면 빨간 경고와 앱 자체 경고음도 함께 제어한다.
                DriveToggleRow(title: "과속 단속 경고",
                               subtitle: "고속도로 \(CameraAlertDistance.label(highwayCameraAlertDistance)) · 국도·시내 \(CameraAlertDistance.label(localCameraAlertDistance)) 전부터 안내",
                               isOn: $cameraAlerts)
                if cameraAlerts {
                    Text("단속 시 화면 빨간 경고와 앱 자체 경고음이 함께 동작해요.")
                        .font(.system(size: 12))
                        .foregroundStyle(DriveTheme.textTertiary)
                }
                DriveHairline()
                cameraDistanceRow(title: "고속도로 단속 안내 거리",
                                  subtitle: "제한속도 90km/h 이상 · 고속도로·자동차전용도로",
                                  choices: CameraAlertDistance.highwayChoices,
                                  selection: $highwayCameraAlertDistance)
                DriveHairline()
                cameraDistanceRow(title: "국도·시내 단속 안내 거리",
                                  subtitle: "일반도로 · 시내 구간",
                                  choices: CameraAlertDistance.localChoices,
                                  selection: $localCameraAlertDistance)
                DriveHairline()
                DriveToggleRow(title: "음성 안내 멘트",
                               subtitle: voiceGuide
                                ? "항목별로 켜고 끌 수 있어요"
                                : "꺼져 있으면 카카오 음성 안내를 모두 재생하지 않아요",
                               isOn: $voiceGuide)
                if voiceGuide {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { showVoiceGuideItems.toggle() }
                    } label: {
                        DriveDisclosureRow(title: showVoiceGuideItems ? "상세 항목 접기" : "상세 항목 보기",
                                           subtitle: "단속 카메라 · 과속 경고 · 어린이보호구역 등 7개 항목",
                                           isExpanded: showVoiceGuideItems)
                    }
                    .buttonStyle(.plain)
                    if showVoiceGuideItems {
                        voiceGuideItems
                    }
                }
                DriveHairline()
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("과속 경고 기준")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(DriveTheme.textPrimary)
                        Text("제한속도 대비 초과 비율")
                            .font(.system(size: 12))
                            .foregroundStyle(DriveTheme.textSecondary)
                    }
                    Spacer(minLength: 8)
                    Menu {
                        ForEach(overSpeedChoices, id: \.self) { value in
                            Button("+\(value)%") { overSpeedPercent = value }
                        }
                    } label: {
                        Text("+\(overSpeedPercent)%")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(DriveTheme.blue)
                    }
                }
            }
        }
    }

    /// 단속 안내 거리 선택 줄. 고속도로(800·1,000·1,200·1,500m) / 국도·시내(400·600·800·1,000m).
    private func cameraDistanceRow(title: String, subtitle: String, choices: [Int],
                                   selection: Binding<Int>) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(DriveTheme.textPrimary)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textSecondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            Menu {
                ForEach(choices, id: \.self) { value in
                    Button {
                        selection.wrappedValue = value
                    } label: {
                        if selection.wrappedValue == value {
                            Label(CameraAlertDistance.label(value), systemImage: "checkmark")
                        } else {
                            Text(CameraAlertDistance.label(value))
                        }
                    }
                }
            } label: {
                Text(CameraAlertDistance.label(selection.wrappedValue))
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(DriveTheme.blue)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 카카오내비처럼 음성 안내를 항목별로 켜고 끈다. 마스터(음성 안내 멘트)가 켜져 있고
    /// '상세 항목 보기'를 펼쳤을 때만 보인다. 높이제한·중량제한 같은 시설·주의 안내는
    /// 기본이 꺼짐이라 주행 중에 뜨지 않는다.
    private var voiceGuideItems: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("안내 항목")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(DriveTheme.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
            voiceItemToggle("단속 카메라", "과속·신호·구간·후면 단속 안내", $voiceCamera)
            voiceItemToggle("과속 경고", "제한속도 초과 경고음·멘트", $voiceOverSpeed)
            voiceItemToggle("어린이보호구역", "어린이보호구역 진입 안내", $voiceSchoolZone)
            voiceItemToggle("버스전용차로", "버스전용차로 안내", $voiceBusLane)
            voiceItemToggle("방향 안내", "교차로·방향 전환 안내(가까울 때만)", $voiceTurn)
            voiceItemToggle("경로 안내", "경로 이탈·경로 변경 안내", $voiceRoute)
            voiceItemToggle("기타 주의 안내", "높이·중량제한·터널·휴게소 등", $voiceFacility)
        }
        .padding(.leading, 4)
    }

    /// 항목별 토글 한 줄. 마스터 스위치 아래에 붙는 작은 줄이라 글자를 조금 줄인다.
    private func voiceItemToggle(_ title: String, _ subtitle: String,
                                 _ isOn: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(DriveTheme.textPrimary)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(DriveTheme.textTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .tint(DriveTheme.green)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 플로팅 팝업

    private var floatingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DriveSectionTitle(text: "플로팅 팝업")
            DriveCard(spacing: 10) {
                DriveToggleRow(title: "다른 앱 위에 PiP 표시", isOn: pipBinding)
                Text("상태: \(pip.statusText)")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(DriveTheme.textPrimary)
                Button("지금 표시해 보기") {
                    pip.showNow()
                }
                .font(.system(size: 15, weight: .bold))
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showPipHelp.toggle() }
                } label: {
                    DriveDisclosureRow(title: showPipHelp ? "설명 접기" : "설명 보기",
                                       isExpanded: showPipHelp)
                }
                .buttonStyle(.plain)
                if showPipHelp {
                    Text("켜 둔 상태에서 주행 중(D·R) 홈·다른 앱으로 나가면 자동으로 떠요. P단으로 주차하거나 기록을 멈추면 자동으로 내려가요. '지금 표시해 보기'는 주차 중에도 테스트할 수 있어요. 재생 중인 음악은 줄지 않고 그대로 나와요. PiP 창의 X로 닫을 수 있고, 앱을 강제 종료하면 사라져요. 안 뜨면 아이폰 설정 > 일반 > 화면 속 화면에서 자동 시작이 켜져 있는지 확인해 주세요.")
                        .font(.system(size: 12))
                        .foregroundStyle(DriveTheme.textTertiary)
                }
            }
        }
    }

    private var pipBinding: Binding<Bool> {
        Binding(
            get: { pip.isEnabled },
            set: { pip.setEnabled($0) }
        )
    }

    // MARK: 주소 · 백업

    private var logbookSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DriveSectionTitle(text: "주소 · 백업")
            DriveCard(spacing: 14) {
                DriveInfoRow(title: "집 / 회사 주소",
                             subtitle: "차계부 거래처 칸 제외 · 주행기록 자동 매칭") {
                    Text(placesReady ? "저장됨" : "설정 필요")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(placesReady ? DriveTheme.textPrimary : DriveTheme.orange)
                }
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showPlaces.toggle() }
                } label: {
                    DriveDisclosureRow(title: "주소 설정",
                                       subtitle: "주소만 넣으면 좌표를 찾아 채워요",
                                       isExpanded: showPlaces)
                }
                .buttonStyle(.plain)
                if showPlaces {
                    PlaceFieldsView(title: "집", name: $model.homeName, address: $model.homeAddress,
                                    latitude: $model.homeLatitudeText, longitude: $model.homeLongitudeText)
                    Divider().overlay(DriveTheme.stroke)
                    PlaceFieldsView(title: "회사", name: $model.companyName, address: $model.companyAddress,
                                    latitude: $model.companyLatitudeText, longitude: $model.companyLongitudeText)
                }
                DriveHairline()
                DriveToggleRow(title: "구글 드라이브 백업",
                               subtitle: "앱 시작·주행 확정·분류 수정 시 드라이브로그/주행기록 CSV·차계부 엑셀 자동 업데이트 (연결은 주행기록 탭에서)",
                               isOn: $googleDriveAutoBackup)
            }
        }
    }

    // MARK: 앱 정보

    private var appSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DriveSectionTitle(text: "앱 정보")
            DriveCard(spacing: 12) {
                DriveInfoRow(title: "버전", subtitle: "드라이브로그") {
                    Text(appVersion)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(DriveTheme.textSecondary)
                }
                DriveHairline()
                DriveTextButton(title: "진단 로그 공유",
                                enabled: !model.logText.isEmpty) {
                    logFile = model.makeLogFile().map(IdentifiableURL.init)
                }
                DriveTextButton(title: "진단 로그 지우기",
                                tint: DriveTheme.red,
                                enabled: !model.logText.isEmpty) {
                    model.clearLog()
                }
            }
        }
    }

    // MARK: 바인딩 · 상태

    private var bindingForLogging: Binding<Bool> {
        Binding(
            get: { model.isLogging },
            set: { newValue in
                guard newValue != model.isLogging else { return }
                model.toggleLogging()
            }
        )
    }

    private var bluetoothState: (text: String, color: Color) {
        if model.isLogging { return ("연결됨", DriveTheme.green) }
        if model.vin.isEmpty { return ("미등록", DriveTheme.textTertiary) }
        return ("대기", DriveTheme.textSecondary)
    }

    private var kakaoState: (text: String, color: Color) {
        if model.kakaoNativeKey.trimmingCharacters(in: .whitespaces).isEmpty {
            return ("키 필요", DriveTheme.orange)
        }
        return ("연동됨", DriveTheme.green)
    }

    private var dataGoKrState: (text: String, color: Color) {
        if dataGoKrKey.trimmingCharacters(in: .whitespaces).isEmpty {
            return ("키 필요", DriveTheme.orange)
        }
        return ("연동됨", DriveTheme.green)
    }

    private var placesReady: Bool {
        model.homePlace != nil && model.companyPlace != nil
    }
}

private var appVersion: String {
    let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-"
    let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "-"
    return "\(version) (\(build))"
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct IdentifiableURL: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}
