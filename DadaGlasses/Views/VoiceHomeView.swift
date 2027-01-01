import SwiftUI

struct VoiceHomeView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var ble: GlassesBLEManager
    @EnvironmentObject var nav: NavigationManager
    @EnvironmentObject var voice: DadaVoiceEngine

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

                VStack(spacing: 12) {
                    // 顶部双通道实时状态胶囊（蓝牙音频 + 眼镜 BLE + 未读微信数）
                    HStack(spacing: 8) {
                        statusPill(
                            icon: voice.isBluetoothAudio ? "headphones" : "iphone",
                            text: voice.audioRouteText,
                            active: voice.isBluetoothAudio
                        )
                        Button {
                            ble.manualReconnect()
                        } label: {
                            statusPill(
                                icon: ble.isConnected ? "eyeglasses" : "antenna.radiowaves.left.and.right",
                                text: ble.isConnected ? "眼镜已连" : "连眼镜",
                                active: ble.isConnected
                            )
                        }
                        if !ble.unreadWechats.isEmpty {
                            Button {
                                voice.sendQuickText("我有几条未读微信？都是谁发了什么？")
                            } label: {
                                statusPill(
                                    icon: "message.fill",
                                    text: "微信 \(ble.unreadWechats.count)",
                                    active: true
                                )
                            }
                        }
                    }
                    .padding(.horizontal)

                    // 若尚未填百炼 Key，给出一步直达提醒
                    if settings.dashscopeApiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button(action: switchToSettings) {
                            HStack {
                                Image(systemName: "key.fill")
                                    .foregroundColor(.yellow)
                                Text("先点这里填一次你的免费百炼 API Key，立刻开启 0.8 秒语音对话")
                                    .font(.footnote.weight(.semibold))
                                    .multilineTextAlignment(.leading)
                                Spacer()
                                Image(systemName: "chevron.right")
                            }
                            .padding(12)
                            .background(Color.yellow.opacity(0.14))
                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.yellow.opacity(0.4), lineWidth: 1))
                            .cornerRadius(14)
                            .foregroundColor(.white)
                        }
                        .padding(.horizontal)
                    }

                    // 实时对话字幕区
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 10) {
                                if voice.messages.isEmpty {
                                    VStack(spacing: 8) {
                                        Text("达达 v2.0 已就绪 · \(nav.currentCity)")
                                            .font(.headline)
                                            .foregroundColor(.white.opacity(0.92))
                                        Text("可点下方开启「本地唤醒」直接喊「达达」，或长按眼镜主键唤醒；无人说话 \(settings.autoSleepSeconds) 秒自动休眠，锁屏绝不后台偷听。")
                                            .font(.footnote)
                                            .foregroundColor(.gray)
                                            .multilineTextAlignment(.center)
                                            .padding(.horizontal, 18)
                                    }
                                    .padding(.top, 24)
                                } else {
                                    ForEach(voice.messages) { msg in
                                        HStack {
                                            if msg.isUser { Spacer(minLength: 44) }
                                            Text(msg.text)
                                                .font(.subheadline)
                                                .padding(.horizontal, 14)
                                                .padding(.vertical, 10)
                                                .background(msg.isUser
                                                            ? Color(red: 0.14, green: 0.39, blue: 0.92)
                                                            : Color.white.opacity(0.10))
                                                .foregroundColor(.white)
                                                .cornerRadius(16)
                                            if !msg.isUser { Spacer(minLength: 44) }
                                        }
                                        .id(msg.id)
                                    }
                                }
                            }
                            .padding(.horizontal)
                        }
                        .onChange(of: voice.messages.count) { _ in
                            if let lastId = voice.messages.last?.id {
                                withAnimation { proxy.scrollTo(lastId, anchor: .bottom) }
                            }
                        }
                    }

                    if !photoFeedback.isEmpty {
                        Text(photoFeedback)
                            .font(.caption.weight(.semibold))
                            .foregroundColor(Color(red: 0.35, green: 0.96, blue: 0.74))
                            .padding(.horizontal)
                    }

                    if !voice.errorMessage.isEmpty {
                        Text(voice.errorMessage)
                            .font(.caption)
                            .foregroundColor(.red.opacity(0.9))
                            .padding(.horizontal)
                    }

                    // 快捷场景胶囊（拍照 / 识物 / 自由倒计时 / 未读微信 / 同步天气）
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 9) {
                            quickChip(icon: "camera.shutter.button.fill", title: "拍张照") {
                                photoFeedback = "正在拍照..."
                                voice.takePhotoDirectly { msg in
                                    photoFeedback = msg
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                                        if photoFeedback == msg { photoFeedback = "" }
                                    }
                                }
                            }
                            quickChip(icon: "eye.fill", title: "看看前面") {
                                voice.captureGlassesAndAsk("帮我看看前面这是什么")
                            }
                            quickChip(icon: "timer", title: "自由倒计时") {
                                showTimerSheet = true
                            }
                            quickChip(icon: "message.badge.filled.fill", title: "未读微信(\(ble.unreadWechats.count))") {
                                voice.sendQuickText("帮我看看我有几条未读微信，都是谁发了什么？")
                            }
                            quickChip(icon: "cloud.sun.fill", title: "推天气上屏") {
                                voice.syncWeatherToGlasses()
                                photoFeedback = "已同步最新天气到眼镜小屏！"
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { photoFeedback = "" }
                            }
                        }
                        .padding(.horizontal)
                    }

                    // 居中全双工通话大球 + 本地唤醒待机开关
                    VStack(spacing: 8) {
                        HStack(spacing: 24) {
                            // 左侧：本地离线「达达」唤醒开关（不上传云端）
                            Button {
                                voice.toggleWakeStandbyOnly()
                            } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: voice.isWakeStandbyActive ? "waveform.circle.fill" : "waveform.circle")
                                        .font(.system(size: 26))
                                        .foregroundColor(voice.isWakeStandbyActive ? Color(red: 0.22, green: 0.97, blue: 0.84) : .gray)
                                    Text(voice.isWakeStandbyActive ? "本地唤醒中" : "开启唤醒词")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundColor(voice.isWakeStandbyActive ? Color(red: 0.22, green: 0.97, blue: 0.84) : .gray)
                                }
                                .frame(width: 72)
                            }
                            .disabled(voice.isSessionActive)

                            // 中间：主通话大球
                            Button {
                                voice.togglePrimaryControl()
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(orbColor.opacity(0.20))
                                        .frame(width: 108 + CGFloat(voice.micLevel * 34),
                                               height: 108 + CGFloat(voice.micLevel * 34))
                                        .animation(.easeOut(duration: 0.12), value: voice.micLevel)

                                    Circle()
                                        .fill(
                                            LinearGradient(
                                                colors: voice.isSessionActive
                                                    ? [Color(red: 0.22, green: 0.97, blue: 0.84), Color(red: 0.14, green: 0.62, blue: 0.96)]
                                                    : (voice.isWakeStandbyActive
                                                       ? [Color(red: 0.12, green: 0.45, blue: 0.42), Color(red: 0.08, green: 0.25, blue: 0.36)]
                                                       : [Color(red: 0.16, green: 0.22, blue: 0.36), Color(red: 0.10, green: 0.15, blue: 0.26)]),
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            )
                                        )
                                        .frame(width: 84, height: 84)
                                        .shadow(color: orbColor.opacity(0.55), radius: 14)

                                    Image(systemName: voice.isSessionActive ? "stop.fill" : "mic.fill")
                                        .font(.system(size: 28, weight: .bold))
                                        .foregroundColor(voice.isSessionActive ? Color(red: 0.02, green: 0.08, blue: 0.12) : .white)
                                }
                            }

                            // 右侧：一键下一首（AMS 控网易云/QQ音乐）
                            Button {
                                ble.controlMusic("next")
                            } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: "forward.end.fill")
                                        .font(.system(size: 22))
                                        .foregroundColor(.white.opacity(0.85))
                                    Text("切下一首")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundColor(.gray)
                                }
                                .frame(width: 72)
                            }
                        }

                        if voice.isSessionActive && voice.sleepCountdownSec > 0 && voice.state == .listening {
                            Text("\(voice.state.rawValue) · \(voice.sleepCountdownSec)秒后休眠")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(Color(red: 0.22, green: 0.97, blue: 0.84))
                        } else {
                            Text(voice.state.rawValue)
                                .font(.caption.weight(.semibold))
                                .foregroundColor((voice.isSessionActive || voice.isWakeStandbyActive) ? Color(red: 0.22, green: 0.97, blue: 0.84) : .gray)
                        }
                    }
                    .padding(.bottom, 8)
                }
                .padding(.top, 8)
            }
            .navigationTitle("达达 AI 眼镜")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showTimerSheet) {
                timerPickerSheet
            }
        }
    }

    private var timerPickerSheet: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Text("自由倒计时（支持任意秒数）")
                    .font(.headline)
                    .padding(.top, 8)

                // 常用一键快捷（含 2 秒 / 10 秒 / 30 秒 / 1 分 / 5 分）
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

                // 自由滚轮选分+秒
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
        case .standbyWake: return Color(red: 0.18, green: 0.78, blue: 0.68)
        case .speaking:  return Color(red: 0.22, green: 0.74, blue: 0.98)
        case .thinking, .connecting: return Color.orange
        case .error:     return Color.red
        case .idle:      return Color.blue
        }
    }

    private func statusPill(icon: String, text: String, active: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2.weight(.bold))
            Text(text)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(active ? Color.green.opacity(0.18) : Color.white.opacity(0.08))
        .foregroundColor(active ? Color(red: 0.35, green: 0.96, blue: 0.74) : .white.opacity(0.75))
        .overlay(Capsule().stroke(active ? Color.green.opacity(0.45) : Color.white.opacity(0.15), lineWidth: 1))
        .clipShape(Capsule())
    }

    private func quickChip(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.caption)
                Text(title).font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.09))
            .foregroundColor(.white)
            .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
            .clipShape(Capsule())
        }
    }
}
