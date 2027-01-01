import SwiftUI
import UIKit

struct CameraViewTab: View {
    @EnvironmentObject var ble: GlassesBLEManager
    @EnvironmentObject var settings: AppSettings

    @State private var currentImage: UIImage?
    @State private var isLive = false
    @State private var liveTimer: Timer?
    @State private var isFetching = false
    @State private var statusBanner = "点击「开启取景」查看眼镜视角，支持真裁剪变焦保存"

    private let zoomLevels: [CGFloat] = [1.0, 1.5, 2.0, 3.0, 4.0]
    private var zoomScale: CGFloat {
        let idx = max(0, min(zoomLevels.count - 1, ble.camZoomIdx))
        return zoomLevels[idx]
    }
    private var activeIp: String {
        !ble.glassesIp.isEmpty ? ble.glassesIp : settings.glassesIp
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                // 取景框（实时同步变焦倍率 + 十字校准线）
                ZStack {
                    RoundedRectangle(cornerRadius: 18)
                        .fill(Color.black)
                        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.cyan.opacity(0.35), lineWidth: 1.5))

                    if let img = currentImage {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .scaleEffect(zoomScale)
                            .animation(.easeOut(duration: 0.18), value: zoomScale)
                            .clipped()
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "camera.viewfinder")
                                .font(.system(size: 38))
                                .foregroundColor(.gray)
                            Text(activeIp.isEmpty ? "请确保眼镜和手机在同一 Wi-Fi / 热点" : "眼镜 IP：\(activeIp)")
                                .font(.footnote)
                                .foregroundColor(.gray)
                        }
                    }

                    // 中心十字准星
                    Rectangle().fill(Color.cyan.opacity(0.45)).frame(height: 1)
                    Rectangle().fill(Color.cyan.opacity(0.45)).frame(width: 1)

                    VStack {
                        HStack {
                            Text(String(format: "%.1fx", zoomScale))
                                .font(.caption.bold().monospacedDigit())
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.black.opacity(0.7))
                                .foregroundColor(Color(red: 0.22, green: 0.97, blue: 0.84))
                                .clipShape(Capsule())
                            Spacer()
                            if !activeIp.isEmpty {
                                Text(activeIp)
                                    .font(.caption2.monospaced())
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.black.opacity(0.65))
                                    .foregroundColor(.white.opacity(0.8))
                                    .clipShape(Capsule())
                            }
                        }
                        Spacer()
                    }
                    .padding(10)
                }
                .frame(height: 260)
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .padding(.horizontal)

                // 变焦同步控制（与眼镜按键 / 达达语音同步）
                HStack(spacing: 12) {
                    Button {
                        ble.setCameraZoom(index: max(0, ble.camZoomIdx - 1))
                    } label: {
                        Label("缩小", systemImage: "minus.magnifyingglass")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        ble.setCameraZoom(index: 0)
                    } label: {
                        Text(String(format: "%.1fx", zoomScale))
                            .font(.headline.monospacedDigit())
                            .frame(width: 72)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)

                    Button {
                        ble.setCameraZoom(index: min(4, ble.camZoomIdx + 1))
                    } label: {
                        Label("放大", systemImage: "plus.magnifyingglass")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal)

                // 主操作：开/关取景 + 拍高清变焦照存相册
                HStack(spacing: 12) {
                    Button {
                        toggleLive()
                    } label: {
                        Label(isLive ? "关闭取景" : "开启取景", systemImage: isLive ? "stop.fill" : "play.fill")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isLive ? .gray : .blue)

                    Button {
                        captureAndSaveHQPhoto()
                    } label: {
                        Label("拍高清变焦照", systemImage: "camera.shutter.button.fill")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                }
                .padding(.horizontal)

                // 镜头倒装方向一键永久校准
                VStack(alignment: .leading, spacing: 8) {
                    Text("镜头安装方向校准（永久写入眼镜）")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.gray)
                    HStack(spacing: 8) {
                        rotBtn("正常 0°", v: 0, h: 0)
                        rotBtn("倒装 180°", v: 1, h: 1)
                        rotBtn("上下翻", v: 1, h: 0)
                        rotBtn("左右镜", v: 0, h: 1)
                    }
                }
                .padding(.horizontal)

                Text(statusBanner)
                    .font(.caption)
                    .foregroundColor(.gray)
                    .padding(.horizontal)

                Spacer()
            }
            .padding(.top, 10)
            .navigationTitle("眼镜相机与校准")
            .navigationBarTitleDisplayMode(.inline)
            .onDisappear { stopLive() }
        }
    }

    private func rotBtn(_ title: String, v: Int, h: Int) -> some View {
        Button(title) {
            ble.setCameraRotation(vFlip: v, hMirror: h)
            statusBanner = "已发送方向校准：\(title)"
        }
        .font(.caption.weight(.semibold))
        .buttonStyle(.bordered)
        .frame(maxWidth: .infinity)
    }

    private func toggleLive() {
        if isLive {
            stopLive()
        } else {
            guard !activeIp.isEmpty else {
                statusBanner = "未获取到眼镜 IP，请确认同 Wi-Fi 后重连蓝牙"
                ble.sendCommand("IP?")
                return
            }
            isLive = true
            statusBanner = "实时取景中（不用时点关闭取景更省电）"
            fetchFrame(hq: false)
            liveTimer = Timer.scheduledTimer(withTimeInterval: 0.65, repeats: true) { _ in
                fetchFrame(hq: false)
            }
        }
    }

    private func stopLive() {
        liveTimer?.invalidate()
        liveTimer = nil
        isLive = false
    }

    private func fetchFrame(hq: Bool, mode: String = "", completion: ((UIImage?) -> Void)? = nil) {
        guard !activeIp.isEmpty, (!isFetching || hq) else { return }
        var suffix = hq ? "?hq=1&t=\(Int(Date().timeIntervalSince1970 * 1000))" : "?t=\(Int(Date().timeIntervalSince1970 * 1000))"
        if !mode.isEmpty { suffix += "&mode=\(mode)" }
        guard let url = URL(string: "http://\(activeIp)/api/cam_snap\(suffix)") else { return }
        isFetching = true
        URLSession.shared.dataTask(with: url) { data, _, _ in
            DispatchQueue.main.async {
                self.isFetching = false
                if let data = data, let img = UIImage(data: data) {
                    self.currentImage = img
                    completion?(img)
                } else {
                    completion?(nil)
                }
            }
        }.resume()
    }

    private func captureAndSaveHQPhoto() {
        statusBanner = "正在抓拍 \(String(format: "%.1fx", zoomScale)) 高清照片..."
        fetchFrame(hq: true, mode: "photo") { img in
            guard let img = img else {
                statusBanner = "抓拍失败，请确认眼镜和手机连同一 Wi-Fi/热点"
                return
            }
            let finalImg = Self.centerCropZoom(image: img, zoom: zoomScale)
            UIImageWriteToSavedPhotosAlbum(finalImg, nil, nil, nil)
            ble.pushSnapOk()
            statusBanner = "✓ 已保存 \(String(format: "%.1fx", zoomScale)) 高清照片到相册（眼镜已闪屏提示）"
        }
    }

    private static func centerCropZoom(image: UIImage, zoom: CGFloat) -> UIImage {
        guard zoom > 1.05, let cg = image.cgImage else { return image }
        let w = CGFloat(cg.width)
        let h = CGFloat(cg.height)
        let cw = max(64, w / zoom)
        let ch = max(48, h / zoom)
        let rect = CGRect(x: (w - cw) / 2.0, y: (h - ch) / 2.0, width: cw, height: ch)
        guard let cropped = cg.cropping(to: rect) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: image.imageOrientation)
    }
}
