import Foundation
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    @Published var vin: String = ""
    @Published var vehicleName: String = "모델Y"
    @Published var batteryCapacityText: String = ""
    @Published var statusText: String = "대기 중"
    @Published var isLogging = false
    @Published var isRecordingTrip = false
    @Published var lastSample: VehicleSample?
    @Published var legs: [TripLeg] = []
    @Published var pairAsOwner = false

    let service = TeslaBLEService()
    let recorder = TripRecorder()
    let locationManager = LocationManager()
    let logStore = LogStore()
    @Published var logText: String = ""

    init() {
        vin = service.savedVIN ?? ""
        legs = recorder.legs
        recorder.vehicleName = vehicleName

        service.onStatusChange = { [weak self] status in
            guard let self else { return }
            switch status {
            case .idle: self.statusText = "대기 중"
            case .connecting: self.statusText = "차량 연결 중..."
            case .pairing: self.statusText = "페어링 요청 중... 차량 화면에서 카드키를 대고 승인하세요"
            case .connected: self.statusText = "연결됨, 기록 중"
            case .paired: self.statusText = "키 등록 완료. 상태 탭에서 기록 시작을 누르세요"
            case .info(let message): self.statusText = message
            case .failed(let message): self.statusText = message
            }
        }
        service.onSample = { [weak self] sample in
            guard let self else { return }
            var sample = sample
            // 차량 위치가 없으면 폰 GPS로 채운다.
            if sample.latitude == nil, let location = self.locationManager.lastLocation {
                sample.latitude = location.coordinate.latitude
                sample.longitude = location.coordinate.longitude
            }
            self.lastSample = sample
            if self.recorder.handle(sample) != nil {
                self.legs = self.recorder.legs
            }
            self.isRecordingTrip = self.recorder.isRecording
        }
        logText = logStore.text
        service.onLog = { [weak self] message in
            guard let self else { return }
            self.logStore.add(message)
            self.logText = self.logStore.text
        }
        vehicleName = UserDefaults.standard.string(forKey: "vehicleName") ?? vehicleName
        batteryCapacityText = UserDefaults.standard.string(forKey: "batteryCapacity") ?? ""
        recorder.vehicleName = vehicleName
        if UserDefaults.standard.bool(forKey: "wasLogging"), !vin.isEmpty {
            toggleLogging()
        }
    }

    func requestPairing() {
        guard vin.count == 17 else { statusText = "VIN은 17자리여야 합니다"; return }
        service.saveVIN(vin)
        Task { await service.requestPairing(vin: vin, asOwner: pairAsOwner) }
    }

    func toggleLogging() {
        if isLogging {
            service.stopLogging()
            locationManager.stop()
            if recorder.finishCurrentTrip() != nil {
                legs = recorder.legs
            }
            isRecordingTrip = false
            isLogging = false
            UserDefaults.standard.set(false, forKey: "wasLogging")
        } else {
            guard vin.count == 17 else { statusText = "VIN은 17자리여야 합니다"; return }
            service.saveVIN(vin)
            UserDefaults.standard.set(vehicleName, forKey: "vehicleName")
            UserDefaults.standard.set(batteryCapacityText, forKey: "batteryCapacity")
            UserDefaults.standard.set(true, forKey: "wasLogging")
            recorder.vehicleName = vehicleName
            recorder.batteryCapacityKwh = Double(batteryCapacityText) ?? 0
            locationManager.requestPermission()
            locationManager.start()
            service.startLogging(vin: vin)
            isLogging = true
        }
    }

    func clearLog() {
        logStore.clear()
        logText = ""
    }

    func makeLogFile() -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tesla-logger-log.txt")
        do { try logText.write(to: url, atomically: true, encoding: .utf8); return url }
        catch { return nil }
    }

    func resetKey() {
        guard !isLogging else { statusText = "기록을 먼저 중지하세요"; return }
        service.resetKey()
        statusText = "키를 지웠습니다. 차량에서도 키를 삭제하고 다시 페어링하세요"
    }

    func deleteLegs(at offsets: IndexSet) {
        recorder.deleteLegs(at: offsets, sortedDescending: legsDescending)
        legs = recorder.legs
    }

    var legsDescending: [TripLeg] {
        legs.sorted { $0.startAt > $1.startAt }
    }

    /// CSV를 임시 파일로 만들어 공유 시트에 넘긴다.
    func makeCSVFile() -> URL? {
        let csv = CSVExporter.makeCSV(legs: legs)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let name = "tesdrive-activity-\(formatter.string(from: Date())).csv"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        // 엑셀에서 한글이 깨지지 않게 UTF-8 BOM을 붙인다.
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data(csv.utf8))
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}
