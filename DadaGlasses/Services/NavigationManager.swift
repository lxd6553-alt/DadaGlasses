import Foundation
import Combine
import CoreLocation
import MapKit

/// 原生苹果地图（国内为高德底层数据，0 地图 Key 免费！）+ 锁屏后台实时导航推送引擎
final class NavigationManager: NSObject, ObservableObject {
    enum TravelMode: String, CaseIterable {
        case driving = "驾车"
        case walking = "步行"
    }

    @Published var currentLocation: CLLocation?
    @Published var currentCity: String = "南宁市"
    @Published var currentAddress: String = "定位中..."
    @Published var speedKmh: Int = 0
    @Published var travelMode: TravelMode = .driving

    @Published var isNavigating = false
    @Published var destinationName = ""
    @Published var destinationCoord: CLLocationCoordinate2D?
    @Published var searchResults: [MKMapItem] = []
    @Published var routePolyline: MKPolyline?

    @Published var nextArrow = "↑"
    @Published var nextDirCode = 0
    @Published var nextActionText = "保持直行"
    @Published var nextDistText = "--"
    @Published var totalRemainText = "--"
    @Published var etaText = "--"
    @Published var statusNote = "输入目的地即可沿真实马路逐路口导航"

    private let locationManager = CLLocationManager()
    private let geocoder = CLGeocoder()
    private weak var ble: GlassesBLEManager?

    private var activeSteps: [MKRoute.Step] = []
    private var stepIndex = 0
    private var routeCoords: [CLLocationCoordinate2D] = []
    private var lastGeocodeDate = Date.distantPast
    private var lastBlePushDate = Date.distantPast
    private var lastPushedDir = -1

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = 3
        locationManager.pausesLocationUpdatesAutomatically = false
    }

    func attachBLE(_ ble: GlassesBLEManager) {
        self.ble = ble
    }

    func requestPermissionsAndLocate() {
        locationManager.requestWhenInUseAuthorization()
        locationManager.startUpdatingLocation()
    }

    func requestAlwaysForBackgroundNav() {
        locationManager.requestAlwaysAuthorization()
        if let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String],
           modes.contains("location") {
            locationManager.allowsBackgroundLocationUpdates = true
            locationManager.showsBackgroundLocationIndicator = true
        }
    }

    // MARK: - 搜索目的地（苹果地图/高德国内 POI，完全免费！）
    func searchDestination(_ query: String, completion: (([MKMapItem]) -> Void)? = nil) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchResults = []
            completion?([])
            return
        }
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = trimmed
        if let loc = currentLocation {
            req.region = MKCoordinateRegion(center: loc.coordinate, latitudinalMeters: 30000, longitudinalMeters: 30000)
        }
        let search = MKLocalSearch(request: req)
        search.start { [weak self] resp, err in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let items = resp?.mapItems, !items.isEmpty {
                    self.searchResults = Array(items.prefix(6))
                    completion?(self.searchResults)
                } else {
                    self.searchResults = []
                    self.statusNote = err?.localizedDescription ?? "未搜到该地点，请换个关键词"
                    completion?([])
                }
            }
        }
    }

    // MARK: - 规划真实马路路线并开启后台导航
    func startNavigation(to item: MKMapItem, completion: ((Bool, String) -> Void)? = nil) {
        requestAlwaysForBackgroundNav()
        destinationName = item.name ?? "目的地"
        destinationCoord = item.placemark.coordinate
        searchResults = []
        statusNote = "正在规划沿路导航..."

        let req = MKDirections.Request()
        req.source = MKMapItem.forCurrentLocation()
        req.destination = item
        req.transportType = (travelMode == .driving) ? .automobile : .walking
        req.requestsAlternateRoutes = false

        let directions = MKDirections(request: req)
        directions.calculate { [weak self] resp, err in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard let route = resp?.routes.first else {
                    let msg = "路线规划失败：\(err?.localizedDescription ?? "请确认已开启定位")"
                    self.statusNote = msg
                    completion?(false, msg)
                    return
                }
                self.activeSteps = route.steps.filter { !$0.instructions.isEmpty }
                self.stepIndex = 0
                self.routePolyline = route.polyline
                self.routeCoords = Self.extractCoords(from: route.polyline)
                self.isNavigating = true
                self.statusNote = "已开启后台导航，锁屏放兜里照样推眼镜小屏！"
                self.updateNavigationProgress(forcePush: true, routeOverride: route)

                let name = item.name ?? self.destinationName
                let reply = "已为你开启\(self.travelMode.rawValue)导航前往\(name)，当前全程约\(self.totalRemainText)，预计需要\(self.etaText)，前方\(self.nextDistText)\(self.nextActionText)，已实时同步到眼镜小屏。"
                completion?(true, reply)
            }
        }
    }

    /// 供「达达 AI」语音直接一句话发起导航（等路线算完返回真实距离与耗时！）
    func startVoiceNavigation(query: String, completion: @escaping (String) -> Void) {
        searchDestination(query) { [weak self] items in
            guard let self = self else { return }
            guard let first = items.first else {
                completion("没有找到「\(query)」，请说一个更具体的地名。")
                return
            }
            self.startNavigation(to: first) { _, summary in
                completion(summary)
            }
        }
    }

    /// 供「达达 AI」实时读取当前导航的真实剩余距离、预计时间与完整逐段左右转路口（绝不说东南西北！）
    func liveNavigationStatusSummary() -> String {
        guard isNavigating else {
            return "当前没有正在进行的导航。"
        }
        let stepsDesc = detailedRouteStepsText(maxSteps: 6)
        return """
        当前正在\(travelMode.rawValue)导航前往「\(destinationName)」：
        - 实际剩余总距离：\(totalRemainText)，预计需要：\(etaText)
        - 眼前下一步：前方 \(nextDistText)\(nextActionText)（当前速度 \(speedKmh)公里每小时）
        - 完整后续逐段路线（仅使用直走/左转/右转/掉头和路名米数，严禁说东南西北！）：
        \(stepsDesc)
        """
    }

    /// 把苹果地图真实算出的每一步转换成自然人性化的「走多少米 -> 左转/右转进哪条路」
    func detailedRouteStepsText(maxSteps: Int = 6) -> String {
        guard !activeSteps.isEmpty else {
            return "前方 \(nextDistText)\(nextActionText)即可到达「\(destinationName)」。"
        }
        let start = min(stepIndex, activeSteps.count - 1)
        let end = min(activeSteps.count, start + maxSteps)
        var lines: [String] = []
        for idx in start..<end {
            let st = activeSteps[idx]
            let dist = Self.formatDist(Int(round(st.distance)))
            let cleanInstr = Self.humanizeInstruction(st.instructions)
            let n = idx - start + 1
            if st.distance >= 15 {
                lines.append("第\(n)步：\(cleanInstr)，走大约\(dist)")
            } else {
                lines.append("第\(n)步：\(cleanInstr)")
            }
        }
        if end < activeSteps.count {
            lines.append("后面还有 \(activeSteps.count - end) 个路口到达「\(destinationName)」。")
        }
        return lines.joined(separator: "；")
    }

    /// 供「摄像头看图实景指路」融合眼前街景与真实导航步骤使用
    func wayfindingContext() -> String {
        if isNavigating {
            return "用户正在\(travelMode.rawValue)前往「\(destinationName)」，剩 \(totalRemainText)（约\(etaText)），下一步真实指令：前方 \(nextDistText)\(nextActionText)。完整后续步骤：\(detailedRouteStepsText(maxSteps: 3))"
        }
        return "用户当前位于 \(currentCity) \(currentAddress)（未开启特定目的地导航，请结合画面客观指路、说明前方路口、斑马线、标志建筑与行进建议）。"
    }

    private static func humanizeInstruction(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // 去掉令人迷糊的东南西北方位词，改为直觉友好的直行/左右转
        let compassWords = ["向东北", "向西北", "向东南", "向西南", "往东北", "往西北", "往东南", "往西南",
                            "向东", "向西", "向南", "向北", "往东", "往西", "往南", "往北",
                            "朝东", "朝西", "朝南", "朝北"]
        for w in compassWords {
            s = s.replacingOccurrences(of: w, with: "向前")
        }
        return s.isEmpty ? "向前直走" : s
    }

    func stopNavigation() {
        isNavigating = false
        activeSteps = []
        routeCoords = []
        routePolyline = nil
        destinationName = ""
        destinationCoord = nil
        nextArrow = "↑"
        nextActionText = "保持直行"
        nextDistText = "--"
        totalRemainText = "--"
        etaText = "--"
        statusNote = "导航已结束"
        locationManager.allowsBackgroundLocationUpdates = false
        ble?.pushNavOff()
    }

    // MARK: - 实时进度计算 + 推眼镜 OLED 像素微地图
    private func updateNavigationProgress(forcePush: Bool, routeOverride: MKRoute? = nil) {
        guard isNavigating, let loc = currentLocation, let dest = destinationCoord else { return }

        let totalDist: Int
        let etaMin: Int
        if let route = routeOverride, route.distance > 0 {
            totalDist = Int(round(route.distance))
            etaMin = max(1, Int(round(route.expectedTravelTime / 60.0)))
        } else {
            totalDist = Int(loc.distance(from: CLLocation(latitude: dest.latitude, longitude: dest.longitude)))
            let avgSpeedMps: Double = (travelMode == .driving) ? max(6.0, loc.speed > 2 ? loc.speed : 8.5) : 1.3
            etaMin = max(1, Int(ceil(Double(totalDist) / avgSpeedMps / 60.0)))
        }
        totalRemainText = Self.formatDist(totalDist)
        etaText = "\(etaMin)分钟"

        if totalDist < 25 {
            nextDirCode = 4
            nextArrow = "★"
            nextActionText = "到达目的地"
            nextDistText = "已到达"
            ble?.pushNavigation(dir: 4, dist: "已到达", action: "到达", eta: "0分", speedKmh: speedKmh)
            isNavigating = false
            statusNote = "已到达 \(destinationName)！"
            return
        }

        // 自动推进到当前未经过的下一个路口
        while stepIndex < activeSteps.count - 1 {
            let stepEnd = Self.lastCoord(of: activeSteps[stepIndex].polyline)
            let d = loc.distance(from: CLLocation(latitude: stepEnd.latitude, longitude: stepEnd.longitude))
            if d < 28 { stepIndex += 1 } else { break }
        }

        var distToTurn = totalDist
        var instr = "保持直行"
        if stepIndex < activeSteps.count {
            let st = activeSteps[stepIndex]
            let pt = Self.lastCoord(of: st.polyline)
            distToTurn = Int(loc.distance(from: CLLocation(latitude: pt.latitude, longitude: pt.longitude)))
            instr = st.instructions
        }

        let (code, arrow, shortZh) = Self.parseTurn(instr)
        nextDirCode = code
        nextArrow = arrow
        nextActionText = shortZh
        nextDistText = Self.formatDist(distToTurn)

        let now = Date()
        if forcePush || code != lastPushedDir || now.timeIntervalSince(lastBlePushDate) >= 2.2 {
            lastBlePushDate = now
            lastPushedDir = code
            ble?.pushNavigation(dir: code, dist: nextDistText, action: shortZh, eta: etaText, speedKmh: speedKmh)
            pushMiniMapToGlasses(userLoc: loc.coordinate)
        }
    }

    private func pushMiniMapToGlasses(userLoc: CLLocationCoordinate2D) {
        guard routeCoords.count >= 2 else { return }
        var minLat = userLoc.latitude, maxLat = userLoc.latitude
        var minLon = userLoc.longitude, maxLon = userLoc.longitude
        for c in routeCoords {
            minLat = min(minLat, c.latitude); maxLat = max(maxLat, c.latitude)
            minLon = min(minLon, c.longitude); maxLon = max(maxLon, c.longitude)
        }
        let spanLat = max(0.0003, maxLat - minLat)
        let spanLon = max(0.0003, maxLon - minLon)
        let scale = min(20.0 / spanLon, 26.0 / spanLat)
        let cx = (minLon + maxLon) / 2.0
        let cy = (minLat + maxLat) / 2.0

        func mapXY(_ c: CLLocationCoordinate2D) -> (Int, Int) {
            let x = max(0, min(24, Int(round(12.0 + (c.longitude - cx) * scale))))
            let y = max(0, min(30, Int(round(15.0 - (c.latitude - cy) * scale))))
            return (x, y)
        }

        let u = mapXY(userLoc)
        let maxPts = 14
        let step = max(1, Int(ceil(Double(routeCoords.count - 1) / Double(maxPts - 1))))
        var pts: [(Int, Int)] = []
        var idx = 0
        while idx < routeCoords.count {
            let xy = mapXY(routeCoords[idx])
            if pts.last.map({ $0.0 != xy.0 || $0.1 != xy.1 }) ?? true {
                pts.append(xy)
            }
            idx += step
        }
        if let last = routeCoords.last {
            let endXY = mapXY(last)
            if pts.last.map({ $0.0 != endXY.0 || $0.1 != endXY.1 }) ?? true, pts.count < 16 {
                pts.append(endXY)
            }
        }
        ble?.pushMiniMap(ux: u.0, uy: u.1, points: pts)
    }

    private static func parseTurn(_ s: String) -> (Int, String, String) {
        if s.contains("掉头") || s.lowercased().contains("u-turn") { return (3, "↺", "前方掉头") }
        if s.contains("左") || s.lowercased().contains("left")     { return (1, "←", "前方左转") }
        if s.contains("右") || s.lowercased().contains("right")    { return (2, "→", "前方右转") }
        if s.contains("到达") || s.lowercased().contains("arrive") { return (4, "★", "到达附近") }
        return (0, "↑", "保持直行")
    }

    private static func formatDist(_ m: Int) -> String {
        if m >= 1000 { return String(format: "%.1f公里", Double(m) / 1000.0) }
        return "\(max(0, m))米"
    }

    private static func extractCoords(from polyline: MKPolyline) -> [CLLocationCoordinate2D] {
        var coords = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: polyline.pointCount)
        polyline.getCoordinates(&coords, range: NSRange(location: 0, length: polyline.pointCount))
        return coords
    }

    private static func lastCoord(of polyline: MKPolyline) -> CLLocationCoordinate2D {
        let count = polyline.pointCount
        guard count > 0 else { return kCLLocationCoordinate2DInvalid }
        var c = kCLLocationCoordinate2DInvalid
        polyline.getCoordinates(&c, range: NSRange(location: count - 1, length: 1))
        return c
    }
}

extension NavigationManager: CLLocationManagerDelegate {
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        currentLocation = loc
        speedKmh = loc.speed > 0.4 ? Int(round(loc.speed * 3.6)) : 0

        if isNavigating {
            updateNavigationProgress(forcePush: false)
        }

        // 每 3 分钟刷新一次中文城市/街道（给「达达 AI」提供精准所在地！）
        if Date().timeIntervalSince(lastGeocodeDate) > 180 {
            lastGeocodeDate = Date()
            geocoder.reverseGeocodeLocation(loc) { [weak self] marks, _ in
                guard let self = self, let pm = marks?.first else { return }
                DispatchQueue.main.async {
                    self.currentCity = pm.locality ?? pm.administrativeArea ?? self.currentCity
                    let parts = [pm.locality, pm.subLocality, pm.thoroughfare].compactMap { $0 }
                    if !parts.isEmpty { self.currentAddress = parts.joined(separator: " ") }
                }
            }
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways {
            manager.startUpdatingLocation()
        }
    }
}
