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

    private var connection: BLEConnection?
    private var vehicle: TeslaVehicle?
    private var pollTask: Task<Void, Never>?
    private var shouldStayConnected = false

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
            status = .paired
        } catch {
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
        vehicle = nil
        connection = nil
        status = .idle
    }

    private func connectionLoop(vin: String) async {
        while shouldStayConnected, !Task.isCancelled {
            do {
                status = .connecting
                let connection = try BLEConnection(vin: vin)
                self.connection = connection
                try await connection.connect(timeout: 20)

                var configuration = TeslaVehicleConfiguration.fourByteNonceBLE
                configuration.commandTimeout = 30
                configuration.sessionTimeout = 30
                let vehicle = try TeslaVehicle(
                    connector: connection,
                    privateKey: loadOrCreateKey(),
                    configuration: configuration
                )
                self.vehicle = vehicle
                try await vehicle.connect()
                status = .info("1/5 블루투스 연결됨, 보안 세션 시작 중")
                try await vehicle.startVCSECSession()
                status = .info("2/5 보안 세션 됨, 차량 상태 확인 중")
                _ = try await vehicle.vehicleStatus()
                status = .info("3/5 차량 상태 응답 받음, 차량 깨우는 중")
                try? await vehicle.wakeVehicle()
                try await Task.sleep(nanoseconds: 3_000_000_000)
                status = .info("4/5 인포테인먼트 세션 시작 중")
                try await vehicle.startInfotainmentSession()
                status = .info("5/5 세션 됨, 데이터 요청 중")
                _ = try? await vehicle.ping()
                status = .connected

                var failures = 0
                while shouldStayConnected, !Task.isCancelled {
                    do {
                        let data = try await Self.lightVehicleData(vehicle)
                        failures = 0
                        status = .connected
                        onSample?(Self.sample(from: data))
                        // 주행 중에는 촘촘히, 주차 중에는 느슨하게 읽는다.
                        let gear = Self.gear(from: data)
                        try await Task.sleep(nanoseconds: gear.isDriving ? 2_000_000_000 : 5_000_000_000)
                    } catch {
                        failures += 1
                        if failures >= 5 { throw error }
                        status = .failed("데이터 조회 재시도 중 (\(failures)/5): \(error.localizedDescription)")
                        try? await vehicle.wakeVehicle()
                        try await Task.sleep(nanoseconds: 5_000_000_000)
                    }
                }
            } catch {
                if shouldStayConnected {
                    status = .failed("연결/조회 실패: \(error.localizedDescription). 10초 뒤 재시도")
                }
                vehicle?.disconnect()
                vehicle = nil
                connection = nil
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
    }

    /// 라이브러리가 공개한 차량 데이터 조회 API를 사용한다.
    /// 항목별 부분 조회 API는 공개 문서에서 확인되지 않아 사용하지 않는다.
    private static func lightVehicleData(_ vehicle: TeslaVehicle) async throws -> CarServer_VehicleData {
        try await vehicle.getVehicleData()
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

        return VehicleSample(
            date: Date(),
            gear: gear(from: data),
            speedKmh: speedKmh,
            odometerKm: odometerKm,
            batteryPercent: battery,
            latitude: latitude,
            longitude: longitude
        )
    }
}
