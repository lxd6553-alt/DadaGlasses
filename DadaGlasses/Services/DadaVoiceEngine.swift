import Foundation
import Combine
import AVFoundation
import CoreLocation

struct ChatBubble: Identifiable {
    let id = UUID()
    let isUser: Bool
    var text: String
    let timestamp: Date
}

/// 达达 AI 全双工实时流式语音引擎（iPhone 5G + 蓝牙 5.4 + 苹果硬件回声消除 + 精准工具调用）
final class DadaVoiceEngine: NSObject, ObservableObject {
    enum State: String {
        case idle = "待机中（点击下方开启通话）"
        case connecting = "正在连接达达..."
        case listening = "聆听中 · 请直接说话"
        case thinking = "达达思考中..."
        case speaking = "达达播报中（防回声已开启）"
        case error = "连接异常"
    }

    @Published var state: State = .idle
    @Published var isSessionActive = false
    @Published var audioRouteText = "检测音频设备中..."
    @Published var isBluetoothAudio = false
    @Published var micLevel: Float = 0.0
    @Published var errorMessage = ""
    @Published var messages: [ChatBubble] = []

    private weak var settings: AppSettings?
    private weak var ble: GlassesBLEManager?
    private weak var nav: NavigationManager?

    private var urlSession: URLSession!
    private var wsTask: URLSessionWebSocketTask?
    private var isReceiving = false
    private var isWsReady = false

    private let audioEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let playbackFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!
    private let targetMicFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    private var audioConverter: AVAudioConverter?
    private var audioGraphReady = false

    private let playLock = NSLock()
    private var activePlaybackBuffers = 0
    private var muteMicUntil = Date.distantPast

    private var currentAssistantBubbleId: UUID?
    private var pendingToolArgs: [String: (name: String, args: String)] = [:]

    override init() {
        super.init()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        observeAudioRoute()
        refreshAudioRouteInfo()
    }

    func attach(settings: AppSettings, ble: GlassesBLEManager, nav: NavigationManager) {
        self.settings = settings
        self.ble = ble
        self.nav = nav
    }

    // MARK: - 音频路由监听（自动识别 Probuds N41 蓝牙 5.4）
    private func observeAudioRoute() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
    }

    @objc private func handleRouteChange() {
        DispatchQueue.main.async {
            self.refreshAudioRouteInfo()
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

    // MARK: - 开启 / 结束全双工实时通话
    func toggleSession() {
        if isSessionActive {
            stopSession()
        } else {
            startSession()
        }
    }

    func startSession() {
        guard let settings = settings else { return }
        let key = settings.dashscopeApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            errorMessage = "请先在底部「设置」页粘贴你的阿里云百炼 API Key"
            state = .error
            return
        }

        errorMessage = ""
        state = .connecting
        isSessionActive = true

        // 1. 申请麦克风权限并配置蓝牙全双工 + 硬件回声消除
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard granted else {
                    self.errorMessage = "请在系统设置允许麦克风权限"
                    self.stopSession()
                    return
                }
                do {
                    try self.startAudioEngine()
                    self.openWebSocket(apiKey: key, model: settings.modelName)
                } catch {
                    self.errorMessage = "音频启动失败：\(error.localizedDescription)"
                    self.stopSession()
                }
            }
        }
    }

    func stopSession() {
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
        state = .idle
        micLevel = 0
        currentAssistantBubbleId = nil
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
        // 开启苹果 FaceTime 级底层硬件回声消除 + 降噪（必须在读取 outputFormat 和 prepare 之前！）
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

        // 双保险防自激：达达正在播报或刚说完 0.55 秒内暂停上传麦克风，彻底根治自己打断自己！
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

        // 计算实时音量柱（供 UI 呼吸球动效）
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
        let b64 = pcmData.base64EncodedString()
        sendJson([
            "type": "input_audio_buffer.append",
            "audio": b64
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
        let voice = settings?.voiceName ?? "Cherry"

        let instructions = """
        你是「达达」，用户戴在脸上的高端 AI 智能眼镜专属私人语音助理。
        当前精确时间：\(nowStr)。
        用户当前 GPS 位置：\(city)（\(addr)）。
        回复规则：
        1. 用自然、简洁、像真人朋友一样的中文口语回答，单次回答尽量控制在 2～3 句话内，不要啰嗦，不要念 Markdown 符号。
        2. 用户问当前时间/日期/星期几时，必须调用 get_current_time 工具拿精确到秒的实时时间，严禁瞎猜！
        3. 用户问天气/温度/下不下雨时，必须调用 get_weather 工具获取实时气象数据，严禁凭记忆编造！
        4. 用户让你看看眼前是什么、读眼前文字、翻译眼前菜单时，调用 look_with_glasses 工具获取眼镜摄像头画面！
        5. 用户说导航去某地时，调用 start_navigation 工具；说切屏幕页、放大/缩小镜头、设倒计时时，调用 control_glasses 工具。
        """

        let tools: [[String: Any]] = [
            [
                "type": "function",
                "function": [
                    "name": "get_current_time",
                    "description": "获取当前精确到秒的北京时间、日期和星期几。用户问几点了、今天几号星期几时必须调用。",
                    "parameters": ["type": "object", "properties": [String: Any]()]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "get_weather",
                    "description": "查询实时天气、温度、体感、降雨概率和今日高低温。用户问天气时必须调用。",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "location": ["type": "string", "description": "城市名，如南宁、北京；问当地天气可留空自动用当前GPS定位"]
                        ]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "look_with_glasses",
                    "description": "立刻通过用户眼镜的摄像头拍一张眼前画面并识别内容。用户说看看这是什么、帮我看看前面、翻译眼前文字时调用。",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "question": ["type": "string", "description": "用户想看或识别的具体问题"]
                        ],
                        "required": ["question"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "start_navigation",
                    "description": "在 iPhone 后台开启真实马路导航，并把转向箭头、车速和微地图实时投到眼镜小屏。",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "destination": ["type": "string", "description": "目的地名称"],
                            "mode": ["type": "string", "enum": ["driving", "walking"], "description": "出行方式"]
                        ],
                        "required": ["destination"]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "control_glasses",
                    "description": "控制眼镜小屏切页、相机变焦放大缩小、设倒计时。",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "action": ["type": "string", "enum": ["page", "zoom", "timer"]],
                            "value": ["type": "string", "description": "page填ticket/weather/nav/ride/status/timer/camera；zoom填in/out/reset；timer填分钟数字"]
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
                        self.stopSession()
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
                self.state = .listening
            }

        case "response.created":
            // 达达即将开口前提前闭麦防回声，绝不录回自己声音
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
                    self.state = .listening
                }
            }

        case "input_audio_buffer.speech_stopped":
            DispatchQueue.main.async {
                self.state = .thinking
            }

        case "conversation.item.input_audio_transcription.completed":
            if let transcript = obj["transcript"] as? String, !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                DispatchQueue.main.async {
                    self.messages.append(ChatBubble(isUser: true, text: transcript, timestamp: Date()))
                    if self.messages.count > 40 { self.messages.removeFirst() }
                }
            }

        case "response.audio.delta":
            if let b64 = obj["delta"] as? String, let pcm = Data(base64Encoded: b64) {
                enqueuePlaybackPCM24k(pcm)
                DispatchQueue.main.async {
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
                executeTool(callId: callId, name: name, argsJson: args)
            }

        case "response.done":
            playLock.lock()
            let stillPlaying = (activePlaybackBuffers > 0)
            playLock.unlock()
            DispatchQueue.main.async {
                self.currentAssistantBubbleId = nil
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

    // MARK: - 快捷文本提问 & 眼镜拍照看一眼
    func sendQuickText(_ text: String) {
        if !isSessionActive {
            startSession()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
                self?.sendQuickTextNow(text)
            }
        } else {
            sendQuickTextNow(text)
        }
    }

    private func sendQuickTextNow(_ text: String) {
        DispatchQueue.main.async {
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
        guard let ip = ble?.glassesIp, !ip.isEmpty else {
            DispatchQueue.main.async {
                self.errorMessage = "眼镜尚未连上同 Wi-Fi/热点，无法抓拍画面"
            }
            return
        }
        if !isSessionActive {
            startSession()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.fetchGlassesSnapAndSend(ip: ip, question: question)
            }
        } else {
            fetchGlassesSnapAndSend(ip: ip, question: question)
        }
    }

    private func fetchGlassesSnapAndSend(ip: String, question: String) {
        guard let url = URL(string: "http://\(ip)/api/cam_snap?t=\(Int(Date().timeIntervalSince1970))") else { return }
        DispatchQueue.main.async { self.state = .thinking }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self = self, let jpg = data, jpg.count > 1000 else {
                DispatchQueue.main.async { self?.errorMessage = "抓拍眼镜画面失败，请确认手机与眼镜在同一网络" }
                return
            }
            self.sendJson(["type": "input_image_buffer.append", "image": jpg.base64EncodedString()])
            self.sendQuickTextNow(question)
        }.resume()
    }

    // MARK: - 精准工具执行（时间 / 实时天气 / 眼镜看图 / 导航 / 控屏）
    private func executeTool(callId: String, name: String, argsJson: String) {
        let args = (try? JSONSerialization.jsonObject(with: Data(argsJson.utf8)) as? [String: Any]) ?? [:]

        func finishTool(_ output: String) {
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
            fetchLiveWeather(cityName: requestedCity) { summary in
                finishTool(summary)
            }

        case "look_with_glasses":
            let q = args["question"] as? String ?? "描述眼前看到的画面"
            guard let ip = ble?.glassesIp, !ip.isEmpty,
                  let url = URL(string: "http://\(ip)/api/cam_snap?t=\(Int(Date().timeIntervalSince1970))") else {
                finishTool("眼镜摄像头当前未连上同一网络，请提醒用户确保眼镜和手机连在同一个WiFi或热点。")
                return
            }
            URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
                if let jpg = data, jpg.count > 1000 {
                    self?.sendJson(["type": "input_image_buffer.append", "image": jpg.base64EncodedString()])
                    finishTool("已成功抓拍眼镜眼前画面，请直接根据刚刚传入的图像回答用户问题：\(q)")
                } else {
                    finishTool("抓拍眼镜画面失败，请稍后重试。")
                }
            }.resume()

        case "start_navigation":
            let dest = args["destination"] as? String ?? ""
            let modeStr = args["mode"] as? String ?? "driving"
            DispatchQueue.main.async {
                self.nav?.travelMode = (modeStr == "walking") ? .walking : .driving
                self.nav?.startVoiceNavigation(query: dest) { reply in
                    finishTool(reply)
                }
            }

        case "control_glasses":
            let action = args["action"] as? String ?? ""
            let val = args["value"] as? String ?? ""
            DispatchQueue.main.async {
                var result = "已执行"
                if action == "page" {
                    let map: [String: Int] = ["ticket": 0, "weather": 1, "nav": 2, "ride": 3, "status": 4, "timer": 5, "camera": 6]
                    if let p = map[val] { self.ble?.switchPage(p); result = "已切换眼镜屏幕到\(val)页" }
                } else if action == "zoom" {
                    var idx = self.ble?.camZoomIdx ?? 0
                    if val == "in" { idx = min(4, idx + 1) }
                    else if val == "out" { idx = max(0, idx - 1) }
                    else { idx = 0 }
                    self.ble?.setCameraZoom(index: idx)
                    let zs = ["1.0x", "1.5x", "2.0x", "3.0x", "4.0x"]
                    result = "已将眼镜镜头变焦调至 \(zs[idx])"
                } else if action == "timer" {
                    let m = Int(val) ?? 5
                    self.ble?.pushTimer(minutes: m)
                    result = m > 0 ? "已设置 \(m) 分钟倒计时" : "已停止倒计时"
                }
                finishTool(result)
            }

        default:
            finishTool("未知工具")
        }
    }

    // MARK: - 实时精准气象查询（优先使用 iPhone 精确 GPS 经纬度，完全免费！）
    private func fetchLiveWeather(cityName: String, completion: @escaping (String) -> Void) {
        let localCity = nav?.currentCity ?? "南宁市"
        let useGps = cityName.isEmpty || localCity.contains(cityName) || cityName.contains(localCity.replacingOccurrences(of: "市", with: ""))

        if useGps, let loc = nav?.currentLocation {
            queryOpenMeteo(lat: loc.coordinate.latitude, lon: loc.coordinate.longitude, label: localCity, completion: completion)
            return
        }

        let q = cityName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "Nanning"
        guard let geoUrl = URL(string: "https://geocoding-api.open-meteo.com/v1/search?name=\(q)&count=1&language=zh&format=json") else {
            queryOpenMeteo(lat: 22.8170, lon: 108.3665, label: "南宁", completion: completion)
            return
        }
        URLSession.shared.dataTask(with: geoUrl) { [weak self] data, _, _ in
            guard let self = self,
                  let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = json["results"] as? [[String: Any]],
                  let first = results.first,
                  let lat = first["latitude"] as? Double,
                  let lon = first["longitude"] as? Double else {
                self?.queryOpenMeteo(lat: 22.8170, lon: 108.3665, label: cityName.isEmpty ? "南宁" : cityName, completion: completion)
                return
            }
            let name = first["name"] as? String ?? cityName
            self.queryOpenMeteo(lat: lat, lon: lon, label: name, completion: completion)
        }.resume()
    }

    private func queryOpenMeteo(lat: Double, lon: Double, label: String, completion: @escaping (String) -> Void) {
        let urlStr = "https://api.open-meteo.com/v1/forecast?latitude=\(lat)&longitude=\(lon)&current=temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m&daily=temperature_2m_max,temperature_2m_min,precipitation_probability_max&timezone=Asia%2FShanghai&forecast_days=2"
        guard let url = URL(string: urlStr) else { completion("天气查询失败"); return }
        URLSession.shared.dataTask(with: url) { data, _, _ in
            guard let data = data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cur = root["current"] as? [String: Any],
                  let daily = root["daily"] as? [String: Any] else {
                completion("暂时无法连接气象服务，请稍后再试。")
                return
            }
            let temp = cur["temperature_2m"] as? Double ?? 0
            let feels = cur["apparent_temperature"] as? Double ?? temp
            let hum = cur["relative_humidity_2m"] as? Double ?? 0
            let code = cur["weather_code"] as? Int ?? 0
            let maxArr = daily["temperature_2m_max"] as? [Double] ?? []
            let minArr = daily["temperature_2m_min"] as? [Double] ?? []
            let rainArr = daily["precipitation_probability_max"] as? [Double] ?? []

            let cond = Self.wmoDescription(code)
            let tMin = minArr.first.map { Int(round($0)) } ?? Int(round(temp))
            let tMax = maxArr.first.map { Int(round($0)) } ?? Int(round(temp))
            let rain = rainArr.first.map { Int(round($0)) } ?? 0

            let summary = "\(label)当前实时天气：\(cond)，实测气温 \(String(format: "%.1f", temp))°C（体感 \(String(format: "%.1f", feels))°C），湿度 \(Int(round(hum)))%，今日气温 \(tMin)°C 到 \(tMax)°C，降水概率 \(rain)%。"
            completion(summary)
        }.resume()
    }

    private static func wmoDescription(_ code: Int) -> String {
        switch code {
        case 0: return "晴朗"
        case 1, 2: return "多云"
        case 3: return "阴天"
        case 45, 48: return "有雾"
        case 51...57: return "毛毛雨"
        case 61...65: return "下雨"
        case 71...77: return "降雪"
        case 80...82: return "阵雨"
        case 95...99: return "雷阵雨"
        default: return "多云"
        }
    }

    static func currentBeijingTimeText() -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.timeZone = TimeZone(identifier: "Asia/Shanghai")
        fmt.dateFormat = "yyyy年MM月dd日 EEEE HH:mm:ss"
        return fmt.string(from: Date())
    }
}

extension DadaVoiceEngine: URLSessionWebSocketDelegate {
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        // 等待服务器发送 session.created 后自动下发 session.update
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        DispatchQueue.main.async {
            if self.isSessionActive {
                self.stopSession()
            }
        }
    }
}
