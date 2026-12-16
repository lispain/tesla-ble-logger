import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        TabView {
            StatusView()
                .tabItem { Label("상태", systemImage: "car.fill") }
            DestinationView()
                .tabItem { Label("목적지", systemImage: "location.fill") }
            LegsView()
                .tabItem { Label("구간", systemImage: "list.bullet") }
            PairingView()
                .tabItem { Label("페어링/설정", systemImage: "key.fill") }
        }
    }
}

struct StatusView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationStack {
            List {
                Section("연결") {
                    Text(model.statusText)
                    Button(model.isLogging ? "기록 중지" : "기록 시작") {
                        model.toggleLogging()
                    }
                    .disabled(model.vin.isEmpty && !model.isLogging)
                    if model.vin.isEmpty {
                        Text("페어링/설정 탭에서 VIN을 먼저 입력하세요")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("현재 차량") {
                    if let sample = model.lastSample {
                        LabeledContent("기어", value: sample.gear.label)
                        LabeledContent("속도", value: sample.speedKmh.map { String(format: "%.0f km/h", $0) } ?? "-")
                        LabeledContent("배터리", value: sample.batteryPercent.map { "\($0)%" } ?? "-")
                        LabeledContent("누적거리", value: sample.odometerKm.map { String(format: "%.1f km", $0) } ?? "-")
                        LabeledContent("구간 기록", value: model.isRecordingTrip ? "기록 중" : "주차/대기")
                    } else {
                        Text("아직 차량 데이터가 없습니다")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("테슬라 주행 기록")
        }
    }
}

struct LegsView: View {
    @EnvironmentObject var model: AppModel
    @State private var csvFile: IdentifiableURL?

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.legsDescending) { leg in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(leg.startAt, format: .dateTime.month().day().hour().minute())
                            .font(.headline)
                        Text(String(format: "%.1f km · %.0f분", leg.distanceKm, leg.durationMinutes))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        if let start = leg.startBattery, let end = leg.endBattery {
                            Text("배터리 \(start)% → \(end)%")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { model.deleteLegs(at: $0) }
            }
            .navigationTitle("기록된 구간")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("CSV 내보내기") {
                        csvFile = model.makeCSVFile().map(IdentifiableURL.init)
                    }
                    .disabled(model.legs.isEmpty)
                }
            }
            .sheet(item: $csvFile) { file in
                ShareSheet(items: [file.url])
            }
        }
    }
}

struct PairingView: View {
    @EnvironmentObject var model: AppModel
    @State private var logFile: IdentifiableURL?

    var body: some View {
        NavigationStack {
            List {
                Section("차량") {
                    TextField("VIN (17자리)", text: $model.vin)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    TextField("차량 이름 (CSV용)", text: $model.vehicleName)
                    TextField("배터리 용량 kWh (선택, 에너지 계산용)", text: $model.batteryCapacityText)
                        .keyboardType(.decimalPad)
                }
                Section("페어링") {
                    Text("1. 차량 근처에서 아래 버튼을 누르세요.\n2. 차량 화면에 키 추가 안내가 뜨면 카드키를 센터콘솔에 대고 승인하세요.\n3. 승인 후 상태 탭에서 기록을 시작하세요.")
                        .font(.footnote)
                    Toggle("소유자 권한으로 등록", isOn: $model.pairAsOwner)
                    Button("차량에 키 등록 요청") {
                        model.requestPairing()
                    }
                    .disabled(model.vin.isEmpty)
                    Text(model.statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("앱 정보") {
                    LabeledContent("버전", value: appVersion)
                }
                Section("진단 로그") {
                    if model.logText.isEmpty {
                        Text("아직 로그가 없습니다").foregroundStyle(.secondary)
                    } else {
                        Text(model.logText)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    Button("로그 공유") { logFile = model.makeLogFile().map(IdentifiableURL.init) }
                        .disabled(model.logText.isEmpty)
                    Button("로그 지우기", role: .destructive) { model.clearLog() }
                }
                Section("키 관리") {
                    Button("저장된 키 삭제", role: .destructive) {
                        model.resetKey()
                    }
                    Text("키를 지우면 차량 설정에서도 이 키를 삭제해야 합니다.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("페어링/설정")
            .sheet(item: $logFile) { file in ShareSheet(items: [file.url]) }
        }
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
