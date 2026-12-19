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
    /// 진행 중인 구간의 실시간 평균 전비(Wh/km). 거리가 짧거나 power가 없으면 nil.
    @Published var activeTripAverageWhPerKm: Double?
    @Published var lastSample: VehicleSample?
    /// BLE 샘플이 최근(12초 이내)에 들어왔는지. 상단 '연결됨' 배지와 PiP 주행 판단에 쓴다.
    /// 샘플 수신 때와 1초 타이머에서 갱신한다.
    @Published private(set) var isBLESampleFresh = false
    private static let sampleFreshSeconds: TimeInterval = 12
    /// 폰 GPS 최신 위치. BLE 샘플이 멈춰도 경로안내·지도 현위치가 이어지게 화면이 본다.
    @Published var lastPhoneLocation: CLLocation?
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

    /// 사용자가 방금 '기록 중지'를 눌렀을 때, 이 시간 동안은 자동 시작을 건너뛰다.
    /// (앱이 강제 종료되면 초기화되는 메모리 값이라 충분하다.)
    private var autoStartSuppressedUntil: Date?
    private static let autoStartSuppression: TimeInterval = 10 * 60

    private func saveSetting(_ value: String, _ key: String) {
        UserDefaults.standard.set(value, forKey: key)
    }

    // 진행 중 경로 상태. 경유지 자동 전환 거리(기본 2km, 설정 2~10km)에 쓴다.
    // 앱이 재시작돼도 자동 전환이 이어지도록 UserDefaults에 저장한다.
    // (기존에는 메모리 값이라 앱을 다시 열면 경로가 사라져 자동 전환이 안 됐다.)
    private var routeStops: [StopDraft] = []
    private var routeIndex = 0
    private var routePurpose: TripPurpose = .business
    private var routeAutoSwitch = true
    /// 경로 시작 시 설정한 자동 전환 거리(m). 기본 2km.
    private var routeAutoSwitchMeters: Double = 2000
    private var routeGroupId = UUID()
    /// 현재 정차지 전송이 성공했는지. 실패하면 자동 재시도하고,
    /// 성공 전에는 다음 목적지로 넘어가지 않는다.
    private var routeCurrentSent = false
    /// 전송 세대. 새 경로를 보내거나 취소하면 올라가서, 늦게 끝난 옛 전송
    /// (경유지 재시도 등)이 새 목적지 기록·상태를 덮지 못하게 한다.
    private var routeGeneration = 0
    private var lastRouteSendAttemptAt: Date?
    private var lastAutoSwitchDiagLogAt: Date?
    var hasActiveRoute: Bool { !routeStops.isEmpty && routeIndex < routeStops.count - 1 }

    /// 경유지 자동 전환이 꺼진 '일괄 전송' 모드인가(0.7.111).
    /// 경유지+최종 목적지를 한 번의 BLE(field 90)로 보내고, 도착하면 차량 재전송 없이
    /// 앱 안내(routeIndex)만 다음 정차지로 넘긴다. 경유지가 없으면 단일 전송과 같아 false.
    var isBatchRoute: Bool { routeStops.count > 1 && !routeAutoSwitch }
    /// 진행 중 경로가 일괄 전송 모드인지(화면 버튼·문구용).
    var activeRouteIsBatch: Bool { hasActiveRoute && !routeAutoSwitch }
    /// 일괄 전송 모드에서 현재 정차지에 이 거리(m) 이내로 들어오면 다음 정차지로 앱 안내를 넘긴다.
    private static let batchWaypointArrivalMeters: Double = 150

    /// PiP 자동 표시 기준이 되는 '설정된 경로' — 경유 경로 진행 중, 전송 재시도 중,
    /// 앱 길안내(경로)가 살아 있음, 또는 목적지 전송 직후 길찾기 준비 중이면 true.
    /// 경로가 없으면 주행 중이어도 PiP를 띄우지 않는다.
    var hasActivePiPRoute: Bool {
        if hasActiveRoute || isSendingDestination { return true }
        if !routeStops.isEmpty && !routeCurrentSent { return true }
        if RouteGuideService.shared.guide != nil { return true }
        if let latest = sendRecordsDescending.first,
           Date().timeIntervalSince(latest.sentAt) < 60 { return true }
        return false
    }

    /// 경로 유무를 PiPManager에 반영한다(주행 중 경로가 생기면 무장, 없어지면 즉시 내림).
    private func syncPiPRouteActive() {
        PiPManager.shared.updateRouteActive(hasActivePiPRoute)
    }

    /// 1초 타이머용 폰 GPS 속도(m/s). 최근 30초 안의 유효한 위치가 없으면 nil.
    private func currentPhoneSpeedMps(now: Date = Date()) -> Double? {
        guard let location = lastPhoneLocation,
              now.timeIntervalSince(location.timestamp) < 30,
              location.speed >= 0 else { return nil }
        return location.speed
    }

    /// BLE 샘플 신선도(최근 12초 이내 수신)를 갱신한다.
    private func refreshSampleFreshness(now: Date = Date()) {
        let fresh = lastSampleAt.map { now.timeIntervalSince($0) < Self.sampleFreshSeconds } ?? false
        if isBLESampleFresh != fresh { isBLESampleFresh = fresh }
    }

    private struct PersistedRoute: Codable {
        var stops: [StopDraft]
        var index: Int
        var purpose: TripPurpose
        var autoSwitch: Bool
        /// 자동 전환 거리(km). 구버전 저장값에는 없을 수 있어 옵셔널(기본 2km).
        var autoSwitchKm: Double?
        var groupId: UUID
        var currentSent: Bool
        var savedAt: Date
    }
    private static let routeStateKey = "activeRouteState"

    private func saveRouteState() {
        guard !routeStops.isEmpty else {
            UserDefaults.standard.removeObject(forKey: Self.routeStateKey)
            return
        }
        let state = PersistedRoute(stops: routeStops, index: routeIndex,
                                   purpose: routePurpose, autoSwitch: routeAutoSwitch,
                                   autoSwitchKm: routeAutoSwitchMeters / 1000,
                                   groupId: routeGroupId, currentSent: routeCurrentSent,
                                   savedAt: Date())
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: Self.routeStateKey)
        }
    }

    private func restoreRouteState() {
        guard let data = UserDefaults.standard.data(forKey: Self.routeStateKey),
              let state = try? JSONDecoder().decode(PersistedRoute.self, from: data),
              !state.stops.isEmpty, state.index < state.stops.count,
              Date().timeIntervalSince(state.savedAt) < 24 * 3600 else { return }
        // 도착 확정·안내 종료된 그룹의 저장 경로는 복원하지 않는다.
        // (집 도착 뒤 앱을 다시 열면 옛 경유지가 안내 대기 중으로 되살아나던 문제)
        // 단, 경유지 도착 래치만으로는 최종 목적지 자동 전환을 막지 않도록
        // 마지막 정차지인 경우에만 버린다. 안내 종료는 사용자가 끝낸 것이라 무조건 버린다.
        let defaults = UserDefaults.standard
        let arrivedGroup = defaults.string(forKey: "guidanceArrivedGroupId") ?? ""
        let endedGroup = defaults.string(forKey: "guidanceEndedGroupId") ?? ""
        if endedGroup == state.groupId.uuidString
            || (arrivedGroup == state.groupId.uuidString && state.index >= state.stops.count - 1) {
            defaults.removeObject(forKey: Self.routeStateKey)
            appendLog("진단: 도착·종료된 저장 경유 경로 버림")
            return
        }
        routeStops = state.stops
        routeIndex = state.index
        routePurpose = state.purpose
        routeAutoSwitch = state.autoSwitch
        routeAutoSwitchMeters = (state.autoSwitchKm ?? 2) * 1000
        routeGroupId = state.groupId
        routeCurrentSent = state.currentSent
        updateActiveRouteText()
        startLocationForDestination()
        startLiveTicker()
        syncPiPRouteActive()
        appendLog("진단: 저장된 경유 경로 복원 · \(routeIndex + 1)/\(routeStops.count) · 자동전환=\(routeAutoSwitch) · 현재전송됨=\(routeCurrentSent)")
        if let location = locationManager.lastLocation {
            checkAutoSwitch(location: location, source: "복원")
        }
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
    private var liveTickerTask: Task<Void, Never>?
    private var lastSampleStaleLogAt: Date?
    private var lastSampleAt: Date?
    private var lastLaunchBackupAt: Date?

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

        // 로그북·드라이브 상태가 바뀌면 이 모델을 보고 있는 화면도 다시 그린다.
        logbook.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        driveSync.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        recorder.onLog = { [weak self] message in self?.appendLog(message) }
        KakaoSafetyService.shared.onLog = { [weak self] message in self?.appendLog(message) }
        SpeedCameraService.shared.onLog = { [weak self] message in self?.appendLog(message) }
        RouteGuideService.shared.onLog = { [weak self] message in self?.appendLog(message) }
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
            // 늦게 도착한 옛 샘플이 최신 화면·구간 값을 되돌리지 않게 버린다.
            // 누적거리는 뒤로 갈 수 없으므로, 눈에 띄게 줄어든 샘플도 옛 응답으로 본다.
            if let last = self.lastSample {
                let outOfOrder = sample.date <= last.date
                let odometerRegressed = (sample.odometerKm ?? .infinity) < (last.odometerKm ?? -.infinity) - 0.05
                if outOfOrder || odometerRegressed {
                    if self.lastSampleStaleLogAt.map({ Date().timeIntervalSince($0) > 30 }) ?? true {
                        self.lastSampleStaleLogAt = Date()
                        self.appendLog("진단: 옛 BLE 샘플 버림 · 순서역행=\(outOfOrder) 누적거리역행=\(odometerRegressed)")
                    }
                    return
                }
            }
            if let last = self.lastSampleAt {
                let gap = sample.date.timeIntervalSince(last)
                if gap > 10 {
                    self.appendLog("진단: BLE 샘플 공백 \(Int(gap))초 후 재개 (기어 \(sample.gear.label))")
                }
            }
            self.lastSampleAt = sample.date
            self.refreshSampleFreshness(now: Date())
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
            // 표시 보장 2중 캐시: 서비스 캐시를 우회한 샘플(재연결 직후 등)이 와도
            // 직전 기어·누적거리를 유지해 화면에서 사라지지 않게 한다.
            if sample.gear == .unknown, let lastGear = self.lastSample?.gear {
                sample.gear = lastGear
            }
            if sample.odometerKm == nil {
                sample.odometerKm = self.lastSample?.odometerKm
            }
            // 배터리·주행가능 값이 빠진 샘플(chargeState 누락 등)이 와도 직전 유효값을 유지해
            // 계기판 배터리·주행가능이 '-'로 깜빡이지 않게 한다(0.7.111).
            if sample.batteryPercent == nil {
                sample.batteryPercent = self.lastSample?.batteryPercent
            }
            if sample.rangeKm == nil {
                sample.rangeKm = self.lastSample?.rangeKm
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
            // 폰 위치 콜백이 백그라운드에서 멈춰도 BLE 샘플 위치로 자동 전환을 판정한다.
            if let lat = sample.latitude, let lon = sample.longitude {
                self.checkAutoSwitch(
                    location: CLLocation(latitude: lat, longitude: lon), source: "BLE샘플")
            }
            // PiP 왼쪽 기어 배지·하단 정보 바(배터리/이번 구간)에 쓸 공유 상태.
            DriveLiveState.shared.updateGear(sample.gear)
            DriveLiveState.shared.updateBattery(sample.batteryPercent)
            DriveLiveState.shared.updateActiveTripDistance(
                self.isRecordingTrip ? self.activeTripDistanceKm : nil)
            // PiP 자동 표시는 주행 중이고 설정된 경로가 있을 때만: 경로 유무를 먼저 반영하고
            // 주행 상태(기어 D·R 또는 구간 기록 중)를 갱신한다.
            self.syncPiPRouteActive()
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
        locationManager.onLocation = { [weak self] location in
            Task { @MainActor in
                guard let self else { return }
                self.lastPhoneLocation = location
                DriveLiveState.shared.updateGPSSpeed(
                    metersPerSecond: location.speed,
                    horizontalAccuracy: location.horizontalAccuracy,
                    speedAccuracy: location.speedAccuracy)
                // BLE 샘플이 멈춰도 이번 구간 거리·단속 안내가 폰 GPS로 이어지게 한다.
                self.recorder.accumulatePhoneLocation(location)
                self.isRecordingTrip = self.recorder.isRecording
                self.refreshActiveTrip()
                if self.isRecordingTrip {
                    DriveLiveState.shared.updateActiveTripDistance(self.activeTripDistanceKm)
                }
                if location.horizontalAccuracy >= 0, location.horizontalAccuracy <= 100 {
                    KakaoSafetyService.shared.startIfNeeded(nativeKey: self.kakaoNativeKey)
                    // 단속 음성 필터(경로선 이탈 판정)가 KNSDK 현위치(KATEC)와 짝지어 쓸 폰 GPS 좌표.
                    ActiveRouteSafetyFilter.shared.updatePosition(
                        lat: location.coordinate.latitude, lon: location.coordinate.longitude)
                    SpeedLimitService.shared.update(lat: location.coordinate.latitude,
                                                    lon: location.coordinate.longitude)
                    SpeedCameraService.shared.update(
                        lat: location.coordinate.latitude, lon: location.coordinate.longitude,
                        speedKmh: DriveLiveState.shared.displaySpeedKmh,
                        roadLimitKmh: SpeedLimitService.shared.limitKmh)
                }
                self.checkAutoSwitch(location: location, source: "폰GPS")
            }
        }
        vehicleName = UserDefaults.standard.string(forKey: "vehicleName") ?? vehicleName
        batteryCapacityText = UserDefaults.standard.string(forKey: "batteryCapacity") ?? ""
        recorder.vehicleName = vehicleName
        restoreRouteState()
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
        startLiveTicker()
        service.startLogging(vin: vin)
        isLogging = true
        autoStartSuppressedUntil = nil
    }

    /// 기록 중지. 바로 다시 자동 시작되지 않도록 잠깐 억제한다.
    /// - Parameter suppressAutoStart: 차와 멀어져 자동으로 멈출 때는 false — 돌아와 앱을 열면 다시 연결되게.
    private func stopLogging(suppressAutoStart: Bool = true) {
        liveTickerTask?.cancel()
        liveTickerTask = nil
        service.stopLogging()
        locationManager.stop()
        if let leg = recorder.finishCurrentTrip() {
            legs = recorder.legs
            handleFinalizedLeg(leg)
        }
        isRecordingTrip = false
        refreshActiveTrip()
        DriveLiveState.shared.updateActiveTripDistance(nil)
        // 기록을 멈췄으면 자동 PiP도 내린다.
        PiPManager.shared.updateDriving(false)
        syncPiPRouteActive()
        isLogging = false
        if isBLESampleFresh { isBLESampleFresh = false }
        if hasActiveRoute || (!routeStops.isEmpty && !routeCurrentSent) { startLiveTicker() }
        UserDefaults.standard.set(false, forKey: "wasLogging")
        if suppressAutoStart {
            autoStartSuppressedUntil = Date().addingTimeInterval(Self.autoStartSuppression)
        }
    }

    /// BLE 샘플 도착과 무관하게 1초마다 주행 시간·구간 거리를 다시 계산하고,
    /// 샘플이 오래 끊기면 진단 로그를 남긴다(경로안내 멈춤 원인 추적용).
    /// 주차 60초 경과·BLE 공백 60초+정지 상태에서는 새 샘플 없이도 구간을 마감하고,
    /// 차와 120초 이상 멀어졌으면 백그라운드 로깅·카카오 단속 안내를 자동으로 멈춘다.
    private func startLiveTicker() {
        liveTickerTask?.cancel()
        liveTickerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.isLogging || self.hasActiveRoute
                        || (!self.routeStops.isEmpty && !self.routeCurrentSent) else { continue }
                // 위치 콜백이 끊겨도 1초마다 마지막 폰 위치로 자동 전환을 다시 판정한다.
                if let location = self.lastPhoneLocation,
                   Date().timeIntervalSince(location.timestamp) < 30 {
                    self.checkAutoSwitch(location: location, source: "타이머")
                }
                self.retryUnsentRouteStopIfNeeded()
                // BLE 샘플 신선도(연결 배지)와 PiP용 경로 유무를 1초마다 반영한다.
                self.refreshSampleFreshness()
                self.syncPiPRouteActive()
                guard self.isLogging else { continue }

                let now = Date()
                let phoneSpeed = self.currentPhoneSpeedMps(now: now)
                // 주차 60초 경과 또는 BLE 공백 60초 + 폰 GPS 정지/도보이면 새 샘플 없이도 구간 마감.
                if let leg = self.recorder.finishIfParkedOrStale(now: now, phoneSpeedMps: phoneSpeed) {
                    self.legs = self.recorder.legs
                    self.handleFinalizedLeg(leg)
                }
                self.isRecordingTrip = self.recorder.isRecording
                self.refreshActiveTrip()
                if self.isRecordingTrip {
                    DriveLiveState.shared.updateActiveTripDistance(self.activeTripDistanceKm)
                } else {
                    DriveLiveState.shared.updateActiveTripDistance(nil)
                }
                // PiP 주행 상태도 신선한 BLE 기어·기록 여부로 다시 맞춘다(끊긴 옛 기어 D로
                // 무한정 '주행 중'을 유지하지 않게).
                let gearDriving = self.isBLESampleFresh
                    && (self.lastSample?.gear.isDriving ?? false)
                PiPManager.shared.updateDriving(gearDriving || self.recorder.isRecording)

                if let last = self.lastSampleAt {
                    let stale = now.timeIntervalSince(last)
                    if stale > 10,
                       self.lastSampleStaleLogAt.map({ now.timeIntervalSince($0) > 30 }) ?? true {
                        self.lastSampleStaleLogAt = now
                        self.appendLog("진단: BLE 샘플 \(Int(stale))초째 없음 · 폰 GPS로 안내/구간 갱신 중 · 기록중=\(self.recorder.isRecording)")
                    }
                    // 차와 완전히 멀어짐: 120초 이상 BLE 샘플 없음 + 구간 기록 끝 + 경로 없음 +
                    // 주행 속도 없음. 이때만 백그라운드 로깅과 카카오 단속 안내를 자동 종료한다.
                    if stale >= 120, !self.recorder.isRecording,
                       !self.hasActivePiPRoute, (phoneSpeed ?? 0) < 1.5 {
                        self.appendLog("진단: BLE \(Int(stale))초째 없음·구간 종료·경로 없음 — 자동 기록 중지")
                        KakaoSafetyService.shared.stop()
                        self.stopLogging(suppressAutoStart: false)
                        continue
                    }
                }
            }
        }
    }

    /// 진행 중 구간의 실시간 거리·시간을 화면에 반영한다.
    /// 기록이 끝났으면 0으로 되돌려 다음 구간 전까지 빈 값이 남지 않게 한다.
    private func refreshActiveTrip() {
        guard recorder.isRecording else {
            if activeTripDistanceKm != 0 { activeTripDistanceKm = 0 }
            if activeTripDurationSeconds != 0 { activeTripDurationSeconds = 0 }
            if activeTripAverageWhPerKm != nil { activeTripAverageWhPerKm = nil }
            return
        }
        // 같은 구간 안에서는 거리가 뒤로 튀지 않게 단조 증가로 유지한다(옛 샘플·GPS 흔들림 차단).
        activeTripDistanceKm = max(activeTripDistanceKm, recorder.currentTripDistanceKm)
        activeTripDurationSeconds = recorder.currentTripDurationSeconds
        activeTripAverageWhPerKm = recorder.currentTripAverageWhPerKm
    }

    func searchPlaces(keyword: String) async -> [DestinationPlace] {
        let near = locationManager.lastLocation.map {
            (lat: $0.coordinate.latitude, lon: $0.coordinate.longitude)
        }
        let key = kakaoKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            destinationStatus = "설정에서 카카오 REST 키를 먼저 넣어 주세요"
            return []
        }
        do {
            let places = try await KakaoPlaceSearch.search(keyword: keyword, apiKey: key, near: near)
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

    /// 경유지 + 최종 목적지 전송.
    /// - 자동 전환 켜짐: 첫 정차지를 지금 보내고 나머지는 autoSwitchKm km 전에 자동 전송한다.
    /// - 자동 전환 꺼짐(일괄 모드): 경유지+최종 목적지를 한 번에 보내고, 도착 시 앱 안내만 넘긴다.
    func sendRoute(waypoints: [StopDraft], final: StopDraft,
                   purpose: TripPurpose, autoSwitch: Bool,
                   autoSwitchKm: Double = DriveSettings.waypointAutoSwitchKm) {
        routeGeneration += 1
        routeStops = waypoints + [final]
        routeIndex = 0
        routePurpose = purpose
        routeAutoSwitch = autoSwitch
        routeAutoSwitchMeters = min(max(autoSwitchKm, 2), 10) * 1000
        routeGroupId = UUID()
        routeCurrentSent = false
        lastRouteSendAttemptAt = nil
        saveRouteState()
        startLocationForDestination()
        startLiveTicker()
        syncPiPRouteActive()
        appendLog("진단: 경유 경로 시작 · 정차지 \(routeStops.count)개 · 자동전환=\(autoSwitch) (\(Self.kmText(routeAutoSwitchMeters)) 전)\(isBatchRoute ? " · 일괄 전송" : "")")
        if isBatchRoute {
            sendBatchStops()
        } else {
            sendCurrentStop()
        }
    }

    func sendNextStop() {
        // 전송 중에 자동 전환과 버튼이 겹쳐 두 번 보내면 routeIndex가 건너뛰어
        // 엉뚱한 목적지가 나가므로, 보내는 중이면 무시한다.
        guard hasActiveRoute, !isSendingDestination else { return }
        routeIndex += 1
        if isBatchRoute {
            // 일괄 전송 모드: 차에는 이미 경유지+최종 목적지가 모두 들어가 있다.
            // BLE 재전송 없이 앱 안내와 상태만 다음 정차지로 바로 넘긴다.
            routeCurrentSent = true
            saveRouteState()
            recordSend(stop: routeStops[routeIndex], index: routeIndex, total: routeStops.count)
            updateActiveRouteText()
            syncPiPRouteActive()
            destinationStatus = "\(routeStops[routeIndex].place.name) 안내로 전환했어요 (차량 경로는 그대로)"
            service.onLog?("일괄 전송 모드: 버튼으로 앱 안내만 \(routeIndex + 1)/\(routeStops.count) \(routeStops[routeIndex].place.name)(으)로 전환")
            return
        }
        routeCurrentSent = false
        saveRouteState()
        syncPiPRouteActive()
        sendCurrentStop()
    }

    /// 도착 확정·안내 종료 때 저장된 경유 경로까지 지운다.
    /// 메모리 상태만 접으면 앱 재실행 때 restoreRouteState가 옛 경유지를 되살린다.
    func clearPersistedRouteState(reason: String) {
        let hadRoute = !routeStops.isEmpty
            || UserDefaults.standard.data(forKey: Self.routeStateKey) != nil
        routeGeneration += 1
        routeStops = []
        routeIndex = 0
        routeCurrentSent = false
        lastRouteSendAttemptAt = nil
        activeRouteText = ""
        saveRouteState()
        syncPiPRouteActive()
        if hadRoute {
            appendLog("진단: 저장된 경유 경로 삭제 · \(reason)")
        }
    }

    func cancelRoute() {
        routeGeneration += 1
        isSendingDestination = false
        routeStops = []
        routeIndex = 0
        routeCurrentSent = false
        saveRouteState()
        activeRouteText = ""
        syncPiPRouteActive()
        destinationStatus = "경로를 취소했어요"
    }

    private func sendCurrentStop() {
        guard routeIndex < routeStops.count else { return }
        let stop = routeStops[routeIndex]
        let index = routeIndex
        let total = routeStops.count
        guard vin.count == 17 else {
            lastRouteSendAttemptAt = Date()
            destinationStatus = "VIN은 17자리여야 합니다"; return
        }
        guard isSendable(stop.place) else {
            // 이름·주소·좌표가 빈 목적지를 보내면 차가 주소 검색을 다시 해
            // A·B·C·D 후보 목록을 띄우므로 여기서 막는다.
            lastRouteSendAttemptAt = Date()
            destinationStatus = "\(stop.place.name) 주소·좌표가 비어 있어 전송하지 않았어요"
            service.onLog?("목적지 전송 건너뜀: 주소·좌표 비어 있음 · \(stop.place.name) · \(stop.place.address)")
            return
        }
        service.saveVIN(vin)
        lastRouteSendAttemptAt = Date()
        let generation = routeGeneration
        isSendingDestination = true
        destinationStatus = "\(stop.place.name) 전송 중..."
        updateActiveRouteText()
        Task {
            do {
                try await service.sendDestination(vin: vin, place: stop.place)
                // 그 사이 새 목적지를 보냈으면 옛 전송 완료가 새 상태를 덮지 않는다.
                guard generation == routeGeneration else { return }
                routeCurrentSent = true
                saveRouteState()
                recordSend(stop: stop, index: index, total: total)
                #if canImport(ActivityKit)
                LiveActivityManager.shared.start(destination: stop.place.name,
                                                 sample: lastSample, reason: "목적지 전송")
                #endif
                self.syncPiPRouteActive()
                PiPManager.shared.prepareIfEnabled()
                if index < total - 1 {
                    destinationStatus = routeAutoSwitch
                        ? "\(stop.place.name) 전송 완료. \(Self.kmText(routeAutoSwitchMeters)) 전에 다음 목적지를 자동 전송해요"
                        : "\(stop.place.name) 전송 완료."
                } else {
                    destinationStatus = "\(stop.place.name) 전송 완료"
                    routeStops = []
                    routeIndex = 0
                    routeCurrentSent = false
                    saveRouteState()
                    activeRouteText = ""
                }
            } catch {
                guard generation == routeGeneration else { return }
                // 실패해도 경로를 버리지 않는다. 타이머가 20초 간격으로 현재 정차지를
                // 다시 보내므로, 자동 전환 전송이 한 번 실패해도 다음 목적지가 나간다.
                routeCurrentSent = false
                saveRouteState()
                destinationStatus = "전송 실패(자동 재시도 예정): \(error.localizedDescription)"
                service.onLog?("목적지 BLE 전송 실패: \(error.localizedDescription) · 20초 후 재시도")
            }
            isSendingDestination = false
            updateActiveRouteText()
            self.syncPiPRouteActive()
        }
    }

    /// 경유지 자동 전환이 꺼져 있을 때 routeStops 전체(경유지 + 최종 목적지)를
    /// field 90 `waypoints` 한 문자열로 묶어 차에 한 번에 보낸다(0.7.111).
    /// 첫 정차지의 전송 기록만 남기고, 앱 안내는 기존처럼 그룹의 stopIndex로
    /// 현재 정차지를 따라간다. 도착하면 checkAutoSwitch가 앱 안내만 다음 정차지로 넘긴다.
    private func sendBatchStops() {
        guard !routeStops.isEmpty else { return }
        let stops = routeStops
        let total = stops.count
        guard vin.count == 17 else {
            lastRouteSendAttemptAt = Date()
            destinationStatus = "VIN은 17자리여야 합니다"; return
        }
        if let invalid = stops.first(where: { !isSendable($0.place) }) {
            lastRouteSendAttemptAt = Date()
            destinationStatus = "\(invalid.place.name) 주소·좌표가 비어 있어 전송하지 않았어요"
            service.onLog?("목적지 일괄 전송 건너뜀: 주소·좌표 비어 있음 · \(invalid.place.name) · \(invalid.place.address)")
            return
        }
        service.saveVIN(vin)
        lastRouteSendAttemptAt = Date()
        let generation = routeGeneration
        isSendingDestination = true
        destinationStatus = "경유지 \(total - 1)곳+최종 목적지 일괄 전송 중..."
        updateActiveRouteText()
        Task {
            do {
                try await service.sendDestinations(vin: vin, places: stops.map(\.place))
                guard generation == routeGeneration else { return }
                routeCurrentSent = true
                saveRouteState()
                recordSend(stop: stops[0], index: 0, total: total)
                #if canImport(ActivityKit)
                LiveActivityManager.shared.start(destination: stops[0].place.name,
                                                 sample: lastSample, reason: "목적지 일괄 전송")
                #endif
                self.syncPiPRouteActive()
                PiPManager.shared.prepareIfEnabled()
                destinationStatus = "경유지 \(total - 1)곳과 최종 목적지를 한 번에 전송했어요. \(stops[0].place.name) 도착하면 다음 목적지 안내로 자동 전환돼요"
            } catch {
                guard generation == routeGeneration else { return }
                routeCurrentSent = false
                saveRouteState()
                destinationStatus = "전송 실패(자동 재시도 예정): \(error.localizedDescription)"
                service.onLog?("목적지 BLE 일괄 전송 실패: \(error.localizedDescription) · 20초 후 재시도")
            }
            isSendingDestination = false
            updateActiveRouteText()
            self.syncPiPRouteActive()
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
        text += routeAutoSwitch ? " · \(Self.kmText(routeAutoSwitchMeters)) 전 자동 전환" : " · 일괄 전송(도착 시 자동 전환)"
        activeRouteText = text
    }

    /// 현재 경유지 설정 거리(routeAutoSwitchMeters) 이내면 다음 목적지를 자동 전송한다.
    /// 폰 GPS 콜백·BLE 샘플·1초 타이머 세 경로에서 모두 호출돼,
    /// 어느 한쪽이 멈춰도(BLE 공백, 백그라운드 위치 정지) 판정이 이어진다.
    /// 일괄 전송 모드(자동 전환 꺼짐)에서는 BLE 재전송 없이 앱 안내만 다음 정차지로 넘긴다.
    private func checkAutoSwitch(location: CLLocation, source: String) {
        guard hasActiveRoute else { return }
        let current = routeStops[routeIndex]
        let meters = location.distance(from: CLLocation(
            latitude: current.place.latitude, longitude: current.place.longitude))
        updateActiveRouteText()
        // 3km 안쪽부터는 판정 상태를 30초 간격으로 남겨, 안 됐을 때 원인을 볼 수 있게 한다.
        if meters <= 3000,
           lastAutoSwitchDiagLogAt.map({ Date().timeIntervalSince($0) > 30 }) ?? true {
            lastAutoSwitchDiagLogAt = Date()
            appendLog("진단: 경유 자동전환 판정 · 경유지까지 \(Int(meters))m · 출처=\(source) · 자동=\(routeAutoSwitch) · 전송중=\(isSendingDestination) · 현재전송됨=\(routeCurrentSent) · 정확도=\(Int(location.horizontalAccuracy))m")
        }
        guard routeCurrentSent, !isSendingDestination else { return }
        // 정확도가 너무 낮으면 엉뚱한 위치로 조기 전환할 수 있어 건너뛴다.
        if location.horizontalAccuracy > 200 { return }
        if !routeAutoSwitch {
            // 일괄 전송 모드: 현재 정차지 150m 이내 진입 시 차량에 다시 보내지 않고
            // 앱 routeIndex만 다음 정차지로 넘겨 TBT·단속 안내·상태 표시를 차량 내비와 맞춘다.
            if meters <= Self.batchWaypointArrivalMeters {
                advanceBatchStop(meters: meters, source: source)
            }
            return
        }
        if meters <= routeAutoSwitchMeters {
            service.onLog?("경유지 \(Self.kmText(routeAutoSwitchMeters)) 이내 (\(Int(meters))m · \(source)), 다음 목적지 자동 전송")
            sendNextStop()
        }
    }

    /// 일괄 전송 모드에서 경유지 도착 시 차량 BLE 재전송 없이 앱 안내만 다음 정차지로 넘긴다.
    private func advanceBatchStop(meters: Double, source: String) {
        guard hasActiveRoute, !routeAutoSwitch else { return }
        let completed = routeStops[routeIndex]
        routeIndex += 1
        routeCurrentSent = true
        saveRouteState()
        let stop = routeStops[routeIndex]
        let index = routeIndex
        let total = routeStops.count
        service.onLog?("경유지 도착(\(Int(meters))m · \(source)) — 차량 재전송 없이 앱 안내를 \(index + 1)/\(total) \(stop.place.name)(으)로 전환 (\(completed.place.name) 경유)")
        recordSend(stop: stop, index: index, total: total)
        updateActiveRouteText()
        syncPiPRouteActive()
    }

    /// 자동 전환 거리를 화면·로그 문구에 쓰이는 짧은 문자열로 만든다(2km·3.5km).
    static func kmText(_ meters: Double) -> String {
        let km = meters / 1000
        if abs(km - km.rounded()) < 0.01 { return "\(Int(km.rounded()))km" }
        return String(format: "%.1fkm", km)
    }

    /// 현재 정차지 전송이 실패한 상태면 20초 간격으로 다시 보낸다.
    private func retryUnsentRouteStopIfNeeded() {
        guard !routeStops.isEmpty, !routeCurrentSent, !isSendingDestination else { return }
        if let last = lastRouteSendAttemptAt, Date().timeIntervalSince(last) < 20 { return }
        appendLog("진단: 미전송 정차지 재시도 · \(routeIndex + 1)/\(routeStops.count) \(routeStops[routeIndex].place.name)\(isBatchRoute ? " (일괄)" : "")")
        if isBatchRoute {
            sendBatchStops()
        } else {
            sendCurrentStop()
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

    /// 주행 중 경유지를 끼워 넣을 때 쓸 현재 최종 목적지.
    /// 목적지 하나로 가는 중이면 마지막 전송 기록(최종 목적지)을 그대로
    /// 최종 목적지로 채워, 경유지만 검색해 추가하면 바로 전송할 수 있게 한다.
    /// 이미 경유 경로가 진행 중이거나 도착·안내 종료된 목적지는 채우지 않는다.
    func currentFinalStopForWaypoint() -> (stop: StopDraft, purpose: TripPurpose)? {
        guard !hasActiveRoute,
              let record = sendRecordsDescending.first(where: { !$0.isWaypoint }),
              Date().timeIntervalSince(record.sentAt) < 12 * 3600 else { return nil }
        let defaults = UserDefaults.standard
        let arrivedGroup = defaults.string(forKey: "guidanceArrivedGroupId") ?? ""
        let endedGroup = defaults.string(forKey: "guidanceEndedGroupId") ?? ""
        guard arrivedGroup != record.groupId.uuidString,
              endedGroup != record.groupId.uuidString else { return nil }
        let stop = StopDraft(place: record.place, kind: record.kind,
                             isClient: record.isClient,
                             clientName: record.clientName.isEmpty
                                 ? record.placeName : record.clientName)
        return (stop, record.purpose)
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
