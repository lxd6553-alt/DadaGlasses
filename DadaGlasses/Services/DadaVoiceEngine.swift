import Foundation
import Combine
import AVFoundation
import AudioToolbox
import CoreLocation
import Speech
import UIKit

struct ChatBubble: Identifiable {
    let id = UUID()
    let isUser: Bool
    var text: String
    let timestamp: Date
}

/// 达达 AI 全双工语音大脑 v2.0
/// 支持：本地「达达」唤醒词 + 15秒无人说话自动休眠防偷听 + 高精视觉识图 + 联网权威资料查阅 + 语音拍照/自由秒倒计时/切歌/查未读微信 + 自动推天气上眼镜
final class DadaVoiceEngine: NSObject, ObservableObject {
    enum State: String {
        case idle = "已休眠（零耗电 · 不监听）"
        case standbyWake = "本地待机中 · 喊「达达」或长按眼镜唤醒"
        case connecting = "正在连接达达..."
        case listening = "对话中 · 请直接说话（安静自动休眠）"
        case thinking = "达达思考 / 查阅中..."
        case speaking = "达达播报中（防回声已开启）"
        case error = "连接异常"
    }

    @Published var state: State = .idle
    @Published var isSessionActive = false
    @Published var isWakeStandbyActive = false
    @Published var audioRouteText = "检测音频设备中..."
    @Published var isBluetoothAudio = false
    @Published var micLevel: Float = 0.0
    @Published var errorMessage = ""
    @Published var messages: [ChatBubble] = []
    @Published var lastWeatherSummary = ""
    @Published var sleepCountdownSec: Int = 0

    private weak var settings: AppSettings?
    private weak var ble: GlassesBLEManager?
    private weak var nav: NavigationManager?

    private var urlSession: URLSession!
    private var wsTask: URLSessionWebSocketTask?
    private var isReceiving = false
    private var isWsReady = false

    // 全双工对话音频管线
    private let audioEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let playbackFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!
    private let targetMicFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    private var audioConverter: AVAudioConverter?
    private var audioGraphReady = false

    private let playLock = NSLock()
    private var activePlaybackBuffers = 0
    private var muteMicUntil = Date.distantPast

    // 本地离线唤醒词管线（纯本机运行，绝不上传云端！）
    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private let wakeAudioEngine = AVAudioEngine()
    private var wakeRequest: SFSpeechAudioBufferRecognitionRequest?
    private var wakeTask: SFSpeechRecognitionTask?
    private var wakeRestartTimer: Timer?
    private var wantWakeStandby = false
    private var isScreenLocked = false

    // 无人说话自动休眠 + 定时同步天气到眼镜
    private var lastActivityDate = Date()
    private var idleWatchTimer: Timer?
    private var weatherSyncTimer: Timer?

    private var currentAssistantBubbleId: UUID?
    private var pendingToolArgs: [String: (name: String, args: String)] = [:]

    override init() {
        super.init()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        observeAudioRoute()
        observeScreenLock()
        refreshAudioRouteInfo()
    }

    func attach(settings: AppSettings, ble: GlassesBLEManager, nav: NavigationManager) {
        self.settings = settings
        self.ble = ble
        self.nav = nav
        startWeatherSyncTimer()
    }

    // MARK: - 音频路由 & 锁屏状态监听（息屏防偷听核心！）
    private func observeAudioRoute() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
    }

    private func observeScreenLock() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenLocked),
            name: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenUnlocked),
            name: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil
        )
    }

    @objc private func handleRouteChange() {
        DispatchQueue.main.async {
            self.refreshAudioRouteInfo()
        }
    }

    @objc private func handleScreenLocked() {
        DispatchQueue.main.async {
            self.isScreenLocked = true
            guard self.settings?.sleepOnScreenLock ?? true else { return }
            // 息屏防偷听：立刻停止本地待机监听；若对话空闲超过 3 秒也立刻断云端麦！
            if self.isWakeStandbyActive {
                self.stopWakeStandbyInternal(keepWantedFlag: true)
            }
            if self.isSessionActive && self.state == .listening && Date().timeIntervalSince(self.lastActivityDate) > 3.0 {
                self.stopActiveConversation(resumeWake: false)
            }
        }
    }

    @objc private func handleScreenUnlocked() {
        DispatchQueue.main.async {
            self.isScreenLocked = false
            if self.wantWakeStandby && !self.isSessionActive && (self.settings?.wakeWordEnabled ?? true) {
                self.startWakeStandby()
            }
        }
    }

    func refreshAudioRouteInfo() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        if let bt = outputs.first(where: {
            $0.portType == .bluetoothHFP || $0.portType == .bluetoothA2DP || $0.portType == .bluetoothLE
        }) {
            isBluetoothAudio = true
            audioRouteText = "蓝牙已接管：\(bt.portName)"
        } else if let first = outputs.first {
            isBluetoothAudio = false
            audioRouteText = "手机音频：\(first.portName)"
        } else {
            isBluetoothAudio = false
            audioRouteText = "未检测到蓝牙耳机"
        }
    }

    func playTimerDoneAlert() {
        AudioServicesPlaySystemSound(1005)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            AudioServicesPlaySystemSound(1005)
        }
    }

    // MARK: - 主按钮三态控制（休眠 <-> 本地唤醒待机 <-> 云端全双工对话）
    func togglePrimaryControl() {
        if isSessionActive {
            // 正在对话 -> 立即结束通话（彻底休眠不偷听）
            wantWakeStandby = false
            stopActiveConversation(resumeWake: false)
        } else if isWakeStandbyActive {
            // 本地待机中点大球 -> 直接立刻进入通话！
            wakeFromExternalTrigger()
        } else {
            // 已休眠 -> 直接开启一次对话（说完全部安静后自动退回本地唤醒或休眠）
            wantWakeStandby = settings?.wakeWordEnabled ?? true
            startActiveConversation()
        }
    }

    func toggleWakeStandbyOnly() {
        if isWakeStandbyActive {
            wantWakeStandby = false
            stopWakeStandbyInternal(keepWantedFlag: false)
        } else if !isSessionActive {
            wantWakeStandby = true
            startWakeStandby()
        }
    }

    /// 眼镜长按主键 (AI_WAKE) 或喊出「达达」触发瞬间唤醒！
    func wakeFromExternalTrigger() {
        DispatchQueue.main.async {
            if self.isSessionActive {
                self.lastActivityDate = Date()
                return
            }
            AudioServicesPlaySystemSound(1113)
            self.stopWakeStandbyInternal(keepWantedFlag: self.settings?.wakeWordEnabled ?? true)
            self.startActiveConversation()
        }
    }

    // MARK: - 本地离线「达达」唤醒词监听（苹果本机 Speech，零云端流量！）
    func startWakeStandby() {
        guard !isSessionActive, !isScreenLocked else { return }
        guard let settings = settings, !settings.dashscopeApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorMessage = "请先在底部「眼镜设置」填入阿里云百炼 API Key"
            state = .error
            return
        }
        wantWakeStandby = true
        SFSpeechRecognizer.requestAuthorization { [weak self] authStatus in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard authStatus == .authorized else {
                    self.errorMessage = "请在系统设置允许「语音识别」权限，才能使用本地「达达」唤醒词"
                    self.state = .idle
                    return
                }
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    DispatchQueue.main.async {
                        guard granted else {
                            self.errorMessage = "请允许麦克风权限"
                            self.state = .idle
                            return
                        }
                        self.beginLocalWakeRecognizer()
                    }
                }
            }
        }
    }

    private func beginLocalWakeRecognizer() {
        stopWakeStandbyInternal(keepWantedFlag: true)
        guard !isSessionActive, !isScreenLocked, let recognizer = speechRecognizer, recognizer.isAvailable else {
            state = .idle
            return
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.allowBluetooth, .defaultToSpeaker, .mixWithOthers])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            refreshAudioRouteInfo()

            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            if recognizer.supportsOnDeviceRecognition {
                req.requiresOnDeviceRecognition = true // 100% 本机离线，绝不上传云端！
            }
            wakeRequest = req

            let inputNode = wakeAudioEngine.inputNode
            let fmt = inputNode.outputFormat(forBus: 0)
            guard fmt.sampleRate > 0 && fmt.channelCount > 0 else {
                state = .idle
                return
            }
            inputNode.removeTap(onBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in
                self?.wakeRequest?.append(buf)
            }

            wakeAudioEngine.prepare()
            try wakeAudioEngine.start()
            isWakeStandbyActive = true
            state = .standbyWake
            errorMessage = ""

            let wakeKeywords = ["达达", "大大", "答答", "哒哒", "打打", "达哥", "dada"]
            wakeTask = recognizer.recognitionTask(with: req) { [weak self] result, err in
                guard let self = self, self.isWakeStandbyActive else { return }
                if let res = result {
                    let text = res.bestTranscription.formattedString.lowercased()
                    if wakeKeywords.contains(where: { text.contains($0) }) {
                        self.wakeFromExternalTrigger()
                        return
                    }
                }
                if err != nil && self.isWakeStandbyActive && !self.isSessionActive && !self.isScreenLocked {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                        guard let self = self, self.wantWakeStandby, !self.isSessionActive, !self.isScreenLocked else { return }
                        self.beginLocalWakeRecognizer()
                    }
                }
            }

            // 苹果语音识别单次约 1 分钟自动截止，每 45 秒静默无缝续接
            wakeRestartTimer?.invalidate()
            wakeRestartTimer = Timer.scheduledTimer(withTimeInterval: 45.0, repeats: false) { [weak self] _ in
                guard let self = self, self.isWakeStandbyActive, !self.isSessionActive, !self.isScreenLocked else { return }
                self.beginLocalWakeRecognizer()
            }
        } catch {
            isWakeStandbyActive = false
            state = .idle
        }
    }

    private func stopWakeStandbyInternal(keepWantedFlag: Bool) {
        if !keepWantedFlag { wantWakeStandby = false }
        isWakeStandbyActive = false
        wakeRestartTimer?.invalidate()
        wakeRestartTimer = nil
        wakeTask?.cancel()
        wakeTask = nil
        wakeRequest?.endAudio()
        wakeRequest = nil
        if wakeAudioEngine.isRunning {
            wakeAudioEngine.stop()
        }
        wakeAudioEngine.inputNode.removeTap(onBus: 0)
        if !isSessionActive {
            state = .idle
        }
    }

    // MARK: - 开启 / 结束云端全双工实时通话 + 自动休眠看门狗
    func startActiveConversation() {
        guard let settings = settings else { return }
        let key = settings.dashscopeApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            errorMessage = "请先在底部「眼镜设置」页粘贴你的阿里云百炼 API Key"
            state = .error
            return
        }

        stopWakeStandbyInternal(keepWantedFlag: settings.wakeWordEnabled)
        errorMessage = ""
        state = .connecting
        isSessionActive = true
        lastActivityDate = Date()

        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard granted else {
                    self.errorMessage = "请在系统设置允许麦克风权限"
                    self.stopActiveConversation(resumeWake: false)
                    return
                }
                do {
                    try self.startAudioEngine()
                    self.openWebSocket(apiKey: key, model: settings.modelName)
                    self.startIdleWatchTimer()
                } catch {
                    self.errorMessage = "音频启动失败：\(error.localizedDescription)"
                    self.stopActiveConversation(resumeWake: false)
                }
            }
        }
    }

    func stopActiveConversation(resumeWake: Bool) {
        idleWatchTimer?.invalidate()
        idleWatchTimer = nil
        sleepCountdownSec = 0
        isSessionActive = false
        isReceiving = false
        isWsReady = false
        playLock.lock()
        activePlaybackBuffers = 0
        muteMicUntil = Date.distantPast
        playLock.unlock()
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        stopAudioEngine()
        micLevel = 0
        currentAssistantBubbleId = nil

        if resumeWake && wantWakeStandby && (settings?.wakeWordEnabled ?? false) && !isScreenLocked {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.startWakeStandby()
            }
        } else {
            state = .idle
        }
    }

    private func startIdleWatchTimer() {
        idleWatchTimer?.invalidate()
        idleWatchTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self, self.isSessionActive else { return }
            let limit = self.settings?.autoSleepSeconds ?? 15
            guard limit > 0 else {
                self.sleepCountdownSec = 0
                return
            }
            self.playLock.lock()
            let playing = (self.activePlaybackBuffers > 0)
            self.playLock.unlock()

            if self.state == .listening && !playing {
                let elapsed = Int(Date().timeIntervalSince(self.lastActivityDate))
                let rem = max(0, limit - elapsed)
                self.sleepCountdownSec = rem
                if elapsed >= limit {
                    // 超过设定秒数没人说话 -> 自动断云端休眠，彻底省电省流量不偷听！
                    AudioServicesPlaySystemSound(1114)
                    self.stopActiveConversation(resumeWake: !self.isScreenLocked && (self.settings?.wakeWordEnabled ?? true))
                }
            } else {
                self.lastActivityDate = Date()
                self.sleepCountdownSec = limit
            }
        }
    }

    // MARK: - AVAudioEngine 全双工（苹果硬件回声消除 + 防自激播报闭麦）
    private func startAudioEngine() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .defaultToSpeaker])
        try session.setPreferredSampleRate(24000)
        try session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        refreshAudioRouteInfo()

        let inputNode = audioEngine.inputNode
        try? inputNode.setVoiceProcessingEnabled(true)

        if !audioGraphReady {
            audioEngine.attach(playerNode)
            audioEngine.connect(playerNode, to: audioEngine.mainMixerNode, format: playbackFormat)
            audioGraphReady = true
        }

        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0 && hwFormat.channelCount > 0 else {
            throw NSError(domain: "DadaAudio", code: -1, userInfo: [NSLocalizedDescriptionKey: "麦克风未就绪，请检查蓝牙连接"])
        }

        audioConverter = AVAudioConverter(from: hwFormat, to: targetMicFormat)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1600, format: hwFormat) { [weak self] buffer, _ in
            self?.processMicBuffer(buffer)
        }

        audioEngine.prepare()
        try audioEngine.start()
        playerNode.play()
    }

    private func stopAudioEngine() {
        audioEngine.inputNode.removeTap(onBus: 0)
        playerNode.stop()
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func processMicBuffer(_ buffer: AVAudioPCMBuffer) {
        guard isSessionActive, isWsReady, wsTask != nil, let converter = audioConverter else { return }

        playLock.lock()
        let echoGuarded = (activePlaybackBuffers > 0) || (Date() < muteMicUntil)
        playLock.unlock()
        if echoGuarded {
            DispatchQueue.main.async { self.micLevel = 0 }
            return
        }

        let ratio = targetMicFormat.sampleRate / buffer.format.sampleRate
        let outFrames = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetMicFormat, frameCapacity: outFrames) else { return }

        var consumed = false
        var err: NSError?
        converter.convert(to: outBuf, error: &err) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }

        guard err == nil, outBuf.frameLength > 0, let int16Ptr = outBuf.int16ChannelData?[0] else { return }
        let count = Int(outBuf.frameLength)

        var sumSq: Double = 0
        for i in 0..<count {
            let v = Double(int16Ptr[i]) / 32768.0
            sumSq += v * v
        }
        let rms = Float(min(1.0, sqrt(sumSq / Double(max(1, count))) * 4.5))
        DispatchQueue.main.async {
            self.micLevel = self.micLevel * 0.65 + rms * 0.35
        }

        let pcmData = Data(bytes: int16Ptr, count: count * MemoryLayout<Int16>.size)
        sendJson([
            "type": "input_audio_buffer.append",
            "audio": pcmData.base64EncodedString()
        ])
    }

    private func enqueuePlaybackPCM24k(_ pcmData: Data) {
        let sampleCount = pcmData.count / 2
        guard sampleCount > 0,
              let buf = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
              let floatPtr = buf.floatChannelData?[0] else { return }

        buf.frameLength = AVAudioFrameCount(sampleCount)
        pcmData.withUnsafeBytes { raw in
            let s16 = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                floatPtr[i] = Float(s16[i]) / 32768.0
            }
        }
        if !playerNode.isPlaying && audioEngine.isRunning {
            playerNode.play()
        }

        playLock.lock()
        activePlaybackBuffers += 1
        muteMicUntil = Date().addingTimeInterval(0.6)
        playLock.unlock()

        playerNode.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self = self else { return }
            self.playLock.lock()
            self.activePlaybackBuffers = max(0, self.activePlaybackBuffers - 1)
            let finishedAll = (self.activePlaybackBuffers == 0)
            if finishedAll {
                self.muteMicUntil = Date().addingTimeInterval(0.55)
            }
            self.playLock.unlock()

            if finishedAll {
                DispatchQueue.main.async {
                    self.lastActivityDate = Date()
                    if self.isSessionActive && self.state == .speaking {
                        self.state = .listening
                    }
                }
            }
        }
    }

    private func interruptPlayback() {
        playLock.lock()
        activePlaybackBuffers = 0
        muteMicUntil = Date.distantPast
        playLock.unlock()
        playerNode.stop()
        if audioEngine.isRunning {
            playerNode.play()
        }
    }

    // MARK: - 阿里云百炼 Realtime WebSocket 长连接
    private func openWebSocket(apiKey: String, model: String) {
        let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "qwen3.8-omni-flash-realtime"
        guard let url = URL(string: "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=\(encodedModel)") else { return }

        var req = URLRequest(url: url)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        wsTask = urlSession.webSocketTask(with: req)
        wsTask?.resume()
        isReceiving = true
        receiveNextMessage()
    }

    private func sendSessionConfigure() {
        let nowStr = Self.currentBeijingTimeText()
        let city = nav?.currentCity ?? "南宁市"
        let addr = nav?.currentAddress ?? city
        let voice = settings?.voiceName ?? "Serena"

        let instructions = """
        你是「达达」，用户戴在脸上的高端 AI 智能眼镜专属私人语音助理。
        当前精确时间：\(nowStr)。
        用户当前 GPS 位置：\(city)（\(addr)）。
        必须严格遵守以下规则：
        1. 用自然、简短、像真人朋友一样的中文口语回答，每次尽量控制在 2～3 句话内，不要念任何 Markdown 符号。
        2. 问时间/日期/星期几 -> 必须调用 get_current_time 工具。
        3. 问天气/温度/下不下雨 -> 必须调用 get_weather 工具（会自动同步并把眼镜小屏切到天气页）。
        4. 【识图防编造铁律】：你本身没有眼睛！每次用户问前面/眼前是什么、让你看东西、读文字、翻译菜单，**每一次都必须调用 look_with_glasses 工具**！严禁不调工具就凭空猜测或编造任何物体！如果工具返回失败或报错，必须如实播报原因，绝不谎称识别成功！
        5. 用户说「打开拍照模式 / 打开相机 / 切到相机界面 / 打开天气页 / 回首页时钟 / 打开音乐页」-> 调用 control_glasses(action="page", value="camera/weather/status/music") 切换眼镜界面！只有用户明确说「拍张照 / 拍照 / 咔嚓」时才调用 control_glasses(action="photo", value="ok")！设任意倒计时（哪怕 2 秒！换算成秒传给 timer_sec）、开始/停止录像、放大/缩小镜头、切歌（下一首/上一首/暂停播放）也调用 control_glasses！
        6. 用户问有多少条未读微信、谁发微信了 -> 必须调用 get_unread_wechat 工具！
        7. 【导航实时数据铁律】：用户说导航去某地或结束导航 -> 调用 start_navigation 工具；用户问「还要多久 / 还有多远 / 几点到 / 下个路口怎么走」-> **必须调用 get_navigation_status 工具读取实时距离和预计分钟数**，严禁凭感觉估算或编造时间！
        8. 【科学常数与合法权威资料查阅铁律】：
           - 你有 100% 把握的常规常识可直接回答；
           - 遇到生僻科学常数、精确专业数值、法规条文、最新资讯或任何你不敢百分百确定的问题，严禁胡编乱造！必须先简短礼貌反问用户：「这个具体数据我不敢百分百确定，需要我帮你联网查阅权威资料吗？」
           - 只要用户同意（说“查一下/好的/帮我查”），或用户一开始就明确要求“帮我查一下…”，立刻调用 search_knowledge 工具联网查权威资料后精准播报！
        """

        let tools: [[String: Any]] = [
            [
                "type": "function",
                "function": [
                    "name": "get_current_time",
                    "description": "获取当前精确到秒的北京时间、日期和星期几。",
                    "parameters": ["type": "object", "properties": [String: Any]()]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "get_weather",
                    "description": "查询实时天气并自动同步刷新到眼镜小屏。",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "location": ["type": "string", "description": "城市名，如南宁、北京；问当地天气留空自动用GPS"]
                        ]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "look_with_glasses",
                    "description": "打开眼镜前置摄像头拍照并高精度识别眼前物体、文字、英文菜单或仪表。",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "question": ["type": "string", "description": "用户想识别的具体问题"]
                        ],
                        "required": ["question"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "search_knowledge",
                    "description": "联网查阅合法公开的权威资料（如科学常数、物理化学参数、法规、百科、最新资讯）。当用户同意查阅或主动要求查询时调用。",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "query": ["type": "string", "description": "要查阅的精确关键词或问题"]
                        ],
                        "required": ["query"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "get_unread_wechat",
                    "description": "查询连接眼镜后收到的未读微信条数、发件人与内容摘要。",
                    "parameters": ["type": "object", "properties": [String: Any]()]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "start_navigation",
                    "description": "在 iPhone 后台开启或停止真实马路导航并投射微地图到眼镜小屏，返回真实距离与预计耗时。",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "destination": ["type": "string", "description": "目的地名称；若要停止导航填 stop"],
                            "mode": ["type": "string", "enum": ["driving", "walking"], "description": "出行方式"]
                        ],
                        "required": ["destination"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "get_navigation_status",
                    "description": "读取当前正在进行的导航的真实剩余距离、预计分钟数、下一路口转向和车速。用户问还要多久/还有多远时必须调用！",
                    "parameters": ["type": "object", "properties": [String: Any]()]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "control_glasses",
                    "description": "语音控制眼镜：拍照存相册、开始/停止录像、镜头变焦、任意秒倒计时（2秒也支持）、网易云/音乐切歌、切换小屏页面。",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "action": ["type": "string", "enum": ["photo", "rec_start", "rec_stop", "zoom", "timer_sec", "music", "page", "hide"]],
                            "value": ["type": "string", "description": "photo/rec_start/rec_stop填ok；zoom填in/out/reset；timer_sec填总秒数整数(如2秒填2,1分半填90,停止填0)；music填next/prev/toggle；page填status/weather/camera/music/nav/ride/ticket/timer；hide填ride/ticket/nav"]
                        ],
                        "required": ["action", "value"]
                    ]
                ]
            ]
        ]

        sendJson([
            "type": "session.update",
            "session": [
                "modalities": ["text", "audio"],
                "voice": voice,
                "input_audio_format": "pcm16",
                "output_audio_format": "pcm16",
                "instructions": instructions,
                "turn_detection": [
                    "type": "server_vad",
                    "threshold": 0.68,
                    "prefix_padding_ms": 300,
                    "silence_duration_ms": 700
                ],
                "tools": tools
            ]
        ])
    }

    private func sendJson(_ dict: [String: Any]) {
        guard let ws = wsTask,
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else { return }
        ws.send(.string(str)) { _ in }
    }

    private func receiveNextMessage() {
        guard isReceiving, let ws = wsTask else { return }
        ws.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let msg):
                switch msg {
                case .string(let text):
                    self.handleServerEvent(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        self.handleServerEvent(text)
                    }
                @unknown default:
                    break
                }
                self.receiveNextMessage()
            case .failure(let err):
                DispatchQueue.main.async {
                    if self.isSessionActive {
                        self.errorMessage = "连接中断：\(err.localizedDescription)"
                        self.stopActiveConversation(resumeWake: false)
                        self.state = .error
                    }
                }
            }
        }
    }

    private func handleServerEvent(_ jsonStr: String) {
        guard let data = jsonStr.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }

        switch type {
        case "session.created":
            sendSessionConfigure()

        case "session.updated":
            self.isWsReady = true
            DispatchQueue.main.async {
                self.lastActivityDate = Date()
                self.state = .listening
            }

        case "response.created":
            playLock.lock()
            muteMicUntil = Date().addingTimeInterval(0.8)
            playLock.unlock()

        case "input_audio_buffer.speech_started":
            playLock.lock()
            let stillSpeaking = (activePlaybackBuffers > 0) || (Date() < muteMicUntil)
            playLock.unlock()
            if !stillSpeaking {
                interruptPlayback()
                DispatchQueue.main.async {
                    self.lastActivityDate = Date()
                    self.state = .listening
                }
            }

        case "input_audio_buffer.speech_stopped":
            DispatchQueue.main.async {
                self.lastActivityDate = Date()
                self.state = .thinking
            }

        case "conversation.item.input_audio_transcription.completed":
            if let transcript = obj["transcript"] as? String, !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                DispatchQueue.main.async {
                    self.lastActivityDate = Date()
                    self.messages.append(ChatBubble(isUser: true, text: transcript, timestamp: Date()))
                    if self.messages.count > 40 { self.messages.removeFirst() }
                }
            }

        case "response.audio.delta":
            if let b64 = obj["delta"] as? String, let pcm = Data(base64Encoded: b64) {
                enqueuePlaybackPCM24k(pcm)
                DispatchQueue.main.async {
                    self.lastActivityDate = Date()
                    if self.state != .speaking { self.state = .speaking }
                }
            }

        case "response.audio_transcript.delta", "response.text.delta":
            if let delta = obj["delta"] as? String, !delta.isEmpty {
                DispatchQueue.main.async {
                    if let id = self.currentAssistantBubbleId,
                       let idx = self.messages.firstIndex(where: { $0.id == id }) {
                        self.messages[idx].text += delta
                    } else {
                        let bubble = ChatBubble(isUser: false, text: delta, timestamp: Date())
                        self.currentAssistantBubbleId = bubble.id
                        self.messages.append(bubble)
                        if self.messages.count > 40 { self.messages.removeFirst() }
                    }
                }
            }

        case "response.function_call_arguments.done":
            let callId = obj["call_id"] as? String ?? ""
            let name = obj["name"] as? String ?? ""
            let args = obj["arguments"] as? String ?? "{}"
            if !callId.isEmpty && !name.isEmpty {
                DispatchQueue.main.async { self.lastActivityDate = Date() }
                executeTool(callId: callId, name: name, argsJson: args)
            }

        case "response.done":
            playLock.lock()
            let stillPlaying = (activePlaybackBuffers > 0)
            playLock.unlock()
            DispatchQueue.main.async {
                self.currentAssistantBubbleId = nil
                self.lastActivityDate = Date()
                if self.isSessionActive && !stillPlaying {
                    self.state = .listening
                }
            }

        case "error":
            let msg = (obj["error"] as? [String: Any])?["message"] as? String ?? "百炼服务报错，请检查 API Key"
            DispatchQueue.main.async {
                self.errorMessage = msg
                self.state = .error
            }

        default:
            break
        }
    }

    // MARK: - 快捷文本提问 & 眼镜一键拍照 / 识物
    func sendQuickText(_ text: String) {
        if !isSessionActive {
            startActiveConversation()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.sendQuickTextNow(text)
            }
        } else {
            sendQuickTextNow(text)
        }
    }

    private func sendQuickTextNow(_ text: String) {
        DispatchQueue.main.async {
            self.lastActivityDate = Date()
            self.messages.append(ChatBubble(isUser: true, text: text, timestamp: Date()))
            self.state = .thinking
        }
        sendJson([
            "type": "conversation.item.create",
            "item": [
                "type": "message",
                "role": "user",
                "content": [["type": "input_text", "text": text]]
            ]
        ])
        sendJson(["type": "response.create"])
    }

    func captureGlassesAndAsk(_ question: String = "请帮我看看眼前这是什么，用简洁口语告诉我。") {
        sendQuickText("帮我用眼镜摄像头看看：\(question)")
    }

    func takePhotoDirectly(completion: ((String) -> Void)? = nil) {
        let ip = resolvedGlassesIp()
        guard !ip.isEmpty,
              let url = URL(string: "http://\(ip)/api/cam_snap?hq=1&mode=photo&t=\(Int(Date().timeIntervalSince1970 * 1000))") else {
            completion?("眼镜摄像头未连上同 Wi-Fi 或热点，请检查眼镜 IP 设置。")
            return
        }
        let zoomLevels: [CGFloat] = [1.0, 1.5, 2.0, 3.0, 4.0]
        let idx = max(0, min(zoomLevels.count - 1, ble?.camZoomIdx ?? 0))
        let scale = zoomLevels[idx]

        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            DispatchQueue.main.async {
                guard let data = data, let img = UIImage(data: data) else {
                    completion?("拍照失败，请确认眼镜和手机在同一个 Wi-Fi 或热点下。")
                    return
                }
                let finalImg = Self.centerCropZoom(image: img, zoom: scale)
                UIImageWriteToSavedPhotosAlbum(finalImg, nil, nil, nil)
                AudioServicesPlaySystemSound(1108) // 清脆快门声！
                self?.ble?.pushSnapOk()            // 0.42 寸小屏闪快门框 + 弹「拍照成功 ✓」！
                completion?("拍照成功！已经以 \(String(format: "%.1fx", scale)) 变焦保存到手机相册，眼镜小屏已闪屏提示。")
            }
        }.resume()
    }

    private func resolvedGlassesIp() -> String {
        let bleIp = ble?.glassesIp.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !bleIp.isEmpty { return bleIp }
        return settings?.glassesIp.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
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

    // MARK: - 7 大精准工具执行
    private func executeTool(callId: String, name: String, argsJson: String) {
        let args = (try? JSONSerialization.jsonObject(with: Data(argsJson.utf8)) as? [String: Any]) ?? [:]

        func finishTool(_ output: String) {
            DispatchQueue.main.async { self.lastActivityDate = Date() }
            sendJson([
                "type": "conversation.item.create",
                "item": [
                    "type": "function_call_output",
                    "call_id": callId,
                    "output": output
                ]
            ])
            sendJson(["type": "response.create"])
        }

        switch name {
        case "get_current_time":
            finishTool("当前精确北京时间：\(Self.currentBeijingTimeText())")

        case "get_weather":
            let requestedCity = (args["location"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            fetchLiveWeather(cityName: requestedCity, pushToGlasses: true, showOnScreen: true) { summary in
                finishTool(summary)
            }

        case "look_with_glasses":
            let q = args["question"] as? String ?? "描述眼前看到的画面"
            let ip = resolvedGlassesIp()
            guard !ip.isEmpty else {
                finishTool("【识图失败，严禁编造画面！】眼镜摄像头当前未连上同一网络，请检查眼镜和手机是否在同一 Wi-Fi 或热点下。")
                return
            }
            DispatchQueue.main.async {
                self.ble?.pushLooking()
                self.state = .thinking
                self.lastActivityDate = Date()
            }
            captureVisionJpeg(ip: ip) { [weak self] compressedJpeg, snapErr in
                guard let self = self else { return }
                guard let jpg = compressedJpeg else {
                    finishTool("【识图失败，严禁编造画面！】抓拍眼镜画面失败（\(snapErr ?? "网络无响应")），请确认眼镜摄像头已插紧且与手机在同一 Wi-Fi。")
                    return
                }
                self.analyzeImageCascade(jpegData: jpg, question: q, models: ["qwen-vl-plus", "qwen3.8-omni-flash", "qwen-vl-max"], idx: 0, lastErr: "") { visionText in
                    finishTool(visionText)
                }
            }

        case "search_knowledge":
            let query = (args["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                finishTool("请告诉我要查什么具体问题。")
                return
            }
            DispatchQueue.main.async {
                self.ble?.pushToast(line1: "联网查阅中", line2: "检索权威资料")
                self.state = .thinking
            }
            searchAuthoritativeKnowledge(query: query) { answer in
                finishTool(answer)
            }

        case "get_unread_wechat":
            DispatchQueue.main.async {
                let items = self.ble?.unreadWechats ?? []
                if items.isEmpty {
                    finishTool("连上眼镜以来，目前有 0 条未读微信通知（注：已设消息免打扰的群或连眼镜前积压的旧红点不计入）。")
                } else {
                    let details = items.enumerated().map { idx, item in
                        "\(idx + 1). \(item.sender)：\(item.preview)"
                    }.joined(separator: "；")
                    finishTool("目前共有 \(items.count) 条未读微信：\(details)")
                }
            }

        case "start_navigation":
            let dest = (args["destination"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let modeStr = args["mode"] as? String ?? "driving"
            DispatchQueue.main.async {
                if dest.lowercased() == "stop" || dest.contains("停止") || dest.contains("结束") || dest.contains("退出") {
                    self.nav?.stopNavigation()
                    finishTool("导航已结束，眼镜小屏导航卡片已收起。")
                    return
                }
                self.nav?.travelMode = (modeStr == "walking") ? .walking : .driving
                self.nav?.startVoiceNavigation(query: dest) { reply in
                    finishTool(reply)
                }
            }

        case "get_navigation_status":
            DispatchQueue.main.async {
                let status = self.nav?.liveNavigationStatusSummary() ?? "当前没有正在进行的导航。"
                finishTool(status)
            }

        case "control_glasses":
            let action = (args["action"] as? String ?? "").lowercased()
            let val = (args["value"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                switch action {
                case "photo":
                    self.takePhotoDirectly { msg in
                        finishTool(msg)
                    }
                    return
                case "rec_start":
                    self.ble?.setCameraRecording(true)
                    finishTool("已开始录像，随时喊我停止录像。")
                case "rec_stop":
                    self.ble?.setCameraRecording(false)
                    finishTool("录像已停止。")
                case "zoom":
                    var idx = self.ble?.camZoomIdx ?? 0
                    if val == "in" || val == "+" { idx = min(4, idx + 1) }
                    else if val == "out" || val == "-" { idx = max(0, idx - 1) }
                    else { idx = 0 }
                    self.ble?.setCameraZoom(index: idx)
                    let zs = ["1.0x", "1.5x", "2.0x", "3.0x", "4.0x"]
                    finishTool("已将眼镜镜头调至 \(zs[idx])。")
                case "timer_sec":
                    let secs = Int(val) ?? 0
                    self.ble?.pushTimerSeconds(secs)
                    if secs <= 0 {
                        finishTool("倒计时已取消，小屏已自动收起。")
                    } else if secs < 60 {
                        finishTool("已开启 \(secs) 秒倒计时，眼镜小屏正在精确倒数。")
                    } else {
                        let m = secs / 60
                        let s = secs % 60
                        let label = s > 0 ? "\(m)分\(s)秒" : "\(m)分钟"
                        finishTool("已开启 \(label) 倒计时。")
                    }
                case "music":
                    let mv = val.lowercased()
                    if mv.contains("next") || mv.contains("下") {
                        self.ble?.controlMusic("next")
                        finishTool("已切到下一首。")
                    } else if mv.contains("prev") || mv.contains("上") {
                        self.ble?.controlMusic("prev")
                        finishTool("已切到上一首。")
                    } else {
                        self.ble?.controlMusic("toggle")
                        finishTool("已切换音乐播放暂停状态。")
                    }
                case "hide":
                    let hv = val.lowercased()
                    if hv.contains("ride") || hv.contains("滴") { self.ble?.pushRideOff(); finishTool("已隐藏滴滴灵动岛。") }
                    else if hv.contains("ticket") || hv.contains("票") { self.ble?.pushTicketOff(); finishTool("已隐藏车票灵动岛。") }
                    else if hv.contains("nav") || hv.contains("导") { self.nav?.stopNavigation(); finishTool("已收起导航灵动岛。") }
                    else { self.ble?.switchPage(4); finishTool("已返回首页大时钟。") }
                case "page":
                    let map: [String: Int] = ["ticket": 0, "weather": 1, "nav": 2, "ride": 3, "status": 4, "timer": 5, "camera": 6, "music": 7]
                    if let p = map[val.lowercased()] {
                        self.ble?.switchPage(p)
                        finishTool("已切换眼镜小屏。")
                    } else {
                        finishTool("已执行切页。")
                    }
                default:
                    finishTool("操作已完成。")
                }
            }

        default:
            finishTool("未知工具")
        }
    }

    // MARK: - 极速抓拍 + 标准 768px JPEG 压缩（不超包、不超时、防坏帧！）
    private func captureVisionJpeg(ip: String, completion: @escaping (Data?, String?) -> Void) {
        let ts = Int(Date().timeIntervalSince1970 * 1000)
        func fetchOne(hq: Int, fallback: Bool) {
            guard let url = URL(string: "http://\(ip)/api/cam_snap?hq=\(hq)&mode=vision&t=\(ts)") else {
                completion(nil, "眼镜 IP 地址无效")
                return
            }
            var req = URLRequest(url: url)
            req.timeoutInterval = 7
            URLSession.shared.dataTask(with: req) { data, _, err in
                if let data = data, data.count > 800, let uiImg = UIImage(data: data) {
                    let resized = Self.resizeForVision(image: uiImg, maxEdge: 768)
                    if let cleanJpg = resized.jpegData(compressionQuality: 0.78) {
                        completion(cleanJpg, nil)
                        return
                    }
                }
                if fallback {
                    fetchOne(hq: 0, fallback: false)
                } else {
                    completion(nil, err?.localizedDescription ?? "返回画面为空")
                }
            }.resume()
        }
        // 优先用快速标准清晰度抓拍（0.3秒出图，不卡死），极速稳定！
        fetchOne(hq: 0, fallback: false)
    }

    private static func resizeForVision(image: UIImage, maxEdge: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxEdge, longest > 0 else { return image }
        let scale = maxEdge / longest
        let newSize = CGSize(width: round(size.width * scale), height: round(size.height * scale))
        let renderer = UIGraphicsImageRenderer(size: newSize)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }

    // MARK: - 百炼多模型自动兜底识图（qwen-vl-plus -> qwen3.8-omni-flash -> qwen-vl-max）
    private func analyzeImageCascade(jpegData: Data, question: String, models: [String], idx: Int, lastErr: String, completion: @escaping (String) -> Void) {
        let key = settings?.dashscopeApiKey.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty,
              let url = URL(string: "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions") else {
            completion("【识图失败，严禁编造画面！】缺少百炼 API Key。")
            return
        }
        guard idx < models.count else {
            let reason = lastErr.isEmpty ? "网络超时" : lastErr
            completion("【识图失败，严禁猜测或编造任何物体！】视觉模型调用失败（\(reason)），请如实告诉用户这个具体原因，切勿胡编面前有什么东西。")
            return
        }

        let modelName = models[idx]
        let b64 = jpegData.base64EncodedString()
        let body: [String: Any] = [
            "model": modelName,
            "max_tokens": 180,
            "messages": [
                [
                    "role": "user",
                    "content": [
                        ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(b64)"]],
                        ["type": "text", "text": "你正在通过智能眼镜前置摄像头帮用户看前方画面。请只描述图片里真实拍到的内容，用简洁清晰的中文口语直接回答（不超过60字）；如果画面太暗或模糊就直说看不清，绝不猜：\(question)"]
                    ]
                ]
            ]
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard let self = self else { return }
            let httpCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if let data = data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let choices = obj["choices"] as? [[String: Any]],
                   let msg = choices.first?["message"] as? [String: Any] {
                    if let content = msg["content"] as? String, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        DispatchQueue.main.async {
                            self.ble?.pushToast(line1: "识图完成", line2: "听达达播报")
                        }
                        completion("眼镜摄像头真实拍到的画面识别结果（请直接如实播报，不要修改物体名称）：\(content)")
                        return
                    }
                }
                let apiErr = (obj["error"] as? [String: Any])?["message"] as? String ?? "HTTP \(httpCode)"
                self.analyzeImageCascade(jpegData: jpegData, question: question, models: models, idx: idx + 1, lastErr: "\(modelName): \(apiErr)", completion: completion)
                return
            }
            let netErr = err?.localizedDescription ?? "HTTP \(httpCode)"
            self.analyzeImageCascade(jpegData: jpegData, question: question, models: models, idx: idx + 1, lastErr: "\(modelName): \(netErr)", completion: completion)
        }.resume()
    }

    // MARK: - 合法权威资料实时联网查阅（百炼 enable_search 官方检索，复用同一 Key！）
    private func searchAuthoritativeKnowledge(query: String, completion: @escaping (String) -> Void) {
        let key = settings?.dashscopeApiKey.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty,
              let url = URL(string: "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions") else {
            completion("缺少百炼 API Key，无法联网查阅。")
            return
        }
        let body: [String: Any] = [
            "model": "qwen-plus",
            "enable_search": true,
            "messages": [
                [
                    "role": "system",
                    "content": "你是严谨的科学和公开资料检索助手。请基于权威公开资料给出准确、简洁、适合语音播报的中文答案（包含精确数值和单位，不超过80字，不要用Markdown）。"
                ],
                [
                    "role": "user",
                    "content": query
                ]
            ]
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 18
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        URLSession.shared.dataTask(with: req) { data, _, _ in
            if let data = data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let choices = obj["choices"] as? [[String: Any]],
               let msg = choices.first?["message"] as? [String: Any],
               let content = msg["content"] as? String, !content.isEmpty {
                completion("权威公开资料检索结果：\(content)")
            } else {
                completion("联网检索暂时超时，请稍后再试。")
            }
        }.resume()
    }

    // MARK: - 实时精准气象查询 + 自动蓝牙推眼镜小屏（永不卡「天气加载中」！）
    private func startWeatherSyncTimer() {
        weatherSyncTimer?.invalidate()
        weatherSyncTimer = Timer.scheduledTimer(withTimeInterval: 1800.0, repeats: true) { [weak self] _ in
            self?.syncWeatherToGlasses()
        }
    }

    func syncWeatherToGlasses(showOnScreen: Bool = false) {
        fetchLiveWeather(cityName: "", pushToGlasses: true, showOnScreen: showOnScreen) { [weak self] summary in
            DispatchQueue.main.async {
                self?.lastWeatherSummary = summary
            }
        }
    }

    private func fetchLiveWeather(cityName: String, pushToGlasses: Bool, showOnScreen: Bool = false, completion: @escaping (String) -> Void) {
        let localCity = nav?.currentCity ?? "南宁市"
        let useGps = cityName.isEmpty || localCity.contains(cityName) || cityName.contains(localCity.replacingOccurrences(of: "市", with: ""))

        if useGps {
            let lat = nav?.currentLocation?.coordinate.latitude ?? 22.8170
            let lon = nav?.currentLocation?.coordinate.longitude ?? 108.3665
            queryOpenMeteo(lat: lat, lon: lon, label: localCity, pushToGlasses: pushToGlasses, showOnScreen: showOnScreen, completion: completion)
            return
        }

        let q = cityName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "Nanning"
        guard let geoUrl = URL(string: "https://geocoding-api.open-meteo.com/v1/search?name=\(q)&count=1&language=zh&format=json") else {
            completion("天气查询链接无效")
            return
        }
        URLSession.shared.dataTask(with: geoUrl) { [weak self] data, _, _ in
            guard let self = self,
                  let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = obj["results"] as? [[String: Any]],
                  let first = results.first,
                  let lat = first["latitude"] as? Double,
                  let lon = first["longitude"] as? Double else {
                self?.queryWttrFallback(city: cityName, pushToGlasses: pushToGlasses, showOnScreen: showOnScreen, completion: completion)
                return
            }
            let name = first["name"] as? String ?? cityName
            self.queryOpenMeteo(lat: lat, lon: lon, label: name, pushToGlasses: pushToGlasses, showOnScreen: showOnScreen, completion: completion)
        }.resume()
    }

    private func queryOpenMeteo(lat: Double, lon: Double, label: String, pushToGlasses: Bool, showOnScreen: Bool = false, completion: @escaping (String) -> Void) {
        let urlStr = "https://api.open-meteo.com/v1/forecast?latitude=\(lat)&longitude=\(lon)&current=temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m&daily=temperature_2m_max,temperature_2m_min,precipitation_probability_max&timezone=Asia%2FShanghai&forecast_days=2"
        guard let url = URL(string: urlStr) else { completion("天气服务不可用"); return }

        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cur = obj["current"] as? [String: Any],
                  let daily = obj["daily"] as? [String: Any] else {
                self?.queryWttrFallback(city: label, pushToGlasses: pushToGlasses, showOnScreen: showOnScreen, completion: completion)
                return
            }
            let temp = cur["temperature_2m"] as? Double ?? 0
            let feels = cur["apparent_temperature"] as? Double ?? temp
            let hum = cur["relative_humidity_2m"] as? Double ?? 60
            let wind = cur["wind_speed_10m"] as? Double ?? 0
            let code = cur["weather_code"] as? Int ?? 0
            let maxArr = daily["temperature_2m_max"] as? [Double] ?? []
            let minArr = daily["temperature_2m_min"] as? [Double] ?? []
            let rainArr = daily["precipitation_probability_max"] as? [Double] ?? []

            let tmax = Int(round(maxArr.first ?? temp))
            let tmin = Int(round(minArr.first ?? temp))
            let rain = Int(round(rainArr.first ?? 0))
            let cond = Self.wmoCodeToChinese(code)
            let tNowInt = Int(round(temp))
            let humInt = Int(round(hum))

            if pushToGlasses {
                DispatchQueue.main.async {
                    self?.ble?.pushWeather(
                        city: label,
                        temp: tNowInt,
                        minT: tmin,
                        maxT: tmax,
                        condZh: cond,
                        humidity: humInt,
                        rainProb: rain,
                        wmo: code,
                        showOnScreen: showOnScreen
                    )
                }
            }

            let summary = "\(label)当前实时天气：\(cond)，气温 \(String(format: "%.1f", temp))度（体感 \(String(format: "%.1f", feels))度），湿度 \(humInt)%，风速 \(Int(round(wind)))公里每小时；今天 \(tmin)到\(tmax)度，降雨概率 \(rain)%。"
            completion(summary)
        }.resume()
    }

    private func queryWttrFallback(city: String, pushToGlasses: Bool, showOnScreen: Bool = false, completion: @escaping (String) -> Void) {
        let q = city.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "Nanning"
        guard let url = URL(string: "https://wttr.in/\(q)?format=j1&lang=zh") else {
            completion("实时天气拉取失败，请检查手机网络")
            return
        }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let curArr = obj["current_condition"] as? [[String: Any]],
                  let cur = curArr.first else {
                completion("实时天气暂时无响应，请稍后再试")
                return
            }
            let tNow = Int(cur["temp_C"] as? String ?? "") ?? 20
            let hum = Int(cur["humidity"] as? String ?? "") ?? 60
            let weatherArr = obj["weather"] as? [[String: Any]]
            let tMax = Int(weatherArr?.first?["maxtempC"] as? String ?? "") ?? (tNow + 3)
            let tMin = Int(weatherArr?.first?["mintempC"] as? String ?? "") ?? (tNow - 3)
            let descArr = cur["lang_zh"] as? [[String: Any]]
            let cond = (descArr?.first?["value"] as? String) ?? "多云"

            if pushToGlasses {
                DispatchQueue.main.async {
                    self?.ble?.pushWeather(
                        city: city,
                        temp: tNow,
                        minT: tMin,
                        maxT: tMax,
                        condZh: String(cond.prefix(4)),
                        humidity: hum,
                        rainProb: cond.contains("雨") ? 70 : 10,
                        wmo: cond.contains("雨") ? 61 : (cond.contains("晴") ? 0 : 2),
                        showOnScreen: showOnScreen
                    )
                }
            }
            completion("\(city)当前天气：\(cond)，\(tNow)度，湿度 \(hum)%，今天 \(tMin)到\(tMax)度。")
        }.resume()
    }

    private static func wmoCodeToChinese(_ code: Int) -> String {
        switch code {
        case 0: return "晴朗"
        case 1, 2: return "多云"
        case 3: return "阴天"
        case 45, 48: return "有雾"
        case 51...57: return "毛毛雨"
        case 61...65: return "小到中雨"
        case 71...77: return "降雪"
        case 80...82: return "阵雨"
        case 95...99: return "雷阵雨"
        default: return "多云"
        }
    }

    private static func currentBeijingTimeText() -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.timeZone = TimeZone(identifier: "Asia/Shanghai")
        fmt.dateFormat = "yyyy年M月d日 EEEE HH:mm:ss"
        return fmt.string(from: Date())
    }
}

extension DadaVoiceEngine: URLSessionWebSocketDelegate {
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        // 等待 session.created 后下发 session.update
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        DispatchQueue.main.async {
            if self.isSessionActive {
                self.stopActiveConversation(resumeWake: false)
            }
        }
    }
}
