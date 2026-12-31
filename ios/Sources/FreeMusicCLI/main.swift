import Foundation
import FreeMusicCore

func assertEq<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
    if actual != expected {
        fputs("❌ FAIL [\(label)]: expected \(expected), got \(actual)\n", stderr)
        exit(1)
    }
}

func assertTrue(_ cond: Bool, _ label: String) {
    if !cond {
        fputs("❌ FAIL [\(label)]\n", stderr)
        exit(1)
    }
}

func runUnitTests() throws {
    // 1. Traditional -> Simplified normalization
    assertEq(TrackRanker.normalize("劉德華 - 男兒志 (Official MV)"), "刘德华男儿志officialmv", "normalize traditional")
    assertEq(TrackRanker.normalize("周杰倫 晴天"), "周杰伦晴天", "normalize jay")

    // 2. Video ID extraction
    assertEq(TrackRanker.extractVideoID(from: "DYptgVvkVLQ"), "DYptgVvkVLQ", "raw id")
    assertEq(TrackRanker.extractVideoID(from: "https://www.youtube.com/watch?v=DYptgVvkVLQ&t=12s"), "DYptgVvkVLQ", "watch url")
    assertEq(TrackRanker.extractVideoID(from: "https://youtu.be/DYptgVvkVLQ"), "DYptgVvkVLQ", "short url")
    assertEq(TrackRanker.extractVideoID(from: "https://music.youtube.com/watch?v=DYptgVvkVLQ"), "DYptgVvkVLQ", "yt music url")
    assertEq(TrackRanker.extractVideoID(from: "https://example.com/watch?v=DYptgVvkVLQ"), nil, "non-yt url")

    // 3. Official-original scoring
    let live = YouTubeCandidate(videoId: "AAAAAAAAAAA", title: "劉德華 - 男兒志 紅館演唱會 Live", channel: "Fan", duration: 260, isLive: false)
    let cover = YouTubeCandidate(videoId: "BBBBBBBBBBB", title: "男兒志 劉德華 翻唱 Cover", channel: "Covers", duration: 230, isLive: false)
    let official = YouTubeCandidate(videoId: "DYptgVvkVLQ", title: "劉德華 - 男兒志 Official Music Video", channel: "劉德華 官方頻道", duration: 245, isLive: false)
    let stream = YouTubeCandidate(videoId: "CCCCCCCCCCC", title: "劉德華 男兒志 直播", channel: "Radio", duration: nil, isLive: true)

    let ranked = TrackRanker.rankCandidates([live, cover, official, stream], query: "刘德华 男儿志")
    assertEq(ranked.count, 3, "live stream excluded")
    assertEq(ranked.first?.videoId, "DYptgVvkVLQ", "official ranked first")
    assertTrue((ranked[0].score ?? 0) > (ranked[1].score ?? 0), "official outscores live/cover")

    // 4. LibraryRepository persistence & playlist
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("freemusic-cli-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let repo = try LibraryRepository(baseDirectory: tmpDir)
    let track = LocalTrack(
        videoId: "DYptgVvkVLQ",
        title: "男儿志",
        artist: "刘德华",
        duration: 245,
        audioRelativePath: "Media/Tracks/DYptgVvkVLQ.m4a",
        coverRelativePath: "Media/Covers/DYptgVvkVLQ.jpg",
        sourceURL: "https://www.youtube.com/watch?v=DYptgVvkVLQ",
        fileSizeBytes: 3_800_000
    )
    try repo.upsertTrack(track)
    try repo.upsertPlaylist(name: "粤语经典", addingTrackIds: ["DYptgVvkVLQ"], createdByAgent: true)

    let reloaded = try LibraryRepository(baseDirectory: tmpDir)
    assertEq(reloaded.allTracks().count, 1, "reloaded track count")
    assertEq(reloaded.searchTracks(query: "劉德華 男兒志").first?.videoId, "DYptgVvkVLQ", "traditional query matches local")
    assertEq(reloaded.tracks(inPlaylistName: "粤语经典").count, 1, "playlist reloaded")
    assertEq(reloaded.totalStorageBytes(), 3_800_000, "storage bytes")
    assertTrue(try reloaded.removeTrack(videoId: "DYptgVvkVLQ"), "remove track")
    assertTrue(reloaded.allTracks().isEmpty, "empty after delete")

    print("✅ PASS: FreeMusicCore unit tests (TrackRanker, VideoID, LibraryRepository) all passed!")
}

@main
struct FreeMusicCLIMain {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        do {
            if args.isEmpty || args.contains("--test") {
                try runUnitTests()
            }
            if let idx = args.firstIndex(of: "--multi"), idx + 1 < args.count {
                let query = args[(idx + 1)...].joined(separator: " ")
                let multi = MultiSourceMusicClient()
                print("🔍 Multi-source search (all 4 sources): \(query)")
                let outcome = await multi.search(query: query, sourceFilter: "all", limit: 3)
                for c in outcome.candidates {
                    print("  [\(c.source.displayName)] score=\(c.score) id=\(c.trackId) dur=\(Int(c.duration ?? 0))s | \(c.title) — \(c.artist)")
                }
                if !outcome.errors.isEmpty {
                    print("  Partial errors: \(outcome.errors)")
                }
                // Verify live stream extraction for Bilibili, YouTube (VISIONOS HLS), SoundCloud, Audius
                for src in [MusicSource.bilibili, .youtube, .soundcloud, .audius] {
                    if let first = outcome.candidates.first(where: { $0.source == src }) {
                        let stream = try await multi.extractAudioStream(idOrURL: first.trackId, explicitSource: src.rawValue)
                        var probe = URLRequest(url: stream.audioURL)
                        for (k, v) in stream.requestHeaders { probe.setValue(v, forHTTPHeaderField: k) }
                        if stream.mimeType != "application/x-mpegURL" {
                            probe.setValue("bytes=0-2047", forHTTPHeaderField: "Range")
                        }
                        let (bytes, resp) = try await URLSession.shared.data(for: probe)
                        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                        assertTrue((200...206).contains(code) && !bytes.isEmpty, "\(src.displayName) probe")
                        print("  ✅ \(src.displayName) stream verified: ext=\(stream.fileExtension) mime=\(stream.mimeType) HTTP \(code) (\(bytes.count) B)")
                    }
                }
            }
            if let idx = args.firstIndex(of: "--live"), idx + 1 < args.count {
                let query = args[(idx + 1)...].joined(separator: " ")
                let yt = YouTubeClient()
                print("🔍 Live YouTube InnerTube search: \(query)")
                let candidates = try await yt.search(query: query, limit: 5)
                for (i, c) in candidates.enumerated() {
                    print("  [\(i + 1)] score=\(c.score ?? 0) id=\(c.videoId) dur=\(Int(c.duration ?? 0))s | \(c.title) — \(c.channel)")
                }
                if let top = candidates.first {
                    print("🎧 Extracting native .m4a stream for \(top.videoId)...")
                    let stream = try await yt.extractAudioStream(videoIDOrURL: top.videoId)
                    print("  ✅ Extracted itag=\(stream.itag) mime=\(stream.mimeType) ext=\(stream.fileExtension) dur=\(Int(stream.duration))s bytes=\(stream.contentLength ?? -1)")
                    var probe = URLRequest(url: stream.audioURL)
                    probe.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
                    for (k, v) in stream.requestHeaders { probe.setValue(v, forHTTPHeaderField: k) }
                    let (sample, resp) = try await URLSession.shared.data(for: probe)
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    assertTrue((200...206).contains(code) && sample.count > 0, "m4a stream byte fetch")
                    print("  ✅ Verified live .m4a media download: HTTP \(code), fetched \(sample.count) bytes!")
                }
            }
        } catch {
            fputs("❌ ERROR: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
