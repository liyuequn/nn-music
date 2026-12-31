import FreeMusicCore
import SwiftUI

struct PlaylistsView: View {
    @EnvironmentObject var coordinator: AppCoordinator
    @EnvironmentObject var player: AudioPlayerEngine

    var onOpenDSH: () -> Void

    var body: some View {
        NavigationStack {
            List {
                if coordinator.playlists.isEmpty {
                    Section {
                        VStack(spacing: 12) {
                            Image(systemName: "text.badge.star")
                                .font(.system(size: 44))
                                .foregroundStyle(.indigo.opacity(0.8))
                            Text("还没有歌单")
                                .font(.headline)
                            Text("试试对 DSH 说：「找 3 首适合夜跑的粤语歌，下好建个『夜跑』歌单」")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button("让 DSH 帮你建歌单", action: onOpenDSH)
                                .buttonStyle(.borderedProminent)
                                .tint(.indigo)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                    }
                } else {
                    ForEach(coordinator.playlists) { playlist in
                        NavigationLink {
                            PlaylistDetailView(playlist: playlist)
                        } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(Color.indigo.opacity(0.15))
                                        .frame(width: 48, height: 48)
                                    Image(systemName: playlist.createdByAgent ? "sparkles" : "music.note.list")
                                        .foregroundStyle(.indigo)
                                }

                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(playlist.name)
                                            .font(.body.weight(.semibold))
                                        if playlist.createdByAgent {
                                            Text("DSH")
                                                .font(.caption2.weight(.bold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.indigo.opacity(0.15))
                                                .foregroundStyle(.indigo)
                                                .clipShape(Capsule())
                                        }
                                    }
                                    Text("\(playlist.trackIds.count) 首离线歌曲")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .contentMargins(.bottom, 130, for: .scrollContent)
            .navigationTitle("歌单")
        }
    }
}

private struct PlaylistDetailView: View {
    @EnvironmentObject var coordinator: AppCoordinator
    @EnvironmentObject var player: AudioPlayerEngine
    let playlist: LocalPlaylist

    var body: some View {
        let playlistTracks = coordinator.repository.tracks(inPlaylistName: playlist.name)
        List {
            if !playlistTracks.isEmpty {
                Section {
                    Button {
                        if let first = playlistTracks.first {
                            player.playTrack(first, inQueue: playlistTracks)
                        }
                    } label: {
                        Label("播放全部 (\(playlistTracks.count))", systemImage: "play.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.indigo)
                    .listRowBackground(Color.clear)
                }
            }

            ForEach(playlistTracks) { track in
                Button {
                    player.playTrack(track, inQueue: playlistTracks)
                } label: {
                    HStack(spacing: 12) {
                        ArtworkView(track: track, repository: coordinator.repository, cornerRadius: 8)
                            .frame(width: 44, height: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.title)
                                .font(.body.weight(.medium))
                                .lineLimit(1)
                            Text(track.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Text(TimeFormatter.mmss(track.duration))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .contentMargins(.bottom, 130, for: .scrollContent)
        .navigationTitle(playlist.name)
    }
}
