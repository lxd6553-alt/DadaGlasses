import SwiftUI

struct SettingsViewTab: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var ble: GlassesBLEManager
    @EnvironmentObject var voice: DadaVoiceEngine

    @State private var wifiSsid = ""
    @State private var wifiPass = ""
    @State private var ridePlate = "桂A·D88666"
    @State private var rideCar = "白色·比亚迪秦PLUS"
    @State private var rideEta = "距650米·3分钟"
    @State private var ridePickup = "桂花路北门"
    @State private var toastMsg = ""

    private let voices = ["Cherry", "Serena", "Ethan", "Chelsie"]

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

                Section(header: Text("双蓝牙连接状态")) {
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
                        if ble.isConnected {
                            Button("断开") { ble.disconnect() }
                                .foregroundColor(.red)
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

                Section(header: Text("快速推滴滴车牌上小屏")) {
                    TextField("完整车牌号", text: $ridePlate)
                    TextField("车型颜色", text: $rideCar)
                    TextField("距离/预计时间", text: $rideEta)
                    TextField("上车点", text: $ridePickup)
                    Button("推送滴滴车牌上 0.42 寸屏") {
                        ble.pushRide(plate: ridePlate, car: rideCar, eta: rideEta, pickup: ridePickup)
                        toastMsg = "已推送完整车牌到眼镜！"
                    }
                }

                Section(header: Text("小屏快捷切换")) {
                    HStack(spacing: 6) {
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
        HudQuickPage(id: 0, name: "车票"),
        HudQuickPage(id: 1, name: "天气"),
        HudQuickPage(id: 2, name: "导航"),
        HudQuickPage(id: 3, name: "滴滴"),
        HudQuickPage(id: 4, name: "总览"),
        HudQuickPage(id: 6, name: "相机")
    ]
}
