import SwiftUI
import MapKit

struct NavigationViewTab: View {
    @EnvironmentObject var nav: NavigationManager
    @EnvironmentObject var ble: GlassesBLEManager
    @State private var query = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                // 驾车 / 步行模式切换 + 搜索框
                HStack(spacing: 8) {
                    Picker("模式", selection: $nav.travelMode) {
                        ForEach(NavigationManager.TravelMode.allCases, id: \.self) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 120)

                    TextField("搜南宁目的地（如 万象城）", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.search)
                        .onSubmit { nav.searchDestination(query) }

                    Button("搜") {
                        nav.searchDestination(query)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal)

                // 搜索候选列表
                if !nav.searchResults.isEmpty {
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(Array(nav.searchResults.enumerated()), id: \.offset) { _, item in
                                Button {
                                    query = item.name ?? ""
                                    nav.startNavigation(to: item)
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.name ?? "未知地点")
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundColor(.white)
                                            Text(item.placemark.title ?? "")
                                                .font(.caption)
                                                .foregroundColor(.gray)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Text("出发")
                                            .font(.caption.weight(.bold))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(Color.blue)
                                            .foregroundColor(.white)
                                            .cornerRadius(8)
                                    }
                                    .padding(10)
                                    .background(Color.white.opacity(0.08))
                                    .cornerRadius(12)
                                }
                            }
                        }
                        .padding(.horizontal)
                    }
                    .frame(maxHeight: 200)
                }

                // 导航 HUD 同步卡（实时同步至眼镜 0.42 寸小屏）
                if nav.isNavigating {
                    HStack(spacing: 14) {
                        Text(nav.nextArrow)
                            .font(.system(size: 40, weight: .black))
                            .foregroundColor(Color(red: 0.22, green: 0.97, blue: 0.84))
                            .frame(width: 54)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(nav.nextDistText) · \(nav.nextActionText)")
                                .font(.headline)
                                .foregroundColor(.white)
                            Text("前往 \(nav.destinationName) · 剩 \(nav.totalRemainText) · 约 \(nav.etaText)")
                                .font(.caption)
                                .foregroundColor(.gray)
                                .lineLimit(1)
                        }
                        Spacer()
                        VStack(alignment: .trailing) {
                            Text("\(nav.speedKmh)")
                                .font(.title2.bold().monospacedDigit())
                                .foregroundColor(Color(red: 0.22, green: 0.97, blue: 0.84))
                            Text("km/h")
                                .font(.caption2)
                                .foregroundColor(.gray)
                        }
                    }
                    .padding(12)
                    .background(Color.white.opacity(0.08))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.cyan.opacity(0.4), lineWidth: 1))
                    .cornerRadius(14)
                    .padding(.horizontal)
                }

                // 原生苹果地图（国内高德底层，支持锁屏后台定位与路线折线）
                NativeRouteMapView(
                    userLocation: nav.currentLocation,
                    polyline: nav.routePolyline,
                    destination: nav.destinationCoord
                )
                .cornerRadius(16)
                .padding(.horizontal)

                // 底部状态与停止导航按钮
                HStack {
                    Text(nav.statusNote)
                        .font(.caption)
                        .foregroundColor(.gray)
                        .lineLimit(1)
                    Spacer()
                    if nav.isNavigating {
                        Button("结束导航") {
                            nav.stopNavigation()
                        }
                        .font(.caption.weight(.bold))
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 8)
            }
            .padding(.top, 8)
            .navigationTitle("原生实景导航（0 Key 免费）")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// 兼容 iOS 16+ 的原生 MKMapView 包装（流畅绘制导航路线折线）
struct NativeRouteMapView: UIViewRepresentable {
    var userLocation: CLLocation?
    var polyline: MKPolyline?
    var destination: CLLocationCoordinate2D?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsUserLocation = true
        map.userTrackingMode = .follow
        let nanning = CLLocationCoordinate2D(latitude: 22.8170, longitude: 108.3665)
        map.setRegion(MKCoordinateRegion(center: nanning, latitudinalMeters: 3000, longitudinalMeters: 3000), animated: false)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        if let loc = userLocation, !context.coordinator.didCenterOnce {
            context.coordinator.didCenterOnce = true
            let region = MKCoordinateRegion(center: loc.coordinate, latitudinalMeters: 1500, longitudinalMeters: 1500)
            map.setRegion(region, animated: true)
        }

        if context.coordinator.lastPolyline !== polyline {
            context.coordinator.lastPolyline = polyline
            map.removeOverlays(map.overlays)
            map.removeAnnotations(map.annotations.filter { !($0 is MKUserLocation) })

            if let poly = polyline {
                map.addOverlay(poly)
                map.setVisibleMapRect(poly.boundingMapRect, edgePadding: UIEdgeInsets(top: 50, left: 40, bottom: 50, right: 40), animated: true)
            }
            if let dest = destination {
                let pin = MKPointAnnotation()
                pin.coordinate = dest
                pin.title = "目的地"
                map.addAnnotation(pin)
            }
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var didCenterOnce = false
        var lastPolyline: MKPolyline?

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let poly = overlay as? MKPolyline {
                let r = MKPolylineRenderer(polyline: poly)
                r.strokeColor = UIColor(red: 0.22, green: 0.97, blue: 0.84, alpha: 0.95)
                r.lineWidth = 6
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }
    }
}
