import SwiftUI

struct TranslatorSheetView: View {
    @EnvironmentObject var translator: TranslationManager
    @EnvironmentObject var voice: DadaVoiceEngine
    @Environment(\.dismiss) private var dismiss

    @State private var manualText = ""

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.03, green: 0.05, blue: 0.12).ignoresSafeArea()

                VStack(spacing: 12) {
                    // 音频路由说明条
                    HStack(spacing: 10) {
                        Label("听英语 → 眼镜显中文 + 耳机听", systemImage: "eyeglasses")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.cyan)
                        Spacer()
                        Label("说中文 → 手机外放英语", systemImage: "speaker.wave.3.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.orange)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal)

                    // 实时听写区
                    if translator.isListening || !translator.liveHeardText.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(translator.activeDirection.rawValue)
                                .font(.caption2.weight(.bold))
                                .foregroundColor(.cyan)
                            Text(translator.liveHeardText.isEmpty ? "请说话..." : translator.liveHeardText)
                                .font(.subheadline)
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(12)
                        .background(Color.cyan.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        .padding(.horizontal)
                    }

                    // 翻译对话流
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 10) {
                                if translator.records.isEmpty {
                                    VStack(spacing: 8) {
                                        Image(systemName: "globe.asia.australia.fill")
                                            .font(.system(size: 34))
                                            .foregroundColor(.cyan.opacity(0.75))
                                        Text("中英双向同声翻译")
                                            .font(.headline)
                                            .foregroundColor(.white)
                                        Text("点左下蓝色按钮听老外说英语（译文自动上眼镜小屏+蓝牙耳机播报）；点右下橙色按钮你说中文，手机大喇叭自动用英语念给对方听！")
                                            .font(.caption)
                                            .foregroundColor(.gray)
                                            .multilineTextAlignment(.center)
                                            .padding(.horizontal, 24)
                                    }
                                    .padding(.top, 36)
                                } else {
                                    ForEach(translator.records) { rec in
                                        translationCard(rec)
                                            .id(rec.id)
                                    }
                                }
                            }
                            .padding(.horizontal)
                        }
                        .onChange(of: translator.records.count) { _ in
                            if let last = translator.records.last {
                                withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                            }
                        }
                    }

                    // 状态提示
                    Text(translator.statusText)
                        .font(.caption)
                        .foregroundColor(.cyan)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)

                    // 嘈杂环境备用打字直译栏
                    HStack(spacing: 8) {
                        TextField("也可打字：输中文外放英语", text: $manualText)
                            .textFieldStyle(.roundedBorder)
                            .font(.subheadline)
                        Button("外放英语") {
                            let t = manualText.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !t.isEmpty else { return }
                            manualText = ""
                            translator.translateAndDeliver(text: t, direction: .zhToEn)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .font(.caption.weight(.bold))
                    }
                    .padding(.horizontal)

                    // 两大核心实体按钮：左「听老外说英语」 / 右「我说中文外放英语」
                    HStack(spacing: 14) {
                        Button {
                            translator.toggleListen(direction: .enToZh)
                        } label: {
                            VStack(spacing: 6) {
                                Image(systemName: (translator.isListening && translator.activeDirection == .enToZh) ? "stop.circle.fill" : "ear.and.waveform")
                                    .font(.title2)
                                Text((translator.isListening && translator.activeDirection == .enToZh) ? "点此立刻翻译" : "听对方说英语")
                                    .font(.subheadline.weight(.bold))
                                Text("眼镜显中文 · 耳机播")
                                    .font(.caption2)
                                    .opacity(0.85)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background((translator.isListening && translator.activeDirection == .enToZh) ? Color.red : Color.blue)
                            .foregroundColor(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                        }

                        Button {
                            translator.toggleListen(direction: .zhToEn)
                        } label: {
                            VStack(spacing: 6) {
                                Image(systemName: (translator.isListening && translator.activeDirection == .zhToEn) ? "stop.circle.fill" : "speaker.wave.3.fill")
                                    .font(.title2)
                                Text((translator.isListening && translator.activeDirection == .zhToEn) ? "点此立刻外放" : "我说中文 → 英语")
                                    .font(.subheadline.weight(.bold))
                                Text("iPhone 大喇叭播给对方")
                                    .font(.caption2)
                                    .opacity(0.85)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background((translator.isListening && translator.activeDirection == .zhToEn) ? Color.red : Color.orange)
                            .foregroundColor(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                        }
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 10)
                }
            }
            .navigationTitle("中英双向同声翻译")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                voice.pauseAllForTranslation()
            }
            .onDisappear {
                translator.stopAll()
                voice.resumeAfterTranslation()
            }
        }
    }

    private func translationCard(_ rec: TranslationRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(rec.direction == .enToZh ? "对方英语 → 中文（已上眼镜）" : "我说中文 → 英语（手机外放）")
                    .font(.caption2.weight(.bold))
                    .foregroundColor(rec.direction == .enToZh ? .cyan : .orange)
                Spacer()
                Button {
                    if rec.direction == .enToZh {
                        translator.speak(text: rec.translatedText, lang: "zh-CN", forcePhoneLoudspeaker: false)
                    } else {
                        translator.speak(text: rec.translatedText, lang: "en-US", forcePhoneLoudspeaker: true)
                    }
                } label: {
                    Label("重播", systemImage: "speaker.wave.2.fill")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundColor(.white.opacity(0.85))
            }
            Text(rec.sourceText)
                .font(.caption)
                .foregroundColor(.gray)
            Text(rec.translatedText)
                .font(.body.weight(.semibold))
                .foregroundColor(.white)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}
