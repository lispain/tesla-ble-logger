import Foundation
import SwiftUI
import Combine
import CoreLocation

@MainActor
final class AppModel: ObservableObject {
    @Published var vin: String = ""
    @Published var vehicleName: String = "모델Y"
    @Published var batteryCapacityText: String = ""
    @Published var statusText: String = "대기 중"
    @Published var isLogging = false
    @Published var isRecordingTrip = false
    /// 진행 중인 구간의 실시간 거리·시간. 구간이 확정되기 전에도 주행 화면의
    /// '이번 구간'·'주행 시간'이 채워지도록 샘플마다 갱신한다.
    @Published var activeTripDistanceKm: Double = 0
    @Published var activeTripDurationSeconds: Double = 0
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
    /// 목적지 검색에 함께 쓰는 Google Places API (New) 키.
    /// 카카오 REST 키와 같이 넣으면 두 검색 결과를 합쳐 보여 준다.
    @Published var googlePlacesKey: String = "" {
        didSet {
            if googlePlacesKey.isEmpty { KeychainStore.delete(account: "google-places-key") }
            else { KeychainStore.save(Data(googlePlacesKey.utf8), account: "google-places-key") }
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

    /// 사용자가 방금 '기록 중지'를 눌렀을 때, 이 시간 동안은 자동 시작을 건너뛰다.
    /// (앱이 강제 종료되면 초기화되는 메모리 값이라 충분하다.)
    private var autoStartSuppressedUntil: Date?
    private static let autoStartSuppression: TimeInterval = 10 * 60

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

    /// 이번 실행 동안 알아낸 Google Place ID. 같은 장소를 다시 보낼 때 재조회를 건너뛰려고 둔다.
    /// (장소 id는 이름+좌표라 재검색해도 같은 키가 나온다. 앱을 끄면 사라진다.)
    private var placeIDCache: [String: String] = [:]

    private func placeWithCachedID(_ place: DestinationPlace) -> DestinationPlace {
        guard place.googlePlaceId == nil, let id = placeIDCache[place.id], !id.isEmpty else {
            return place
        }
        var copy = place
        copy.googlePlaceId = id
        return copy
    }

    private func cachePlaceID(_ id: String?, for place: DestinationPlace) {
        guard let id, !id.isEmpty else { return }
        placeIDCache[place.id] = id
    }

    /// 이름·주소가 모두 비었거나 좌표가 0,0인 목적지는 보내지 않는다.
    /// 그대로 보내면 차가 주소를 다시 검색해 A·B·C·D 후보 목록을 띄운다.
    private func isSendable(_ place: DestinationPlace) -> Bool {
        let name = place.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = place.address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !(name.isEmpty && address.isEmpty) else { return false }
        return place.latitude != 0 || place.longitude != 0
    }

    let service = TeslaBLEService()
    let recorder = TripRecorder()
    let locationManager = LocationManager()
    let logStore = LogStore()
    let logbook = LogbookStore()
    let driveSync = GoogleDriveSync()
    @Published var logText: String = ""

    private var cancellables = Set<AnyCancellable>()
    private var backupQueue: Task<Void, Never>?
    private var lastLaunchBackupAt: Date?

    init() {
        vin = service.savedVIN ?? ""
        if let data = KeychainStore.load(account: "kakao-rest-key") {
            kakaoKey = String(data: data, encoding: .utf8) ?? ""
        }
        if let data = KeychainStore.load(account: "kakao-native-key") {
            kakaoNativeKey = String(data: data, encoding: .utf8) ?? ""
        }
        if let data = KeychainStore.load(account: "google-places-key") {
            googlePlacesKey = String(data: data, encoding: .utf8) ?? ""
        } else if let legacy = UserDefaults.standard.string(forKey: DriveSettingsKey.googlePlacesKey),
                  !legacy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // 0.7.31까지 설정 화면이 UserDefaults에 두던 키를 Keychain으로 옮긴다.
            googlePlacesKey = legacy
            UserDefaults.standard.removeObject(forKey: DriveSettingsKey.googlePlacesKey)
        }
        legs = recorder.legs
        recorder.vehicleName = vehicleName

        // 로그북·드라이브 상태가 바뀌면 이 모델을 보고 있는 화면도 다시 그린다.
        logbook.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        driveSync.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        recorder.onLog = { [weak self] message in self?.appendLog(message) }
        // 분류·수정·확정·삭제 즉시 해당 월 백업.
        logbook.onMutate = { [weak self] dateKey in
            self?.backupAfterEdit(dateKey: dateKey)
        }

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
            // 위치는 폰 GPS를 우선한다. 차량 BLE locationState는 주행 중 15초에 한 번만
            // 새로 읽으므로 그대로 쓰면 위치가 최대 15초 낡아, 단속카메라 안내와 경로
            // 안내가 15초마다 뚝뚝 끊긴다. 폰 GPS(10m 단위, 기준 0.6초)가 살아 있으면
            // 그 좌표로 덮어쓰고, 폰 GPS가 없거나 오래/부정확할 때만 차량 위치를 쓴다.
            let phone = self.locationManager.lastLocation
            let phoneFresh = phone.map { sample.date.timeIntervalSince($0.timestamp) < 20 } ?? false
            let phoneAccurate = phone.map { $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy <= 100 } ?? false
            if let phone, phoneFresh, phoneAccurate {
                sample.latitude = phone.coordinate.latitude
                sample.longitude = phone.coordinate.longitude
            } else if sample.latitude == nil, let phone {
                // 차량 위치도 이번 턴에 못 받았으면, 정확도가 낮더라도 폰 GPS로 채운다.
                sample.latitude = phone.coordinate.latitude
                sample.longitude = phone.coordinate.longitude
            }
            self.lastSample = sample
            // 화면 밖 표시(PiP)용 공유 상태와 단속·제한속도 서비스를 여기서 구동한다.
            // 대시보드 뷰가 떠 있지 않거나 앱이 백그라운드여도 갱신이 이어진다.
            DriveLiveState.shared.updateVehicleSpeed(sample.speedKmh)
            if let lat = sample.latitude, let lon = sample.longitude {
                KakaoSafetyService.shared.startIfNeeded(nativeKey: self.kakaoNativeKey)
                SpeedLimitService.shared.update(lat: lat, lon: lon)
                SpeedCameraService.shared.update(
                    lat: lat, lon: lon,
                    // 단속 판정도 화면·PiP와 같이 GPS 우선 속도를 쓴다.
                    speedKmh: DriveLiveState.shared.displaySpeedKmh ?? sample.speedKmh,
                    roadLimitKmh: SpeedLimitService.shared.limitKmh)
            }
            if let leg = self.recorder.handle(sample) {
                self.legs = self.recorder.legs
                self.handleFinalizedLeg(leg)
            }
            self.isRecordingTrip = self.recorder.isRecording
            self.refreshActiveTrip()
            // PiP 자동 표시는 주행 중일 때만: 기어 D·R이거나 구간 기록 중.
            PiPManager.shared.updateDriving(sample.gear.isDriving || self.recorder.isRecording)
            #if canImport(ActivityKit)
            LiveActivityManager.shared.update(sample: sample, speedLimit: nil, guide: nil, camera: nil)
            #endif
        }
        logText = logStore.text
        service.onLog = { [weak self] message in
            guard let self else { return }
            self.logStore.add(message)
            self.logText = self.logStore.text
        }
        #if canImport(ActivityKit)
        LiveActivityManager.shared.onLog = { [weak self] message in
            self?.appendLog(message)
        }
        #endif
        #if canImport(CallKit)
        // 통화 중 내비 음성 안내를 쉬게 하려고 앱을 열 때부터 통화를 감시한다.
        _ = CallObserver.shared
        #endif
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
        // 0.7.53에서 한 번 더 승계한다: 실차 진단으로 골라 둔 형식(주소만·좌표만·
        // Place ID 등)이 남아 있으면 차가 주소를 다시 검색해 A·B·C·D 검색 목록을
        // 띄우므로, 저장돼 있던 값과 상관없이 기본값(이름+주소+좌표, order=0)으로 맞췄다.
        // 0.7.56에서는 기본값이 Tesdrive와 같은 field 90 `location:위도|경도|이름`으로
        // 바뀌었으므로 버전을 4로 올려 저장돼 있던 형식을 다시 기본값으로 맞춘다.
        // 이후 사용자가 진단 메뉴에서 직접 고른 값은 그대로 유지된다.
        let variantVersion = 4
        if UserDefaults.standard.integer(forKey: "preferredDestinationVariantVersion") >= variantVersion,
           let raw = UserDefaults.standard.string(forKey: "preferredDestinationVariant"),
           let variant = TeslaBLEService.DestinationVariant(rawValue: raw) {
            preferredDestinationVariant = variant
        } else {
            preferredDestinationVariant = .default
            UserDefaults.standard.set(preferredDestinationVariant.rawValue,
                                      forKey: "preferredDestinationVariant")
            UserDefaults.standard.set(variantVersion, forKey: "preferredDestinationVariantVersion")
        }
        locationManager.onLocation = { [weak self] location in
            Task { @MainActor in
                DriveLiveState.shared.updateGPSSpeed(
                    metersPerSecond: location.speed)
                self?.checkAutoSwitch(location: location)
            }
        }
        vehicleName = UserDefaults.standard.string(forKey: "vehicleName") ?? vehicleName
        batteryCapacityText = UserDefaults.standard.string(forKey: "batteryCapacity") ?? ""
        recorder.vehicleName = vehicleName
        // 기록 자동 시작은 autoStartLogging()이 맡는다(설정 토글·방금 중지한 경우를 반영).
    }

    func requestPairing() {
        guard vin.count == 17 else { statusText = "VIN은 17자리여야 합니다"; return }
        service.saveVIN(vin)
        Task { await service.requestPairing(vin: vin, asOwner: pairAsOwner) }
    }

    func toggleLogging() {
        if isLogging {
            stopLogging()
        } else {
            guard vin.count == 17 else { statusText = "VIN은 17자리여야 합니다"; return }
            beginLogging(auto: false)
        }
    }

    /// 앱 시작·포그라운드 복귀·단축어(drivelog://start)에서 부른다.
    /// 설정이 꺼져 있거나 방금 사용자가 '중지'를 누른 직후에는 건너뛴다.
    /// - Parameter forced: 단축어처럼 사용자가 직접 부른 경우에는 설정·중지 억제를 무시한다.
    @discardableResult
    func autoStartLogging(forced: Bool = false) -> Bool {
        // 앱 시작·포그라운드 복귀 때마다 백업부터 시도한다(10분 간격 제한).
        // 구간 확정 때만 돌던 기존 구조에서는 확정 이벤트를 놓치면 백업이 멈췄다.
        backupOnLaunch()
        guard vin.count == 17 else {
            if forced { statusText = "VIN 17자리를 먼저 등록해 주세요" }
            return false
        }
        guard !isLogging else { return false }
        guard forced || DriveSettings.autoConnectOnLaunch else { return false }
        if !forced, let until = autoStartSuppressedUntil, Date() < until { return false }
        beginLogging(auto: true)
        return true
    }

    /// drivelog://start, drivelog:// 같은 주소를 단축어·자동화에서 열었을 때.
    func handleOpenURL(_ url: URL) {
        guard url.scheme?.lowercased() == "drivelog" else { return }
        let host = (url.host ?? "").lowercased()
        let path = url.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard host.isEmpty || host == "start" || path == "start" else { return }
        autoStartLogging(forced: true)
    }

    private func beginLogging(auto: Bool) {
        if auto { statusText = "자동으로 연결하는 중..." }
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
        autoStartSuppressedUntil = nil
    }

    /// 기록 중지. 바로 다시 자동 시작되지 않도록 잠깐 억제한다.
    private func stopLogging() {
        service.stopLogging()
        locationManager.stop()
        if let leg = recorder.finishCurrentTrip() {
            legs = recorder.legs
            handleFinalizedLeg(leg)
        }
        isRecordingTrip = false
        refreshActiveTrip()
        // 기록을 멈췄으면 자동 PiP도 내린다.
        PiPManager.shared.updateDriving(false)
        isLogging = false
        UserDefaults.standard.set(false, forKey: "wasLogging")
        autoStartSuppressedUntil = Date().addingTimeInterval(Self.autoStartSuppression)
    }

    /// 진행 중 구간의 실시간 거리·시간을 화면에 반영한다.
    /// 기록이 끝났으면 0으로 되돌려 다음 구간 전까지 빈 값이 남지 않게 한다.
    private func refreshActiveTrip() {
        guard recorder.isRecording else {
            if activeTripDistanceKm != 0 { activeTripDistanceKm = 0 }
            if activeTripDurationSeconds != 0 { activeTripDurationSeconds = 0 }
            return
        }
        activeTripDistanceKm = recorder.currentTripDistanceKm
        activeTripDurationSeconds = recorder.currentTripDurationSeconds
    }

    func searchPlaces(keyword: String) async -> [DestinationPlace] {
        let near = locationManager.lastLocation.map {
            (lat: $0.coordinate.latitude, lon: $0.coordinate.longitude)
        }
        let result = await PlaceSearch.searchCombined(
            keyword: keyword, kakaoKey: kakaoKey, googleKey: googlePlacesKey, near: near)
        destinationStatus = result.status
        return result.places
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
        // 전송 중에 자동 전환과 버튼이 겹쳐 두 번 보내면 routeIndex가 건너뛰어
        // 엉뚱한 목적지가 나가므로, 보내는 중이면 무시한다.
        guard hasActiveRoute, !isSendingDestination else { return }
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
        guard isSendable(stop.place) else {
            // 이름·주소·좌표가 빈 목적지를 보내면 차가 주소 검색을 다시 해
            // A·B·C·D 후보 목록을 띄우므로 여기서 막는다.
            destinationStatus = "\(stop.place.name) 주소·좌표가 비어 있어 전송하지 않았어요"
            service.onLog?("목적지 전송 건너뜀: 주소·좌표 비어 있음 · \(stop.place.name) · \(stop.place.address)")
            return
        }
        service.saveVIN(vin)
        isSendingDestination = true
        destinationStatus = "\(stop.place.name) 전송 중..."
        updateActiveRouteText()
        Task {
            do {
                let place = placeWithCachedID(stop.place)
                let usedPlaceId = try await service.sendDestination(
                    vin: vin, place: place, variant: preferredDestinationVariant,
                    googlePlacesKey: googlePlacesKey)
                cachePlaceID(usedPlaceId, for: place)
                recordSend(stop: stop, index: index, total: total, googlePlaceId: usedPlaceId)
                #if canImport(ActivityKit)
                LiveActivityManager.shared.start(destination: stop.place.name,
                                                 sample: lastSample, reason: "목적지 전송")
                #endif
                PiPManager.shared.prepareIfEnabled()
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

    private func recordSend(stop: StopDraft, index: Int, total: Int, googlePlaceId: String? = nil) {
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
            clientName: stop.effectiveClientName,
            googlePlaceId: googlePlaceId
        )
        sendRecords.append(record)
        Self.saveSendRecords(sendRecords)
    }

    var sendRecordsDescending: [SendRecord] {
        sendRecords.sorted { $0.sentAt > $1.sentAt }
    }

    /// 최근 전송 목록용. 집/회사는 처음부터 넣지 않는다.
    /// (차계부 자동 연결용 내부 전송 기록은 그대로 유지한다.)
    var recentSendRecords: [SendRecord] {
        sendRecordsDescending.filter { $0.kind == .place }
    }

    func deleteSendRecord(id: UUID) {
        sendRecords.removeAll { $0.id == id }
        Self.saveSendRecords(sendRecords)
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

    func setPreferredDestinationVariant(_ variant: TeslaBLEService.DestinationVariant) {
        preferredDestinationVariant = variant
        UserDefaults.standard.set(variant.rawValue, forKey: "preferredDestinationVariant")
        UserDefaults.standard.set(3, forKey: "preferredDestinationVariantVersion")
        destinationStatus = "기본 전송 형식을 저장했어요: \(variant.label)"
        service.onLog?("기본 목적지 전송 형식 저장: \(variant.label)")
    }

    func sendDestination(_ place: DestinationPlace, variant: TeslaBLEService.DestinationVariant) {
        guard vin.count == 17 else { destinationStatus = "VIN은 17자리여야 합니다"; return }
        guard isSendable(place) else {
            destinationStatus = "목적지 주소·좌표가 비어 있어 전송하지 않았어요"
            service.onLog?("목적지 전송 건너뜀: 주소·좌표 비어 있음 · \(place.name) · \(place.address)")
            return
        }
        service.saveVIN(vin)
        isSendingDestination = true
        destinationStatus = "전송 중..."
        Task {
            do {
                let placeWithID = placeWithCachedID(place)
                let usedPlaceId = try await service.sendDestination(vin: vin, place: placeWithID, variant: variant,
                                                  googlePlacesKey: googlePlacesKey)
                cachePlaceID(usedPlaceId, for: placeWithID)
                destinationStatus = "전송 완료. 차 화면에서 바로 경로가 설정되는지 확인하세요"
                #if canImport(ActivityKit)
                LiveActivityManager.shared.start(destination: place.name,
                                                 sample: lastSample, reason: "목적지 전송")
                #endif
                PiPManager.shared.prepareIfEnabled()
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
        backupAfterEdit(dateKey: nil)
    }

    var legsDescending: [TripLeg] {
        legs.sorted { $0.startAt > $1.startAt }
    }

    // MARK: - 구글 드라이브 자동 백업

    /// 주행 구간이 새로 확정되면 로그북에 반영하고,
    /// 구글 드라이브 연결 + 자동 백업 설정이 켜져 있으면 해당 월의 두 CSV를 백그라운드로 병합 업로드한다.
    private func handleFinalizedLeg(_ leg: TripLeg) {
        logbook.sync(appLegs: [leg], sends: sendRecords,
                     home: homePlace, company: companyPlace)
        appendLog("주행 구간 확정: \(String(format: "%.2f", leg.distanceKm))km")
        let ym = Self.yearMonth(for: leg.startAt)
        enqueueBackup(year: ym.year, month: ym.month, reason: "주행 확정")
    }

    /// 기록기(recorder)에 쌓인 앱 주행 구간 중 아직 로그북에 없는 구간을 모두 반영한다.
    func syncLogbookFromRecorder() {
        logbook.sync(appLegs: legs, sends: sendRecords,
                     home: homePlace, company: companyPlace)
    }

    /// 앱 시작·포그라운드 복귀 시 백업. 데이터 있는 모든 월을 대상으로 한다.
    func backupOnLaunch() {
        if let last = lastLaunchBackupAt, Date().timeIntervalSince(last) < 600 { return }
        lastLaunchBackupAt = Date()
        syncLogbookFromRecorder()
        // 백업 전에 외근 기록 병합을 한 번 더 보장한다(수동 초안 + 집 복귀 구간 등).
        logbook.autoRegisterAll()
        for ym in backupMonths() {
            enqueueBackup(year: ym.year, month: ym.month, reason: "앱 시작")
        }
    }

    /// 분류·수정·확정·삭제 직후 해당 월 백업.
    private func backupAfterEdit(dateKey: String?) {
        if let dateKey, dateKey.count >= 7,
           let year = Int(dateKey.prefix(4)),
           let month = Int(dateKey.dropFirst(5).prefix(2)) {
            enqueueBackup(year: year, month: month, reason: "분류·수정")
        } else {
            let ym = Self.yearMonth(for: Date())
            enqueueBackup(year: ym.year, month: ym.month, reason: "분류·수정")
        }
    }

    /// 구글 드라이브 연결 직후 드라이브로그/주행기록·차계부 폴더를 만들고
    /// 현재 월과 데이터가 있는 월의 CSV 두 개를 바로 만들어 올린다.
    func connectGoogleDrive() async {
        await driveSync.connect()
        guard driveSync.isConnected else { return }
        appendLog("구글 드라이브 연결 성공 - 백업 폴더/CSV 준비")
        syncLogbookFromRecorder()
        do {
            _ = try await driveSync.ensureBackupFolders()
        } catch {
            driveSync.statusText = "백업 폴더 준비 실패: \(error.localizedDescription)"
            appendLog("드라이브 폴더 준비 실패: \(error.localizedDescription)")
            return
        }
        for ym in backupMonths() {
            await uploadBackupMonth(year: ym.year, month: ym.month, reason: "연결 직후")
        }
    }

    /// 자동 백업 Task를 순서대로 실행해 같은 파일을 동시에 쓰지 않게 한다.
    private func enqueueBackup(year: Int, month: Int, reason: String) {
        guard DriveSettings.googleDriveAutoBackup else {
            driveSync.statusText = "백업 꺼짐: 설정에서 구글 드라이브 백업을 켜 주세요"
            appendLog("드라이브 백업 건너뜀(\(reason)): 자동 백업 설정 꺼짐")
            return
        }
        guard driveSync.isConnected else {
            driveSync.statusText = "백업 대기: 구글 드라이브 연결이 필요해요 (주행기록 탭에서 연결)"
            appendLog("드라이브 백업 건너뜀(\(reason)): 구글 드라이브 미연결")
            return
        }
        let previous = backupQueue
        backupQueue = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self else { return }
            await self.uploadBackupMonth(year: year, month: month, reason: reason)
        }
    }

    /// 해당 연/월의 주행기록 CSV(기존 행 보존 + 새 행 병합)와
    /// 차계부 엑셀(기존 파일/셀 값 보존 + 빈 날짜만 채움)을 드라이브에 저장한다.
    /// 실패해도 주행 기록/앱 동작은 막지 않고 statusText와 로그에만 남긴다.
    func uploadBackupMonth(year: Int, month: Int, reason: String) async {
        let csvName = logbook.monthlyCSVFileName(year: year, month: month)
        let xlsxName = logbook.monthlyLogbookFileName(year: year, month: month)
        do {
            let tripsResult = try await driveSync.mergeMonthlyCSV(
                fileName: csvName,
                data: Self.csvData(logbook.monthlyCSV(year: year, month: month)),
                folderName: GoogleDriveSync.tripsFolderName,
                keyColumns: ["시작 일시"]
            )
            let xlsxResult = try await uploadLogbookWorkbook(year: year, month: month, fileName: xlsxName)
            let time = DateFormatter()
            time.dateFormat = "HH:mm"
            driveSync.statusText = "백업 완료 \(time.string(from: Date())) · \(csvName) \(tripsResult.summary), \(xlsxName) \(xlsxResult)"
            appendLog("드라이브 백업(\(reason)) \(csvName)/\(xlsxName): "
                + "주행기록 \(tripsResult.summary), 차계부 \(xlsxResult)")
        } catch {
            driveSync.statusText = "드라이브 백업 실패: \(error.localizedDescription)"
            appendLog("드라이브 백업 실패(\(reason)) \(csvName)/\(xlsxName): \(error.localizedDescription)")
        }
    }

    /// 차계부 엑셀을 만든다. 드라이브에 같은 달 파일이 있으면 그 파일을 양식으로 써서
    /// 기존 시트/셀 값을 보존한 채 비어 있는 날짜 행만 채우고, 없으면 앱 번들 양식으로 새로 만든다.
    private func uploadLogbookWorkbook(year: Int, month: Int, fileName: String) async throws -> String {
        let existing = try await driveSync.downloadBackupFile(
            fileName: fileName, folderName: GoogleDriveSync.logbookFolderName)
        let templateData: Data
        if let existing {
            templateData = existing
        } else {
            guard let templateURL = Bundle.main.url(forResource: "logbook-template", withExtension: "xlsx"),
                  let bundled = try? Data(contentsOf: templateURL) else {
                throw GoogleDriveSyncError.invalidInput("엑셀 양식 파일을 찾지 못했습니다.")
            }
            templateData = bundled
        }
        let rows = logbook.dayLogs(year: year, month: month).map { dayLog -> WorkbookDayRow in
            let day = Int(dayLog.dateKey.split(separator: "-").last ?? "") ?? 1
            return WorkbookDayRow(day: day, departure: dayLog.departure,
                                  clients: dayLog.clients, clientKm: dayLog.clientKm,
                                  destName: dayLog.destName, destKm: dayLog.destKm)
        }
        let workbook = try LogbookWorkbook.makeWorkbook(template: templateData,
                                                        year: year, month: month, rows: rows)
        if let existing, existing == workbook {
            driveSync.statusText = "\(GoogleDriveSync.rootFolderName)/\(GoogleDriveSync.logbookFolderName)/\(fileName) 변경 없음"
            return "변경 없음"
        }
        try await driveSync.uploadBackupFile(fileName: fileName, data: workbook,
                                             folderName: GoogleDriveSync.logbookFolderName,
                                             mimeType: GoogleDriveSync.xlsxMimeType)
        return existing == nil ? "새로 저장" : "기존 값 보존 후 업데이트"
    }

    /// 현재 월과 로그북에 데이터가 있는 월 목록(오름차순).
    private func backupMonths() -> [(year: Int, month: Int)] {
        var keys = Set<String>()
        for leg in logbook.legs { keys.insert(String(leg.dateKey.prefix(7))) }
        for dayLog in logbook.dayLogs { keys.insert(String(dayLog.dateKey.prefix(7))) }
        keys.insert(Self.monthKey(for: Date()))
        return keys.compactMap { key -> (year: Int, month: Int)? in
            let parts = key.split(separator: "-")
            guard parts.count == 2,
                  let year = Int(parts[0]), let month = Int(parts[1]) else { return nil }
            return (year, month)
        }.sorted { ($0.year, $0.month) < ($1.year, $1.month) }
    }

    private static func yearMonth(for date: Date) -> (year: Int, month: Int) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Seoul") ?? .current
        let components = calendar.dateComponents([.year, .month], from: date)
        return (components.year ?? 2000, components.month ?? 1)
    }

    private static func monthKey(for date: Date) -> String {
        let ym = yearMonth(for: date)
        return String(format: "%04d-%02d", ym.year, ym.month)
    }

    private static func csvData(_ csv: String) -> Data {
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data(csv.utf8))
        return data
    }

    private func appendLog(_ message: String) {
        logStore.add(message)
        logText = logStore.text
    }

}
