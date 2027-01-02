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

    private struct SleepOption: Identifiable {
        let id: Int
        let label: String
    }

    private static let sleepOptions: [SleepOption] = [
        SleepOption(id: 8,  label: "8 秒无声自动进待机（默认推荐）"),
        SleepOption(id: 10, label: "10 秒无声自动进待机"),
        SleepOption(id: 15, label: "15 秒无声自动进待机"),
        SleepOption(id: 30, label: "30 秒无声自动进待机"),
        SleepOption(id: 0,  label: "手动说「没事了」前不自动待机")
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section(header: Text("达达 AI 大脑与角色语音（西天取经 4 人组）")) {
                    SecureField("粘贴阿里云百炼 API Key (sk-...)", text: $settings.dashscopeApiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Picker("AI 角色音色", selection: $settings.personaId) {
                        ForEach(VoicePersona.all) { p in
                            Text(p.displayName).tag(p.id)
                        }
                    }

                    TextField("可选：百炼声音复刻自定义音色 ID（留空用上方角色）", text: $settings.customVoiceId)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote)

                    TextField("模型名称", text: $settings.modelName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section(header: Text("自动开启 · 8秒待机 · 防偷听总开关")) {
                    Toggle("AI 语音系统总开关（关掉彻底静默零耗电）", isOn: Binding(
                        get: { settings.systemPowerEnabled },
                        set: { voice.setSystemPower(enabled: $0) }
                    ))

                    Toggle("连上眼镜自动开启「达达」唤醒待机", isOn: $settings.autoWakeOnConnect)

                    Toggle("本地「达达」唤醒词（离线零流量）", isOn: $settings.wakeWordEnabled)

                    Picker("无人说话自动进待机", selection: $settings.autoSleepSeconds) {
                        ForEach(Self.sleepOptions) { opt in
                            Text(opt.label).tag(opt.id)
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
