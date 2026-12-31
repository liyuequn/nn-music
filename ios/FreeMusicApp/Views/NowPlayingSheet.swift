import FreeMusicCore
import SwiftUI

struct NowPlayingSheet: View {
    @EnvironmentObject var coordinator: AppCoordinator
    @EnvironmentObject var player: AudioPlayerEngine
    @Environment(\.dismiss) private var dismiss

    @State private var isDraggingSlider = false
    @State private var sliderValue: Double = 0
    @State private var showLyrics = false

    private var activeLyricIndex: Int? {
        LRCParser.activeLineIndex(in: coordinator.currentLyricsLines, at: player.currentTime)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                if let track = player.currentTrack {
                    Picker("视图", selection: $showLyrics) {
                        Text("封面").tag(false)
                        Text("歌词").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 170)
                    .padding(.top, 4)

                    if showLyrics {
                        lyricsPane(for: track)
                    } else {
                        coverPane(for: track)
                    }

                    // Progress Slider
                    VStack(spacing: 6) {
                        let maxDur = max(player.duration, track.duration, 1)
                        Slider(
                            value: Binding(
                                get: { isDraggingSlider ? sliderValue : player.currentTime },
                                set: { sliderValue = $0 }
                            ),
                            in: 0...maxDur,
                            onEditingChanged: { editing in
                                isDraggingSlider = editing
                                if !editing {
                                    player.seek(to: sliderValue)
                                }
                            }
                        )
                        .tint(Color(red: 1.0, green: 0.24, blue: 0.55))

                        HStack {
                            Text(TimeFormatter.mmss(isDraggingSlider ? sliderValue : player.currentTime))
                            Spacer()
                            if let sleepText = player.sleepTimerStatusText {
                                Label(sleepText, systemImage: "moon.zzz.fill")
                                    .foregroundStyle(.pink)
                            }
                            Spacer()
                            Text(TimeFormatter.mmss(maxDur))
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 26)

                    // Main Transport Controls + Mode & Sleep Timer
                    HStack(spacing: 28) {
                        Button {
                            player.cyclePlaybackMode()
                        } label: {
                            VStack(spacing: 2) {
                                Image(systemName: player.playbackMode.sfSymbol)
                                    .font(.title3)
                                Text(player.playbackMode.displayName)
                                    .font(.system(size: 10))
                            }
                            .foregroundStyle(player.playbackMode == .repeatAll ? Color.secondary : Color.pink)
                            .frame(width: 48)
                        }

                        Button {
                            player.previous()
                        } label: {
                            Image(systemName: "backward.fill")
                                .font(.title2)
                        }

                        Button {
                            player.togglePlayPause()
                        } label: {
                            Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 62))
                                .foregroundStyle(
                                    LinearGradient(
                                        colors: [Color(red: 1.0, green: 0.24, blue: 0.55), Color.purple],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                        }

                        Button {
                            player.next()
                        } label: {
                            Image(systemName: "forward.fill")
                                .font(.title2)
                        }

                        Menu {
                            Button("15 分钟后停止") { player.setSleepTimer(minutes: 15) }
                            Button("30 分钟后停止") { player.setSleepTimer(minutes: 30) }
                            Button("60 分钟后停止") { player.setSleepTimer(minutes: 60) }
                            Button("播完当前这首停止") { player.setSleepTimer(minutes: nil, afterCurrent: true) }
                            if player.sleepTimerStatusText != nil {
                                Divider()
                                Button("关闭睡眠定时", role: .destructive) {
                                    player.setSleepTimer(minutes: nil, afterCurrent: false)
                                }
                            }
                        } label: {
                            VStack(spacing: 2) {
                                Image(systemName: player.sleepTimerStatusText == nil ? "moon.zzz" : "moon.zzz.fill")
                                    .font(.title3)
                                Text("定时")
                                    .font(.system(size: 10))
                            }
                            .foregroundStyle(player.sleepTimerStatusText == nil ? Color.secondary : Color.pink)
                            .frame(width: 48)
                        }
                    }
                    .foregroundStyle(.primary)
                    .padding(.bottom, 8)
                } else {
                    Spacer()
                    Text("当前没有正在播放的歌曲")
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
            .padding(.bottom, 12)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if let track = player.currentTrack {
                        Text(TimeFormatter.megabytes(track.fileSizeBytes))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("收起") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func coverPane(for track: LocalTrack) -> some View {
        Spacer(minLength: 4)
        ArtworkView(track: track, repository: coordinator.repository, cornerRadius: 22)
            .frame(width: 268, height: 268)
            .shadow(color: .black.opacity(0.22), radius: 18, y: 10)
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showLyrics = true
                }
            }

        VStack(spacing: 6) {
            Text(track.title)
                .font(.title2.bold())
                .multilineTextAlignment(.center)
                .lineLimit(2)
            Text(track.artist)
                .font(.body)
                .foregroundStyle(.secondary)

            // Live single-line lyric teaser under artist
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showLyrics = true
                }
            } label: {
                Group {
                    if let idx = activeLyricIndex, coordinator.currentLyricsLines.indices.contains(idx) {
                        Text(coordinator.currentLyricsLines[idx].text)
                    } else if let first = coordinator.currentLyricsLines.first {
                        Text(first.text)
                    } else if coordinator.isLoadingLyrics {
                        Text("正在匹配歌词...")
                    } else {
                        Text("轻点查看或匹配歌词")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.pink.opacity(0.9))
                .lineLimit(1)
                .padding(.top, 4)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 24)
        Spacer(minLength: 4)
    }

    @ViewBuilder
    private func lyricsPane(for track: LocalTrack) -> some View {
        VStack(spacing: 6) {
            Text(track.title)
                .font(.headline)
                .lineLimit(1)
            Text(track.artist)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 24)

        if coordinator.isLoadingLyrics {
            Spacer()
            VStack(spacing: 10) {
                ProgressView()
                Text("正在联网匹配滚动歌词...")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        } else if coordinator.currentLyricsLines.isEmpty {
            Spacer()
            VStack(spacing: 14) {
                Image(systemName: "quote.bubble")
                    .font(.system(size: 40))
                    .foregroundStyle(.secondary.opacity(0.6))
                Text("暂时还没有找到这首歌的歌词")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button {
                    Task {
                        await coordinator.loadOrFetchLyrics(for: track, forceRefresh: true)
                    }
                } label: {
                    Label("重新联网匹配歌词", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.borderedProminent)
                .tint(.pink)
            }
            Spacer()
        } else {
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 16) {
                        Color.clear.frame(height: 60)
                        ForEach(coordinator.currentLyricsLines) { line in
                            let isActive = (activeLyricIndex == line.id)
                            Text(line.text)
                                .font(isActive ? .title3.bold() : .body)
                                .foregroundStyle(isActive ? Color.primary : Color.secondary.opacity(0.55))
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                                .scaleEffect(isActive ? 1.03 : 1.0)
                                .animation(.easeOut(duration: 0.2), value: isActive)
                                .id(line.id)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if let t = line.time {
                                        player.seek(to: t)
                                    }
                                }
                        }
                        Color.clear.frame(height: 100)
                    }
                    .padding(.horizontal, 24)
                }
                .onChange(of: activeLyricIndex) { _, newIdx in
                    guard let newIdx else { return }
                    withAnimation(.easeInOut(duration: 0.35)) {
                        proxy.scrollTo(newIdx, anchor: .center)
                    }
                }
                .onAppear {
                    if let idx = activeLyricIndex {
                        proxy.scrollTo(idx, anchor: .center)
                    }
                }
            }
        }
    }
}
