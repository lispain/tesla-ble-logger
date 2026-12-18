import Foundation
import TeslaBLEKeyKit

/// TeslaBLEKeyKit(misakatao/TeslaBLEKeyKit 0.1.0) 어댑터.
/// 확인한 실제 API:
/// - TeslaPrivateKey.generate() / init(rawRepresentation:) / rawRepresentation / publicKey
/// - BLEConnection(vin:) throws, connect(timeout:) async throws, close()
/// - TeslaPairing(connector:).requestPairing(publicKey:role:formFactor:) async throws (미인증 whitelist 요청)
/// - TeslaVehicle(connector:privateKey:configuration:) throws, connect(), disconnect(),
///   startVCSECSession(), startInfotainmentSession(), getVehicleData() async throws -> CarServer_VehicleData
/// - CarServer_VehicleData.chargeState.batteryLevel (Int32, %),
///   driveState.shiftState.type (.p/.r/.n/.d), driveState.speed (UInt32),
///   driveState.odometerInHundredthsOfAMile (Int32),
///   locationState.latitude/longitude (Float)
/// 라이브러리에 없는 것: 연결 끊김 콜백, CoreBluetooth 상태 복원, 데이터 구독(폴링만 가능).
@MainActor
final class TeslaBLEService {
    enum Status: Equatable {
        case idle
        case connecting
        case pairing
        case connected
        case paired
        case info(String)
        case failed(String)
    }

    private(set) var status: Status = .idle {
        didSet { onStatusChange?(status) }
    }
    var onStatusChange: ((Status) -> Void)?
    var onSample: ((VehicleSample) -> Void)?
    var onLog: ((String) -> Void)?
    private func log(_ message: String) { onLog?(message) }

    private var connection: BLEConnection?
    private var vehicle: TeslaVehicle?
    private var pollTask: Task<Void, Never>?
    private var shouldStayConnected = false

    private var logObserver: NSObjectProtocol?

    init() {
        // 라이브러리 내부 오류(복호화 실패, 응답 버려짐, 프레이밍 오류 등)를 앱 로그로 끌어온다.
        // 이전에는 이 오류들이 조용히 삼켜져서 타임아웃으로만 보였다.
        logObserver = NotificationCenter.default.addObserver(
            forName: .teslaBLEKeyLog, object: nil, queue: .main
        ) { [weak self] note in
            guard let message = note.userInfo?["message"] as? String else { return }
            let keywords = ["RX ", "TX ", "Decrypting", "Process response", "Framer",
                            "dropping", "dropped", "parse inbound", "Replayed",
                            "Session info", "Sending to domain", "Framer error", "Inbound"]
            if keywords.contains(where: { message.contains($0) }) {
                Task { @MainActor in self?.log("[라이브러리] \(message)") }
            }
        }
    }

    private let keyAccount = "tesla-ble-private-key"
    private let vinAccount = "tesla-vin"

    var savedVIN: String? {
        guard let data = KeychainStore.load(account: vinAccount) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func saveVIN(_ vin: String) {
        KeychainStore.save(Data(vin.uppercased().utf8), account: vinAccount)
    }

    /// 저장된 개인키를 불러오거나, 없으면 새로 만들어 Keychain에 저장한다.
    func loadOrCreateKey() -> TeslaPrivateKey {
        if let data = KeychainStore.load(account: keyAccount),
           let key = try? TeslaPrivateKey(rawRepresentation: data) {
            return key
        }
        let key = TeslaPrivateKey.generate()
        KeychainStore.save(key.rawRepresentation, account: keyAccount)
        return key
    }

    func resetKey() {
        KeychainStore.delete(account: keyAccount)
    }

    /// 차량에 키 등록을 요청한다. 요청 후 차량 화면에서 카드키를 콘솔에 대고 승인해야 한다.
    /// 라이브러리 내부 타임아웃이 10초라 카드키를 미리 준비해 두는 게 좋다.
    func requestPairing(vin: String, asOwner: Bool = false) async {
        status = .pairing
        let key = loadOrCreateKey()
        do {
            let connection = try BLEConnection(vin: vin.uppercased())
            try await connection.connect(timeout: 20)
            let pairing = TeslaPairing(connector: connection)
            try await pairing.requestPairing(
                publicKey: key.publicKey,
                role: asOwner ? .owner : .driver,
                formFactor: .iosDevice
            )
            connection.close()
            log("키 등록 성공 (권한: \(asOwner ? "소유자" : "운전자"))")
            status = .paired
        } catch {
            log("키 등록 실패: \(error.localizedDescription)")
            status = .failed("페어링 요청 실패: \(error.localizedDescription)")
        }
    }

    func startLogging(vin: String) {
        shouldStayConnected = true
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            await self?.connectionLoop(vin: vin.uppercased())
        }
    }

    func stopLogging() {
        shouldStayConnected = false
        pollTask?.cancel()
        pollTask = nil
        vehicle?.disconnect()
        connection?.close()
        vehicle = nil
        connection = nil
        isDrivingPoll = false
        hasCachedChargeState = false
        status = .idle
    }

    private func connectionLoop(vin: String) async {
        while shouldStayConnected, !Task.isCancelled {
            do {
                status = .connecting
                let connection = try BLEConnection(vin: vin)
                self.connection = connection
                try await connection.connect(timeout: 20)

                var configuration = TeslaVehicleConfiguration.standard
                configuration.commandTimeout = 10
                configuration.sessionTimeout = 30
                let vehicle = try TeslaVehicle(
                    connector: connection,
                    privateKey: loadOrCreateKey(),
                    configuration: configuration
                )
                self.vehicle = vehicle
                try await vehicle.connect()
                status = .info("1/5 블루투스 연결됨, 보안 세션 시작 중"); log("BLE 연결 성공, VCSEC 세션 시작")
                try await vehicle.startVCSECSession()
                status = .info("2/5 보안 세션 됨, 차량 상태 확인 중"); log("VCSEC 세션 성공, 차량 상태 요청")
                do { _ = try await vehicle.vehicleStatus(); log("차량 상태 응답 성공") }
                catch { log("차량 상태 응답 실패(계속 진행): \(error.localizedDescription)") }
                status = .info("3/5 차량 깨우는 중"); log("wake 전송")
                try? await vehicle.wakeVehicle()
                try await Task.sleep(nanoseconds: 3_000_000_000)
                status = .info("4/5 인포테인먼트 세션 시작 중"); log("인포테인먼트 세션 시작 (표준 nonce)")
                try await vehicle.startInfotainmentSession()
                status = .info("5/5 세션 됨, 데이터 요청 중")
                log("인포테인먼트 세션 성공")
                do { _ = try await vehicle.ping(); log("ping 성공") }
                catch { log("ping 실패: \(error.localizedDescription)") }
                status = .connected

                // 새 세션은 전체 카테고리를 한 번씩 읽으며 시작한다(캐시 초기화).
                isDrivingPoll = false
                hasCachedChargeState = false
                lastChargeFetchAt = .distantPast
                lastLocationFetchAt = .distantPast

                var failures = 0
                while shouldStayConnected, !Task.isCancelled {
                    do {
                        let data = try await fetchDataWithFallbacks(vehicle, attempt: failures)
                        if failures > 0 { log("데이터 조회 성공 (재시도 \(failures)회 후)") }
                        failures = 0
                        status = .connected
                        let sample = Self.sample(from: data)
                        // 다음 턴부터는 이번에 읽은 기어 상태에 맞춰 요청 묶음과 간격을 고른다.
                        isDrivingPoll = sample.gear.isDriving
                        onSample?(sample)
                        // 주행 중에는 0.2초로 속도·기어를 BLE가 응답하는 최대 속도로 갱신하고,
                        // 주차 중에는 기존처럼 5초 간격으로 느슨하게 읽는다.
                        try await Task.sleep(nanoseconds: isDrivingPoll ? 200_000_000 : 5_000_000_000)
                    } catch {
                        failures += 1
                        // 주행 중 연속 실패는 초고속 폴링을 잠시 접고, 다음 턴에
                        // 전체 카테고리를 한 번 읽어 상태를 되찾게 한다.
                        if failures >= 2 { isDrivingPoll = false }
                        if failures >= 5 { throw error }
                        log("데이터 조회 실패 \(failures)/5: \(error.localizedDescription)")
                        status = .failed("데이터 조회 재시도 중 (\(failures)/5): \(error.localizedDescription)")
                        try await Task.sleep(nanoseconds: 5_000_000_000)
                    }
                }
            } catch {
                if shouldStayConnected {
                    log("연결/조회 실패: \(error.localizedDescription)")
                    status = .failed("연결/조회 실패: \(error.localizedDescription). 10초 뒤 재시도")
                }
                vehicle?.disconnect()
                vehicle = nil
                connection = nil
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
    }

    /// 목적지 전송 형식. TesDrive처럼 추가 터치 없이 바로 설정되고,
    /// 집/회사 같은 사용자 지정 이름이 근처 건물명으로 바뀌지 않는 형식을 쓴다.
    ///
    /// 실차에서 확인된 문제: field 106에 이름만 넣으면 카드에는 이름이 뜨지만,
    /// 경로를 시작하면 차량이 좌표를 다시 해석해 근처 건물명을 표시했다.
    /// 그래서 기본값은 좌표와 함께 "이름\n주소"를 destination 문자열로 보낸다.
    /// order는 현재 RemoteNavTripOrder_E 기준 REPLACE=0이며, 이 값이 기존 경로를
    /// 교체해 자동 시작하는 값이다. 구형 기준의 1은 현재 PREPEND라 카드에서 멈출 수 있다.
    enum DestinationVariant: Equatable {
        case gpsDestinationNameAddress(order: UInt64)
        case gpsDestinationNameAddressComma(order: UInt64)
        case gpsDestinationAddress(order: UInt64)
        case gpsDestination(order: UInt64)          // 이름만 (기존 형식)
        case gpsDestinationNameAddressNoOrder
        case addressNameAddress(order: UInt64)
        case addressOnly(order: UInt64)
        case addressName(order: UInt64)
        case gpsOnly(order: UInt64)
        case gpsOnlyNoOrder
        case gpsDestinationEmpty(order: UInt64)
        case gpsDestinationEmptyNoOrder
        case gpsDestinationNoName(order: UInt64)
        case gpsDestinationNoNameNoOrder
        case googlePlaceId
        case waypointsCoordinate
        /// Tesdrive 4.3.3과 같은 방식: field 90에 `location:위도|경도|이름`
        case waypointsLocation
        case waypointsLocationNoName
        // 진단 24부터: 자동 시작 원인을 좁히기 위한 순서·간격·동시 전송 조합
        case nameAddressThenGpsImmediate        // 24: field 106(order=0) → 즉시 field 53(order=1)
        case gpsThenNameAddressImmediate        // 25: field 53(order=1) → 즉시 field 106(order=0)
        case combinedNameAddressAndGps          // 26: 한 패킷에 field 106(order=0)+field 53(order=1)
        case repeatNameAddressImmediate         // 27: field 106(order=0) → 즉시 같은 field 106
        case nameAddressThenGpsAfterOneSecond   // 28: field 106(order=0) → 1초 → field 53(order=1)
        case navigationURL(order: UInt64)       // 30: field 21에 구글지도 URL

        var label: String {
            switch self {
            case .gpsDestinationNameAddress(let order):
                return "이름+주소 줄바꿈+좌표(field 106, order=\(order))"
            case .gpsDestinationNameAddressComma(let order):
                return "이름, 주소+좌표(field 106, order=\(order))"
            case .gpsDestinationAddress(let order):
                return "주소+좌표(field 106, order=\(order))"
            case .gpsDestination(let order):
                return "이름만+좌표(field 106, order=\(order))"
            case .gpsDestinationNameAddressNoOrder:
                return "이름+주소 줄바꿈+좌표(field 106, order 생략)"
            case .addressNameAddress(let order):
                return "이름+주소 줄바꿈(field 21, order=\(order))"
            case .addressOnly(let order):
                return "주소만(field 21, order=\(order))"
            case .addressName(let order):
                return "이름만(field 21, order=\(order))"
            case .gpsOnly(let order):
                return "좌표만(field 53, order=\(order))"
            case .gpsOnlyNoOrder:
                return "좌표만(field 53, order 생략)"
            case .gpsDestinationEmpty(let order):
                return "빈 이름+좌표(field 106, order=\(order))"
            case .gpsDestinationEmptyNoOrder:
                return "빈 이름+좌표(field 106, order 생략)"
            case .gpsDestinationNoName(let order):
                return "이름 필드 없음+좌표(field 106, order=\(order))"
            case .gpsDestinationNoNameNoOrder:
                return "이름 필드 없음+좌표(field 106, order 생략)"
            case .googlePlaceId:
                return "Google Place ID(field 90, refId)"
            case .waypointsCoordinate:
                return "좌표 문자열(field 90)"
            case .waypointsLocation:
                return "location:위도|경도|이름(field 90, Tesdrive 방식)"
            case .waypointsLocationNoName:
                return "location:위도|경도(field 90, 이름 없음)"
            case .nameAddressThenGpsImmediate:
                return "이름+주소(field 106, order=0) → 즉시 좌표(field 53, order=1)"
            case .gpsThenNameAddressImmediate:
                return "좌표(field 53, order=1) → 즉시 이름+주소(field 106, order=0)"
            case .combinedNameAddressAndGps:
                return "한 패킷에 field 106(order=0)+field 53(order=1) 동시"
            case .repeatNameAddressImmediate:
                return "이름+주소(field 106, order=0) → 즉시 같은 field 106 재전송"
            case .nameAddressThenGpsAfterOneSecond:
                return "이름+주소(field 106, order=0) → 1초 뒤 좌표(field 53, order=1)"
            case .navigationURL(let order):
                return "구글지도 URL(field 21, order=\(order))"
            }
        }

        var rawValue: String {
            switch self {
            case .gpsDestinationNameAddress(let order): return "gpsDestinationNameAddress-\(order)"
            case .gpsDestinationNameAddressComma(let order): return "gpsDestinationNameAddressComma-\(order)"
            case .gpsDestinationAddress(let order): return "gpsDestinationAddress-\(order)"
            case .gpsDestination(let order): return "gpsDestination-\(order)"
            case .gpsDestinationNameAddressNoOrder: return "gpsDestinationNameAddress-none"
            case .addressNameAddress(let order): return "addressNameAddress-\(order)"
            case .addressOnly(let order): return "addressOnly-\(order)"
            case .addressName(let order): return "addressName-\(order)"
            case .gpsOnly(let order): return "gpsOnly-\(order)"
            case .gpsOnlyNoOrder: return "gpsOnly-none"
            case .gpsDestinationEmpty(let order): return "gpsDestinationEmpty-\(order)"
            case .gpsDestinationEmptyNoOrder: return "gpsDestinationEmpty-none"
            case .gpsDestinationNoName(let order): return "gpsDestinationNoName-\(order)"
            case .gpsDestinationNoNameNoOrder: return "gpsDestinationNoName-none"
            case .googlePlaceId: return "googlePlaceId-0"
            case .waypointsCoordinate: return "waypointsCoordinate-0"
            case .waypointsLocation: return "waypointsLocation-0"
            case .waypointsLocationNoName: return "waypointsLocationNoName-0"
            case .nameAddressThenGpsImmediate: return "nameAddressThenGpsImmediate-0"
            case .gpsThenNameAddressImmediate: return "gpsThenNameAddressImmediate-0"
            case .combinedNameAddressAndGps: return "combinedNameAddressAndGps-0"
            case .repeatNameAddressImmediate: return "repeatNameAddressImmediate-0"
            case .nameAddressThenGpsAfterOneSecond: return "nameAddressThenGpsAfterOneSecond-0"
            case .navigationURL(let order): return "navigationURL-\(order)"
            }
        }

        init?(rawValue: String) {
            // 예전 주소 형식은 이름+주소를 한 줄로 보내던 형식이라 새 이름+주소 형식으로 승계한다.
            if rawValue.hasPrefix("address-"),
               let order = UInt64(rawValue.dropFirst("address-".count)) {
                self = .addressNameAddress(order: order)
                return
            }
            let parts = rawValue.split(separator: "-").map(String.init)
            guard parts.count == 2 else { return nil }
            if parts[1] == "none" {
                switch parts[0] {
                case "gpsDestinationNameAddress": self = .gpsDestinationNameAddressNoOrder
                case "gpsOnly": self = .gpsOnlyNoOrder
                case "gpsDestinationEmpty": self = .gpsDestinationEmptyNoOrder
                case "gpsDestinationNoName": self = .gpsDestinationNoNameNoOrder
                default: return nil
                }
                return
            }
            guard let order = UInt64(parts[1]) else { return nil }
            switch parts[0] {
            case "gpsDestinationNameAddress": self = .gpsDestinationNameAddress(order: order)
            case "gpsDestinationNameAddressComma": self = .gpsDestinationNameAddressComma(order: order)
            case "gpsDestinationAddress": self = .gpsDestinationAddress(order: order)
            case "gpsDestination": self = .gpsDestination(order: order)
            case "addressNameAddress": self = .addressNameAddress(order: order)
            case "addressOnly": self = .addressOnly(order: order)
            case "addressName": self = .addressName(order: order)
            case "gpsOnly": self = .gpsOnly(order: order)
            case "gpsDestinationEmpty": self = .gpsDestinationEmpty(order: order)
            case "gpsDestinationNoName": self = .gpsDestinationNoName(order: order)
            case "googlePlaceId": self = .googlePlaceId
            case "waypointsCoordinate": self = .waypointsCoordinate
            case "waypointsLocation": self = .waypointsLocation
            case "waypointsLocationNoName": self = .waypointsLocationNoName
            // 진단 24~30은 붙는 숫자가 고정값(0)이라 파싱한 order를 버린다.
            case "nameAddressThenGpsImmediate": self = .nameAddressThenGpsImmediate
            case "gpsThenNameAddressImmediate": self = .gpsThenNameAddressImmediate
            case "combinedNameAddressAndGps": self = .combinedNameAddressAndGps
            case "repeatNameAddressImmediate": self = .repeatNameAddressImmediate
            case "nameAddressThenGpsAfterOneSecond": self = .nameAddressThenGpsAfterOneSecond
            case "navigationURL": self = .navigationURL(order: order)
            default: return nil
            }
        }

        /// 기본값: Tesdrive 4.3.3과 같은 field 90 `location:위도|경도|이름`(2026-12-18 확정).
        /// 차가 주소를 다시 검색해 A·B·C·D 목록을 띄우지 않고 바로 경로 안내를 시작하는 형식이다.
        static let `default`: DestinationVariant = .waypointsLocation

        /// 자동 시작과 이름 유지가 모두 되는지 실차에서 한 번씩 비교하는 순서.
        static let diagnosticVariants: [DestinationVariant] = [
            .gpsDestinationNameAddress(order: 0),
            .gpsDestinationNameAddressComma(order: 0),
            .addressNameAddress(order: 0),
            .addressOnly(order: 0),
            .gpsDestinationAddress(order: 0),
            .gpsDestination(order: 0),
            .gpsDestinationNameAddressNoOrder,
            .gpsOnly(order: 0),
            .gpsDestinationNameAddress(order: 1),
            // 진단 10부터: 검색을 거치지 않는 좌표·Place ID 조합
            .gpsOnly(order: 1),                    // 10
            .gpsOnlyNoOrder,                       // 11
            .gpsDestinationEmpty(order: 1),        // 12
            .googlePlaceId,                        // 13
            .gpsDestinationEmpty(order: 0),        // 14
            .gpsDestinationEmptyNoOrder,           // 15
            .gpsDestinationNoName(order: 1),       // 16
            .gpsDestinationNoName(order: 0),       // 17
            .gpsDestinationNoNameNoOrder,          // 18
            .waypointsCoordinate,                  // 19
            .addressNameAddress(order: 1),         // 20
            .addressOnly(order: 1),                // 21
            .gpsDestinationAddress(order: 1),      // 22
            .gpsDestination(order: 1),             // 23
            // 진단 24부터: 자동 시작이 되는 순간을 좀히기 위한 순서·간격·동시 전송
            .nameAddressThenGpsImmediate,          // 24
            .gpsThenNameAddressImmediate,          // 25
            .combinedNameAddressAndGps,            // 26
            .repeatNameAddressImmediate,           // 27
            .nameAddressThenGpsAfterOneSecond,     // 28
            .gpsDestinationNameAddress(order: 3),  // 29
            .navigationURL(order: 0),              // 30
            .waypointsLocation,                    // 31: field 90 location:이름 포함(Tesdrive 방식)
            .waypointsLocationNoName,              // 32: field 90 location:이름 없음
        ]

        var requiresGooglePlaceId: Bool { self == .googlePlaceId }

        /// 이 형식이 실제로 보낼 단계들. 대부분은 payload 하나지만,
        /// 진단 24~28은 두 번 보내는 순서와 간격 자체가 관찰 대상이라 여러 단계다.
        /// `delayNanoseconds`는 **그 단계를 보내기 전에** 쉬는 시간이다(0이면 간격 없이 바로).
        func steps(for place: DestinationPlace, googlePlaceId: String? = nil) -> [NavigationActionEncoder.Step] {
            let name = place.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let address = (place.roadAddress.isEmpty ? place.lotAddress : place.roadAddress)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let nameAddress = Self.joined(name: name, address: address, separator: "\n")

            switch self {
            case .nameAddressThenGpsImmediate:
                return [
                    NavigationActionEncoder.Step(
                        label: "1/2 field 106 이름+주소 order=0",
                        payload: NavigationActionEncoder.gpsDestination(
                            name: nameAddress, latitude: place.latitude,
                            longitude: place.longitude, order: 0)),
                    NavigationActionEncoder.Step(
                        label: "2/2 field 53 좌표만 order=1 (간격 없음)",
                        payload: NavigationActionEncoder.gpsOnly(
                            latitude: place.latitude, longitude: place.longitude, order: 1)),
                ]
            case .gpsThenNameAddressImmediate:
                return [
                    NavigationActionEncoder.Step(
                        label: "1/2 field 53 좌표만 order=1",
                        payload: NavigationActionEncoder.gpsOnly(
                            latitude: place.latitude, longitude: place.longitude, order: 1)),
                    NavigationActionEncoder.Step(
                        label: "2/2 field 106 이름+주소 order=0 (간격 없음)",
                        payload: NavigationActionEncoder.gpsDestination(
                            name: nameAddress, latitude: place.latitude,
                            longitude: place.longitude, order: 0)),
                ]
            case .combinedNameAddressAndGps:
                // oneof 위반을 일부로 만드는 단계다. proto에 내비 필드가 없어서
                // vehicleAction 안에 106과 53을 wire format으로 직접 이어 붙인다.
                return [
                    NavigationActionEncoder.Step(
                        label: "한 패킷에 field 106(order=0)+field 53(order=1) 동시",
                        payload: NavigationActionEncoder.combinedNavigation([
                            (field: 106, inner: NavigationActionEncoder.gpsDestinationInner(
                                name: nameAddress, latitude: place.latitude,
                                longitude: place.longitude, order: 0)),
                            (field: 53, inner: NavigationActionEncoder.gpsOnlyInner(
                                latitude: place.latitude, longitude: place.longitude, order: 1)),
                        ])),
                ]
            case .repeatNameAddressImmediate:
                let payload = NavigationActionEncoder.gpsDestination(
                    name: nameAddress, latitude: place.latitude,
                    longitude: place.longitude, order: 0)
                return [
                    NavigationActionEncoder.Step(
                        label: "1/2 field 106 이름+주소 order=0", payload: payload),
                    NavigationActionEncoder.Step(
                        label: "2/2 같은 field 106 재전송 (간격 없음)", payload: payload),
                ]
            case .nameAddressThenGpsAfterOneSecond:
                return [
                    NavigationActionEncoder.Step(
                        label: "1/2 field 106 이름+주소 order=0",
                        payload: NavigationActionEncoder.gpsDestination(
                            name: nameAddress, latitude: place.latitude,
                            longitude: place.longitude, order: 0)),
                    NavigationActionEncoder.Step(
                        label: "2/2 field 53 좌표만 order=1 (1초 대기 뒤)",
                        payload: NavigationActionEncoder.gpsOnly(
                            latitude: place.latitude, longitude: place.longitude, order: 1),
                        delayNanoseconds: 1_000_000_000),
                ]
            default:
                guard let payload = singlePayload(for: place, googlePlaceId: googlePlaceId) else { return [] }
                return [NavigationActionEncoder.Step(label: label, payload: payload)]
            }
        }

        /// 한 번만 보내는 형식의 payload.
        /// 진단 24~28처럼 여러 단계인 형식은 `steps`가 만들고 여기서는 nil을 돌려준다.
        func singlePayload(for place: DestinationPlace, googlePlaceId: String? = nil) -> Data? {
            let name = place.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let address = (place.roadAddress.isEmpty ? place.lotAddress : place.roadAddress)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let nameAddress = Self.joined(name: name, address: address, separator: "\n")
            let nameAddressComma = Self.joined(name: name, address: address, separator: ", ")

            switch self {
            case .gpsDestinationNameAddress(let order):
                return NavigationActionEncoder.gpsDestination(
                    name: nameAddress, latitude: place.latitude,
                    longitude: place.longitude, order: order)
            case .gpsDestinationNameAddressComma(let order):
                return NavigationActionEncoder.gpsDestination(
                    name: nameAddressComma, latitude: place.latitude,
                    longitude: place.longitude, order: order)
            case .gpsDestinationAddress(let order):
                return NavigationActionEncoder.gpsDestination(
                    name: address.isEmpty ? name : address, latitude: place.latitude,
                    longitude: place.longitude, order: order)
            case .gpsDestination(let order):
                return NavigationActionEncoder.gpsDestination(
                    name: name, latitude: place.latitude,
                    longitude: place.longitude, order: order)
            case .gpsDestinationNameAddressNoOrder:
                return NavigationActionEncoder.gpsDestination(
                    name: nameAddress, latitude: place.latitude,
                    longitude: place.longitude, order: nil)
            case .addressNameAddress(let order):
                return NavigationActionEncoder.address(nameAddress, order: order)
            case .addressOnly(let order):
                return NavigationActionEncoder.address(address.isEmpty ? name : address, order: order)
            case .addressName(let order):
                return NavigationActionEncoder.address(name, order: order)
            case .gpsOnly(let order):
                return NavigationActionEncoder.gpsOnly(
                    latitude: place.latitude, longitude: place.longitude, order: order)
            case .gpsOnlyNoOrder:
                return NavigationActionEncoder.gpsOnly(
                    latitude: place.latitude, longitude: place.longitude, order: nil)
            case .gpsDestinationEmpty(let order):
                return NavigationActionEncoder.gpsDestination(
                    name: "", latitude: place.latitude,
                    longitude: place.longitude, order: order)
            case .gpsDestinationEmptyNoOrder:
                return NavigationActionEncoder.gpsDestination(
                    name: "", latitude: place.latitude,
                    longitude: place.longitude, order: nil)
            case .gpsDestinationNoName(let order):
                return NavigationActionEncoder.gpsDestination(
                    name: nil, latitude: place.latitude,
                    longitude: place.longitude, order: order)
            case .gpsDestinationNoNameNoOrder:
                return NavigationActionEncoder.gpsDestination(
                    name: nil, latitude: place.latitude,
                    longitude: place.longitude, order: nil)
            case .googlePlaceId:
                // Place ID 조회는 전송 전에 끝내고 여기로 넘긴다. 없으면 빈 refId가 나가므로
                // sendDestination에서 먼저 막는다.
                return NavigationActionEncoder.waypoints(["refId:\(googlePlaceId ?? "")"])
            case .waypointsCoordinate:
                return NavigationActionEncoder.waypoints(
                    ["\(place.latitude),\(place.longitude)"])
            case .waypointsLocation:
                // Tesdrive 4.3.3과 같은 형식: `location:위도|경도|encodeURIComponent(이름)`
                return NavigationActionEncoder.waypointsLocation(
                    name: name, latitude: place.latitude, longitude: place.longitude)
            case .waypointsLocationNoName:
                return NavigationActionEncoder.waypointsLocation(
                    name: "", latitude: place.latitude, longitude: place.longitude)
            case .navigationURL(let order):
                // 차가 구글지도 URL을 직접 받아 목적지를 찾을 수 있는지 보는 형식(진단 30).
                return NavigationActionEncoder.navigationText(
                    "https://maps.google.com/?q=\(place.latitude),\(place.longitude)",
                    order: order)
            case .nameAddressThenGpsImmediate, .gpsThenNameAddressImmediate,
                 .combinedNameAddressAndGps, .repeatNameAddressImmediate,
                 .nameAddressThenGpsAfterOneSecond:
                // 여러 단계 형식이라 `steps`가 직접 만든다.
                return nil
            }
        }

        private static func joined(name: String, address: String, separator: String) -> String {
            if name.isEmpty { return address }
            if address.isEmpty || address == name { return name }
            return "\(name)\(separator)\(address)"
        }
    }

    /// TesDrive 방식 BLE 직접 전송: Infotainment 세션 + AES-GCM 암호화 RoutableMessage.
    /// 기록 중이면 기존 연결을 쓰고, 아니면 일회성으로 연결해 보낸다.
    /// 반환값은 이번 전송에 쓴 Google Place ID(없거나 쓰지 않았으면 nil).
    @discardableResult
    func sendDestination(vin: String, place: DestinationPlace, variant: DestinationVariant,
                         googlePlacesKey: String = "") async throws -> String? {
        var googlePlaceId: String?
        if variant.requiresGooglePlaceId {
            // 검색할 때 받아 둔 Place ID가 있으면 그대로 쓴다(네트워크 재조회 생략).
            let stored = place.googlePlaceId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !stored.isEmpty {
                googlePlaceId = stored
                log("저장된 Google Place ID 사용(재조회 생략): \(place.name) · \(stored)")
            } else {
                googlePlaceId = try await GooglePlaceIDLookup.placeID(for: place, apiKey: googlePlacesKey)
                log("Google Place ID 조회 완료: \(place.name) · \(googlePlaceId ?? "")")
            }
        }
        let steps = variant.steps(for: place, googlePlaceId: googlePlaceId)
        guard !steps.isEmpty else {
            throw NSError(domain: "TeslaBLELogger", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "보낼 payload가 없는 형식입니다: \(variant.label)"])
        }
        let totalBytes = steps.reduce(0) { $0 + $1.payload.count }
        // 어떤 주소가 실제로 나갔는지 로그에 남긴다. 저장된 주소가 엉동한 값이면 여기서 보인다.
        log("목적지 BLE 전송 시작: \(place.name) · \(place.address) · \(variant.label), \(steps.count)단계 payload \(totalBytes)B")
        if let vehicle {
            vehicle.flags = TeslaVehicle.defaultFlags
            try await send(steps, using: vehicle)
            return googlePlaceId
        }
        let connection = try BLEConnection(vin: vin.uppercased())
        try await connection.connect(timeout: 20)
        defer { connection.close() }
        var configuration = TeslaVehicleConfiguration.standard
        configuration.commandTimeout = 10
        configuration.sessionTimeout = 30
        let vehicle = try TeslaVehicle(
            connector: connection, privateKey: loadOrCreateKey(), configuration: configuration)
        try await vehicle.connect()
        defer { vehicle.disconnect() }
        log("BLE 연결 성공, VCSEC 세션 시작")
        try await vehicle.startVCSECSession()
        log("VCSEC 세션 성공, wake 전송")
        try? await vehicle.wakeVehicle()
        try await Task.sleep(nanoseconds: 2_000_000_000)
        log("인포테인먼트 세션 시작 (표준 nonce)")
        try await vehicle.startInfotainmentSession()
        log("인포테인먼트 세션 성공")
        do { _ = try await vehicle.ping(); log("ping 성공") }
        catch { log("ping 실패: \(error.localizedDescription)") }
        vehicle.flags = TeslaVehicle.defaultFlags
        try await send(steps, using: vehicle)
        return googlePlaceId
    }

    /// 단계들을 순서대로 보낸다. 진단 24~28은 두 단계의 순서·간격이 관찰 대상이라
    /// 앞 단계가 거부돼도 기록만 남기고 다음 단계를 그대로 보낸다.
    /// (한 번이라도 응답이 오면 성공으로 보고, 모두 실패했을 때만 첫 오류를 던진다.)
    private func send(_ steps: [NavigationActionEncoder.Step], using vehicle: TeslaVehicle) async throws {
        var failures: [String] = []
        var firstError: Error?
        for (index, step) in steps.enumerated() {
            if step.delayNanoseconds > 0 {
                let ms = step.delayNanoseconds / 1_000_000
                log("목적지 BLE 전송 대기 " + "\(ms)ms 후 \(index + 1)/\(steps.count) 단계")
                try await Task.sleep(nanoseconds: step.delayNanoseconds)
            }
            do {
                let response = try await vehicle.sendRawInfotainmentAction(step.payload)
                log("목적지 BLE 전송 응답 [\(index + 1)/\(steps.count)] \(step.label) · payload \(step.payload.count)B · \(response.actionStatus.result)")
            } catch {
                log("목적지 BLE 전송 실패 [\(index + 1)/\(steps.count)] \(step.label): \(error.localizedDescription)")
                failures.append(step.label)
                if firstError == nil { firstError = error }
            }
        }
        if failures.count == steps.count, let firstError {
            throw firstError
        }
        if !failures.isEmpty {
            log("목적지 BLE 전송: \(steps.count - failures.count)/\(steps.count) 단계만 응답, 실패: \(failures.joined(separator: ", "))")
        }
    }

    /// 카테고리를 하나씩 나눠 순차 요청하고 결과를 합친다.
    ///
    /// fault 25는 MESSAGEFAULT_ERROR_RESPONSE_MTU_EXCEEDED, 즉 응답이 BLE MTU를
    /// 넘는다는 뜻이다. 충전+주행+위치를 한 번에 요청하면 응답이 커서 차가
    /// fault 25로 거부하고, 위치만 요청하면 성공하는 것이 실차 로그로 확인됐다.
    /// 그래서 한 요청에는 카테고리 하나만 싣는다. 한 카테고리가 실패해도
    /// 나머지는 살려서 속도·기어·배터리·위치가 가능한 만큼 갱신되게 한다.
    /// flags는 항상 2(응답 암호화 비트)다. 0/1은 차가 fault 28로 거부한다.
    private var lastDataCompositionLog = ""

    /// 주행 중 초고속 폴링 상태. true면 driveState만 0.2초 간격으로 읽고
    /// 충전·위치는 15초에 한 번만 새로 읽는다.
    private var isDrivingPoll = false
    /// 주행 중에는 매 턴 배터리를 읽지 않으므로 마지막 값을 들고 있다가 합쳐,
    /// 화면의 배터리 %가 깜빡이거나 사라지지 않게 한다.
    /// 위치는 이렇게 캐시하지 않는다(낡은 좌표가 폰 GPS를 덮어쓰면 안 됨).
    private var cachedChargeState = CarServer_ChargeState()
    private var hasCachedChargeState = false
    private var lastChargeFetchAt: Date = .distantPast
    private var lastLocationFetchAt: Date = .distantPast
    /// 주행 중 충전·위치를 새로 읽는 간격(초).
    private let slowCategoryInterval: TimeInterval = 15

    private func fetchDataWithFallbacks(_ vehicle: TeslaVehicle, attempt: Int) async throws -> CarServer_VehicleData {
        vehicle.flags = TeslaVehicle.defaultFlags
        var merged = CarServer_VehicleData()
        var succeeded: [String] = []
        var failed: [String] = []
        var lastError: Error?

        // 주행 중에는 충전을 15초에 한 번만 새로 읽고, 그 사이에는 캐시를 쓴다.
        // 위치는 캐시하지 않는다. 15초 전 좌표를 매 턴 다시 싣으면 AppModel에서 폰 GPS를
        // 덮어써 단속카메라·경로 안내가 15초마다 끊기므로, 실제로 받아온 턴에만 싣고
        // 나머지 턴은 비워 AppModel이 폰 GPS로 채우게 한다.
        let now = Date()
        let refreshCharge = !isDrivingPoll || !hasCachedChargeState
            || now.timeIntervalSince(lastChargeFetchAt) >= slowCategoryInterval
        let refreshLocation = !isDrivingPoll
            || now.timeIntervalSince(lastLocationFetchAt) >= slowCategoryInterval

        // 주행(속도·기어·누적거리)을 먼저 읽어 주행 기록이 끊기지 않게 한다.
        do {
            let data = try await Self.vehicleData(vehicle, charge: false, drive: true, location: false)
            if data.hasDriveState { merged.driveState = data.driveState }
            succeeded.append("주행")
        } catch {
            failed.append("주행")
            lastError = error
            log("데이터 요청 실패: 주행만, \(error.localizedDescription)")
        }
        if refreshCharge {
            // 실패해도 다음 15초까지는 다시 밀어붙이지 않는다.
            lastChargeFetchAt = now
            do {
                let data = try await Self.vehicleData(vehicle, charge: true, drive: false, location: false)
                if data.hasChargeState {
                    merged.chargeState = data.chargeState
                    cachedChargeState = data.chargeState
                    hasCachedChargeState = true
                }
                succeeded.append("충전")
            } catch {
                failed.append("충전")
                lastError = error
                log("데이터 요청 실패: 충전만, \(error.localizedDescription)")
            }
        } else if hasCachedChargeState {
            merged.chargeState = cachedChargeState
            succeeded.append("충전(유지)")
        }
        if refreshLocation {
            lastLocationFetchAt = now
            do {
                let data = try await Self.vehicleData(vehicle, charge: false, drive: false, location: true)
                // 받아온 턴에만 위치를 싣는다(캐시 유지 없음). 나머지 턴은 폰 GPS가 채운다.
                if data.hasLocationState { merged.locationState = data.locationState }
                succeeded.append("위치")
            } catch {
                failed.append("위치")
                lastError = error
                log("데이터 요청 실패: 위치만, \(error.localizedDescription)")
            }
        }

        guard !succeeded.isEmpty else {
            throw lastError ?? NSError(domain: "TeslaBLELogger", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "차량 데이터 요청이 모두 실패했습니다"])
        }

        // 어떤 카테고리가 실제로 왔는지, 핵심 값이 있는지를 구성 변화 때만 남긴다.
        let sample = Self.sample(from: merged)
        let composition = "성공[\(succeeded.joined(separator: "+"))]"
            + (failed.isEmpty ? "" : " 실패[\(failed.joined(separator: "+"))]")
            + " 기어=\(sample.gear.label)"
            + " 속도=\(sample.speedKmh == nil ? "없음" : "있음")"
            + " 배터리=\(sample.batteryPercent == nil ? "없음" : "있음")"
            + " 누적거리=\(sample.odometerKm == nil ? "없음" : "있음")"
            + " 위치=\(sample.latitude == nil ? "없음" : "있음")"
        if composition != lastDataCompositionLog {
            lastDataCompositionLog = composition
            log("데이터 요청(카테고리 분리): \(composition)")
        }
        return merged
    }

    /// 카테고리 하나만 요청한다. 여러 개를 한 번에 실으면 응답 MTU 초과(fault 25).
    private static func vehicleData(_ vehicle: TeslaVehicle, charge: Bool, drive: Bool, location: Bool) async throws -> CarServer_VehicleData {
        var action = CarServer_VehicleAction()
        var getData = CarServer_GetVehicleData()
        if charge { getData.getChargeState = CarServer_GetChargeState() }
        if drive { getData.getDriveState = CarServer_GetDriveState() }
        if location { getData.getLocationState = CarServer_GetLocationState() }
        action.getVehicleData = getData
        let response = try await vehicle.sendVehicleAction(action)
        guard case .vehicleData(let data) = response.responseMsg else {
            throw NSError(domain: "TeslaBLELogger", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "차량 데이터 응답 형식이 다릅니다"])
        }
        return data
    }

    private static func gear(from data: CarServer_VehicleData) -> Gear {
        let type = data.driveState.shiftState.type
        if case .p? = type { return .park }
        if case .r? = type { return .reverse }
        if case .n? = type { return .neutral }
        if case .d? = type { return .drive }
        return .unknown
    }

    private static func sample(from data: CarServer_VehicleData) -> VehicleSample {
        let drive = data.driveState
        let charge = data.chargeState
        let location = data.locationState

        // odometer는 1/100 마일 단위. km로 변환한다.
        var odometerKm: Double?
        if drive.optionalOdometerInHundredthsOfAMile != nil {
            odometerKm = Double(drive.odometerInHundredthsOfAMile) / 100.0 * 1.609344
        }
        // speed 단위는 proto에 명시가 없어 mph로 가정한다. TODO: 실차 확인.
        var speedKmh: Double?
        if drive.optionalSpeedFloat != nil {
            speedKmh = Double(drive.speedFloat) * 1.609344
        } else if drive.optionalSpeed != nil {
            speedKmh = Double(drive.speed) * 1.609344
        }
        var battery: Int?
        if charge.optionalBatteryLevel != nil {
            battery = Int(charge.batteryLevel)
        }
        var latitude: Double?
        var longitude: Double?
        if location.optionalLatitude != nil, location.optionalLongitude != nil,
           location.latitude != 0 || location.longitude != 0 {
            latitude = Double(location.latitude)
            longitude = Double(location.longitude)
        }

        var rangeKm: Double?
        if charge.optionalBatteryRange != nil, charge.batteryRange > 0 {
            rangeKm = Double(charge.batteryRange) * 1.609344
        }
        return VehicleSample(
            date: Date(),
            gear: gear(from: data),
            speedKmh: speedKmh,
            odometerKm: odometerKm,
            batteryPercent: battery,
            rangeKm: rangeKm,
            powerKw: drive.optionalPower != nil ? Int(drive.power) : nil,
            routeDestination: drive.optionalActiveRouteDestination != nil && !drive.activeRouteDestination.isEmpty ? drive.activeRouteDestination : nil,
            routeMinutesToArrival: drive.optionalActiveRouteMinutesToArrival != nil ? Double(drive.activeRouteMinutesToArrival) : nil,
            routeKmToArrival: drive.optionalActiveRouteMilesToArrival != nil ? Double(drive.activeRouteMilesToArrival) * 1.609344 : nil,
            routeEnergyAtArrival: drive.optionalActiveRouteEnergyAtArrival != nil ? Double(drive.activeRouteEnergyAtArrival) : nil,
            latitude: latitude,
            longitude: longitude
        )
    }
}
