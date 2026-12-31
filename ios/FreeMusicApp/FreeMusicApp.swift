import SwiftUI

@main
struct FreeMusicApp: App {
    @StateObject private var coordinator = AppCoordinator()

    var body: some Scene {
        WindowGroup {
            MainTabView()
                .environmentObject(coordinator)
                .environmentObject(coordinator.player)
                .environmentObject(coordinator.downloadManager)
        }
    }
}
