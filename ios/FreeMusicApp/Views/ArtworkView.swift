import FreeMusicCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct ArtworkView: View {
    let track: LocalTrack
    let repository: LibraryRepository
    var cornerRadius: CGFloat = 10

    var body: some View {
        // Color.clear strictly conforms to the parent .frame(...) so 16:9 thumbnails
        // never overflow horizontally into adjacent song titles in HStack rows.
        Color.clear
            .overlay {
                #if canImport(UIKit)
                if let rel = track.coverRelativePath,
                   let uiImage = UIImage(contentsOfFile: repository.absoluteURL(forRelativePath: rel).path) {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFill()
                } else {
                    placeholder
                }
                #else
                placeholder
                #endif
            }
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 1.0, green: 0.24, blue: 0.55), Color(red: 1.0, green: 0.52, blue: 0.25)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: "music.note")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white.opacity(0.92))
        }
    }
}

enum TimeFormatter {
    static func mmss(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }

    static func megabytes(_ bytes: Int64) -> String {
        let mb = Double(bytes) / (1024 * 1024)
        return String(format: "%.1f MB", mb)
    }
}
