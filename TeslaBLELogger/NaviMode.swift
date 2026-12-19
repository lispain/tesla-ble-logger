import SwiftUI
import MapKit
import UIKit

// MARK: - 현위치 보간 (GPS 1Hz 수신을 60fps 표시로)

/// 폰 GPS는 보통 1초에 한 번 오므로, 받은 좌표를 그대로 찍으면 현위치가
/// 계단식으로 끊겨 보인다. 마지막 GPS 속도·진행 방향으로 다음 수신까지
/// 위치를 예측하고, 화면 갱신마다 표시 위치를 예측 위치 쪽으로 부드럽게
/// 당겨 내비 앱처럼 연속으로 움직이게 한다.
/// 경로선에서 30m 안이면 경로선 쪽으로 끌어당겨(스냅) 도로를 벗어나 흔들리지 않게 한다.
struct NaviLocationSmoother {
    private(set) var displayed: CLLocationCoordinate2D?
    private(set) var heading: Double = 0
    private var hasHeading = false
    private var targetHeading: Double = 0
    private var fixCoordinate: CLLocationCoordinate2D?
    private var fixTime: TimeInterval = 0
    private var velocityEast: Double = 0
    private var velocityNorth: Double = 0
    private var lastFrameTime: TimeInterval = 0

    private static func metersPerDegLon(at lat: Double) -> Double {
        111_320.0 * max(0.2, cos(lat * .pi / 180))
    }

    private static func offset(_ c: CLLocationCoordinate2D, east: Double, north: Double)
        -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(
            latitude: c.latitude + north / 111_320.0,
            longitude: c.longitude + east / metersPerDegLon(at: c.latitude))
    }

    private static func delta(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D)
        -> (east: Double, north: Double) {
        ((b.longitude - a.longitude) * metersPerDegLon(at: a.latitude),
         (b.latitude - a.latitude) * 111_320.0)
    }

    /// 새 GPS 좌표를 받는다. 같은 수신이 SwiftUI 갱신으로 여러 번 들어와도 한 번만 반영한다.
    mutating func ingest(coordinate raw: CLLocationCoordinate2D,
                         timestamp: TimeInterval?,
                         speedMps: Double?,
                         course: Double?,
                         route: RoutePolyline) {
        let now = Date().timeIntervalSince1970
        let time = timestamp ?? now
        var coordinate = raw
        // 경로 스냅: 가까울수록 강하게 경로선에 붙인다.
        if !route.isEmpty {
            let projection = route.project(lat: raw.latitude, lon: raw.longitude)
            if projection.offsetM <= 30 {
                let snapped = route.point(at: projection.alongM)
                let weight = projection.offsetM <= 10
                    ? 1.0 : (30 - projection.offsetM) / 20 * 0.7
                coordinate = CLLocationCoordinate2D(
                    latitude: raw.latitude + (snapped.lat - raw.latitude) * weight,
                    longitude: raw.longitude + (snapped.lon - raw.longitude) * weight)
            }
        }
        guard let previousFix = fixCoordinate, displayed != nil else {
            displayed = coordinate
            fixCoordinate = coordinate
            fixTime = time
            lastFrameTime = now
            if let course, course >= 0, (speedMps ?? 0) > 2.5 {
                heading = course; targetHeading = course; hasHeading = true
            }
            return
        }
        let dt = time - fixTime
        // 중복·역행 수신은 버린다(같은 좌표로 속도를 0으로 만들지 않게).
        guard dt > 0.05 else { return }
        let jump = GeoMath.distanceM(lat1: previousFix.latitude, lon1: previousFix.longitude,
                                     lat2: coordinate.latitude, lon2: coordinate.longitude)
        // 터널 출구처럼 크게 튄 위치는 보간으로 끌지 않고 바로 다시 잡는다.
        if jump > 250 || dt > 10 {
            displayed = coordinate
            velocityEast = 0; velocityNorth = 0
        } else {
            let d = Self.delta(from: previousFix, to: coordinate)
            var measuredEast = d.east / dt
            var measuredNorth = d.north / dt
            let measuredSpeed = (measuredEast * measuredEast + measuredNorth * measuredNorth).squareRoot()
            if measuredSpeed > 45 {
                measuredEast *= 45 / measuredSpeed
                measuredNorth *= 45 / measuredSpeed
            }
            // GPS 흔들림이 속도에 그대로 실리지 않게 완만히 섞는다.
            velocityEast += (measuredEast - velocityEast) * 0.45
            velocityNorth += (measuredNorth - velocityNorth) * 0.45
            if let speedMps, speedMps >= 0, let course, course >= 0, speedMps > 2.5 {
                let rad = course * .pi / 180
                velocityEast += (sin(rad) * speedMps - velocityEast) * 0.35
                velocityNorth += (cos(rad) * speedMps - velocityNorth) * 0.35
            } else if let speedMps, speedMps >= 0, speedMps < 0.5 {
                velocityEast *= 0.4
                velocityNorth *= 0.4
            }
        }
        if let course, course >= 0, (speedMps ?? 0) > 2.5 {
            targetHeading = course; hasHeading = true
        } else if jump > 6 {
            targetHeading = GeoMath.bearing(lat1: previousFix.latitude, lon1: previousFix.longitude,
                                            lat2: coordinate.latitude, lon2: coordinate.longitude)
            hasHeading = true
        }
        if !hasHeading { heading = targetHeading }
        fixCoordinate = coordinate
        fixTime = time
    }

    /// 화면 갱신마다 호출해 표시 위치·방위를 한 프레임만큼 전진시킨다.
    @discardableResult
    mutating func advance(now: TimeInterval = Date().timeIntervalSince1970)
        -> CLLocationCoordinate2D? {
        guard let current = displayed, let fix = fixCoordinate else { return nil }
        let dt = min(max(now - lastFrameTime, 0), 0.1)
        lastFrameTime = now
        guard dt > 0 else { return current }
        // 다음 GPS가 오기 전까지 속도만큼 예측하되, 수신이 끊기면 1.5초 뒤 멈춘다.
        let age = min(max(now - fixTime, 0), 1.5)
        let predicted = Self.offset(fix, east: velocityEast * age, north: velocityNorth * age)
        let alpha = 1 - exp(-dt / 0.18)
        let d = Self.delta(from: current, to: predicted)
        displayed = Self.offset(current, east: d.east * alpha, north: d.north * alpha)
        if hasHeading {
            var diff = (targetHeading - heading).truncatingRemainder(dividingBy: 360)
            if diff > 180 { diff -= 360 }
            if diff < -180 { diff += 360 }
            let step = diff * (1 - exp(-dt / 0.35))
            heading = (heading + max(-75 * dt, min(75 * dt, step)) + 360)
                .truncatingRemainder(dividingBy: 360)
        }
        return displayed
    }
}

#if canImport(KNSDK)
import KNSDK
#endif

// MARK: - 내비 모드 (2026-12-18 사용자 승인 시안 navi_mode_example.png)
//
// 계기판 화면 ↔ 내비 모드를 버튼 하나로 오간다.
// - 지도: 카카오내비 SDK(KNSDK)의 지도 뷰(KNMapView)를 쓴다. KNSDK를 못 불러오는
//   빌드에서만 MKMapView로 대체한다. 경로선은 카카오 길찾기 REST로 받은 좌표
//   (RouteGuide.routePoints)를 KATEC 좌표로 바꿔 KNMapPolyline으로 그린다.
//   지도는 다크(driveNight), 진행 방향(heading) 기준 위쪽 고정, 현위치 추적.
// - HUD: 좌상단 다음 회전 카드 + 그다음 안내 1줄, 우상단 단속/제한속도 아이콘,
//   좌하단 휴게소·충전 칩, 우하단 현위치 재정렬 버튼.
// - 하단 콤팩트 바: 속도 + 가속/회생 호, 목적지·남은 시간·거리·도착 시각,
//   배터리·이번 구간, 계기판 보기·안내 종료 버튼.

// MARK: - 지도에 찍는 아이콘 (KNMapView·MKMapView 공용)

/// 현위치(파란 원 + 흰 화살표)와 목적지·단속 카메라 마커 이미지를 그린다.
/// 지도가 진행 방향으로 돌아가므로 현위치 화살표는 화면 기준 위쪽을 가리킨다.
enum NaviMapIcons {
    static let vehicleSize: CGFloat = 40

    static func vehicle() -> UIImage {
        let diameter = vehicleSize
        let size = CGSize(width: diameter, height: diameter)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            let circle = UIBezierPath(ovalIn: CGRect(x: 3, y: 3, width: diameter - 6, height: diameter - 6))
            UIColor(red: 0.180, green: 0.427, blue: 0.980, alpha: 1).setFill()
            circle.fill()
            UIColor.white.setStroke()
            circle.lineWidth = 3
            circle.stroke()
            let arrow = UIBezierPath()
            arrow.move(to: CGPoint(x: diameter / 2, y: diameter * 0.26))
            arrow.addLine(to: CGPoint(x: diameter * 0.70, y: diameter * 0.66))
            arrow.addLine(to: CGPoint(x: diameter / 2, y: diameter * 0.56))
            arrow.addLine(to: CGPoint(x: diameter * 0.30, y: diameter * 0.66))
            arrow.close()
            UIColor.white.setFill()
            arrow.fill()
        }
    }

    static func place(isCamera: Bool) -> UIImage {
        let size: CGFloat = isCamera ? 34 : 26
        let canvas = CGSize(width: size, height: size)
        let renderer = UIGraphicsImageRenderer(size: canvas)
        return renderer.image { _ in
            let red = UIColor(red: 0.949, green: 0.282, blue: 0.302, alpha: 1)
            let green = UIColor(red: 0.133, green: 0.780, blue: 0.427, alpha: 1)
            let rect = CGRect(x: 2, y: 2, width: size - 4, height: size - 4)
            let circle = UIBezierPath(ovalIn: rect)
            (isCamera ? UIColor.white : green).setFill()
            circle.fill()
            (isCamera ? red : UIColor.white).setStroke()
            circle.lineWidth = isCamera ? 4 : 3
            circle.stroke()
            if isCamera,
               let symbol = UIImage(systemName: "video.fill")?
                .withTintColor(.black, renderingMode: .alwaysOriginal) {
                let inner = size * 0.42
                symbol.draw(in: CGRect(x: (size - inner) / 2, y: (size - inner) / 2,
                                       width: inner, height: inner))
            }
        }
    }
}

#if canImport(KNSDK)

// MARK: - 카카오내비 지도 (KNMapView)

/// KNMapView를 담는 그릇. 카카오 SDK 초기화가 끝나 지도 뷰를 만들 수 있게 되면 안에 붙인다.
final class NaviMapContainerView: UIView {
    weak var mapView: UIView?

    override func layoutSubviews() {
        super.layoutSubviews()
        mapView?.frame = bounds
    }
}

/// 카카오 길찾기 경로선 + 현위치 + 목적지 + 앞쪽 단속 카메라를 그리는 카카오내비 다크 지도.
struct NaviMapView: UIViewRepresentable {
    var route: [RoutePoint]
    var destination: CLLocationCoordinate2D?
    var destinationName: String
    var location: CLLocationCoordinate2D?
    /// GPS 수신 시각·속도·진행 방향. 현위치 보간 예측에 쓴다.
    var locationTimestamp: TimeInterval? = nil
    var locationSpeedMps: Double? = nil
    var locationCourse: Double? = nil
    /// 앞쪽 단속 카메라까지 남은 거리(m). 경로선 위에 마커를 찍는다.
    var cameraAheadM: Double?
    /// 현위치를 계속 따라갈지. 사용자가 지도를 움직이면 false가 된다.
    var follow: Bool
    var onUserMove: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> NaviMapContainerView {
        let container = NaviMapContainerView()
        container.backgroundColor = .clear
        context.coordinator.parent = self
        context.coordinator.attachIfNeeded(to: container)
        return container
    }

    func updateUIView(_ container: NaviMapContainerView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.attachIfNeeded(to: container)
        context.coordinator.apply()
    }

    static func dismantleUIView(_ container: NaviMapContainerView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: NaviMapView
        private weak var map: KNMapView?
        private weak var container: NaviMapContainerView?

        private var retryCount = 0
        private var retryScheduled = false
        private var didRequestInit = false
        private var didAddGestures = false
        private var reportedUserMove = false

        private var routeKey = ""
        private var routeCasing: KNMapPolyline?
        private var routeLine: KNMapPolyline?
        private var line = RoutePolyline()

        private var vehicleMarker: KNMapMarker?
        private var destinationMarker: KNMapMarker?
        private var cameraMarker: KNMapMarker?

        // KNMapPolyline.lineColor·KNMapMarker.icon은 assign(unowned unsafe) 속성이라
        // 색·이미지 객체를 여기에 강하게 붙잡아 둔다(임시 객체가 바로 해제되지 않게).
        private let routeCasingColor = UIColor(red: 0.02, green: 0.10, blue: 0.28, alpha: 0.95)
        private let routeLineColor = UIColor(red: 0.180, green: 0.427, blue: 0.980, alpha: 1)
        private let vehicleIcon = NaviMapIcons.vehicle()
        private let destinationIcon = NaviMapIcons.place(isCamera: false)
        private let cameraIcon = NaviMapIcons.place(isCamera: true)

        private var smoother = NaviLocationSmoother()
        private var displayLink: CADisplayLink?
        private var lastProject: CLLocationCoordinate2D?
        private var alongM: Double = 0
        private var lastFollow = false
        private var hasCamera = false
        /// 따라가기를 처음 시작할 때 한 번만 줌을 맞춘다(이후엔 사용자가 바꾼 줌을 유지).
        private var didSetInitialZoom = false

        init(parent: NaviMapView = NaviMapView(route: [], destination: nil, destinationName: "",
                                               location: nil, cameraAheadM: nil, follow: true,
                                               onUserMove: {})) {
            self.parent = parent
            super.init()
        }

        // MARK: 지도 뷰 준비

        /// KNMapView는 KNSDK 초기화 뒤에만 만들 수 있다. 아직이면 잠깐 뒤 다시 시도한다.
        func attachIfNeeded(to container: NaviMapContainerView) {
            guard map == nil else { return }
            self.container = container
            // 앱이 아직 카카오 SDK를 초기화하지 않았으면 저장된 네이티브 앱 키로 초기화를 시작한다.
            if !didRequestInit,
               let data = KeychainStore.load(account: "kakao-native-key"),
               let key = String(data: data, encoding: .utf8), !key.isEmpty {
                didRequestInit = true
                Task { @MainActor in KakaoSafetyService.shared.startIfNeeded(nativeKey: key) }
            }
            let fallbackSize = CGSize(width: 360, height: 420)
            let size = container.bounds.isEmpty ? fallbackSize : container.bounds.size
            guard let sdk = KNSDK.sharedInstance(),
                  let mapView = sdk.makeMapView(withFrame: CGRect(origin: .zero, size: size)) else {
                scheduleRetry(for: container)
                return
            }
            mapView.frame = container.bounds.isEmpty ? CGRect(origin: .zero, size: fallbackSize) : container.bounds
            mapView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            mapView.mapTheme = KNMapTheme.driveNight()
            mapView.isVisibleTraffic = false
            mapView.isVisibleBuilding = true
            mapView.useTiltGesture = false
            mapView.useZoomGesture = true
            mapView.useBearingGesture = true
            mapView.usePanningGesture = true
            mapView.setZoomRange(minimum: 0.1, maximum: 30.0)
            // SDK GPS 위치 표시는 숨기고, 앱이 받은 위치로 직접 차량 마커를 찍는다.
            mapView.userLocation.isVisible = false
            container.addSubview(mapView)
            container.mapView = mapView
            self.map = mapView
            addUserGestureRecognizers(to: mapView)
            apply()
        }

        private func scheduleRetry(for container: NaviMapContainerView) {
            guard !retryScheduled, retryCount < 60 else { return }
            retryScheduled = true
            retryCount += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak container] in
                guard let self else { return }
                self.retryScheduled = false
                guard let container, container.window != nil else { return }
                self.attachIfNeeded(to: container)
            }
        }

        func detach() {
            displayLink?.invalidate()
            displayLink = nil
            for marker in [vehicleMarker, destinationMarker, cameraMarker].compactMap({ $0 }) {
                map?.remove(marker)
            }
            vehicleMarker = nil
            destinationMarker = nil
            cameraMarker = nil
            if let casing = routeCasing { map?.remove(casing) }
            if let line = routeLine { map?.remove(line) }
            routeCasing = nil
            routeLine = nil
            map = nil
        }

        /// 지도 위에서 손가락으로 움직이면 현위치 추적을 끈다(재정렬 버튼으로 돌아온다).
        private func addUserGestureRecognizers(to mapView: KNMapView) {
            guard !didAddGestures else { return }
            didAddGestures = true
            let recognizers: [UIGestureRecognizer] = [
                UIPanGestureRecognizer(target: self, action: #selector(handleUserGesture(_:))),
                UIRotationGestureRecognizer(target: self, action: #selector(handleUserGesture(_:))),
            ]
            for recognizer in recognizers {
                recognizer.delegate = self
                recognizer.cancelsTouchesInView = false
                mapView.addGestureRecognizer(recognizer)
            }
        }

        @objc private func handleUserGesture(_ recognizer: UIGestureRecognizer) {
            guard recognizer.state == .began || recognizer.state == .changed else { return }
            guard parent.follow, !reportedUserMove else { return }
            reportedUserMove = true
            parent.onUserMove()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        // MARK: 좌표 변환 (WGS84 → KATEC)

        private func toFloatPoint(lat: Double, lon: Double) -> FloatPoint? {
            guard let point = KNSDK.sharedInstance()?
                .convertWGS84ToKATEC(withLongitude: lon, latitude: lat) else { return nil }
            return FloatPoint(x: Float(point.x), y: Float(point.y))
        }

        private func toFloatPoint(_ coordinate: CLLocationCoordinate2D) -> FloatPoint? {
            toFloatPoint(lat: coordinate.latitude, lon: coordinate.longitude)
        }

        // MARK: 갱신

        func apply() {
            guard let map else { return }
            if !parent.follow { reportedUserMove = false }
            updateRoute(on: map)
            updateVehicle(on: map)
            updateDestination(on: map)
            updateCamera(on: map)
            updateCameraFollow(on: map)
        }

        private func updateRoute(on map: KNMapView) {
            let key = Self.routeKey(parent.route)
            guard key != routeKey else { return }
            routeKey = key
            if let casing = routeCasing { map.remove(casing) }
            if let line = routeLine { map.remove(line) }
            routeCasing = nil
            routeLine = nil
            line = RoutePolyline()
            guard parent.route.count > 1 else { return }
            // KNMapPolyline 두께는 최대 5. 케이싱(진한 남색) 위에 본선(파랑)을 얹는다.
            let casing = KNMapPolyline.polyline()
            casing.lineColor = routeCasingColor
            casing.lineWidth = 5
            casing.priority = 10
            let main = KNMapPolyline.polyline()
            main.lineColor = routeLineColor
            main.lineWidth = 3
            main.priority = 20
            var added = 0
            for point in parent.route {
                guard let katec = toFloatPoint(lat: point.lat, lon: point.lon) else { continue }
                casing.add(katec)
                main.add(katec)
                added += 1
            }
            guard added > 1 else { return }
            routeCasing = casing
            routeLine = main
            map.add(casing)
            map.add(main)
            line = RoutePolyline(points: parent.route)
        }

        private func updateVehicle(on map: KNMapView) {
            guard let coordinate = parent.location else { return }
            smoother.ingest(coordinate: coordinate,
                            timestamp: parent.locationTimestamp,
                            speedMps: parent.locationSpeedMps,
                            course: parent.locationCourse,
                            route: line)
            startDisplayLinkIfNeeded()
            renderVehicleFrame(on: map)
        }

        private func startDisplayLinkIfNeeded() {
            guard displayLink == nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(displayLinkTick))
            link.preferredFramesPerSecond = 60
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        @objc private func displayLinkTick() {
            guard let map else { return }
            renderVehicleFrame(on: map)
            updateCameraFollow(on: map)
        }

        /// 보간된 현위치를 마커에 찍는다(GPS 수신 때가 아니라 매 프레임).
        private func renderVehicleFrame(on map: KNMapView) {
            guard let coordinate = smoother.advance(),
                  let katec = toFloatPoint(coordinate) else { return }
            if let marker = vehicleMarker {
                marker.coordinate = katec
            } else {
                let marker = KNMapMarker.marker(coordinate: katec)
                marker.icon = vehicleIcon
                // 마커 이미지 원점이 하단 중앙이라 반지름만큼 내려 원 중심을 좌표에 맞춘다.
                marker.pixelOffset = IntPoint(x: 0, y: Int32(NaviMapIcons.vehicleSize * 0.5))
                marker.priority = 50
                marker.isVisibleCalloutBubble = false
                vehicleMarker = marker
                map.add(marker)
            }
        }

        private func updateDestination(on map: KNMapView) {
            guard let coordinate = parent.destination, let katec = toFloatPoint(coordinate) else {
                if let marker = destinationMarker {
                    map.remove(marker)
                    destinationMarker = nil
                }
                return
            }
            if let marker = destinationMarker {
                marker.coordinate = katec
            } else {
                let marker = KNMapMarker.marker(coordinate: katec)
                let icon = destinationIcon
                marker.icon = icon
                marker.pixelOffset = IntPoint(x: 0, y: Int32(icon.size.height * 0.5))
                marker.priority = 30
                marker.isVisibleCalloutBubble = false
                destinationMarker = marker
                map.add(marker)
            }
        }

        private func updateCamera(on map: KNMapView) {
            guard let ahead = parent.cameraAheadM, let location = parent.location,
                  !line.isEmpty else {
                if let marker = cameraMarker {
                    map.remove(marker)
                    cameraMarker = nil
                }
                hasCamera = false
                return
            }
            let moved = lastProject.map {
                GeoMath.distanceM(lat1: $0.latitude, lon1: $0.longitude,
                                  lat2: location.latitude, lon2: location.longitude)
            } ?? .greatestFiniteMagnitude
            if moved > 15 || !hasCamera {
                alongM = line.project(lat: location.latitude, lon: location.longitude).alongM
                lastProject = location
            }
            let point = line.point(at: alongM + ahead)
            guard let katec = toFloatPoint(lat: point.lat, lon: point.lon) else { return }
            if let marker = cameraMarker {
                marker.coordinate = katec
            } else {
                let marker = KNMapMarker.marker(coordinate: katec)
                let icon = cameraIcon
                marker.icon = icon
                marker.pixelOffset = IntPoint(x: 0, y: Int32(icon.size.height * 0.5))
                marker.priority = 40
                marker.isVisibleCalloutBubble = false
                cameraMarker = marker
                map.add(marker)
            }
            hasCamera = true
        }

        private func updateCameraFollow(on map: KNMapView) {
            let recentered = parent.follow && !lastFollow
            lastFollow = parent.follow
            guard parent.follow, let coordinate = smoother.displayed,
                  let katec = toFloatPoint(coordinate) else { return }
            if !didSetInitialZoom {
                didSetInitialZoom = true
                let update = KNMapCameraUpdate.cameraUpdate()
                    .target(to: katec)
                    .zoom(to: 1.0)
                    .bearing(to: Float(smoother.heading))
                map.moveCamera(update, withUserLocation: false)
            } else if recentered {
                let update = KNMapCameraUpdate.cameraUpdate()
                    .target(to: katec)
                    .bearing(to: Float(smoother.heading))
                map.animateCamera(update, duration: 350, withUserLocation: false)
            } else {
                // 매 프레임 보간 위치로 조금씩 옮겨 지도 자체가 끊기지 않게 한다.
                let update = KNMapCameraUpdate.cameraUpdate()
                    .target(to: katec)
                    .bearing(to: Float(smoother.heading))
                map.moveCamera(update, withUserLocation: false)
            }
        }

        static func routeKey(_ points: [RoutePoint]) -> String {
            // 0.7.111: 점 개수·처음·끝만 비교하면 중간 경로가 바뀐 재탐색 경로선을 놓칠 수 있어
            // 앞뒤와 중간 표본점까지 함께 지문으로 만든다.
            RoutePoint.fingerprint(points)
        }
    }
}

#endif

// MARK: - 애플 지도 (위성지도 선택 시 + KNSDK를 못 불러오는 빌드용)

/// 현위치(진행 방향 화살표가 그려진 파란 원).
final class NaviVehicleAnnotation: NSObject, MKAnnotation {
    @objc dynamic var coordinate: CLLocationCoordinate2D
    init(coordinate: CLLocationCoordinate2D) {
        self.coordinate = coordinate
        super.init()
    }
}

/// 목적지 핀 / 단속 카메라 마커처럼 한 점을 찍는 표시.
final class NaviPlaceAnnotation: NSObject, MKAnnotation {
    let title: String?
    let isCamera: Bool
    @objc dynamic var coordinate: CLLocationCoordinate2D

    init(coordinate: CLLocationCoordinate2D, title: String?, isCamera: Bool) {
        self.coordinate = coordinate
        self.title = title
        self.isCamera = isCamera
        super.init()
    }
}

/// 현위치 파란 원. 지도가 진행 방향으로 돌아가므로 화살표는 화면 기준 위쪽을 가리킨다.
final class NaviVehicleMarkerView: MKAnnotationView {
    static let diameter: CGFloat = NaviMapIcons.vehicleSize
    /// 지도 카메라 방향 대비 화살표를 돌릴 각도(도). 따라가는 중에는 0.
    var markerHeading: Double = 0 {
        didSet {
            imageView?.transform = CGAffineTransform(rotationAngle: CGFloat(markerHeading * .pi / 180))
        }
    }
    private weak var imageView: UIImageView?

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        let size = Self.diameter
        frame = CGRect(x: 0, y: 0, width: size, height: size)
        backgroundColor = .clear
        canShowCallout = false
        isUserInteractionEnabled = false
        let view = UIImageView(image: NaviMapIcons.vehicle())
        view.frame = bounds
        addSubview(view)
        imageView = view
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 목적지(초록 원) · 단속 카메라(빨간 원) 마커.
final class NaviPlaceMarkerView: MKAnnotationView {
    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        let isCamera = (annotation as? NaviPlaceAnnotation)?.isCamera ?? false
        let image = NaviMapIcons.place(isCamera: isCamera)
        frame = CGRect(x: 0, y: 0, width: image.size.width, height: image.size.height)
        backgroundColor = .clear
        canShowCallout = false
        isUserInteractionEnabled = false
        self.image = image
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 카카오 길찾기 경로선 + 현위치 + 목적지 + 앞쪽 단속 카메라를 그리는 다크 지도.
struct AppleNaviMapView: UIViewRepresentable {
    var route: [RoutePoint]
    var destination: CLLocationCoordinate2D?
    var destinationName: String
    var location: CLLocationCoordinate2D?
    /// GPS 수신 시각·속도·진행 방향. 현위치 보간 예측에 쓴다.
    var locationTimestamp: TimeInterval? = nil
    var locationSpeedMps: Double? = nil
    var locationCourse: Double? = nil
    /// 앞쪽 단속 카메라까지 남은 거리(m). 경로선 위에 마커를 찍는다.
    var cameraAheadM: Double?
    /// 현위치를 계속 따라갈지. 사용자가 지도를 움직이면 false가 된다.
    var follow: Bool
    var onUserMove: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.overrideUserInterfaceStyle = .dark
        map.mapType = .hybrid
        map.pointOfInterestFilter = .excludingAll
        map.showsCompass = false
        map.showsScale = false
        map.showsBuildings = false
        map.showsUserLocation = false
        map.isPitchEnabled = false
        map.isRotateEnabled = true
        map.isZoomEnabled = true
        context.coordinator.bind(map: map)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.apply()
    }

    static func dismantleUIView(_ map: MKMapView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: AppleNaviMapView
        private weak var map: MKMapView?

        private var routeCasing: MKPolyline?
        private var routeLine: MKPolyline?
        private var routeKey = ""
        private var line = RoutePolyline()

        private let vehicle = NaviVehicleAnnotation(
            coordinate: CLLocationCoordinate2D(latitude: 0, longitude: 0))
        private var vehicleAdded = false
        private var destinationMarker: NaviPlaceAnnotation?
        private var cameraMarker: NaviPlaceAnnotation?

        private var smoother = NaviLocationSmoother()
        private var displayLink: CADisplayLink?
        private var lastProject: CLLocationCoordinate2D?
        private var alongM: Double = 0
        private var lastFollow = false
        private var hasCamera = false

        init(parent: AppleNaviMapView = AppleNaviMapView(route: [], destination: nil, destinationName: "",
                                               location: nil, cameraAheadM: nil, follow: true,
                                               onUserMove: {})) {
            self.parent = parent
            super.init()
        }

        func bind(map: MKMapView) {
            self.map = map
        }

        func detach() {
            displayLink?.invalidate()
            displayLink = nil
            map = nil
        }

        // MARK: 갱신

        func apply() {
            guard let map else { return }
            updateRoute(on: map)
            updateVehicle(on: map)
            updateDestination(on: map)
            updateCamera(on: map)
            updateCameraFollow(on: map)
        }

        private func updateRoute(on map: MKMapView) {
            let key = Self.routeKey(parent.route)
            guard key != routeKey else { return }
            routeKey = key
            if let casing = routeCasing { map.removeOverlay(casing) }
            if let line = routeLine { map.removeOverlay(line) }
            routeCasing = nil
            routeLine = nil
            line = RoutePolyline()
            guard parent.route.count > 1 else { return }
            var coordinates = parent.route.map {
                CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon)
            }
            if coordinates.count <= 2 {
                // 2점뿐이면 MapKit이 그리지 못하는 경우가 있어 그대로 둔다.
                let straight = MKPolyline(coordinates: &coordinates, count: coordinates.count)
                routeLine = straight
                map.addOverlay(straight, level: .aboveRoads)
                return
            }
            let casing = MKPolyline(coordinates: &coordinates, count: coordinates.count)
            let main = MKPolyline(coordinates: &coordinates, count: coordinates.count)
            routeCasing = casing
            routeLine = main
            map.addOverlay(casing, level: .aboveRoads)
            map.addOverlay(main, level: .aboveRoads)
            line = RoutePolyline(points: parent.route)
        }

        private func updateVehicle(on map: MKMapView) {
            guard let coordinate = parent.location else { return }
            smoother.ingest(coordinate: coordinate,
                            timestamp: parent.locationTimestamp,
                            speedMps: parent.locationSpeedMps,
                            course: parent.locationCourse,
                            route: line)
            startDisplayLinkIfNeeded()
            renderVehicleFrame(on: map)
        }

        private func startDisplayLinkIfNeeded() {
            guard displayLink == nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(displayLinkTick))
            link.preferredFramesPerSecond = 60
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        @objc private func displayLinkTick() {
            guard let map else { return }
            renderVehicleFrame(on: map)
            updateCameraFollow(on: map)
        }

        private func renderVehicleFrame(on map: MKMapView) {
            guard let coordinate = smoother.advance() else { return }
            vehicle.coordinate = coordinate
            if !vehicleAdded {
                map.addAnnotation(vehicle)
                vehicleAdded = true
            }
        }

        private func updateDestination(on map: MKMapView) {
            guard let coordinate = parent.destination else {
                if let marker = destinationMarker {
                    map.removeAnnotation(marker)
                    destinationMarker = nil
                }
                return
            }
            if let marker = destinationMarker {
                marker.coordinate = coordinate
            } else {
                let marker = NaviPlaceAnnotation(coordinate: coordinate,
                                                 title: parent.destinationName, isCamera: false)
                destinationMarker = marker
                map.addAnnotation(marker)
            }
        }

        private func updateCamera(on map: MKMapView) {
            guard let ahead = parent.cameraAheadM, let location = parent.location,
                  !line.isEmpty else {
                if let marker = cameraMarker {
                    map.removeAnnotation(marker)
                    cameraMarker = nil
                }
                hasCamera = false
                return
            }
            let moved = lastProject.map {
                GeoMath.distanceM(lat1: $0.latitude, lon1: $0.longitude,
                                  lat2: location.latitude, lon2: location.longitude)
            } ?? .greatestFiniteMagnitude
            if moved > 15 || !hasCamera {
                alongM = line.project(lat: location.latitude, lon: location.longitude).alongM
                lastProject = location
            }
            let point = line.point(at: alongM + ahead)
            let coordinate = CLLocationCoordinate2D(latitude: point.lat, longitude: point.lon)
            if let marker = cameraMarker {
                marker.coordinate = coordinate
            } else {
                let marker = NaviPlaceAnnotation(coordinate: coordinate,
                                                 title: "단속 카메라", isCamera: true)
                cameraMarker = marker
                map.addAnnotation(marker)
            }
            hasCamera = true
        }

        private func updateCameraFollow(on map: MKMapView) {
            let recentered = parent.follow && !lastFollow
            lastFollow = parent.follow
            guard parent.follow, let coordinate = smoother.displayed else { return }
            let camera = MKMapCamera(lookingAtCenter: coordinate, fromDistance: 900,
                                     pitch: 0, heading: smoother.heading)
            map.setCamera(camera, animated: recentered)
        }

        static func routeKey(_ points: [RoutePoint]) -> String {
            // 0.7.111: 점 개수·처음·끝만 비교하면 중간 경로가 바뀐 재탐색 경로선을 놓칠 수 있어
            // 앞뒤와 중간 표본점까지 함께 지문으로 만든다.
            RoutePoint.fingerprint(points)
        }

        // MARK: MKMapViewDelegate

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let polyline = overlay as? MKPolyline else {
                return MKOverlayRenderer(overlay: overlay)
            }
            let renderer = MKPolylineRenderer(polyline: polyline)
            if overlay === routeCasing {
                renderer.strokeColor = UIColor(red: 0.02, green: 0.10, blue: 0.28, alpha: 0.95)
                renderer.lineWidth = 16
            } else {
                renderer.strokeColor = UIColor(red: 0.180, green: 0.427, blue: 0.980, alpha: 1)
                renderer.lineWidth = 9
            }
            renderer.lineCap = .round
            renderer.lineJoin = .round
            return renderer
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is NaviVehicleAnnotation {
                let id = "naviVehicle"
                if let view = mapView.dequeueReusableAnnotationView(withIdentifier: id)
                    as? NaviVehicleMarkerView {
                    view.annotation = annotation
                    return view
                }
                let view = NaviVehicleMarkerView(annotation: annotation, reuseIdentifier: id)
                view.markerHeading = 0
                return view
            }
            if let place = annotation as? NaviPlaceAnnotation {
                let id = place.isCamera ? "naviCamera" : "naviDestination"
                if let view = mapView.dequeueReusableAnnotationView(withIdentifier: id) {
                    view.annotation = annotation
                    return view
                }
                return NaviPlaceMarkerView(annotation: annotation, reuseIdentifier: id)
            }
            return nil
        }

        /// 지도가 돌아간 만큼 현위치 화살표도 화면 위쪽을 향하게 맞춘다.
        func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
            guard let view = mapView.view(for: vehicle) as? NaviVehicleMarkerView else { return }
            let offset = smoother.heading - mapView.camera.heading
            view.markerHeading = GeoMath.angleDiff(smoother.heading, mapView.camera.heading) < 6 ? 0 : offset
        }

        func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
            guard parent.follow, Self.hasActiveGesture(mapView) else { return }
            parent.onUserMove()
        }

        /// 지도가 스스로 움직인 것(카메라 설정)과 사용자가 민 것을 구분한다.
        private static func hasActiveGesture(_ mapView: MKMapView) -> Bool {
            for view in mapView.subviews {
                for recognizer in view.gestureRecognizers ?? [] {
                    if recognizer.state == .began || recognizer.state == .changed {
                        return true
                    }
                }
            }
            return false
        }
    }
}


#if !canImport(KNSDK)
/// KNSDK를 못 불러오는 빌드에서는 애플 지도가 일반지도 역할도 한다.
typealias NaviMapView = AppleNaviMapView
#endif

// MARK: - 내비 모드 화면

struct NaviModeView: View {
    var guide: RouteGuide?
    var destinationName: String
    var destinationLatitude: Double?
    var destinationLongitude: Double?
    var currentLatitude: Double?
    var currentLongitude: Double?
    var currentTimestamp: TimeInterval? = nil
    var currentSpeedMps: Double? = nil
    var currentCourse: Double? = nil
    var camera: CameraAlert?
    var limitKmh: Int?
    /// 앞쪽 단속 카메라까지 남은 거리. 지도 마커 위치를 잡는 데 쓴다.
    var cameraAheadM: Double?
    var speedKmh: Double
    var powerKw: Int?
    var batteryPercent: Int?
    var rangeKm: Double?
    var tripDistanceText: String
    var cameraWarning: Bool
    var onShowDashboard: () -> Void
    var onEndGuidance: () -> Void

    /// 현위치 추적 중인지. 지도를 직접 움직이면 꺼지고, 재정렬 버튼으로 돌아온다.
    @State private var following = true
    /// 정션뷰·차선 안내(카카오 KNSDK 경로 안내) 오버레이를 위해 공유 서비스를 본다.
    @ObservedObject private var kakaoSafety = KakaoSafetyService.shared
    /// 일반(카카오)/위성(애플) 지도 선택. 설정 탭 토글과 같은 값을 쓴다.
    @AppStorage(DriveSettingsKey.naviMapSatellite) private var satelliteMap = false
    /// 단속 경고 번쩍임 토글(애니메이션 반복용). 계기판과 같은 규칙.
    @State private var cameraPulseOn = false
    /// 작은 게이지가 0.2초 간격 정수 kW를 계단처럼 끊기지 않고 따라가도록
    /// 저역통과 스무딩(EMA)한 파워 값. 계기판과 같은 방식.
    @State private var gaugePowerKw: Double = 0

    var body: some View {
        GeometryReader { geo in
            ZStack {
                VStack(spacing: 10) {
                    mapSection
                    compactBar
                }
                .padding(.horizontal, 14)
                // 정션뷰·차선 안내 오버레이(0.7.112): 계기판과 같은 설정값으로 내비 모드 위에 띄운다.
                RouteGuideOverlayLayer(junctionImage: kakaoSafety.junctionImage,
                                       laneInfos: kakaoSafety.laneInfos,
                                       containerSize: geo.size)
            }
        }
        .onAppear {
            // 내비 모드로 들어온 순간의 파워에서 바로 출발한다(값이 그대로면 onChange가 안 온다).
            if let power = powerKw { gaugePowerKw = Double(power) }
        }
        .onChange(of: powerKw) { newPower in
            guard let newPower else { gaugePowerKw = 0; return }
            gaugePowerKw += (Double(newPower) - gaugePowerKw) * 0.38
        }
    }

    // MARK: 지도 + HUD

    private var mapSection: some View {
        ZStack {
            Group {
                if satelliteMap {
                    AppleNaviMapView(route: guide?.routePoints ?? [],
                                     destination: destinationCoordinate,
                                     destinationName: destinationName,
                                     location: currentCoordinate,
                                     locationTimestamp: currentTimestamp,
                                     locationSpeedMps: currentSpeedMps,
                                     locationCourse: currentCourse,
                                     cameraAheadM: cameraAheadM,
                                     follow: following,
                                     onUserMove: { following = false })
                } else {
                    NaviMapView(route: guide?.routePoints ?? [],
                                destination: destinationCoordinate,
                                destinationName: destinationName,
                                location: currentCoordinate,
                                locationTimestamp: currentTimestamp,
                                locationSpeedMps: currentSpeedMps,
                                locationCourse: currentCourse,
                                cameraAheadM: cameraAheadM,
                                follow: following,
                                onUserMove: { following = false })
                }
            }
                .background(DriveTheme.card.opacity(0.6))
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))

            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 8) {
                    tbtBlock
                    Spacer(minLength: 4)
                    cameraBlock
                }
                Spacer(minLength: 0)
                HStack(alignment: .bottom, spacing: 8) {
                    restChip
                    Spacer(minLength: 4)
                    mapTypeButton
                    recenterButton
                }
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(DriveTheme.stroke, lineWidth: 1)
        )
    }

    /// 좌상단 다음 회전 카드 + 그다음 안내 한 줄.
    private var tbtBlock: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                TurnIcon(symbol: RouteGuide.symbolName(type: guide?.nextGuideType, guidance: guide?.nextGuidance ?? ""),
                         size: 34, weight: .bold)
                    .foregroundStyle(Color.white)
                    .frame(width: 40)
                VStack(alignment: .leading, spacing: 0) {
                    Text(guide.map { distanceText($0.nextDistanceM) } ?? "—")
                        .font(.system(size: 36, weight: .heavy))
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    Text(tbtText)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.88))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                LinearGradient(colors: [DriveTheme.blue, DriveTheme.blueDeep],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))

            if !subGuidanceText.isEmpty {
                Text(subGuidanceText)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.9))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .background(Color(red: 0.055, green: 0.094, blue: 0.196).opacity(0.94))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var tbtText: String {
        guard let guide else {
            return destinationName.isEmpty ? "목적지를 보내면 안내가 시작돼요" : "경로를 받는 중"
        }
        let guidance = guide.nextGuidance.trimmingCharacters(in: .whitespacesAndNewlines)
        return guidance.isEmpty ? (destinationName.isEmpty ? "직진" : destinationName) : guidance
    }

    /// "다음 1.2 km 앞 좌회전 · 마곡중앙로" 한 줄.
    private var subGuidanceText: String {
        guard let guide, !guide.secondGuidance.isEmpty else { return "" }
        let second = guide.secondGuidance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !second.isEmpty else { return "" }
        return "다음 \(distanceText(guide.secondDistanceM)) 앞 \(second)"
    }

    /// 우상단 단속 카메라(또는 도로 제한속도) 아이콘 + 남은 거리.
    @ViewBuilder
    private var cameraBlock: some View {
        if camera != nil || limitKmh != nil {
            Group {
                if let camera {
                    CameraAlertIcon(
                        limitKmh: camera.limitKmh ?? limitKmh,
                        distanceM: camera.isSection
                            ? Double(camera.sectionRemainM ?? Int(camera.distanceM))
                            : camera.distanceM,
                        isSection: camera.isSection,
                        isBackward: camera.isBackward,
                        sectionAvgSpeedKmh: camera.sectionAvgSpeedKmh,
                        diameter: 58,
                        showsSectionHeader: false)
                } else if let limit = limitKmh {
                    CameraAlertIcon(limitKmh: limit, diameter: 58)
                }
            }
            .padding(8)
            .background(DriveTheme.card.opacity(0.92))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(DriveTheme.stroke, lineWidth: 1)
            )
        }
    }

    /// 좌하단 다음 휴게소·충전 정보 칩. 유효한 정보가 있을 때만 보여 준다.
    @ViewBuilder
    private var restChip: some View {
        if let rest = guide?.restAreas.first {
            HStack(spacing: 7) {
                RestChargerIconView(icon: .restArea, size: 22)
                Text("\(restShortName(rest.name)) · \(distanceText(rest.distanceM))")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.black.opacity(0.6))
            .clipShape(Capsule())
            .overlay(Capsule().stroke(DriveTheme.stroke, lineWidth: 1))
        }
    }

    /// 우하단 일반/위성 지도 전환 버튼. 설정 토글과 같은 값을 바꾼다.
    private var mapTypeButton: some View {
        Button {
            satelliteMap.toggle()
        } label: {
            VStack(spacing: 1) {
                Image(systemName: satelliteMap ? "map.fill" : "globe.asia.australia.fill")
                    .font(.system(size: 16, weight: .bold))
                Text(satelliteMap ? "일반" : "위성")
                    .font(.system(size: 10, weight: .heavy))
            }
            .foregroundStyle(Color.white)
            .frame(width: 44, height: 44)
            .background(DriveTheme.card.opacity(0.92))
            .clipShape(Circle())
            .overlay(Circle().stroke(DriveTheme.stroke, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    /// 우하단 현위치 재정렬(자동 추적 복귀) 버튼.
    private var recenterButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { following = true }
        } label: {
            Image(systemName: following ? "location.fill" : "location")
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(following ? Color.white : DriveTheme.blue)
                .frame(width: 44, height: 44)
                .background(DriveTheme.card.opacity(0.92))
                .clipShape(Circle())
                .overlay(Circle().stroke(DriveTheme.stroke, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    // MARK: 하단 콤팩트 바

    private var compactBar: some View {
        HStack(alignment: .center, spacing: 12) {
            compactGauge
            VStack(alignment: .leading, spacing: 6) {
                Text(destinationName.isEmpty ? "목적지 없음" : destinationName)
                    .font(.system(size: 20, weight: .heavy))
                    .foregroundStyle(DriveTheme.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(remainingLine)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(red: 0.45, green: 0.68, blue: 1.0))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                HStack(spacing: 7) {
                    if let batteryPercent {
                        naviChip("배터리 \(batteryPercent)%\(rangeSuffix)",
                                 tint: batteryPercent <= 20 ? DriveTheme.orange : DriveTheme.green)
                    }
                    naviChip("이번 구간 \(tripDistanceText)", tint: DriveTheme.textSecondary)
                }
                HStack(spacing: 8) {
                    Button(action: onShowDashboard) {
                        Text("계기판 보기")
                            .font(.system(size: 15, weight: .heavy))
                            .foregroundStyle(Color.white)
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .background(DriveTheme.blue)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    Button(action: onEndGuidance) {
                        Text("안내 종료")
                            .font(.system(size: 15, weight: .heavy))
                            .foregroundStyle(DriveTheme.red)
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .background(DriveTheme.cardRaised)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DriveTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func naviChip(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(tint)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(DriveTheme.cardRaised)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    /// 계기판과 같은 규칙의 작은 속도계(가속 파랑 · 회생 초록 · 단속 경고 번쩍임).
    private var compactGauge: some View {
        let speed = max(0, speedKmh)
        let power: Double? = powerKw == nil ? nil : gaugePowerKw
        let driveFraction: Double
        let regenFraction: Double
        if let power {
            // 계기판과 같은 비선형(sqrt) 스케일·같은 호 비율(0.46): 15kW≈32%, 50kW≈58%, 150kW+ 100%.
            driveFraction = power > 0 ? min((power / 150.0).squareRoot(), 1) : 0
            // 회생제동: 10kW≈43%, 25kW≈67%, 55kW+ 100%.
            regenFraction = power < 0 ? min((-power / 55.0).squareRoot(), 1) : 0
        } else {
            driveFraction = min(speed / 200.0, 1)
            regenFraction = 0
        }
        let sweep = 0.46
        return ZStack {
            Circle()
                .stroke(Color.white.opacity(0.10), style: StrokeStyle(lineWidth: 8, lineCap: .round))
            if cameraWarning {
                Circle()
                    .fill(DriveTheme.red.opacity(0.55))
                    .scaleEffect(0.86)
                    .opacity(cameraPulseOn ? 1 : 0.15)
                    .animation(.easeInOut(duration: 0.55)
                        .repeatForever(autoreverses: true), value: cameraPulseOn)
                    .onAppear { cameraPulseOn = true }
                    .onDisappear { cameraPulseOn = false }
                    .allowsHitTesting(false)
            }
            Circle()
                .trim(from: 0, to: driveFraction * sweep)
                .stroke(DriveTheme.blue, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.25), value: driveFraction)
            Circle()
                .trim(from: 0, to: regenFraction * sweep)
                .stroke(DriveTheme.green, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .scaleEffect(x: -1, y: 1)
                .animation(.easeOut(duration: 0.25), value: regenFraction)
            VStack(spacing: 0) {
                Text("\(Int(speed))")
                    .font(.system(size: 40, weight: .heavy))
                    .foregroundStyle(DriveTheme.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                Text("km/h")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DriveTheme.textSecondary)
            }
        }
        .frame(width: 110, height: 110)
    }

    // MARK: 값

    private var currentCoordinate: CLLocationCoordinate2D? {
        guard let currentLatitude, let currentLongitude else { return nil }
        return CLLocationCoordinate2D(latitude: currentLatitude, longitude: currentLongitude)
    }

    private var destinationCoordinate: CLLocationCoordinate2D? {
        guard let destinationLatitude, let destinationLongitude else { return nil }
        return CLLocationCoordinate2D(latitude: destinationLatitude, longitude: destinationLongitude)
    }

    private var rangeSuffix: String {
        guard let rangeKm else { return "" }
        return String(format: " · %.0fkm", rangeKm)
    }

    /// "18분 남음 · 4.2 km · 10:10 도착"
    private var remainingLine: String {
        guard let guide else { return "경로 안내 대기 중" }
        let minutes = max(0, guide.durationSec / 60)
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        let arrival = formatter.string(from: Date().addingTimeInterval(guide.durationSec))
        let minutesText = minutes >= 60
            ? String(format: "%d시간 %d분", Int(minutes) / 60, Int(minutes) % 60)
            : "\(Int(minutes.rounded()))분"
        return "\(minutesText) 남음 · \(String(format: "%.1f", guide.remainingM / 1000)) km · \(arrival) 도착"
    }

    private func distanceText(_ meters: Double) -> String {
        meters >= 1000 ? String(format: "%.1f km", meters / 1000) : "\(Int(meters.rounded())) m"
    }

    /// "입장휴게소(서울방향)" → "입장휴게소 서울방향"
    private func restShortName(_ name: String) -> String {
        name.replacingOccurrences(of: "(", with: " ")
            .replacingOccurrences(of: ")", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    /// 안내 문구에 맞는 회전 화살표.
}
