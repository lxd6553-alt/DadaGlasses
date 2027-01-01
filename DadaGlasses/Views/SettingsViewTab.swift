import SwiftUI

struct SettingsViewTab: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var ble: GlassesBLEManager
    @EnvironmentObject var voice: DadaVoiceEngine

    @State private var wifiSsid = ""
    @State private var wifiPass = ""
    @State private var ridePlate = ""
    @State private var rideCar = ""
    @State private var rideEta = ""
    @State private var ridePickup = ""
    @State private var toastMsg = ""

    private let voices = ["Serena", "Cherry", "Ethan", "Chelsie"]
    private let sleepOptions: [(Int, String)] = [
        (10, "10 秒无人说话自动休眠"),
        (15, "15 秒无人说话自动休眠（推荐）"),
        (30, "30 秒无人说话自动休眠"),
        (60, "60 秒无人说话自动休眠"),
        (0,  "手动关闭前不自动休眠")
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section(header: Text("达达 AI 大脑配置（存在本机，绝不上传）")) {
                    SecureField("粘贴阿里云百炼 API Key (sk-...)", text: $settings.dashscopeApiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Picker("达达音色", selection: $settings.voiceName) {
                        ForEach(voices, id: \.self) { v in
                            Text(v).tag(v)
                        }
                    }

                    TextField("模型名称", text: $settings.modelName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section(header: Text("语音唤醒与防偷听省电")) {
                    Toggle("本地「达达」唤醒词（离线零流量）", isOn: $settings.wakeWordEnabled)

                    Picker("自动休眠时长", selection: $settings.autoSleepSeconds) {
                        ForEach(sleepOptions, id: \.0) { sec, label in
                            Text(label).tag(sec)
                        }
                    }

                    Toggle("锁屏自动断麦（息屏绝不偷偷监听）", isOn: $settings.sleepOnScreenLock)
                }

                Section(header: Text("双蓝牙连接与实时同步")) {
                    HStack {
                        Text("蓝牙音频（听歌/通话/达达）")
                        Spacer()
                        Text(voice.audioRouteText)
                            .font(.caption)
                            .foregroundColor(voice.isBluetoothAudio ? .green : .orange)
                    }

                    HStack {
                        Text("眼镜小屏控制（BLE）")
                        Spacer()
                        Text(ble.statusText)
                            .font(.caption)
                            .foregroundColor(ble.isConnected ? .green : .orange)
                    }

                    HStack {
                        Button("自动重连眼镜") {
                            ble.manualReconnect()
                        }
                        Spacer()
                        Button("立即推天气上屏") {
                            ble.pushCurrentTime()
                            voice.syncWeatherToGlasses(showOnScreen: true)
                            toastMsg = "已蓝牙对时并推送最新天气到眼镜小屏！"
                        }
                    }
                }

                Section(header: Text("给眼镜一键配 Wi-Fi / iPhone 热点（仅拍照识物需要）")) {
                    TextField("2.4GHz Wi-Fi 或 iPhone 热点名称", text: $wifiSsid)
                        .textInputAutocapitalization(.never)
                    SecureField("Wi-Fi / 热点密码", text: $wifiPass)
                    HStack {
                        TextField("当前眼镜 IP（自动获取）", text: $settings.glassesIp)
                            .keyboardType(.decimalPad)
                            .onChange(of: settings.glassesIp) { newVal in
                                ble.glassesIp = newVal
                            }
                        Button("蓝牙配网") {
                            guard !wifiSsid.isEmpty else { return }
                            ble.pushWiFi(ssid: wifiSsid, pass: wifiPass)
                            toastMsg = "已通过蓝牙发送 Wi-Fi 配置给眼镜！"
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }

                Section(header: Text("灵动岛按需卡片（平时自动隐藏，有需要才推）")) {
                    TextField("真实车牌号（例：桂A·D88666）", text: $ridePlate)
                    TextField("车型颜色（例：白色·比亚迪）", text: $rideCar)
                    TextField("距离/预计时间（例：距650米·3分钟）", text: $rideEta)
                    TextField("上车点（例：北门）", text: $ridePickup)
                    HStack {
                        Button("推滴滴车牌上屏") {
                            guard !ridePlate.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                            ble.pushRide(plate: ridePlate, car: rideCar, eta: rideEta, pickup: ridePickup)
                            toastMsg = "已激活滴滴灵动岛！"
                        }
                        Spacer()
                        Button("收起车牌/车票岛") {
                            ble.pushRideOff()
                            ble.pushTicketOff()
                            toastMsg = "已收起滴滴和车票灵动岛！"
                        }
                        .foregroundColor(.orange)
                    }
                }

                Section(header: Text("小屏常驻页快捷切换")) {
                    HStack(spacing: 8) {
                        ForEach(Self.quickPages) { item in
                            Button(item.name) { ble.switchPage(item.id) }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.bordered)
                        }
                    }
                }

                if !toastMsg.isEmpty {
                    Section {
                        Text(toastMsg)
                            .font(.footnote)
                            .foregroundColor(.green)
                    }
                }
            }
            .navigationTitle("眼镜与 AI 设置")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private struct HudQuickPage: Identifiable {
        let id: Int
        let name: String
    }

    private static let quickPages: [HudQuickPage] = [
        HudQuickPage(id: 4, name: "首页时钟"),
        HudQuickPage(id: 1, name: "实时天气"),
        HudQuickPage(id: 6, name: "相机"),
        HudQuickPage(id: 7, name: "音乐")
    ]
}
