import SwiftUI
import UIKit

struct VoiceHomeView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var ble: GlassesBLEManager
    @EnvironmentObject var nav: NavigationManager
    @EnvironmentObject var voice: DadaVoiceEngine
    @EnvironmentObject var translator: TranslationManager

    var switchToSettings: () -> Void

    private struct TimerQuickPreset: Identifiable {
        let id: Int
        let seconds: Int
        let title: String
    }

    private let timerQuickPresets: [TimerQuickPreset] = [
        TimerQuickPreset(id: 2, seconds: 2, title: "2秒"),
        TimerQuickPreset(id: 10, seconds: 10, title: "10秒"),
        TimerQuickPreset(id: 30, seconds: 30, title: "30秒"),
        TimerQuickPreset(id: 60, seconds: 60, title: "1分"),
        TimerQuickPreset(id: 300, seconds: 300, title: "5分")
    ]

    @State private var showTimerSheet = false
    @State private var showTranslatorSheet = false
    @State private var showPersonaSheet = false
    @State private var customMin = 0
    @State private var customSec = 10
    @State private var photoFeedback = ""

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.02, green: 0.04, blue: 0.10), Color(red: 0.04, green: 0.08, blue: 0.18)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                VStack(spacing: 10) {
                    // 顶部双通道状态 + 系统总开关
                    HStack(spacing: 6) {
                        statusPill(
                            icon: voice.isBluetoothAudio ? "headphones" : "iphone",
                            text: voice.isBluetoothAudio ? "蓝牙音频" : "手机扬声",
                            active: voice.isBluetoothAudio
                        )
                        Button {
                            ble.manualReconnect()
                        } label: {
                            statusPill(
                                icon: "eyeglasses",
                                text: ble.isConnected ? "眼镜已连" : "重连眼镜",
                                active: ble.isConnected
                            )
                        }
                        Button {
                            voice.setSystemPower(enabled: !settings.systemPowerEnabled)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: settings.systemPowerEnabled ? "power.circle.fill" : "power.circle")
                                    .font(.caption2)
                                Text(settings.systemPowerEnabled ? "系统开启" : "系统已关")
                                    .font(.caption2.weight(.bold))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(settings.systemPowerEnabled ? Color.cyan.opacity(0.22) : Color.red.opacity(0.28))
                            .foregroundColor(settings.systemPowerEnabled ? .cyan : .red)
                            .clipShape(Capsule())
                        }
                    }
                    .padding(.horizontal)

                    // 当前角色语音切换条（西天取经 4 人组一键切！）
                    Button {
                        showPersonaSheet = true
                    } label: {
                        HStack(spacing: 6) {
                            Text(settings.currentPersona.displayName)
                                .font(.caption.weight(.bold))
                            Text("· \(settings.currentPersona.subtitle)")
                                .font(.caption2)
                                .foregroundColor(.white.opacity(0.75))
                            Image(systemName: "chevron.down.circle.fill")
                                .font(.caption2)
                                .foregroundColor(.cyan)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.08))
                        .foregroundColor(.white)
                        .clipShape(Capsule())
                    }

                    // 美团商圈门店排队领号一键直达条
                    if let mt = voice.meituanShortcut {
                        HStack(spacing: 8) {
                            Button {
                                voice.launchMeituanShortcut(mt)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "fork.knife.circle.fill")
                                        .foregroundColor(.black)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(mt.title)
                                            .font(.caption.weight(.bold))
                                            .foregroundColor(.black)
                                        Text("说「需要」或点此直达美团领号 →")
                                            .font(.caption2)
                                            .foregroundColor(.black.opacity(0.78))
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(Color(red: 1.0, green: 0.82, blue: 0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                            }
                            Button {
                                voice.meituanShortcut = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.gray)
                            }
                        }
                        .padding(.horizontal)
                    }

                    // 手势指店待下单确认卡（瑞幸 / 星巴克 / 美团一键拉起结算！）
                    if let order = voice.pendingOrder {
                        HStack(spacing: 8) {
                            Button {
                                voice.launchPendingOrder(order)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "cup.and.saucer.fill")
                                        .foregroundColor(.white)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("待确认下单：\(order.storeDetail)")
                                            .font(.caption.weight(.bold))
                                            .foregroundColor(.white)
                                            .lineLimit(1)
                                        Text("\(order.itemDesc)\(order.customizations.isEmpty ? "" : " · \(order.customizations)") · 点此打开\(order.launchAppLabel) →")
                                            .font(.caption2)
                                            .foregroundColor(.white.opacity(0.88))
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(
                                    LinearGradient(
                                        colors: [Color(red: 0.05, green: 0.38, blue: 0.78), Color(red: 0.08, green: 0.56, blue: 0.62)],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                            }
                            Button {
                                voice.pendingOrder = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.gray)
                            }
                        }
                        .padding(.horizontal)
                    }

                    if settings.dashscopeApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button(action: switchToSettings) {
                            HStack {
                                Image(systemName: "key.fill")
                                Text("先点此填入百炼 API Key，立刻开启全双工达达语音")
                                    .font(.footnote.weight(.semibold))
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity)
                            .background(Color.orange.opacity(0.22))
                            .foregroundColor(.orange)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .padding(.horizontal)
                        }
                    }

                    // 实时语音对话气泡流
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 10) {
                                if voice.messages.isEmpty {
                                    VStack(spacing: 8) {
                                        Text("连上眼镜自动待机 · 随时喊「达达」")
                                            .font(.headline)
                                            .foregroundColor(.white.opacity(0.92))
                                        Text("· 西天取经4人组任选（点上方角色栏切换）\n· 说完 8 秒或说「没事了」自动退回待机\n· 「帮我看看前面怎么走」融合镜头实景指路\n· 「查万象城海底捞排队」联动美团一键看排号\n· 点「中英翻译」：听英语显眼镜、说中文手机外放")
                                            .font(.caption)
                                            .foregroundColor(.gray)
                                            .multilineTextAlignment(.center)
                                            .lineSpacing(4)
                                    }
                                    .padding(.top, 20)
                                } else {
                                    ForEach(voice.messages) { msg in
                                        HStack {
                                            if msg.isUser { Spacer(minLength: 42) }
                                            Text(msg.text)
                                                .font(.subheadline)
                                                .padding(.horizontal, 14)
                                                .padding(.vertical, 10)
                                                .background(msg.isUser ? Color.blue.opacity(0.88) : Color.white.opacity(0.11))
                                                .foregroundColor(.white)
                                                .clipShape(RoundedRectangle(cornerRadius: 16))
                                            if !msg.isUser { Spacer(minLength: 42) }
                                        }
                                        .id(msg.id)
                                    }
                                }
                            }
                            .padding(.horizontal)
                            .padding(.vertical, 4)
                        }
                        .onChange(of: voice.messages.count) { _ in
                            if let last = voice.messages.last {
                                withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                            }
                        }
                    }

                    if !voice.errorMessage.isEmpty {
                        Text(voice.errorMessage)
                            .font(.caption)
                            .foregroundColor(.red)
                            .padding(.horizontal)
                    }

                    if !photoFeedback.isEmpty {
                        Text(photoFeedback)
                            .font(.caption)
                            .foregroundColor(.green)
                            .padding(.horizontal)
                    }

                    // 快捷操作栏（中英翻译 / 看图指路 / 拍照 / 识物 / 自由倒计时 / 未读微信 / 推天气）
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            quickActionChip(icon: "globe", title: "中英翻译") {
                                showTranslatorSheet = true
                            }
                            quickActionChip(icon: "figure.walk.motion", title: "看图指路") {
                                voice.requestVisualWayfinding()
                            }
                            quickActionChip(icon: "cup.and.saucer.fill", title: "手势点单") {
                                voice.sendQuickText("帮我看看我手指指着前面哪家店，我想在这家店买一杯冰美式不加糖不加奶")
                            }
                            quickActionChip(icon: "camera.fill", title: "拍张照") {
                                photoFeedback = "正在用眼镜拍照..."
                                voice.takePhotoDirectly { msg in
                                    photoFeedback = msg
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { photoFeedback = "" }
                                }
                            }
                            quickActionChip(icon: "eye.fill", title: "看看前面") {
                                voice.captureGlassesAndAsk("帮我看看前面这是什么")
                            }
                            quickActionChip(icon: "timer", title: "自由倒计时") {
                                showTimerSheet = true
                            }
                            quickActionChip(icon: "message.fill", title: "未读微信 (\(ble.unreadWechats.count))") {
                                voice.sendQuickText("帮我看看我有几条未读微信，都是谁发了什么？")
                            }
                            quickActionChip(icon: "cloud.sun.fill", title: "推天气上屏") {
                                ble.pushCurrentTime()
                                voice.syncWeatherToGlasses(showOnScreen: true)
                                photoFeedback = "已同步时间与实时天气到眼镜小屏！"
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { photoFeedback = "" }
                            }
                        }
                        .padding(.horizontal)
                    }

                    // 底部核心交互区：左侧「唤醒待机」+ 中间大球 + 右侧「切下一首」
                    VStack(spacing: 8) {
                        HStack(spacing: 24) {
                            Button {
                                voice.toggleWakeStandbyOnly()
                            } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: voice.isWakeStandbyActive ? "waveform.circle.fill" : "waveform.circle")
                                        .font(.title2)
                                    Text(voice.isWakeStandbyActive ? "待机中" : "开启待机")
                                        .font(.caption2)
                                }
                                .foregroundColor(voice.isWakeStandbyActive ? Color(red: 0.22, green: 0.97, blue: 0.84) : .gray)
                                .frame(width: 66)
                            }

                            Button {
                                voice.togglePrimaryControl()
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(orbColor.opacity(0.24))
                                        .frame(width: 102 + CGFloat(voice.micLevel * 32),
                                               height: 102 + CGFloat(voice.micLevel * 32))
                                        .animation(.easeOut(duration: 0.12), value: voice.micLevel)

                                    Circle()
                                        .fill(
                                            LinearGradient(
                                                colors: voice.isSessionActive
                                                    ? [Color(red: 0.22, green: 0.97, blue: 0.84), Color(red: 0.22, green: 0.74, blue: 0.97)]
                                                    : (voice.isWakeStandbyActive
                                                       ? [Color(red: 0.12, green: 0.45, blue: 0.42), Color(red: 0.10, green: 0.30, blue: 0.50)]
                                                       : [Color(red: 0.12, green: 0.18, blue: 0.32), Color(red: 0.16, green: 0.24, blue: 0.44)]),
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            )
                                        )
                                        .frame(width: 82, height: 82)
                                        .shadow(color: orbColor.opacity(0.5), radius: 14)

                                    Image(systemName: voice.isSessionActive ? "stop.fill" : (settings.systemPowerEnabled ? "mic.fill" : "power"))
                                        .font(.system(size: 28, weight: .bold))
                                        .foregroundColor(voice.isSessionActive ? Color(red: 0.02, green: 0.08, blue: 0.12) : .white)
                                }
                            }

                            Button {
                                ble.controlMusic("next")
                            } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: "forward.end.fill")
                                        .font(.title2)
                                    Text("切下一首")
                                        .font(.caption2)
                                }
                                .foregroundColor(.white.opacity(0.82))
                                .frame(width: 66)
                            }
                        }

                        // 状态与 8 秒自动待机倒计时提示
                        if voice.isSessionActive && voice.sleepCountdownSec > 0 && voice.state == .listening {
                            Text("对话中 · \(voice.sleepCountdownSec)秒无声或说「没事了」进待机")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(Color(red: 0.22, green: 0.97, blue: 0.84))
                        } else {
                            Text(voice.state.rawValue)
                                .font(.caption.weight(.semibold))
                                .foregroundColor((voice.isSessionActive || voice.isWakeStandbyActive) ? Color(red: 0.22, green: 0.97, blue: 0.84) : (settings.systemPowerEnabled ? .gray : .red))
                        }
                    }
                    .padding(.bottom, 8)
                }
                .padding(.top, 6)
            }
            .navigationTitle("达达 AI 眼镜")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showTimerSheet) {
                timerPickerSheet
            }
            .sheet(isPresented: $showTranslatorSheet) {
                TranslatorSheetView()
            }
            .sheet(isPresented: $showPersonaSheet) {
                personaPickerSheet
            }
            .onChange(of: voice.shouldOpenTranslator) { openNow in
                if openNow {
                    voice.shouldOpenTranslator = false
                    showTranslatorSheet = true
                }
            }
        }
    }

    private var personaPickerSheet: some View {
        NavigationStack {
            List {
                Section(header: Text("西天取经 4 人组 + 特色音色（切换后下次对话生效）")) {
                    ForEach(VoicePersona.all) { p in
                        Button {
                            settings.personaId = p.id
                            settings.customVoiceId = ""
                            showPersonaSheet = false
                            if voice.isSessionActive {
                                voice.stopActiveConversation(resumeWake: true)
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(p.displayName)
                                        .font(.headline)
                                        .foregroundColor(.white)
                                    Text("\(p.subtitle) · 原生音色 \(p.apiVoice)")
                                        .font(.caption)
                                        .foregroundColor(.gray)
                                }
                                Spacer()
                                if settings.personaId == p.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(.cyan)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("选择 AI 语音角色")
            .navigationBarTitleDisplayMode(.inline)
            .presentationDetents([.medium, .large])
        }
    }

    private var timerPickerSheet: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Text("自由倒计时（支持任意秒数）")
                    .font(.headline)
                    .padding(.top, 8)

                HStack(spacing: 10) {
                    ForEach(timerQuickPresets) { item in
                        Button(item.title) {
                            ble.pushTimerSeconds(item.seconds)
                            showTimerSheet = false
                        }
                        .buttonStyle(.borderedProminent)
                        .font(.caption.weight(.bold))
                    }
                }

                HStack {
                    Picker("分", selection: $customMin) {
                        ForEach(0..<120, id: \.self) { m in Text("\(m) 分").tag(m) }
                    }
                    .pickerStyle(.wheel)
                    .frame(height: 130)

                    Picker("秒", selection: $customSec) {
                        ForEach(0..<60, id: \.self) { s in Text("\(s) 秒").tag(s) }
                    }
                    .pickerStyle(.wheel)
                    .frame(height: 130)
                }
                .padding(.horizontal)

                HStack(spacing: 14) {
                    Button("停止倒计时") {
                        ble.pushTimerSeconds(0)
                        showTimerSheet = false
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)

                    Button("启动倒计时") {
                        let total = customMin * 60 + customSec
                        if total > 0 {
                            ble.pushTimerSeconds(total)
                            showTimerSheet = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
                Spacer()
            }
            .presentationDetents([.medium])
        }
    }

    private var orbColor: Color {
        switch voice.state {
        case .listening: return Color(red: 0.22, green: 0.97, blue: 0.84)
        case .speaking: return Color(red: 0.22, green: 0.74, blue: 0.97)
        case .thinking, .connecting: return .orange
        case .standbyWake: return Color(red: 0.20, green: 0.75, blue: 0.65)
        case .error, .systemOff: return .red
        case .idle: return .blue
        }
    }

    private func statusPill(icon: String, text: String, active: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2)
            Text(text)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(active ? Color.green.opacity(0.2) : Color.white.opacity(0.08))
        .foregroundColor(active ? .green : .gray)
        .clipShape(Capsule())
    }

    private func quickActionChip(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.caption)
                Text(title).font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.09))
            .foregroundColor(.white)
            .clipShape(Capsule())
        }
    }
}
