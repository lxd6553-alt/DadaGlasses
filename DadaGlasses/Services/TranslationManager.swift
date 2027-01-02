import Foundation
import AVFoundation
import Speech
import Combine

struct TranslationRecord: Identifiable {
    let id = UUID()
    let direction: TranslationManager.Direction
    let sourceText: String
    let translatedText: String
    let timestamp: Date
}

/// 双向实时语音翻译引擎：
/// - 对方说英语 (EN -> ZH)：眼镜小屏实时显示中文译文 + 蓝牙耳机播报中文给你听！
/// - 我说中文 (ZH -> EN)：翻译成地道英文 + 自动切换 iPhone 手机外放扬声器大声念给对方听！
final class TranslationManager: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    enum Direction: String {
        case enToZh = "对方英语 → 耳机/眼镜中文"
        case zhToEn = "我说中文 → 手机外放英语"
    }

    @Published var isListening = false
    @Published var activeDirection: Direction = .enToZh
    @Published var liveHeardText = ""
    @Published var statusText = "点击下方按钮：听老外说英语，或你说中文手机外放英语"
    @Published var isTranslating = false
    @Published var isSpeaking = false
    @Published var records: [TranslationRecord] = []

    private weak var settings: AppSettings?
    private weak var ble: GlassesBLEManager?

    private let enRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let zhRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private let audioEngine = AVAudioEngine()
    private var recogRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recogTask: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?

    private let synthesizer = AVSpeechSynthesizer()
    private var speakingToPhoneSpeaker = false

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func attach(settings: AppSettings, ble: GlassesBLEManager) {
        self.settings = settings
        self.ble = ble
    }

    // MARK: - 启动/停止单轮或连续语音拾音
    func toggleListen(direction: Direction) {
        if isListening && activeDirection == direction {
            finishListeningAndTranslate()
            return
        }
        stopListeningOnly()
        activeDirection = direction
        startListening(direction: direction)
    }

    func stopAll() {
        stopListeningOnly()
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        isSpeaking = false
        restoreBluetoothAudioRoute()
        ble?.clearTranslation()
    }

    private func startListening(direction: Direction) {
        SFSpeechRecognizer.requestAuthorization { [weak self] auth in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard auth == .authorized else {
                    self.statusText = "请在系统设置开启「语音识别」权限"
                    return
                }
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    DispatchQueue.main.async {
                        guard granted else {
                            self.statusText = "请在系统设置开启「麦克风」权限"
                            return
                        }
                        self.beginRecognition(direction: direction)
                    }
                }
            }
        }
    }

    private func beginRecognition(direction: Direction) {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        guard let recognizer = (direction == .enToZh ? enRecognizer : zhRecognizer), recognizer.isAvailable else {
            statusText = direction == .enToZh ? "英语语音识别暂不可用" : "中文语音识别暂不可用"
            return
        }

        do {
            let session = AVAudioSession.sharedInstance()
            // 听对方说英语时优先用手机主麦（收环境对面声音更清晰）；我说中文时允许蓝牙麦！
            if direction == .enToZh {
                try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothA2DP])
            } else {
                try session.setCategory(.playAndRecord, mode: .measurement, options: [.allowBluetooth, .defaultToSpeaker])
            }
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            recogRequest = req

            let inputNode = audioEngine.inputNode
            let fmt = inputNode.outputFormat(forBus: 0)
            guard fmt.sampleRate > 0 && fmt.channelCount > 0 else {
                statusText = "麦克风尚未就绪，请重试"
                return
            }
            inputNode.removeTap(onBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in
                self?.recogRequest?.append(buf)
            }

            audioEngine.prepare()
            try audioEngine.start()
            isListening = true
            liveHeardText = ""
            statusText = (direction == .enToZh)
                ? "正在听对方说英语...（说完停顿 1.6 秒自动翻中文上眼镜）"
                : "正在听你说中文...（说完停顿 1.6 秒自动手机外放英语）"

            recogTask = recognizer.recognitionTask(with: req) { [weak self] result, err in
                DispatchQueue.main.async {
                    guard let self = self, self.isListening else { return }
                    if let res = result {
                        let txt = res.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !txt.isEmpty {
                            self.liveHeardText = txt
                            self.resetSilenceAutoFinish()
                        }
                        if res.isFinal {
                            self.finishListeningAndTranslate()
                        }
                    } else if err != nil && !self.liveHeardText.isEmpty {
                        self.finishListeningAndTranslate()
                    }
                }
            }
        } catch {
            isListening = false
            statusText = "录音启动失败：\(error.localizedDescription)"
        }
    }

    private func resetSilenceAutoFinish() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 1.6, repeats: false) { [weak self] _ in
            self?.finishListeningAndTranslate()
        }
    }

    func finishListeningAndTranslate() {
        let captured = liveHeardText.trimmingCharacters(in: .whitespacesAndNewlines)
        let dir = activeDirection
        stopListeningOnly()
        guard !captured.isEmpty else {
            statusText = "没有听到清晰语音，请再点一次重试"
            return
        }
        translateAndDeliver(text: captured, direction: dir)
    }

    private func stopListeningOnly() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        isListening = false
        recogTask?.cancel()
        recogTask = nil
        recogRequest?.endAudio()
        recogRequest = nil
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
    }

    // MARK: - 文本直译（也可手动打字翻译）
    func translateAndDeliver(text: String, direction: Direction) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let key = settings?.dashscopeApiKey.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty,
              let url = URL(string: "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions") else {
            statusText = "请先在「眼镜设置」填写阿里云百炼 API Key"
            return
        }

        isTranslating = true
        statusText = (direction == .enToZh) ? "正在翻译成中文并推送到眼镜..." : "正在翻译成地道英文..."

        let sysPrompt = (direction == .enToZh)
            ? "你是专业口语同声传译。把用户发来的英文精准、自然地翻译成简短地道中文口语，只输出中文译文，绝不加任何解释或引号。"
            : "You are a professional spoken interpreter. Translate the Chinese sentence into natural, polite, idiomatic spoken English. Output ONLY the English translation with no extra explanation or quotes."

        let body: [String: Any] = [
            "model": "qwen-plus",
            "max_tokens": 160,
            "messages": [
                ["role": "system", "content": sysPrompt],
                ["role": "user", "content": clean]
            ]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        URLSession.shared.dataTask(with: req) { [weak self] data, _, err in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isTranslating = false
                guard let data = data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let choices = obj["choices"] as? [[String: Any]],
                      let msg = choices.first?["message"] as? [String: Any],
                      let translated = (msg["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !translated.isEmpty else {
                    self.statusText = "翻译请求失败：\(err?.localizedDescription ?? "请检查网络或 API Key")"
                    return
                }

                let rec = TranslationRecord(
                    direction: direction,
                    sourceText: clean,
                    translatedText: translated,
                    timestamp: Date()
                )
                self.records.append(rec)
                if self.records.count > 30 { self.records.removeFirst() }

                if direction == .enToZh {
                    // 1. 立刻把中文译文推上 0.42 寸眼镜小屏！
                    self.ble?.pushTranslation(tag: "英译中", text: translated)
                    // 2. 通过蓝牙耳机播报中文给佩戴者听！
                    self.statusText = "已推送中文到眼镜小屏 + 蓝牙耳机播报"
                    self.speak(text: translated, lang: "zh-CN", forcePhoneLoudspeaker: false)
                } else {
                    // 1. 眼镜小屏提示已外放英语
                    self.ble?.pushTranslation(tag: "中译英", text: "手机外放中")
                    // 2. 强制切到 iPhone 手机外放扬声器，大声清晰播给老外听！
                    self.statusText = "正在用 iPhone 外放扬声器播放英语给对方听..."
                    self.speak(text: translated, lang: "en-US", forcePhoneLoudspeaker: true)
                }
            }
        }.resume()
    }

    // MARK: - 智能双路由语音播报（中文走蓝牙耳机给我听 / 英语强制走手机大喇叭给老外听！）
    func speak(text: String, lang: String, forcePhoneLoudspeaker: Bool) {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        speakingToPhoneSpeaker = forcePhoneLoudspeaker
        do {
            let session = AVAudioSession.sharedInstance()
            if forcePhoneLoudspeaker {
                // 关键：不含 .allowBluetooth / .allowBluetoothA2DP + 强制 overrideOutputAudioPort(.speaker)
                // 确保声音 100% 从 iPhone 底部立体声大喇叭放出，不走蓝牙眼镜小喇叭！
                try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
                try session.setActive(true)
                try session.overrideOutputAudioPort(.speaker)
            } else {
                // 走蓝牙耳机（Probuds N41）私密播报中文给用户听
                try session.overrideOutputAudioPort(.none)
                try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
                try session.setActive(true)
            }
        } catch {
            statusText = "音频切换提示：\(error.localizedDescription)"
        }

        let utt = AVSpeechUtterance(string: text)
        utt.voice = AVSpeechSynthesisVoice(language: lang)
        utt.rate = forcePhoneLoudspeaker ? 0.48 : 0.52
        utt.volume = 1.0
        isSpeaking = true
        synthesizer.speak(utt)
    }

    private func restoreBluetoothAudioRoute() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.overrideOutputAudioPort(.none)
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .defaultToSpeaker])
        } catch {}
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            self.isSpeaking = false
            if self.speakingToPhoneSpeaker {
                self.speakingToPhoneSpeaker = false
                self.restoreBluetoothAudioRoute()
                self.statusText = "英语外放完成，音频已自动切回眼镜蓝牙！"
            }
        }
    }
}
