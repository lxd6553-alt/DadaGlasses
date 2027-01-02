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

struct MeituanShortcut: Identifiable {
    let id = UUID()
    let title: String
    let query: String
    let appURL: URL?
    let webURL: URL?
}

struct PendingOrderCard: Identifiable {
    let id = UUID()
    let brandName: String
    let storeDetail: String
    let itemDesc: String
    let customizations: String
    let appURL: URL?
    let webURL: URL?
    let launchAppLabel: String
}

/// 达达 AI 全双工语音大脑 v3.0
/// 支持：西天取经4人组角色语音 + 连镜自动待机 + 8秒无声/说「没事了」秒进待机 + 逐段左右转口述导航 + 摄像头看图指路 + 美团排队领号联动 + 手势指店代买确认 + 中英双向翻译联动
final class DadaVoiceEngine: NSObject, ObservableObject {
    enum State: String {
        case systemOff = "系统已手动关闭（零监听 · 零耗电）"
        case idle = "已休眠（点击大球或打开唤醒词）"
        case standbyWake = "待机等候中 · 直接喊「达达」唤醒"
        case connecting = "正在连接达达..."
        case listening = "对话中 · 说完8秒或说「没事了」自动待机"
        case thinking = "思考 / 查阅中..."
        case speaking = "播报中（防回声已开启）"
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
    @Published var meituanShortcut: MeituanShortcut? = nil
    @Published var pendingOrder: PendingOrderCard? = nil
    @Published var shouldOpenTranslator = false

    private weak var settings: AppSettings?
    private weak var ble: GlassesBLEManager?
    private weak var nav: NavigationManager?

    private var urlSession: URLSession!
    private var wsTask: URLSessionWebSocketTask?
    private var isReceiving = false
    private var isWsReady = false
    private var pendingQuickText: String? = nil
    private var pendingStandbyAfterSpeech = false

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

    // 无人说话自动待机 + 定时同步天气到眼镜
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

    // MARK: - 系统总开关 + 连上眼镜自动进「达达」待机 + 主按钮三态控制
    func handleGlassesConnectedAutoWake() {
        DispatchQueue.main.async {
            guard let s = self.settings else { return }
            guard s.systemPowerEnabled, s.autoWakeOnConnect, s.wakeWordEnabled else { return }
            guard !s.dashscopeApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            if !self.isSessionActive && !self.isWakeStandbyActive && !self.isScreenLocked {
                self.wantWakeStandby = true
                self.startWakeStandby()
            }
        }
    }

    func setSystemPower(enabled: Bool) {
        DispatchQueue.main.async {
            self.settings?.systemPowerEnabled = enabled
            if !enabled {
                self.wantWakeStandby = false
                self.pendingQuickText = nil
                self.pendingStandbyAfterSpeech = false
                self.stopActiveConversation(resumeWake: false)
                self.stopWakeStandbyInternal(keepWantedFlag: false)
                self.state = .systemOff
            } else {
                self.state = .idle
                if (self.settings?.wakeWordEnabled ?? true) && !self.isScreenLocked {
                    self.wantWakeStandby = true
                    self.startWakeStandby()
                }
            }
        }
    }

    /// 打开中英双语翻译时暂时交出麦克风/音频会话，关掉翻译后自动恢复「达达」待机
    func pauseAllForTranslation() {
        DispatchQueue.main.async {
            if self.isSessionActive {
                self.stopActiveConversation(resumeWake: false)
            }
            if self.isWakeStandbyActive {
                self.stopWakeStandbyInternal(keepWantedFlag: true)
            }
        }
    }

    func resumeAfterTranslation() {
        DispatchQueue.main.async {
            guard let s = self.settings, s.systemPowerEnabled, s.wakeWordEnabled, !self.isScreenLocked else { return }
            if !self.isSessionActive && !self.isWakeStandbyActive {
                self.wantWakeStandby = true
                self.startWakeStandby()
            }
        }
    }

    func togglePrimaryControl() {
        guard settings?.systemPowerEnabled ?? true else {
            // 如果总开关关着，点中间大球一键重新开启系统并进对话
            settings?.systemPowerEnabled = true
            wantWakeStandby = settings?.wakeWordEnabled ?? true
            startActiveConversation()
            return
        }
        if isSessionActive {
            // 正在对话 -> 立刻退回本地「达达」待机（如开了唤醒词）或彻底休眠
            let backToWake = (settings?.wakeWordEnabled ?? true) && !isScreenLocked
            wantWakeStandby = backToWake
            stopActiveConversation(resumeWake: backToWake)
        } else if isWakeStandbyActive {
            // 本地待机中点大球 -> 直接立刻进入通话！
            wakeFromExternalTrigger()
        } else {
            // 已休眠 -> 直接开启一次对话（说完 8 秒或说「没事了」自动回「达达」待机）
            wantWakeStandby = settings?.wakeWordEnabled ?? true
            startActiveConversation()
        }
    }

    func toggleWakeStandbyOnly() {
        guard settings?.systemPowerEnabled ?? true else {
            setSystemPower(enabled: true)
            return
        }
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
            guard self.settings?.systemPowerEnabled ?? true else { return }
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
        guard settings?.systemPowerEnabled ?? true else {
            state = .systemOff
            return
        }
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
        pendingStandbyAfterSpeech = false
        playLock.lock()
        activePlaybackBuffers = 0
        muteMicUntil = Date.distantPast
        playLock.unlock()
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        stopAudioEngine()
        micLevel = 0
        currentAssistantBubbleId = nil

        let powerOn = settings?.systemPowerEnabled ?? true
        if !powerOn {
            state = .systemOff
            return
        }
        if resumeWake && wantWakeStandby && (settings?.wakeWordEnabled ?? false) && !isScreenLocked {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.startWakeStandby()
            }
        } else {
            state = .idle
        }
    }

    /// 收到「没事了 / 退下吧」等指令后，立刻进入后台「达达」待机模式！
    private func triggerStandbyTransition() {
        DispatchQueue.main.async {
            guard self.isSessionActive else { return }
            AudioServicesPlaySystemSound(1114)
            let canWake = (self.settings?.systemPowerEnabled ?? true) && (self.settings?.wakeWordEnabled ?? true) && !self.isScreenLocked
            self.wantWakeStandby = canWake
            self.stopActiveConversation(resumeWake: canWake)
        }
    }

    private func startIdleWatchTimer() {
        idleWatchTimer?.invalidate()
        idleWatchTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self, self.isSessionActive else { return }
            let limit = self.settings?.autoSleepSeconds ?? 8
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
                    // 超过设定秒数（默认 8 秒）没人说话 -> 自动断云端、退回本地「达达」待机！
                    self.triggerStandbyTransition()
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
                    if self.pendingStandbyAfterSpeech {
                        self.pendingStandbyAfterSpeech = false
                        self.triggerStandbyTransition()
                        return
                    }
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
        let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "qwen3.5-omni-plus-realtime"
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
        let persona = settings?.currentPersona ?? VoicePersona.all[0]
        let voice = settings?.resolvedApiVoice ?? "Ryan"

        let instructions = """
        \(persona.personaPrompt)
        当前精确时间：\(nowStr)。
        用户当前 GPS 位置：\(city)（\(addr)）。
        必须严格遵守以下规则：
        1. 用自然、简短、生动的中文口语回答，每次尽量控制在 2～3 句话内（除非用户让你详细讲路线），不要念任何 Markdown 符号。
        2. 问时间/日期/星期几 -> 必须调用 get_current_time 工具。
        3. 问天气/温度/下不下雨 -> 必须调用 get_weather 工具（会自动同步并把眼镜小屏切到天气页）。
        4. 【识图防编造铁律】：你本身没有眼睛！每次用户问前面/眼前是什么、让你看东西、读文字、翻译菜单，**每一次都必须调用 look_with_glasses 工具**！严禁不调工具就凭空猜测或编造任何物体！如果工具返回失败或报错，必须如实播报原因，绝不谎称识别成功！
        5. 【看图实景指路】：当用户让你「看着前面路带我走 / 帮我看看前面该怎么走 / 眼前往哪边拐 / 看图指路」时，必须调用 visual_wayfinding 工具，融合眼镜实拍街景和真实导航步骤给用户直观指路！
        6. 【导航人性化口述铁律】：
           - 开启/停止导航 -> 调用 start_navigation；
           - 问「还要多久 / 还有多远 / 怎么走 / 详细讲讲路线」-> 必须调用 get_navigation_status 读取真实路线数据；
           - **严禁说东南西北！** 全程只用「直走 / 左转 / 右转 / 掉头 + 路名 + 米数」口述！
           - 用户要简略就报总时间 + 下一路口；用户要详细怎么走就把后面每一段真实路名、米数和左右转按顺序讲清！
        7. 【美团排队查询 + 主动问领号】：
           - 用户问某个商圈某家店排多少桌/排队情况 -> 调用 check_meituan_queue 工具，播报查到的公开营业和排队热度后，**必须主动反问用户：「需要我立刻用美团帮你打开领号吗？」**
           - 只要用户回答「需要 / 帮我领号 / 排吧 / 领一个」-> **立刻调用 confirm_meituan_queue 工具**自动拉起美团直达该店领号！
        8. 【手势指店代买下单闭环】：
           - 当用户指着街边门店说「帮我在这家店买一杯美式不加糖不加奶 / 帮我买这家的奶茶」-> **必须调用 identify_store_and_prepare_order 工具**，打开眼镜前置摄像头识别手指方向和门头招牌并结合 GPS 锁定门店！
           - 收到工具返回的识别门店与订单详情后，先向用户清晰念出确认单（门店名 + 商品 + 定制要求）并反问：「确认是这家店，帮你打开下单付款吗？」
           - 只要用户说「确认下单 / 对就是这家买吧 / 确认购买」-> **立刻调用 confirm_place_order 工具**自动拉起对应品牌 App（瑞幸/星巴克/美团等）去结算！
        9. 【主动待机指令】：当用户说「没事了 / 没啥事了 / 退下吧 / 休眠吧 / 先这样 / 不用了 / 拜拜」等结束语 -> 必须调用 go_to_standby 工具，然后只用 1 句简短角色告别语收尾（例如：「\(persona.standbyBye)」），立刻退回后台等候呼唤「达达」！
        10. 语音控制眼镜：
           - 「打开拍照模式 / 打开相机 / 切到天气 / 回首页 / 打开音乐」-> control_glasses(action="page", value="...")
           - 「拍张照」-> control_glasses(action="photo", value="ok")；录像/变焦/任意秒倒计时(timer_sec)/切歌(music) -> control_glasses
           - 「打开英语翻译 / 帮我翻译 / 双语翻译」-> control_glasses(action="translate", value="open")
           - 「有多少条未读微信」-> get_unread_wechat
        11. 【科学常数与合法权威资料查阅铁律】：遇到生僻科学常数、精确专业数值、法规条文或任何不敢百分百确定的问题，严禁胡编！必须先礼貌反问：「这个具体数据我不敢百分百确定，需要我帮你联网查阅权威资料吗？」用户同意或主动要求查询时调用 search_knowledge！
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
                    "name": "visual_wayfinding",
                    "description": "摄像头看图实景指路：抓拍眼前真实街景并融合当前实时导航路线，看着画面中的斑马线/招牌/岔路口直接告诉用户往哪边走。",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "question": ["type": "string", "description": "用户关于眼前路况或怎么走的提问"]
                        ]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "check_meituan_queue",
                    "description": "查询指定商圈某家店的美团排队等位与门店信息，查询完主动询问用户是否需要拉起美团领号。",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "area": ["type": "string", "description": "商圈或地段名称，如万象城、会展航洋城"],
                            "shop": ["type": "string", "description": "店名，如海底捞、费大厨、太二酸菜鱼"]
                        ],
                        "required": ["shop"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "confirm_meituan_queue",
                    "description": "当用户同意「需要帮我排队领号」时调用，立刻在手机上自动拉起美团 App 直达刚才查过的门店领号页！",
                    "parameters": ["type": "object", "properties": [String: Any]()]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "identify_store_and_prepare_order",
                    "description": "手势指店代买：打开眼镜前置摄像头识别用户手指指向哪家门店（如瑞幸咖啡、星巴克等）并结合当前 GPS 定位锁定门店，生成待确认点单卡片。",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "item": ["type": "string", "description": "用户要买的商品，如冰美式咖啡、生椰拿铁、珍珠奶茶"],
                            "customizations": ["type": "string", "description": "定制要求，如不加糖不加奶、去冰、大杯"],
                            "brand_hint": ["type": "string", "description": "若用户口头提到了品牌（如瑞幸咖啡）则填入，否则留空靠摄像头识别"]
                        ],
                        "required": ["item"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "confirm_place_order",
                    "description": "当用户确认手势识店结果并说「确认下单 / 买吧」时调用，立刻在手机上自动拉起对应品牌 App（瑞幸/星巴克/美团等）进入下单结算！",
                    "parameters": ["type": "object", "properties": [String: Any]()]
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
                    "description": "在 iPhone 后台开启或停止真实马路导航并投射微地图到眼镜小屏，返回真实距离、预计耗时与逐段左右转路线。",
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
                    "description": "读取当前导航的真实剩余距离、预计分钟数和完整逐段左右转路线（路名+米数）。用户问还要多久、还有多远或怎么走时必须调用！",
                    "parameters": ["type": "object", "properties": [String: Any]()]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "go_to_standby",
                    "description": "当用户说「没事了 / 退下吧 / 待机 / 休眠 / 不用了 / 拜拜」时调用，立刻在说完简短告别后退回后台等候呼唤「达达」。",
                    "parameters": ["type": "object", "properties": [String: Any]()]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "control_glasses",
                    "description": "语音控制眼镜：拍照存相册、开始/停止录像、镜头变焦、任意秒倒计时（2秒也支持）、网易云/音乐切歌、切换小屏页面、打开双语翻译。",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "action": ["type": "string", "enum": ["photo", "rec_start", "rec_stop", "zoom", "timer_sec", "music", "page", "hide", "translate"]],
                            "value": ["type": "string", "description": "photo/rec_start/rec_stop/translate填ok；zoom填in/out/reset；timer_sec填总秒数整数(如2秒填2,停止填0)；music填next/prev/toggle；page填status/weather/camera/music/nav/ride/ticket/timer；hide填ride/ticket/nav"]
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
                if let queued = self.pendingQuickText {
                    self.pendingQuickText = nil
                    self.sendQuickTextNow(queued)
                } else {
                    self.state = .listening
                }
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
                let cleanT = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async {
                    self.lastActivityDate = Date()
                    self.messages.append(ChatBubble(isUser: true, text: cleanT, timestamp: Date()))
                    if self.messages.count > 40 { self.messages.removeFirst() }
                    // 兜底快检：用户明确说「没事了 / 退下吧 / 待机吧 / 拜拜」等，播完回应立刻回后台待机！
                    let byeTriggers = ["没事了", "没啥事了", "没别的事", "退下吧", "先退下", "待机吧", "进入待机", "休眠吧", "先这样吧", "不用了谢谢", "拜拜"]
                    if cleanT.count <= 14 && byeTriggers.contains(where: { cleanT.contains($0) }) {
                        self.pendingStandbyAfterSpeech = true
                    }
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
                if self.pendingStandbyAfterSpeech && !stillPlaying {
                    self.pendingStandbyAfterSpeech = false
                    self.triggerStandbyTransition()
                    return
                }
                if self.isSessionActive && !stillPlaying {
                    self.state = .listening
                }
            }

        case "error":
            let msg = (obj["error"] as? [String: Any])?["message"] as? String ?? "百炼服务报错，请检查 API Key 或免费额度"
            DispatchQueue.main.async {
                self.errorMessage = msg
                self.state = .error
            }

        default:
            break
        }
    }

    // MARK: - 快捷文本提问 & 眼镜一键拍照 / 识物 / 看图指路（修复休眠态 Socket 未连接！）
    func sendQuickText(_ text: String) {
        if !(settings?.systemPowerEnabled ?? true) {
            settings?.systemPowerEnabled = true
        }
        if isSessionActive && isWsReady {
            sendQuickTextNow(text)
        } else {
            pendingQuickText = text
            if !isSessionActive {
                wantWakeStandby = settings?.wakeWordEnabled ?? true
                startActiveConversation()
            }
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

    func requestVisualWayfinding() {
        sendQuickText("请用眼镜摄像头看图实景指路，告诉我眼前该怎么走。")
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

    // MARK: - 10 大精准工具执行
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

        case "visual_wayfinding":
            let q = args["question"] as? String ?? "结合眼前画面告诉我该往哪边走"
            let ip = resolvedGlassesIp()
            let navCtx = nav?.wayfindingContext() ?? "当前未开启导航"
            guard !ip.isEmpty else {
                finishTool("眼镜摄像头当前未连上同一 Wi-Fi，先按地图数据为你指路：\(navCtx)")
                return
            }
            DispatchQueue.main.async {
                self.ble?.pushToast(line1: "看图指路中", line2: "结合实景导航")
                self.state = .thinking
                self.lastActivityDate = Date()
            }
            captureVisionJpeg(ip: ip) { [weak self] compressedJpeg, snapErr in
                guard let self = self else { return }
                guard let jpg = compressedJpeg else {
                    finishTool("眼前画面抓拍失败（\(snapErr ?? "网络异常")），先按地图为你口述：\(navCtx)")
                    return
                }
                let wayPrompt = """
                你是正在用户身旁陪走的实景指路向导。
                【真实地图导航数据】：\(navCtx)
                【用户提问】：\(q)
                请把眼镜拍到的眼前真实画面（斑马线、路口、招牌、岔路、障碍物）与真实导航下一步结合起来，用非常接地气、直白易懂的中文口语直接指路（只用「直走 / 左转 / 右转 / 过斑马线」，严禁说东南西北！如果画面模糊或看不出路口就直说，只结合真实导航数据指路，不超过 70 字）。
                """
                self.analyzeImageCascade(jpegData: jpg, question: wayPrompt, models: ["qwen-vl-plus", "qwen3.8-omni-flash", "qwen-vl-max"], idx: 0, lastErr: "") { visionText in
                    finishTool(visionText)
                }
            }

        case "check_meituan_queue":
            let area = (args["area"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let shop = (args["shop"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let city = nav?.currentCity ?? "南宁市"
            guard !shop.isEmpty else {
                finishTool("请告诉我你要查哪家店的名字和商圈。")
                return
            }
            let fullQuery = [city.replacingOccurrences(of: "市", with: ""), area, shop].filter { !$0.isEmpty }.joined(separator: " ")
            let enc = fullQuery.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            let appURL = URL(string: "imeituan://www.meituan.com/search?q=\(enc)")
            let webURL = URL(string: "https://i.meituan.com/s/?w=\(enc)")
            DispatchQueue.main.async {
                self.ble?.pushToast(line1: "查美团排队", line2: String(shop.prefix(6)))
                self.state = .thinking
                self.meituanShortcut = MeituanShortcut(
                    title: "美团直达：\(area.isEmpty ? "" : area + "·")\(shop)",
                    query: fullQuery,
                    appURL: appURL,
                    webURL: webURL
                )
            }
            searchMeituanQueueInfo(city: city, area: area, shop: shop) { answer in
                finishTool("\(answer) 请务必在回答最后主动询问用户：「需要我立刻用美团帮你打开领号吗？」")
            }

        case "confirm_meituan_queue":
            DispatchQueue.main.async {
                guard let mt = self.meituanShortcut else {
                    finishTool("你还没有指定要领号哪家店，请告诉我商圈和店名。")
                    return
                }
                self.ble?.pushToast(line1: "美团取号", line2: "已拉起美团")
                self.launchMeituanShortcut(mt)
                finishTool("已经帮你自动拉起美团 App 直达「\(mt.title)」，看一眼此刻精准剩余桌数，点一下「立即取号」即可完成领号！")
            }

        case "identify_store_and_prepare_order":
            let item = (args["item"] as? String ?? "美式咖啡").trimmingCharacters(in: .whitespacesAndNewlines)
            let custom = (args["customizations"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let brandHint = (args["brand_hint"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let ip = resolvedGlassesIp()
            let city = nav?.currentCity ?? "南宁市"
            let addr = nav?.currentAddress ?? city

            DispatchQueue.main.async {
                self.ble?.pushToast(line1: "识手势认店", line2: "锁定门头中")
                self.state = .thinking
                self.lastActivityDate = Date()
            }

            if ip.isEmpty {
                let fallbackBrand = brandHint.isEmpty ? "附近门店" : brandHint
                let card = buildOrderCard(brand: fallbackBrand, city: city, addr: addr, item: item, custom: custom)
                DispatchQueue.main.async {
                    self.pendingOrder = card
                    self.ble?.pushToast(line1: "确认下单?", line2: String(card.brandName.prefix(6)))
                }
                finishTool("眼镜摄像头当前未连 Wi-Fi，按你当前定位 \(addr) 和口述品牌为你准备好订单：门店「\(card.storeDetail)」，商品「\(item)\(custom.isEmpty ? "" : "（\(custom)）")」。请先向用户确认门店和饮品规格，并问：「确认帮你打开\(card.launchAppLabel)下单吗？」")
                return
            }

            captureVisionJpeg(ip: ip) { [weak self] compressedJpeg, snapErr in
                guard let self = self else { return }
                guard let jpg = compressedJpeg else {
                    let fallbackBrand = brandHint.isEmpty ? "眼前门店" : brandHint
                    let card = self.buildOrderCard(brand: fallbackBrand, city: city, addr: addr, item: item, custom: custom)
                    DispatchQueue.main.async { self.pendingOrder = card }
                    finishTool("镜头抓拍暂时失败（\(snapErr ?? "网络异常")），先按你口述和定位准备订单：门店「\(card.storeDetail)」，商品「\(item)\(custom.isEmpty ? "" : "（\(custom)）")」。请询问用户是否确认打开\(card.launchAppLabel)下单。")
                    return
                }

                let gesturePrompt = """
                用户正站在街边门店前，想要点单：「\(item) \(custom)」（口头提示品牌：\(brandHint.isEmpty ? "无" : brandHint)）。
                用户当前 GPS 位置：\(city) \(addr)。
                请仔细看图片：
                1. 如果画面里有用户的手或手指指向，优先识别手指正指着的那一家店铺招牌！
                2. 如果没有手，识别画面正前方最醒目的店铺招牌名称。
                请严格按这一行格式回答（不要多余解释）：
                品牌名|画面确认说明
                例如：瑞幸咖啡|看到你正指着蓝色鹿头的瑞幸咖啡门店
                如果画面完全看不到任何招牌，品牌名填「未识别到招牌」。
                """
                self.analyzeImageCascade(jpegData: jpg, question: gesturePrompt, models: ["qwen-vl-plus", "qwen3.8-omni-flash", "qwen-vl-max"], idx: 0, lastErr: "") { visionRaw in
                    let cleaned = visionRaw.replacingOccurrences(of: "眼镜摄像头真实拍到的画面识别结果（请直接如实播报，不要修改物体名称）：", with: "")
                    let parts = cleaned.split(separator: "|", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    var detectedBrand = parts.first ?? ""
                    let visualNote = parts.count > 1 ? parts[1] : cleaned
                    if detectedBrand.isEmpty || detectedBrand.contains("未识别") || detectedBrand.contains("识图失败") {
                        detectedBrand = brandHint.isEmpty ? "附近门店" : brandHint
                    }
                    let card = self.buildOrderCard(brand: detectedBrand, city: city, addr: addr, item: item, custom: custom)
                    DispatchQueue.main.async {
                        self.pendingOrder = card
                        self.ble?.pushToast(line1: "确认下单?", line2: String(card.brandName.prefix(6)))
                    }
                    finishTool("手势识店结果：\(visualNote)。已锁定门店「\(card.storeDetail)」，准备下单：「\(card.itemDesc)\(card.customizations.isEmpty ? "" : " · \(card.customizations)")」。请向用户清晰复述门店名称和饮品定制要求，并问：「确认是这家店，帮你打开\(card.launchAppLabel)下单付款吗？」")
                }
            }

        case "confirm_place_order":
            DispatchQueue.main.async {
                guard let order = self.pendingOrder else {
                    finishTool("目前还没有待确认的订单，你可以指着门店告诉我你想买什么。")
                    return
                }
                self.ble?.pushToast(line1: "拉起下单", line2: "刷脸付款")
                self.launchPendingOrder(order)
                finishTool("已为你自动拉起「\(order.launchAppLabel)」直达「\(order.storeDetail)」，你的点单「\(order.itemDesc)\(order.customizations.isEmpty ? "" : " · \(order.customizations)")」也已贴在屏幕上，确认后刷 Face ID 付款即可！")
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

        case "go_to_standby":
            DispatchQueue.main.async {
                self.pendingStandbyAfterSpeech = true
                let bye = self.settings?.currentPersona.standbyBye ?? "好的，我先退下待机，有事随时喊达达。"
                finishTool("请立刻只用这一句简短告别语结束对话：「\(bye)」，说完系统会自动退回后台等候呼唤达达。")
                // 4 秒安全兜底，防止无音频返回时卡住不退回待机
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                    guard let self = self, self.pendingStandbyAfterSpeech else { return }
                    self.pendingStandbyAfterSpeech = false
                    self.triggerStandbyTransition()
                }
            }

        case "control_glasses":
            let action = (args["action"] as? String ?? "").lowercased()
            let val = (args["value"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                switch action {
                case "translate":
                    self.shouldOpenTranslator = true
                    self.pendingStandbyAfterSpeech = false
                    finishTool("已为你打开中英双向同声翻译界面！对方说英语眼镜显中文、你说中文手机大声播英语。")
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

    // MARK: - 美团商圈门店排队情况检索 + 手机端一键直达美团排号
    private func searchMeituanQueueInfo(city: String, area: String, shop: String, completion: @escaping (String) -> Void) {
        let key = settings?.dashscopeApiKey.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty,
              let url = URL(string: "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions") else {
            completion("缺少百炼 API Key，但已为你把这家店的美团直达入口推到手机屏幕，点一下即可查看实时排队。")
            return
        }
        let target = [city, area, shop].filter { !$0.isEmpty }.joined(separator: " ")
        let nowStr = Self.currentBeijingTimeText()
        let body: [String: Any] = [
            "model": "qwen-plus",
            "enable_search": true,
            "messages": [
                [
                    "role": "system",
                    "content": "你是本地生活探店助手。当前时间：\(nowStr)。请检索公开的美团/大众点评门店信息（营业状态、营业时间、具体楼层位置、是否支持美团线上取号、以及当前时段常规排队热度）。严禁凭空编造精确的实时等待桌数！若公开网页查不到此刻实时桌数，如实说明并提示用户点击手机屏幕上的「美团直达」按钮一键看实时叫号和线上取号。用口语简洁总结，不超过 90 字，不要 Markdown。"
                ],
                [
                    "role": "user",
                    "content": "请查询 \(target) 在美团上的门店营业时间、位置、排队等位热度及是否支持线上取号。"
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
                completion("美团公开门店与排队信息：\(content)（已将「打开美团看实时排号」一键入口推送到手机屏幕顶部，点一下即可直接查看此刻精确桌数并线上取号！）")
            } else {
                completion("公开网页暂未拉取到该店详情，但我已把「打开美团看实时排号」一键入口推到手机屏幕上，点一下直接进美团看实时等位和线上取号！")
            }
        }.resume()
    }

    // MARK: - 品牌智能跳转引擎（瑞幸 / 星巴克 / 美团外卖自动匹配 + 剪贴板粘贴定制口令）
    func launchMeituanShortcut(_ mt: MeituanShortcut) {
        DispatchQueue.main.async {
            if let appURL = mt.appURL, UIApplication.shared.canOpenURL(appURL) {
                UIApplication.shared.open(appURL)
            } else if let webURL = mt.webURL {
                UIApplication.shared.open(webURL)
            }
        }
    }

    func launchPendingOrder(_ order: PendingOrderCard) {
        DispatchQueue.main.async {
            let note = "\(order.brandName) \(order.itemDesc) \(order.customizations)".trimmingCharacters(in: .whitespaces)
            UIPasteboard.general.string = note
            if let appURL = order.appURL, UIApplication.shared.canOpenURL(appURL) {
                UIApplication.shared.open(appURL)
            } else if let webURL = order.webURL {
                UIApplication.shared.open(webURL)
            }
        }
    }

    private func buildOrderCard(brand: String, city: String, addr: String, item: String, custom: String) -> PendingOrderCard {
        let lower = brand.lowercased()
        let shortCity = city.replacingOccurrences(of: "市", with: "")
        let storeDetail = addr.isEmpty ? "\(brand)（\(shortCity)）" : "\(brand)（\(addr)附近）"
        let qStr = [shortCity, brand, item].filter { !$0.isEmpty }.joined(separator: " ")
        let enc = qStr.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let meituanApp = URL(string: "imeituan://www.meituan.com/search?q=\(enc)")
        let meituanWeb = URL(string: "https://i.meituan.com/s/?w=\(enc)")

        if lower.contains("瑞幸") || lower.contains("luckin") {
            return PendingOrderCard(
                brandName: "瑞幸咖啡",
                storeDetail: storeDetail,
                itemDesc: item,
                customizations: custom,
                appURL: URL(string: "luckincoffee://"),
                webURL: meituanApp ?? meituanWeb,
                launchAppLabel: "瑞幸咖啡 App"
            )
        } else if lower.contains("星巴克") || lower.contains("starbucks") {
            return PendingOrderCard(
                brandName: "星巴克",
                storeDetail: storeDetail,
                itemDesc: item,
                customizations: custom,
                appURL: URL(string: "starbucks://"),
                webURL: meituanApp ?? meituanWeb,
                launchAppLabel: "星巴克 App"
            )
        } else {
            return PendingOrderCard(
                brandName: brand,
                storeDetail: storeDetail,
                itemDesc: item,
                customizations: custom,
                appURL: meituanApp,
                webURL: meituanWeb,
                launchAppLabel: "美团点单"
            )
        }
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
