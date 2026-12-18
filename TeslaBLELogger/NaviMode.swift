import SwiftUI
import MapKit
import UIKit

// MARK: - 내비 모드 (2026-12-18 사용자 승인 시안 navi_mode_example.png)
//
// 계기판 화면 ↔ 내비 모드를 버튼 하나로 오간다.
// - 지도: MapKit(MKMapView)을 쓴다. KNSDK 지도 뷰는 앱 키 인증·수명주기 래핑이
//   불확실하고 `#if canImport(KNSDK)` 밖에서도 빌드가 깨지지 않아야 해서, 경로선은
//   카카오 길찾기 REST로 받은 좌표(RouteGuide.routePoints)를 그대로 그린다.
//   지도는 다크, 진행 방향(heading) 기준 위쪽 고정, 현위치 추적.
// - HUD: 좌상단 다음 회전 카드 + 그다음 안내 1줄, 우상단 단속/제한속도 아이콘,
//   좌하단 휴게소·충전 칩, 우하단 현위치 재정렬 버튼.
// - 하단 콤팩트 바: 속도 + 가속/회생 호, 목적지·남은 시간·거리·도착 시각,
//   배터리·이번 구간, 계기판 보기·안내 종료 버튼.

// MARK: - 지도에 찍는 표시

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

// MARK: - 지도 표시 뷰

/// 현위치 파란 원. 지도가 진행 방향으로 돌아가므로 화살표는 화면 기준 위쪽을 가리킨다.
final class NaviVehicleMarkerView: MKAnnotationView {
    static let diameter: CGFloat = 40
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
        let view = UIImageView(image: Self.drawImage())
        view.frame = bounds
        addSubview(view)
        imageView = view
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func drawImage() -> UIImage {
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
}

/// 목적지(초록 원) · 단속 카메라(빨간 원) 마커.
final class NaviPlaceMarkerView: MKAnnotationView {
    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        let isCamera = (annotation as? NaviPlaceAnnotation)?.isCamera ?? false
        let size: CGFloat = isCamera ? 34 : 26
        frame = CGRect(x: 0, y: 0, width: size, height: size)
        backgroundColor = .clear
        canShowCallout = false
        isUserInteractionEnabled = false
        image = Self.drawImage(isCamera: isCamera, size: size)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func drawImage(isCamera: Bool, size: CGFloat) -> UIImage {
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

// MARK: - 지도 래퍼

/// 카카오 길찾기 경로선 + 현위치 + 목적지 + 앞쪽 단속 카메라를 그리는 다크 지도.
struct NaviMapView: UIViewRepresentable {
    var route: [RoutePoint]
    var destination: CLLocationCoordinate2D?
    var destinationName: String
    var location: CLLocationCoordinate2D?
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
        map.mapType = .standard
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

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: NaviMapView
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

        private var heading: Double = 0
        private var lastCenter: CLLocationCoordinate2D?
        /// 카메라를 마지막으로 옮긴 위치. updateVehicle이 lastCenter를 먼저 갱신하므로 따로 둔다.
        private var lastCameraCenter: CLLocationCoordinate2D?
        private var lastProject: CLLocationCoordinate2D?
        private var alongM: Double = 0
        private var lastFollow = false
        private var hasCamera = false

        init(parent: NaviMapView = NaviMapView(route: [], destination: nil, destinationName: "",
                                               location: nil, cameraAheadM: nil, follow: true,
                                               onUserMove: {})) {
            self.parent = parent
            super.init()
        }

        func bind(map: MKMapView) {
            self.map = map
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
            let moved = lastCenter.map {
                GeoMath.distanceM(lat1: $0.latitude, lon1: $0.longitude,
                                  lat2: coordinate.latitude, lon2: coordinate.longitude) ?? 0
            } ?? .greatestFiniteMagnitude
            if moved > 8 {
                if let lastCenter {
                    let to = GeoMath.bearing(lat1: lastCenter.latitude, lon1: lastCenter.longitude,
                                             lat2: coordinate.latitude, lon2: coordinate.longitude)
                    // 8m 넘게 움직였을 때만 방위를 새로 잡는다(GPS 흔들림으로 화면이 돌지 않게).
                    // 진행 방향에서 12도 이상 틀어졌을 때만 바꿔, 곡선에서 천천히 따라 돈다.
                    if heading == 0 || GeoMath.angleDiff(to, heading) >= 12 { heading = to }
                }
                lastCenter = coordinate
            }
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
                                  lat2: location.latitude, lon2: location.longitude) ?? 0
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
            guard let coordinate = parent.location else { return }
            let recentered = parent.follow && !lastFollow
            lastFollow = parent.follow
            guard parent.follow else { return }
            let moved = lastCameraCenter.map {
                GeoMath.distanceM(lat1: $0.latitude, lon1: $0.longitude,
                                  lat2: coordinate.latitude, lon2: coordinate.longitude) ?? 0
            } ?? .greatestFiniteMagnitude
            let headingChanged = GeoMath.angleDiff(map.camera.heading, heading) > 2
            guard recentered || moved > 2 || headingChanged else { return }
            lastCameraCenter = coordinate
            let camera = MKMapCamera(lookingAtCenter: coordinate, fromDistance: 900,
                                     pitch: 0, heading: heading)
            map.setCamera(camera, animated: !recentered)
        }

        static func routeKey(_ points: [RoutePoint]) -> String {
            guard let first = points.first, let last = points.last else { return "0" }
            return "\(points.count)|\(first.lat),\(first.lon)|\(last.lat),\(last.lon)"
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
            let offset = heading - mapView.camera.heading
            view.markerHeading = GeoMath.angleDiff(heading, mapView.camera.heading) < 6 ? 0 : offset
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

// MARK: - 내비 모드 화면

struct NaviModeView: View {
    var guide: RouteGuide?
    var destinationName: String
    var destinationLatitude: Double?
    var destinationLongitude: Double?
    var currentLatitude: Double?
    var currentLongitude: Double?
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
    var cameraWarningStrong: Bool
    var onShowDashboard: () -> Void
    var onEndGuidance: () -> Void

    /// 현위치 추적 중인지. 지도를 직접 움직이면 꺼지고, 재정렬 버튼으로 돌아온다.
    @State private var following = true
    /// 단속 경고 번쩍임 토글(애니메이션 반복용). 계기판과 같은 규칙.
    @State private var cameraPulseOn = false

    var body: some View {
        VStack(spacing: 10) {
            mapSection
            compactBar
        }
        .padding(.horizontal, 14)
    }

    // MARK: 지도 + HUD

    private var mapSection: some View {
        ZStack {
            NaviMapView(route: guide?.routePoints ?? [],
                        destination: destinationCoordinate,
                        destinationName: destinationName,
                        location: currentCoordinate,
                        cameraAheadM: cameraAheadM,
                        follow: following,
                        onUserMove: { following = false })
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
                Image(systemName: naviTurnIcon(guide?.nextGuidance ?? ""))
                    .font(.system(size: 34, weight: .bold))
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
        let driveFraction: Double
        let regenFraction: Double
        if let power = powerKw {
            driveFraction = power > 0 ? min(Double(power) / 200.0, 1) : 0
            regenFraction = power < 0 ? min(Double(-power) / 80.0, 1) : 0
        } else {
            driveFraction = min(speed / 200.0, 1)
            regenFraction = 0
        }
        let sweep = 0.34
        return ZStack {
            Circle()
                .stroke(Color.white.opacity(0.10), style: StrokeStyle(lineWidth: 8, lineCap: .round))
            if cameraWarning {
                Circle()
                    .fill(DriveTheme.red.opacity(cameraWarningStrong ? 0.55 : 0.35))
                    .scaleEffect(0.86)
                    .opacity(cameraPulseOn ? 1 : 0.15)
                    .animation(.easeInOut(duration: cameraWarningStrong ? 0.55 : 0.85)
                        .repeatForever(autoreverses: true), value: cameraPulseOn)
                    .onAppear { cameraPulseOn = true }
                    .onDisappear { cameraPulseOn = false }
                    .allowsHitTesting(false)
            }
            Circle()
                .trim(from: 0, to: driveFraction > 0 ? max(driveFraction * sweep, 0.02) : 0)
                .stroke(DriveTheme.blue, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.28), value: driveFraction)
            Circle()
                .trim(from: 0, to: regenFraction > 0 ? max(regenFraction * sweep, 0.02) : 0)
                .stroke(DriveTheme.green, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .scaleEffect(x: -1, y: 1)
                .animation(.easeOut(duration: 0.28), value: regenFraction)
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
    private func naviTurnIcon(_ guidance: String) -> String {
        if guidance.contains("유턴") { return "arrow.uturn.left" }
        if guidance.contains("좌회전") || guidance.contains("왼쪽") { return "arrow.turn.up.left" }
        if guidance.contains("우회전") || guidance.contains("오른쪽") { return "arrow.turn.up.right" }
        if guidance.contains("목적지") || guidance.contains("도착") { return "mappin.and.ellipse" }
        if guidance.contains("출구") || guidance.contains("진출") { return "arrow.up.right" }
        return "arrow.up"
    }
}
