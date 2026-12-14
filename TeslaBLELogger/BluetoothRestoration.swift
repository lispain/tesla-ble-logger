@preconcurrency import CoreBluetooth
import Foundation

/// CoreBluetooth 상태 복원 선언용 매니저.
/// TeslaBLEKeyKit의 BLEConnection은 자체 CBCentralManager를 복원 식별자 없이 만들기 때문에,
/// 앱이 시스템에 의해 종료된 뒤 블루투스 이벤트로 다시 깨어나는 경로는 라이브러리가 제공하지 않는다.
/// 이 매니저는 복원 식별자를 등록해 앱이 깨어날 기회를 만들고, 깨어나면 재연결을 시도하게 한다.
/// TODO: 라이브러리가 복원 식별자를 지원하면 이 우회는 제거할 것.
final class BluetoothRestoration: NSObject, CBCentralManagerDelegate {
    private var central: CBCentralManager?
    var onRestored: (() -> Void)?

    func start() {
        guard central == nil else { return }
        central = CBCentralManager(
            delegate: self,
            queue: nil,
            options: [CBCentralManagerOptionRestoreIdentifierKey: "com.example.teslablelogger.central"]
        )
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {}

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        onRestored?()
    }
}
