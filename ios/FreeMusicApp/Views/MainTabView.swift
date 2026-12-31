import SwiftUI

struct MainTabView: View {
    @EnvironmentObject var coordinator: AppCoordinator
    @EnvironmentObject var player: AudioPlayerEngine

    @State private var showNowPlaying = false
    @State private var showDSHChat = false

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView {
                LibraryView(onOpenDSH: { showDSHChat = true })
                    .tabItem {
                        Label("曲库", systemImage: "music.note.list")
                    }

                PlaylistsView(onOpenDSH: { showDSHChat = true })
                    .tabItem {
                        Label("歌单", systemImage: "rectangle.stack.fill")
                    }

                SettingsView()
                    .tabItem {
                        Label("设置", systemImage: "gearshape.fill")
                    }
            }
            .tint(Color(red: 1.0, green: 0.24, blue: 0.55))

            // Floating MiniPlayer + Dopamine DSH Agent Pill above the tab bar
            VStack(spacing: 10) {
                HStack {
                    Spacer()
                    Button {
                        showDSHChat = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: coordinator.isAgentRunning ? "waveform.circle.fill" : "sparkles")
                                .symbolEffect(.pulse, isActive: coordinator.isAgentRunning)
                            Text(coordinator.isAgentRunning ? "DSH 执行中..." : "跟 DSH 点歌")
                                .font(.subheadline.weight(.semibold))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(
                            LinearGradient(
                                colors: [
                                    Color(red: 1.0, green: 0.24, blue: 0.55),
                                    Color(red: 1.0, green: 0.55, blue: 0.15),
                                    Color.purple
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .foregroundStyle(.white)
                        .clipShape(Capsule())
                        .shadow(color: .pink.opacity(0.38), radius: 9, y: 4)
                    }
                }
                .padding(.horizontal, 16)

                if player.currentTrack != nil {
                    MiniPlayerBar {
                        showNowPlaying = true
                    }
                    .padding(.horizontal, 12)
                }
            }
            .padding(.bottom, 58)
        }
        .sheet(isPresented: $showNowPlaying) {
            NowPlayingSheet()
                .environmentObject(coordinator)
                .environmentObject(player)
        }
        .sheet(isPresented: $showDSHChat) {
            DSHChatSheet()
                .environmentObject(coordinator)
                .environmentObject(player)
                .presentationDetents([.large, .fraction(0.8)])
                .presentationDragIndicator(.visible)
        }
    }
}
