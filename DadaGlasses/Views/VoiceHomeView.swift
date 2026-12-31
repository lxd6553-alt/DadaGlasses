import SwiftUI

struct VoiceHomeView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var ble: GlassesBLEManager
    @EnvironmentObject var nav: NavigationManager
    @EnvironmentObject var voice: DadaVoiceEngine

    var switchToSettings: () -> Void

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.02, green: 0.04, blue: 0.10), Color(red: 0.04, green: 0.08, blue: 0.18)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                VStack(spacing: 14) {
                    // 顶部双通道实时状态胶囊（蓝牙音频 + 眼镜 BLE）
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
                                        Text("达达已就绪 · \(nav.currentCity)")
                                            .font(.headline)
                                            .foregroundColor(.white.opacity(0.9))
                                        Text("点下方发光圆球开启全双工通话，手机锁屏揣兜里也能直接对着蓝牙眼镜说话，随时插嘴打断。")
                                            .font(.footnote)
                                            .foregroundColor(.gray)
                                            .multilineTextAlignment(.center)
                                            .padding(.horizontal, 20)
                                    }
                                    .padding(.top, 28)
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

                    if !voice.errorMessage.isEmpty {
                        Text(voice.errorMessage)
                            .font(.caption)
                            .foregroundColor(.red.opacity(0.9))
                            .padding(.horizontal)
                    }

                    // 快捷场景胶囊（眼镜识物 / 实时天气 / 精确报时）
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            quickChip(icon: "eye.fill", title: "眼镜看一眼") {
                                voice.captureGlassesAndAsk()
                            }
                            quickChip(icon: "cloud.sun.fill", title: "本地精准天气") {
                                voice.sendQuickText("帮我查一下我当前所在城市的实时天气和今天温度")
                            }
                            quickChip(icon: "clock.fill", title: "精确报时") {
                                voice.sendQuickText("现在精确几点几分？今天星期几？")
                            }
                            quickChip(icon: "eyeglasses", title: "切眼镜下一页") {
                                ble.switchPage((ble.currentPage + 1) % 7)
                            }
                        }
                        .padding(.horizontal)
                    }

                    // 居中全双工通话呼吸球
                    VStack(spacing: 10) {
                        Button {
                            voice.toggleSession()
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(orbColor.opacity(0.20))
                                    .frame(width: 112 + CGFloat(voice.micLevel * 36),
                                           height: 112 + CGFloat(voice.micLevel * 36))
                                    .animation(.easeOut(duration: 0.12), value: voice.micLevel)

                                Circle()
                                    .fill(
                                        LinearGradient(
                                            colors: voice.isSessionActive
                                                ? [Color(red: 0.22, green: 0.97, blue: 0.84), Color(red: 0.14, green: 0.62, blue: 0.96)]
                                                : [Color(red: 0.16, green: 0.22, blue: 0.36), Color(red: 0.10, green: 0.15, blue: 0.26)],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        )
                                    )
                                    .frame(width: 88, height: 88)
                                    .shadow(color: orbColor.opacity(0.55), radius: 16)

                                Image(systemName: voice.isSessionActive ? "stop.fill" : "mic.fill")
                                    .font(.system(size: 30, weight: .bold))
                                    .foregroundColor(voice.isSessionActive ? Color(red: 0.02, green: 0.08, blue: 0.12) : .white)
                            }
                        }

                        Text(voice.state.rawValue)
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(voice.isSessionActive ? Color(red: 0.22, green: 0.97, blue: 0.84) : .gray)
                    }
                    .padding(.bottom, 10)
                }
                .padding(.top, 8)
            }
            .navigationTitle("达达 AI 眼镜")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var orbColor: Color {
        switch voice.state {
        case .listening: return Color(red: 0.22, green: 0.97, blue: 0.84)
        case .speaking:  return Color(red: 0.22, green: 0.74, blue: 0.98)
        case .thinking, .connecting: return Color.orange
        case .error:     return Color.red
        case .idle:      return Color.blue
        }
    }

    private func statusPill(icon: String, text: String, active: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption.weight(.bold))
            Text(text)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(active ? Color.green.opacity(0.18) : Color.white.opacity(0.08))
        .foregroundColor(active ? Color(red: 0.35, green: 0.96, blue: 0.74) : .white.opacity(0.75))
        .overlay(Capsule().stroke(active ? Color.green.opacity(0.45) : Color.white.opacity(0.15), lineWidth: 1))
        .clipShape(Capsule())
    }

    private func quickChip(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.caption)
                Text(title).font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.09))
            .foregroundColor(.white)
            .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 1))
            .clipShape(Capsule())
        }
    }
}
