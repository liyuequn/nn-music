import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct DSHChatSheet: View {
    @EnvironmentObject var coordinator: AppCoordinator
    @EnvironmentObject var player: AudioPlayerEngine
    @Environment(\.dismiss) private var dismiss

    @StateObject private var voiceInput = VoiceInputManager()

    @State private var inputText = ""
    @State private var isTextInputMode = false
    @FocusState private var isInputFocused: Bool

    // WeChat-style press-to-talk gesture state
    @State private var isPressingVoiceBar = false
    @State private var isCancelingVoice = false
    @State private var holdStartTask: Task<Void, Never>?
    @State private var didEnterRecording = false
    @State private var wasPlayingBeforeVoice = false

    private let quickPrompts = [
        "帮我下首周杰伦的晴天",
        "全库随机播放",
        "给当前这首歌找下歌词",
        "15分钟后自动停"
    ]

    var body: some View {
        NavigationStack {
            ZStack {
                VStack(spacing: 0) {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 14) {
                                if coordinator.messages.count <= 1 {
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 8) {
                                            ForEach(quickPrompts, id: \.self) { prompt in
                                                Button {
                                                    coordinator.sendUserMessage(prompt)
                                                } label: {
                                                    Text(prompt)
                                                        .font(.caption.weight(.medium))
                                                        .padding(.horizontal, 12)
                                                        .padding(.vertical, 8)
                                                        .background(Color.pink.opacity(0.12))
                                                        .foregroundStyle(.pink)
                                                        .clipShape(Capsule())
                                                }
                                                .disabled(!coordinator.isDSHReady || coordinator.isAgentRunning)
                                            }
                                        }
                                    }
                                    .padding(.bottom, 4)
                                }

                                ForEach(coordinator.messages) { msg in
                                    MessageRow(message: msg) { videoId in
                                        if let track = coordinator.repository.track(forVideoId: videoId) {
                                            player.playTrack(track, inQueue: coordinator.tracks)
                                        }
                                    }
                                    .id(msg.id)
                                }
                            }
                            .padding(16)
                        }
                        .onTapGesture {
                            isInputFocused = false
                        }
                        .onChange(of: coordinator.messages.count) { _, _ in
                            if let last = coordinator.messages.last {
                                withAnimation {
                                    proxy.scrollTo(last.id, anchor: .bottom)
                                }
                            }
                        }
                    }

                    if let voiceErr = voiceInput.errorMessage {
                        Text(voiceErr)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.08))
                    }

                    Divider()

                    wechatBottomInputBar
                }

                // WeChat-style floating voice recording overlay
                if voiceInput.isRecording {
                    voiceRecordingOverlay
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }
            }
            .animation(.easeOut(duration: 0.16), value: voiceInput.isRecording)
            .navigationTitle("DSH 音乐助手")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(coordinator.isDSHReady ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(coordinator.isDSHReady ? "本地 DSH 就绪" : "启动中...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        Button {
                            coordinator.resetChat()
                        } label: {
                            Image(systemName: "arrow.counterclockwise")
                        }
                        Button("完成") { dismiss() }
                    }
                }
            }
        }
    }

    // MARK: - WeChat-style Bottom Bar (Tap to Type, Hold to Speak)

    private var wechatBottomInputBar: some View {
        HStack(alignment: .center, spacing: 10) {
            // Left WeChat-style mode toggle icon (voice <-> keyboard)
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isTextInputMode.toggle()
                    isInputFocused = isTextInputMode
                }
            } label: {
                Image(systemName: isTextInputMode ? "waveform.circle" : "keyboard")
                    .font(.system(size: 26))
                    .foregroundStyle(.primary.opacity(0.8))
                    .frame(width: 34, height: 34)
            }

            if isTextInputMode {
                TextField("跟 DSH 说想听的歌、播控或建歌单...", text: $inputText)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .focused($isInputFocused)
                    .submitLabel(.send)
                    .onSubmit {
                        sendCurrentInput()
                    }
            } else {
                // Hybrid WeChat Hold-to-Talk & Tap-to-Type Pill
                ZStack {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(
                            voiceInput.isRecording
                                ? (isCancelingVoice ? Color.red.opacity(0.18) : Color.pink.opacity(0.18))
                                : (isPressingVoiceBar ? Color.secondary.opacity(0.22) : Color.secondary.opacity(0.12))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .stroke(
                                    voiceInput.isRecording
                                        ? (isCancelingVoice ? Color.red.opacity(0.5) : Color.pink.opacity(0.5))
                                        : Color.clear,
                                    lineWidth: 1
                                )
                        )

                    HStack(spacing: 6) {
                        Image(systemName: voiceInput.isRecording ? "mic.fill" : "mic")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(voiceInput.isRecording ? (isCancelingVoice ? .red : .pink) : .primary)
                        Text(voiceButtonLabel)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(voiceInput.isRecording ? (isCancelingVoice ? .red : .pink) : .primary)
                    }
                }
                .frame(height: 40)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            handleVoicePressChanged(translation: value.translation)
                        }
                        .onEnded { value in
                            handleVoicePressEnded(translation: value.translation)
                        }
                )
                .disabled(!coordinator.isDSHReady || coordinator.isAgentRunning)
            }

            // Right Action Button: Stop (when agent running) or Send (when typing)
            if coordinator.isAgentRunning {
                Button {
                    coordinator.cancelAgent()
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(.red)
                }
            } else if isTextInputMode {
                Button {
                    sendCurrentInput()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(canSend ? .pink : .secondary.opacity(0.35))
                }
                .disabled(!canSend)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var voiceButtonLabel: String {
        if voiceInput.isRecording {
            return isCancelingVoice ? "松开 取消" : "松开 发送"
        }
        return "按住 说话 · 轻点打字"
    }

    private var voiceRecordingOverlay: some View {
        VStack(spacing: 14) {
            Spacer()

            VStack(spacing: 12) {
                // Live transcript preview bubble
                Text(voiceInput.transcript.isEmpty ? "正在聆听，请直接说出歌名或指令..." : voiceInput.transcript)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .padding(.horizontal, 16)

                // Animated live waveform bars
                HStack(spacing: 5) {
                    ForEach(0..<9, id: \.self) { idx in
                        let factor = sin(Double(idx) * 0.9 + Double(voiceInput.audioLevel) * 8.0) * 0.5 + 0.5
                        let barHeight = max(8, CGFloat(10 + Double(voiceInput.audioLevel) * 28 * factor))
                        Capsule()
                            .fill(isCancelingVoice ? Color.white.opacity(0.75) : Color.white)
                            .frame(width: 4, height: barHeight)
                            .animation(.linear(duration: 0.08), value: voiceInput.audioLevel)
                    }
                }
                .frame(height: 36)

                HStack(spacing: 6) {
                    Image(systemName: isCancelingVoice ? "xmark.circle.fill" : "arrow.up.circle")
                    Text(isCancelingVoice ? "松开手指，取消发送" : "松开发送，上滑取消")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.92))
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 20)
            .frame(minWidth: 230, maxWidth: 300)
            .background(
                (isCancelingVoice
                    ? LinearGradient(colors: [Color.red, Color.orange], startPoint: .topLeading, endPoint: .bottomTrailing)
                    : LinearGradient(colors: [Color(red: 1.0, green: 0.24, blue: 0.55), Color.purple], startPoint: .topLeading, endPoint: .bottomTrailing)),
                in: RoundedRectangle(cornerRadius: 24, style: .continuous)
            )
            .shadow(color: .black.opacity(0.28), radius: 18, y: 8)

            Spacer()
                .frame(height: 110)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.18))
        .allowsHitTesting(false)
    }

    // MARK: - Hold vs Tap Logic

    private func handleVoicePressChanged(translation: CGSize) {
        if !isPressingVoiceBar {
            isPressingVoiceBar = true
            isCancelingVoice = false
            didEnterRecording = false

            // Wait 180ms to distinguish a crisp tap (open text box) from a WeChat hold-to-talk press
            holdStartTask?.cancel()
            holdStartTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 180_000_000)
                guard !Task.isCancelled, isPressingVoiceBar else { return }
                didEnterRecording = true
                triggerHaptic(.medium)

                wasPlayingBeforeVoice = player.isPlaying
                if wasPlayingBeforeVoice {
                    player.pause()
                }
                let started = await voiceInput.startRecording()
                if !started {
                    didEnterRecording = false
                    if wasPlayingBeforeVoice {
                        player.resume()
                        wasPlayingBeforeVoice = false
                    }
                }
            }
        }

        if didEnterRecording {
            let shouldCancel = translation.height < -60
            if shouldCancel != isCancelingVoice {
                isCancelingVoice = shouldCancel
                triggerHaptic(.light)
            }
        }
    }

    private func handleVoicePressEnded(translation: CGSize) {
        holdStartTask?.cancel()
        holdStartTask = nil
        isPressingVoiceBar = false

        // Quick tap -> open keyboard input mode!
        if !didEnterRecording {
            let moved = hypot(translation.width, translation.height)
            if moved < 20 {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isTextInputMode = true
                    isInputFocused = true
                }
            }
            return
        }

        let commit = !isCancelingVoice
        didEnterRecording = false
        isCancelingVoice = false

        Task { @MainActor in
            let spoken = await voiceInput.stopRecording(commit: commit)
            player.configureAudioSessionForPlayback()

            if commit && !spoken.isEmpty {
                triggerHaptic(.light)
                coordinator.sendUserMessage(spoken)
                // If user asked a question (not changing playback), resume background music if it was playing
                if wasPlayingBeforeVoice {
                    player.resume()
                }
            } else if wasPlayingBeforeVoice {
                player.resume()
            }
            wasPlayingBeforeVoice = false
        }
    }

    private func triggerHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        #if canImport(UIKit)
        UIImpactFeedbackGenerator(style: style).impactOccurred()
        #endif
    }

    private var canSend: Bool {
        coordinator.isDSHReady && !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func sendCurrentInput() {
        guard canSend else { return }
        let text = inputText
        inputText = ""
        coordinator.sendUserMessage(text)
    }
}

private struct MessageRow: View {
    let message: ChatBubbleMessage
    var onTapTrack: (String) -> Void

    var body: some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 44)
                Text(message.text)
                    .font(.body)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        LinearGradient(
                            colors: [Color(red: 1.0, green: 0.24, blue: 0.55), Color.purple],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                    )
                    .foregroundStyle(.white)
            }

        case .assistant:
            VStack(alignment: .leading, spacing: 8) {
                if !message.reasoning.isEmpty {
                    DisclosureGroup("思考过程") {
                        Text(message.reasoning)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(10)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                }

                ForEach(message.toolCards) { card in
                    ToolCardRow(card: card, onTapTrack: onTapTrack)
                }

                if !message.text.isEmpty {
                    Text(message.text)
                        .font(.body)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                } else if message.toolCards.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                            .scaleEffect(0.8)
                        Text("DSH 正在思考...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .systemError:
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(message.text)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            .padding(10)
            .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

private struct ToolCardRow: View {
    let card: ToolCardItem
    var onTapTrack: (String) -> Void

    var body: some View {
        Button {
            if let vid = card.videoId, card.status == .success {
                onTapTrack(vid)
            }
        } label: {
            HStack(spacing: 10) {
                Group {
                    switch card.status {
                    case .running:
                        ProgressView()
                            .scaleEffect(0.85)
                    case .success:
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    case .failed:
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.red)
                    }
                }
                .frame(width: 22)

                VStack(alignment: .leading, spacing: 2) {
                    Text(card.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(card.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer()

                if card.videoId != nil && card.status == .success {
                    Image(systemName: "play.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.pink)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.pink.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.pink.opacity(0.2), lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
    }
}
