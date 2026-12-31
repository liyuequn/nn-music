import FreeMusicCore
import SwiftUI

struct LibraryView: View {
    @EnvironmentObject var coordinator: AppCoordinator
    @EnvironmentObject var player: AudioPlayerEngine
    @EnvironmentObject var downloadManager: TrackDownloadManager

    var onOpenDSH: () -> Void
    @State private var searchText = ""

    private var filteredTracks: [LocalTrack] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return coordinator.tracks }
        return coordinator.repository.searchTracks(query: q)
    }

    var body: some View {
        NavigationStack {
            List {
                if !downloadManager.activeDownloads.isEmpty {
                    Section("正在下载到本机") {
                        ForEach(Array(downloadManager.activeDownloads.values)) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(item.title)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Spacer()
                                    Text("\(Int(item.progress * 100))%")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                ProgressView(value: item.progress)
                                    .tint(.pink)
                                Text(item.stage)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                if filteredTracks.isEmpty {
                    Section {
                        VStack(spacing: 14) {
                            Image(systemName: "headphones.circle.fill")
                                .font(.system(size: 52))
                                .foregroundStyle(.pink.opacity(0.85))
                            Text(coordinator.tracks.isEmpty ? "本地离线曲库还是空的" : "没有匹配的歌曲")
                                .font(.headline)
                            Text("按住跟 DSH 说想听的歌，它会自动搜 YouTube 原版、配好滚动歌词并保存到本地离线播放。")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button {
                                onOpenDSH()
                            } label: {
                                Label("呼出 DSH 点第一首歌", systemImage: "sparkles")
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 18)
                                    .padding(.vertical, 10)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.pink)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                    }
                } else {
                    Section {
                        ForEach(filteredTracks) { track in
                            Button {
                                player.playTrack(track, inQueue: filteredTracks)
                            } label: {
                                HStack(spacing: 12) {
                                    ArtworkView(track: track, repository: coordinator.repository, cornerRadius: 8)
                                        .frame(width: 48, height: 48)

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(track.title)
                                            .font(.body.weight(player.currentTrack?.videoId == track.videoId ? .bold : .medium))
                                            .foregroundStyle(player.currentTrack?.videoId == track.videoId ? .pink : .primary)
                                            .lineLimit(1)
                                        HStack(spacing: 6) {
                                            Text(track.artist)
                                                .lineLimit(1)
                                            Text("·")
                                            Text(TimeFormatter.mmss(track.duration))
                                                .monospacedDigit()
                                            if track.lyricsRelativePath != nil {
                                                Text("词")
                                                    .font(.system(size: 9, weight: .bold))
                                                    .padding(.horizontal, 4)
                                                    .padding(.vertical, 1)
                                                    .background(Color.pink.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
                                                    .foregroundStyle(.pink)
                                            }
                                        }
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    }

                                    Spacer()

                                    if player.currentTrack?.videoId == track.videoId {
                                        Image(systemName: player.isPlaying ? "waveform" : "pause.fill")
                                            .foregroundStyle(.pink)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    coordinator.deleteTrack(track)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    } header: {
                        HStack {
                            Text("离线歌曲 (\(filteredTracks.count))")
                            Spacer()
                            Text(TimeFormatter.megabytes(coordinator.repository.totalStorageBytes()))
                                .font(.caption)
                        }
                    }
                }
            }
            .contentMargins(.bottom, 130, for: .scrollContent)
            .navigationTitle("妞妞音乐")
            .toolbar {
                if !filteredTracks.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            player.playAll(filteredTracks, shuffled: true)
                        } label: {
                            Label("随机播放", systemImage: "shuffle")
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: "搜索本地曲库（支持繁简）")
        }
    }
}
