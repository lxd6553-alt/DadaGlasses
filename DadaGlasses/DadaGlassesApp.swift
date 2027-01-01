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
                    ble.onAiWake = {
                        voice.wakeFromExternalTrigger()
                    }
                    ble.onTimerDone = {
                        voice.playTimerDoneAlert()
                    }
                    ble.onConnectedReady = {
                        voice.syncWeatherToGlasses()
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
    @Published var wakeWordEnabled: Bool {
        didSet { UserDefaults.standard.set(wakeWordEnabled, forKey: "dada_wake_word_on") }
    }
    @Published var autoSleepSeconds: Int {
        didSet { UserDefaults.standard.set(autoSleepSeconds, forKey: "dada_auto_sleep_sec") }
    }
    @Published var sleepOnScreenLock: Bool {
        didSet { UserDefaults.standard.set(sleepOnScreenLock, forKey: "dada_sleep_on_lock") }
    }

    init() {
        self.dashscopeApiKey = UserDefaults.standard.string(forKey: "dada_dashscope_key") ?? ""
        self.voiceName = UserDefaults.standard.string(forKey: "dada_voice_name") ?? "Serena"
        self.glassesIp = UserDefaults.standard.string(forKey: "dada_glasses_ip") ?? ""
        self.modelName = UserDefaults.standard.string(forKey: "dada_model_name") ?? "qwen3.8-omni-flash-realtime"
        if UserDefaults.standard.object(forKey: "dada_wake_word_on") == nil {
            self.wakeWordEnabled = true
        } else {
            self.wakeWordEnabled = UserDefaults.standard.bool(forKey: "dada_wake_word_on")
        }
        let savedSleep = UserDefaults.standard.integer(forKey: "dada_auto_sleep_sec")
        self.autoSleepSeconds = (UserDefaults.standard.object(forKey: "dada_auto_sleep_sec") == nil) ? 15 : savedSleep
        if UserDefaults.standard.object(forKey: "dada_sleep_on_lock") == nil {
            self.sleepOnScreenLock = true
        } else {
            self.sleepOnScreenLock = UserDefaults.standard.bool(forKey: "dada_sleep_on_lock")
        }
    }
}
