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
// - 과속 단속 경고 · 음성 안내 멘트 · 단속 경고음 · 과속 경고 기준 = 저장되는 설정으로,
//   주행 화면/단속 안내가 이 값을 읽는다. 기본값은 기존 동작과 같다.
// - 플로팅 팝업은 PiP(다른 앱 위 속도·단속 아이콘)가 기본이고,
//   라이브 액티비티(잠금화면·다이내믹 아일랜드)는 폴백으로 함께 유지한다.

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
    @AppStorage(DriveSettingsKey.alertSound) private var alertSound = true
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
    /// 임시: 미니멀 UI 단속 아이콘 크기·위치 튜닝.
    @AppStorage(DriveSettingsKey.minimalCameraDiameter) private var minimalCameraDiameter = 94.0
    @AppStorage(DriveSettingsKey.minimalCameraOffsetX) private var minimalCameraOffsetX = 0.0
    @AppStorage(DriveSettingsKey.minimalCameraOffsetY) private var minimalCameraOffsetY = 0.0
    @AppStorage(DriveSettingsKey.minimalCameraSectionDiameter) private var minimalCameraSectionDiameter = 94.0
    @AppStorage(DriveSettingsKey.minimalCameraSectionOffsetX) private var minimalCameraSectionOffsetX = 0.0
    @AppStorage(DriveSettingsKey.minimalCameraSectionOffsetY) private var minimalCameraSectionOffsetY = 0.0
    @AppStorage(DriveSettingsKey.minimalCameraBackwardDiameter) private var minimalCameraBackwardDiameter = 94.0
    @AppStorage(DriveSettingsKey.minimalCameraBackwardOffsetX) private var minimalCameraBackwardOffsetX = 0.0
    @AppStorage(DriveSettingsKey.minimalCameraBackwardOffsetY) private var minimalCameraBackwardOffsetY = 0.0
    @AppStorage(DriveSettingsKey.minimalCameraPreview) private var minimalCameraPreview = false
    @AppStorage(DriveSettingsKey.minimalCameraPreviewKind) private var minimalCameraPreviewKind = "general"
    @AppStorage(DriveSettingsKey.minimalCameraAnimDuration) private var minimalCameraAnimDuration = 0.45
    @ObservedObject private var pip = PiPManager.shared
    #if canImport(ActivityKit)
    @ObservedObject private var liveActivity = LiveActivityManager.shared
    #endif

    @State private var logFile: IdentifiableURL?
    @State private var showPairing = false
    @State private var showKakaoKeys = false
    @State private var showPlaces = false

    private let overSpeedChoices = [0, 5, 10, 15, 20]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    DriveScreenHeader(title: "설정", subtitle: "연결과 안내 방식을 정해요")
                    vehicleSection
                    driveStyleSection
                    navigationSection
                    restChargerSection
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
                Text(driveUIStyleRaw == DriveUIStyle.minimal.rawValue
                     ? "미니멀 UI: 가운데 속도 · 가로 파워/회생 바 · TPMS·온도·누적거리 · 이번 구간·주행 시간·평균 전비"
                     : "원형 게이지: 원형 속도계(파워·회생 호) · 배터리·주행가능 · 이번 구간·주행 시간·누적거리")
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textTertiary)
            }
            if driveUIStyleRaw == DriveUIStyle.minimal.rawValue {
                minimalCameraTuningCard
            }
        }
    }

    /// 임시 튜닝 카드: 미니멀 UI 단속 아이콘의 지름·X·Y 오프셋을 슬라이더로 맞추고
    /// 단속 미리보기 토글로 실제 단속이 없을 때도 위치를 확인할 수 있게 한다.
    private var minimalCameraTuningCard: some View {
        DriveCard(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("임시: 미니멀 UI 단속 아이콘 튜닝")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(DriveTheme.textPrimary)
                Text("일반·구간·후면 단속 아이콘의 크기(지름)와 위치(오른쪽 절반 중앙 기준 X·Y 오프셋)를 종류별로 맞춰요. 주행 화면에 바로 반영됩니다.")
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textSecondary)
            }
            DriveToggleRow(title: "단속 미리보기",
                           subtitle: "단속구간이 아닐 때도 아이콘과 왼쪽 절반 이동을 미리 보여 줘요",
                           isOn: $minimalCameraPreview)
            if minimalCameraPreview {
                DriveSegmented(
                    options: [
                        (value: "general", label: "일반"),
                        (value: "section", label: "구간단속"),
                        (value: "backward", label: "후면단속")
                    ],
                    selection: $minimalCameraPreviewKind)
            }
            DriveHairline()
            minimalTuningGroup(title: "일반 단속",
                               diameter: $minimalCameraDiameter,
                               offsetX: $minimalCameraOffsetX,
                               offsetY: $minimalCameraOffsetY)
            DriveHairline()
            minimalTuningGroup(title: "구간단속",
                               diameter: $minimalCameraSectionDiameter,
                               offsetX: $minimalCameraSectionOffsetX,
                               offsetY: $minimalCameraSectionOffsetY)
            DriveHairline()
            minimalTuningGroup(title: "후면단속",
                               diameter: $minimalCameraBackwardDiameter,
                               offsetX: $minimalCameraBackwardOffsetX,
                               offsetY: $minimalCameraBackwardOffsetY)
            DriveHairline()
            minimalTuningSlider(title: "이동 속도 (애니메이션 시간)", value: $minimalCameraAnimDuration,
                                range: 0.20...1.50, step: 0.05, format: "%.2f초")
            Text("이동 속도는 단속 미리보기를 켜고 껴 보면서 속도가 가운데 ↔ 왼쪽 절반으로 움직이는 시간을 바로 체감해 볼 수 있어요.")
                .font(.system(size: 12))
                .foregroundStyle(DriveTheme.textTertiary)
            DriveTextButton(title: "기본값으로 되돌리기", tint: DriveTheme.orange) {
                minimalCameraDiameter = 94
                minimalCameraOffsetX = 0
                minimalCameraOffsetY = 0
                minimalCameraSectionDiameter = 94
                minimalCameraSectionOffsetX = 0
                minimalCameraSectionOffsetY = 0
                minimalCameraBackwardDiameter = 94
                minimalCameraBackwardOffsetX = 0
                minimalCameraBackwardOffsetY = 0
                minimalCameraAnimDuration = 0.45
            }
        }
    }

    /// 단속 종류 하나의 크기·가로·세로 슬라이더 묶음.
    private func minimalTuningGroup(title: String, diameter: Binding<Double>,
                                    offsetX: Binding<Double>, offsetY: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(DriveTheme.textSecondary)
            minimalTuningSlider(title: "크기 (지름)", value: diameter, range: 40...180)
            minimalTuningSlider(title: "X 오프셋 (오른쪽 +)", value: offsetX, range: -160...160)
            minimalTuningSlider(title: "Y 오프셋 (아래 +)", value: offsetY, range: -100...100)
        }
    }

    private func minimalTuningSlider(title: String, value: Binding<Double>,
                                     range: ClosedRange<Double>, step: Double = 1,
                                     format: String = "%.0f pt") -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(DriveTheme.textPrimary)
                Spacer(minLength: 8)
                Text(String(format: format, value.wrappedValue))
                    .font(.system(size: 14, weight: .bold).monospacedDigit())
                    .foregroundStyle(DriveTheme.blue)
            }
            Slider(value: value, in: range, step: step)
                .tint(DriveTheme.blue)
        }
    }

    // MARK: 네비 · 단속 안내

    private var navigationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DriveSectionTitle(text: "네비 · 단속 안내")
            DriveCard(spacing: 14) {
                DriveInfoRow(title: "카카오내비 연동",
                             subtitle: model.kakaoNativeKey.isEmpty
                                ? "네이티브 앱 키를 넣으면 경로·단속 안내가 켜져요"
                                : "네이티브 앱 키 입력됨 · 경로/단속 수신") {
                    Text(kakaoState.text)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(kakaoState.color)
                }
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { showKakaoKeys.toggle() }
                } label: {
                    DriveDisclosureRow(title: "카카오 키 입력",
                                       subtitle: "REST 키 · 네이티브 앱 키",
                                       isExpanded: showKakaoKeys)
                }
                .buttonStyle(.plain)
                if showKakaoKeys {
                    kakaoKeyFields
                }
                DriveHairline()
                DriveToggleRow(title: "과속 단속 경고",
                               subtitle: "고속도로 \(CameraAlertDistance.label(highwayCameraAlertDistance)) · 국도·시내 \(CameraAlertDistance.label(localCameraAlertDistance)) 전부터 안내",
                               isOn: $cameraAlerts)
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
                    voiceGuideItems
                }
                DriveHairline()
                // 카카오 SDK의 단속 음성·경고 멘트는 위 '음성 안내 멘트' 항목(단속 카메라·과속 경고)이 제어하고,
                // 이 스위치는 단속 시 속도계 원 안쪽 빨간 경고와 앱 자체 경고음(카카오 미연결 시)을 켜고 끈다.
                DriveToggleRow(title: "단속 경고음",
                               subtitle: "단속 시 게이지 원 안쪽 빨간 경고 · 앱 자체 경고음",
                               isOn: $alertSound)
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

    /// 카카오내비처럼 음성 안내를 항목별로 켜고 끈다. 마스터(음성 안내 멘트)가 켜져 있을 때만 보인다.
    /// 높이제한·중량제한 같은 시설·주의 안내는 기본이 꺼짐이라 주행 중에 뜨지 않는다.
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

    private var kakaoKeyFields: some View {
        VStack(alignment: .leading, spacing: 10) {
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
        }
        .padding(.top, 4)
    }

    // MARK: 휴게소 충전기

    /// 경로상 휴게소의 NACS·DC콤보 기수를 보려면 공공데이터포털 인증키가 필요하다.
    /// 키가 없으면 주행 화면에는 커넥터 종류 아이콘만 보인다.
    private var restChargerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DriveSectionTitle(text: "휴게소 충전기")
            DriveCard(spacing: 12) {
                DriveInfoRow(title: "공공데이터포털 인증키",
                             subtitle: dataGoKrKey.trimmingCharacters(in: .whitespaces).isEmpty
                                ? "키를 넣으면 휴게소별 NACS·DC콤보 사용 가능 기수를 보여줘요"
                                : "등록됨 · 고속도로 휴게소 충전기 조회") {
                    Text(dataGoKrKey.trimmingCharacters(in: .whitespaces).isEmpty ? "키 필요" : "연동됨")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(dataGoKrKey.trimmingCharacters(in: .whitespaces).isEmpty
                                         ? DriveTheme.orange : DriveTheme.green)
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

    // MARK: 플로팅 팝업

    private var floatingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            DriveSectionTitle(text: "플로팅 팝업")
            DriveCard(spacing: 10) {
                DriveToggleRow(title: "다른 앱 위에 PiP 표시",
                               subtitle: "속도 크게 + 단속 아이콘 옆 (A 미니멀)",
                               isOn: pipBinding)
                Text("상태: \(pip.statusText)")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(DriveTheme.textPrimary)
                Button("지금 표시해 보기") {
                    pip.showNow()
                }
                .font(.system(size: 15, weight: .bold))
                Text("켜 둔 상태에서 주행 중(D·R) 홈·다른 앱으로 나가면 자동으로 떠요. P단으로 주차하거나 기록을 멈추면 자동으로 내려가요. '지금 표시해 보기'는 주차 중에도 테스트할 수 있어요. 재생 중인 음악은 줄지 않고 그대로 나와요. PiP 창의 X로 닫을 수 있고, 앱을 강제 종료하면 사라져요. 안 뜨면 아이폰 설정 > 일반 > 화면 속 화면에서 자동 시작이 켜져 있는지 확인해 주세요.")
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textTertiary)
                #if canImport(ActivityKit)
                DriveHairline()
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("잠금화면 표시")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(DriveTheme.textPrimary)
                        Text("라이브 액티비티 폴백")
                            .font(.system(size: 12))
                            .foregroundStyle(DriveTheme.textSecondary)
                    }
                    Spacer(minLength: 8)
                    DriveBadge(text: "라이브 액티비티", background: DriveTheme.cardRaised,
                               foreground: DriveTheme.textSecondary)
                }
                Text("상태: \(liveActivity.statusText)")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(DriveTheme.textPrimary)
                Button("지금 표시해 보기") {
                    liveActivity.start(destination: "표시 테스트", sample: model.lastSample,
                                       reason: "설정 테스트")
                }
                .font(.system(size: 15, weight: .bold))
                Text("목적지를 보내거나 주행을 시작하면 잠금화면·다이내믹 아일랜드에 속도, 기어, 배터리, 목적지 안내와 단속 경고가 떠요. 안 뜨면 위 상태와 아이폰 설정 > 드라이브로그 > 실시간 현황 허용을 확인해 주세요. P로 5분 이상 주차하면 종료돼요.")
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.textTertiary)
                #endif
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
