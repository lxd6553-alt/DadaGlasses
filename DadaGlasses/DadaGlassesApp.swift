import SwiftUI

@main
struct DadaGlassesApp: App {
    @StateObject private var settings = AppSettings()
    @StateObject private var ble = GlassesBLEManager()
    @StateObject private var nav = NavigationManager()
    @StateObject private var voice = DadaVoiceEngine()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(settings)
                .environmentObject(ble)
                .environmentObject(nav)
                .environmentObject(voice)
                .preferredColorScheme(.dark)
                .onAppear {
                    // 启动时自动把持久化设置和核心管理器接起来
                    ble.glassesIp = settings.glassesIp
                    ble.onIpUpdated = { newIp in
                        settings.glassesIp = newIp
                    }
                    nav.attachBLE(ble)
                    voice.attach(settings: settings, ble: ble, nav: nav)
                    ble.startAutoConnect()
                    nav.requestPermissionsAndLocate()
                }
        }
    }
}

/// 本地持久化配置（绝不在源码中写死任何密钥）
final class AppSettings: ObservableObject {
    @Published var dashscopeApiKey: String {
        didSet { UserDefaults.standard.set(dashscopeApiKey, forKey: "dada_dashscope_key") }
    }
    @Published var voiceName: String {
        didSet { UserDefaults.standard.set(voiceName, forKey: "dada_voice_name") }
    }
    @Published var glassesIp: String {
        didSet { UserDefaults.standard.set(glassesIp, forKey: "dada_glasses_ip") }
    }
    @Published var modelName: String {
        didSet { UserDefaults.standard.set(modelName, forKey: "dada_model_name") }
    }

    init() {
        self.dashscopeApiKey = UserDefaults.standard.string(forKey: "dada_dashscope_key") ?? ""
        self.voiceName = UserDefaults.standard.string(forKey: "dada_voice_name") ?? "Cherry"
        self.glassesIp = UserDefaults.standard.string(forKey: "dada_glasses_ip") ?? ""
        self.modelName = UserDefaults.standard.string(forKey: "dada_model_name") ?? "qwen3.8-omni-flash-realtime"
    }
}
