import CoreLocation
import Foundation

/// 차량 위치가 없을 때 쓸 폰 GPS. 백그라운드 위치 모드와 함께 쓴다.
final class LocationManager: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private(set) var lastLocation: CLLocation?
    var onLocation: ((CLLocation) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = kCLDistanceFilterNone
        manager.activityType = .automotiveNavigation
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
    }

    func requestPermission() {
        manager.requestAlwaysAuthorization()
    }

    func start() {
        manager.startUpdatingLocation()
    }

    func stop() {
        manager.stopUpdatingLocation()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // 오래됐거나 정확도가 나쁜 좌표가 현위치를 튀게 하지 않게 거른다.
        // (desiredAccuracy는 이미 내비용 최고 정확도, 거리 필터 없음)
        let now = Date()
        let previous = lastLocation
        let usable = locations.filter { location in
            location.horizontalAccuracy >= 0 && location.horizontalAccuracy <= 100
                && now.timeIntervalSince(location.timestamp) <= 10
                && (previous.map { location.timestamp > $0.timestamp } ?? true)
        }
        guard let location = usable.last else { return }
        lastLocation = location
        onLocation?(location)
    }
}
