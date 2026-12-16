import Foundation
import SwiftUI
import CoreLocation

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
    @Published var kakaoKey: String = "" {
        didSet {
            if kakaoKey.isEmpty { KeychainStore.delete(account: "kakao-rest-key") }
            else { KeychainStore.save(Data(kakaoKey.utf8), account: "kakao-rest-key") }
        }
    }
    /// 카카오내비 KNSDK 초기화용 네이티브 앱 키 (REST 키와 다름, 같은 카카오 앱에서 발급)
    @Published var kakaoNativeKey: String = "" {
        didSet {
            if kakaoNativeKey.isEmpty { KeychainStore.delete(account: "kakao-native-key") }
            else { KeychainStore.save(Data(kakaoNativeKey.utf8), account: "kakao-native-key") }
        }
    }
    @Published var isSendingDestination = false
    @Published var destinationStatus = ""
    @Published var sendRecords: [SendRecord] = []
    @Published var homeName: String = "집" { didSet { saveSetting(homeName, "homeName") } }
    @Published var homeAddress: String = "" { didSet { saveSetting(homeAddress, "homeAddress") } }
    @Published var homeLatitudeText: String = "" { didSet { saveSetting(homeLatitudeText, "homeLatitude") } }
    @Published var homeLongitudeText: String = "" { didSet { saveSetting(homeLongitudeText, "homeLongitude") } }
    @Published var companyName: String = "회사" { didSet { saveSetting(companyName, "companyName") } }
    @Published var companyAddress: String = "서울시 금천구 벚꽃로 298" { didSet { saveSetting(companyAddress, "companyAddress") } }
    @Published var companyLatitudeText: String = "37.481444" { didSet { saveSetting(companyLatitudeText, "companyLatitude") } }
    @Published var companyLongitudeText: String = "126.883874" { didSet { saveSetting(companyLongitudeText, "companyLongitude") } }
    @Published var activeRouteText = ""
    @Published var preferredDestinationVariant: TeslaBLEService.DestinationVariant = .default

    private func saveSetting(_ value: String, _ key: String) {
        UserDefaults.standard.set(value, forKey: key)
    }

    // 진행 중 경로 상태. 경유지 1km 전 자동 전환에 쓴다.
    private var routeStops: [StopDraft] = []
    private var routeIndex = 0
    private var routePurpose: TripPurpose = .business
    private var routeAutoSwitch = true
    private var routeGroupId = UUID()
    var hasActiveRoute: Bool { !routeStops.isEmpty && routeIndex < routeStops.count - 1 }

    let service = TeslaBLEService()
    let recorder = TripRecorder()
    let locationManager = LocationManager()
    let logStore = LogStore()
    @Published var logText: String = ""

    init() {
        vin = service.savedVIN ?? ""
        if let data = KeychainStore.load(account: "kakao-rest-key") {
            kakaoKey = String(data: data, encoding: .utf8) ?? ""
        }
        if let data = KeychainStore.load(account: "kakao-native-key") {
            kakaoNativeKey = String(data: data, encoding: .utf8) ?? ""
        }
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
        homeName = UserDefaults.standard.string(forKey: "homeName") ?? homeName
        homeAddress = UserDefaults.standard.string(forKey: "homeAddress") ?? ""
        homeLatitudeText = UserDefaults.standard.string(forKey: "homeLatitude") ?? ""
        homeLongitudeText = UserDefaults.standard.string(forKey: "homeLongitude") ?? ""
        companyName = UserDefaults.standard.string(forKey: "companyName") ?? companyName
        // 회사 주소·좌표는 기본값으로 미리 넣어 둔다. 저장된 값이 비어 있으면 기본값을 쓴다.
        let savedCompanyAddress = UserDefaults.standard.string(forKey: "companyAddress") ?? ""
        companyAddress = savedCompanyAddress.isEmpty ? "서울시 금천구 벚꽃로 298" : savedCompanyAddress
        let savedCompanyLatitude = UserDefaults.standard.string(forKey: "companyLatitude") ?? ""
        companyLatitudeText = savedCompanyLatitude.isEmpty ? "37.481444" : savedCompanyLatitude
        let savedCompanyLongitude = UserDefaults.standard.string(forKey: "companyLongitude") ?? ""
        companyLongitudeText = savedCompanyLongitude.isEmpty ? "126.883874" : savedCompanyLongitude
        saveSetting(companyAddress, "companyAddress")
        saveSetting(companyLatitudeText, "companyLatitude")
        saveSetting(companyLongitudeText, "companyLongitude")
        sendRecords = Self.loadSendRecords()
        // 0.6.1에서 기본 형식이 이름만+좌표에서 이름+주소+좌표로 바뀌었다.
        // 예전 기본값이 저장돼 있어도 새 기본값을 쓰도록 한 번만 승계한다.
        // 이후 진단에서 사용자가 직접 저장한 형식은 그대로 유지한다.
        if UserDefaults.standard.integer(forKey: "preferredDestinationVariantVersion") >= 2,
           let raw = UserDefaults.standard.string(forKey: "preferredDestinationVariant"),
           let variant = TeslaBLEService.DestinationVariant(rawValue: raw) {
            preferredDestinationVariant = variant
        } else {
            preferredDestinationVariant = .default
            UserDefaults.standard.set(preferredDestinationVariant.rawValue,
                                      forKey: "preferredDestinationVariant")
            UserDefaults.standard.set(2, forKey: "preferredDestinationVariantVersion")
        }
        locationManager.onLocation = { [weak self] location in
            Task { @MainActor in self?.checkAutoSwitch(location: location) }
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

    func searchPlaces(keyword: String) async -> [DestinationPlace] {
        let near = locationManager.lastLocation.map {
            (lat: $0.coordinate.latitude, lon: $0.coordinate.longitude)
        }
        do {
            let places = try await KakaoPlaceSearch.search(keyword: keyword, apiKey: kakaoKey, near: near)
            destinationStatus = "검색 결과 \(places.count)개"
            return places
        } catch {
            destinationStatus = error.localizedDescription
            return []
        }
    }

    /// 주소 한 줄을 카카오 주소 검색으로 좌표로 바꾼다. 집/회사 설정에서 쓴다.
    func geocodeAddress(_ address: String) async -> DestinationPlace? {
        let query = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        do {
            return try await KakaoPlaceSearch.geocode(address: query, apiKey: kakaoKey)
        } catch {
            destinationStatus = error.localizedDescription
            return nil
        }
    }

    var homePlace: DestinationPlace? {
        place(name: homeName, address: homeAddress,
              latitudeText: homeLatitudeText, longitudeText: homeLongitudeText)
    }

    var companyPlace: DestinationPlace? {
        place(name: companyName, address: companyAddress,
              latitudeText: companyLatitudeText, longitudeText: companyLongitudeText)
    }

    private func place(name: String, address: String,
                       latitudeText: String, longitudeText: String) -> DestinationPlace? {
        guard let lat = Double(latitudeText), let lon = Double(longitudeText) else { return nil }
        return DestinationPlace(name: name.isEmpty ? address : name,
                                roadAddress: address, lotAddress: "",
                                latitude: lat, longitude: lon)
    }

    func startLocationForDestination() {
        locationManager.requestPermission()
        locationManager.start()
    }

    func distanceText(to place: DestinationPlace) -> String? {
        guard let location = locationManager.lastLocation else { return nil }
        let meters = location.distance(
            from: CLLocation(latitude: place.latitude, longitude: place.longitude))
        if meters < 1000 { return String(format: "%.0fm", meters) }
        return String(format: "%.1fkm", meters / 1000)
    }

    /// 경유지 + 최종 목적지 전송. 첫 정차지를 지금 보내고,
    /// 나머지는 자동(1km 전) 또는 수동 버튼으로 이어 보낸다.
    func sendRoute(waypoints: [StopDraft], final: StopDraft,
                   purpose: TripPurpose, autoSwitch: Bool) {
        routeStops = waypoints + [final]
        routeIndex = 0
        routePurpose = purpose
        routeAutoSwitch = autoSwitch
        routeGroupId = UUID()
        startLocationForDestination()
        sendCurrentStop()
    }

    func sendNextStop() {
        guard hasActiveRoute else { return }
        routeIndex += 1
        sendCurrentStop()
    }

    func cancelRoute() {
        routeStops = []
        routeIndex = 0
        activeRouteText = ""
        destinationStatus = "경로를 취소했어요"
    }

    private func sendCurrentStop() {
        guard routeIndex < routeStops.count else { return }
        let stop = routeStops[routeIndex]
        let index = routeIndex
        let total = routeStops.count
        guard vin.count == 17 else { destinationStatus = "VIN은 17자리여야 합니다"; return }
        service.saveVIN(vin)
        isSendingDestination = true
        destinationStatus = "\(stop.place.name) 전송 중..."
        updateActiveRouteText()
        Task {
            do {
                try await service.sendDestination(
                    vin: vin, place: stop.place, variant: preferredDestinationVariant)
                recordSend(stop: stop, index: index, total: total)
                if index < total - 1 {
                    destinationStatus = routeAutoSwitch
                        ? "\(stop.place.name) 전송 완료. 1km 전에 다음 목적지를 자동 전송해요"
                        : "\(stop.place.name) 전송 완료. 다음은 버튼으로 전송하세요"
                } else {
                    destinationStatus = "\(stop.place.name) 전송 완료"
                    routeStops = []
                    routeIndex = 0
                    activeRouteText = ""
                }
            } catch {
                destinationStatus = "전송 실패: \(error.localizedDescription)"
                service.onLog?("목적지 BLE 전송 실패: \(error.localizedDescription)")
            }
            isSendingDestination = false
            updateActiveRouteText()
        }
    }

    private func updateActiveRouteText() {
        guard hasActiveRoute else { activeRouteText = ""; return }
        let current = routeStops[routeIndex]
        let next = routeStops[routeIndex + 1]
        var text = "현재: \(current.place.name) → 다음: \(next.place.name)"
        if let location = locationManager.lastLocation {
            let meters = location.distance(from: CLLocation(
                latitude: current.place.latitude, longitude: current.place.longitude))
            text += String(format: " · 경유지까지 %.1fkm", meters / 1000)
        }
        text += routeAutoSwitch ? " · 1km 전 자동 전환" : " · 수동 전환"
        activeRouteText = text
    }

    /// 폰 위치가 현재 경유지 1km 이내면 다음 목적지를 자동 전송한다.
    private func checkAutoSwitch(location: CLLocation) {
        guard hasActiveRoute, routeAutoSwitch, !isSendingDestination else { return }
        let current = routeStops[routeIndex]
        let meters = location.distance(from: CLLocation(
            latitude: current.place.latitude, longitude: current.place.longitude))
        updateActiveRouteText()
        if meters <= 1000 {
            service.onLog?("경유지 1km 이내 (\(Int(meters))m), 다음 목적지 자동 전송")
            sendNextStop()
        }
    }

    private func recordSend(stop: StopDraft, index: Int, total: Int) {
        let record = SendRecord(
            groupId: routeGroupId,
            sentAt: Date(),
            stopIndex: index,
            stopCount: total,
            isWaypoint: index < total - 1,
            autoSwitch: routeAutoSwitch,
            purpose: routePurpose,
            kind: stop.kind,
            placeName: stop.place.name,
            roadAddress: stop.place.roadAddress,
            lotAddress: stop.place.lotAddress,
            latitude: stop.place.latitude,
            longitude: stop.place.longitude,
            isClient: stop.effectiveIsClient,
            clientName: stop.effectiveClientName
        )
        sendRecords.append(record)
        Self.saveSendRecords(sendRecords)
    }

    var sendRecordsDescending: [SendRecord] {
        sendRecords.sorted { $0.sentAt > $1.sentAt }
    }

    func deleteSendRecords(at offsets: IndexSet) {
        let sorted = sendRecordsDescending
        let ids = Set(offsets.map { sorted[$0].id })
        sendRecords.removeAll { ids.contains($0.id) }
        Self.saveSendRecords(sendRecords)
    }

    private static let sendRecordsKey = "sendRecords"

    private static func loadSendRecords() -> [SendRecord] {
        guard let data = UserDefaults.standard.data(forKey: sendRecordsKey),
              let records = try? JSONDecoder().decode([SendRecord].self, from: data)
        else { return [] }
        return records
    }

    private static func saveSendRecords(_ records: [SendRecord]) {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: sendRecordsKey)
        }
    }

    func makeSendRecordCSVFile() -> URL? {
        let csv = SendRecordCSV.makeCSV(records: sendRecords)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let name = "destination-sends-\(formatter.string(from: Date())).csv"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data(csv.utf8))
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    func setPreferredDestinationVariant(_ variant: TeslaBLEService.DestinationVariant) {
        preferredDestinationVariant = variant
        UserDefaults.standard.set(variant.rawValue, forKey: "preferredDestinationVariant")
        UserDefaults.standard.set(2, forKey: "preferredDestinationVariantVersion")
        destinationStatus = "기본 전송 형식을 저장했어요: \(variant.label)"
        service.onLog?("기본 목적지 전송 형식 저장: \(variant.label)")
    }

    func sendDestination(_ place: DestinationPlace, variant: TeslaBLEService.DestinationVariant) {
        guard vin.count == 17 else { destinationStatus = "VIN은 17자리여야 합니다"; return }
        service.saveVIN(vin)
        isSendingDestination = true
        destinationStatus = "전송 중..."
        Task {
            do {
                try await service.sendDestination(vin: vin, place: place, variant: variant)
                destinationStatus = "전송 완료. 차 화면에서 바로 경로가 설정되는지 확인하세요"
            } catch {
                destinationStatus = "전송 실패: \(error.localizedDescription)"
                service.onLog?("목적지 BLE 전송 실패: \(error.localizedDescription)")
            }
            isSendingDestination = false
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

}
