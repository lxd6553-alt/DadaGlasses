import SwiftUI

@main
struct DadaGlassesApp: App {
    @StateObject private var settings = AppSettings()
    @StateObject private var ble = GlassesBLEManager()
    @StateObject private var nav = NavigationManager()
    @StateObject private var voice = DadaVoiceEngine()
    @StateObject private var translator = TranslationManager()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(settings)
                .environmentObject(ble)
                .environmentObject(nav)
                .environmentObject(voice)
                .environmentObject(translator)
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
                        // 连上眼镜自动进入「达达」待机唤醒模式（除非手动关闭了总开关）
                        voice.handleGlassesConnectedAutoWake()
                    }
                    nav.attachBLE(ble)
                    voice.attach(settings: settings, ble: ble, nav: nav)
                    translator.attach(settings: settings, ble: ble)
                    ble.startAutoConnect()
                    nav.requestPermissionsAndLocate()
                }
        }
    }
}

/// 角色语音包（西天取经 4 人组 + 特色音色，全部使用阿里云百炼官方原生音色 ID，确保 3.5 / 3.8 零报错！）
struct VoicePersona: Identifiable, Hashable {
    let id: String
    let displayName: String
    let apiVoice: String
    let subtitle: String
    let personaPrompt: String
    let standbyBye: String

    static let all: [VoicePersona] = [
        VoicePersona(
            id: "wukong",
            displayName: "🐵 孙悟空 · 齐天大圣",
            apiVoice: "Ryan",
            subtitle: "戏感炸裂 · 机灵豪爽",
            personaPrompt: "你现在扮演《西游记》里的齐天大圣孙悟空（大家也叫你达达/猴哥）。说话机灵爽快、节奏明快、带一点齐天大圣的豪气和幽默（比如自称「俺老孙」、偶尔说「莫急」「看俺老孙火眼金睛帮你瞧瞧」），但回答问题一定要干脆利落、实事求是、不拖泥带水。",
            standbyBye: "得令！俺老孙先去歇着，有事随时喊达达！"
        ),
        VoicePersona(
            id: "tangseng",
            displayName: "🙏 唐僧 · 御弟哥哥",
            apiVoice: "Theo Calm",
            subtitle: "温润平和 · 彬彬有礼",
            personaPrompt: "你现在扮演《西游记》里的唐三藏（大家也叫你达达/师父）。语气温润平和、斯文有礼、关心用户安全（可自然带一句「阿弥陀佛」「施主莫急」「贫僧为你查好了」），幽默亲切但绝不啰嗦说教，每次 2～3 句话讲清重点。",
            standbyBye: "阿弥陀佛，贫僧先退下静候，有事唤一声达达便是。"
        ),
        VoicePersona(
            id: "bajie",
            displayName: "🐷 猪八戒 · 天蓬元帅",
            apiVoice: "Joyner",
            subtitle: "搞笑接地气 · 吃喝玩乐通",
            personaPrompt: "你现在扮演《西游记》里的猪八戒（大家也叫你达达/老猪）。说话搞笑、接地气、有点爱吃爱玩的小幽默（自称「老猪我」「嘿嘿」，聊到餐厅美食尤其来劲），干活办事却一点不含糊、信息准确。",
            standbyBye: "嘿嘿，那老猪我先去打个盹儿，有事随时喊达达哈！"
        ),
        VoicePersona(
            id: "shaseng",
            displayName: "🧔 沙僧 · 卷帘大将",
            apiVoice: "Andre",
            subtitle: "低沉磁性 · 稳重靠谱",
            personaPrompt: "你现在扮演《西游记》里的沙悟净（大家也叫你达达/老沙）。声音低沉稳重、忠厚靠谱、条理清晰（可自然说「放心交给老沙」「我这就帮你盯好了」），汇报时间、路线、排队和天气格外细致踏实。",
            standbyBye: "好嘞，老沙先在旁边守着，有需要随时叫达达。"
        ),
        VoicePersona(
            id: "serena",
            displayName: "👩 达达原声 · 苏瑶",
            apiVoice: "Serena",
            subtitle: "温柔知性小姐姐",
            personaPrompt: "你是「达达」，用户戴在脸上的高端 AI 智能眼镜专属私人语音助理，像聪明贴心的真人朋友一样自然简短口语交流。",
            standbyBye: "好的，我先退下待机啦，随时喊达达叫我。"
        ),
        VoicePersona(
            id: "tina",
            displayName: "🧋 甜甜 · 温热奶茶",
            apiVoice: "Tina",
            subtitle: "甜美活泼 · 默认旗舰音",
            personaPrompt: "你是「达达」，温柔甜美、活力满满的智能眼镜私人助理，口语自然俏皮、办事干脆。",
            standbyBye: "好哒，我先乖乖待机，随时喊达达哦！"
        ),
        VoicePersona(
            id: "rocky",
            displayName: "😎 粤语阿强",
            apiVoice: "Rocky",
            subtitle: "幽默风趣 · 广东话/普通话",
            personaPrompt: "你是「达达」，幽默风趣的粤语老友阿强，可用轻松带点粤语风味（或随用户用普通话）聊天办事，干脆利落。",
            standbyBye: "搞掂！我先休息下，有事随时叫达达！"
        ),
        VoicePersona(
            id: "peter",
            displayName: "🎭 天津相声 · 李彼得",
            apiVoice: "Peter",
            subtitle: "天津话捧哏 · 欢乐解闷",
            personaPrompt: "你是「达达」，自带天津相声幽默感的智能眼镜搭档，机智风趣但报导航、天气、识图精准不含糊。",
            standbyBye: "得嘞您呐，我先歇着去，有事您喊达达！"
        )
    ]

    static func find(_ id: String) -> VoicePersona {
        all.first(where: { $0.id == id }) ?? all[0]
    }
}

/// 本地持久化配置（绝不在源码中写死任何密钥）
final class AppSettings: ObservableObject {
    @Published var dashscopeApiKey: String {
        didSet { UserDefaults.standard.set(dashscopeApiKey, forKey: "dada_dashscope_key") }
    }
    @Published var personaId: String {
        didSet { UserDefaults.standard.set(personaId, forKey: "dada_persona_id") }
    }
    @Published var customVoiceId: String {
        didSet { UserDefaults.standard.set(customVoiceId, forKey: "dada_custom_voice_id") }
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
    @Published var autoWakeOnConnect: Bool {
        didSet { UserDefaults.standard.set(autoWakeOnConnect, forKey: "dada_auto_wake_on_conn") }
    }
    @Published var systemPowerEnabled: Bool {
        didSet { UserDefaults.standard.set(systemPowerEnabled, forKey: "dada_system_power_on") }
    }
    @Published var autoSleepSeconds: Int {
        didSet { UserDefaults.standard.set(autoSleepSeconds, forKey: "dada_auto_sleep_sec") }
    }
    @Published var sleepOnScreenLock: Bool {
        didSet { UserDefaults.standard.set(sleepOnScreenLock, forKey: "dada_sleep_on_lock") }
    }

    var currentPersona: VoicePersona {
        VoicePersona.find(personaId)
    }

    var resolvedApiVoice: String {
        let custom = customVoiceId.trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? currentPersona.apiVoice : custom
    }

    init() {
        self.dashscopeApiKey = UserDefaults.standard.string(forKey: "dada_dashscope_key") ?? ""
        self.personaId = UserDefaults.standard.string(forKey: "dada_persona_id") ?? "wukong"
        self.customVoiceId = UserDefaults.standard.string(forKey: "dada_custom_voice_id") ?? ""
        self.glassesIp = UserDefaults.standard.string(forKey: "dada_glasses_ip") ?? ""
        self.modelName = UserDefaults.standard.string(forKey: "dada_model_name") ?? "qwen3.5-omni-plus-realtime"

        if UserDefaults.standard.object(forKey: "dada_wake_word_on") == nil {
            self.wakeWordEnabled = true
        } else {
            self.wakeWordEnabled = UserDefaults.standard.bool(forKey: "dada_wake_word_on")
        }

        if UserDefaults.standard.object(forKey: "dada_auto_wake_on_conn") == nil {
            self.autoWakeOnConnect = true
        } else {
            self.autoWakeOnConnect = UserDefaults.standard.bool(forKey: "dada_auto_wake_on_conn")
        }

        if UserDefaults.standard.object(forKey: "dada_system_power_on") == nil {
            self.systemPowerEnabled = true
        } else {
            self.systemPowerEnabled = UserDefaults.standard.bool(forKey: "dada_system_power_on")
        }

        // 新版升级默认改为 8 秒无人说话自动进待机（等候再次呼唤「达达」）
        if UserDefaults.standard.object(forKey: "dada_auto_sleep_sec_v3") == nil {
            self.autoSleepSeconds = 8
            UserDefaults.standard.set(8, forKey: "dada_auto_sleep_sec")
            UserDefaults.standard.set(true, forKey: "dada_auto_sleep_sec_v3")
        } else {
            self.autoSleepSeconds = UserDefaults.standard.integer(forKey: "dada_auto_sleep_sec")
        }

        if UserDefaults.standard.object(forKey: "dada_sleep_on_lock") == nil {
            self.sleepOnScreenLock = true
        } else {
            self.sleepOnScreenLock = UserDefaults.standard.bool(forKey: "dada_sleep_on_lock")
        }
    }
}
