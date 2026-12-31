import XCTest
@testable import FreeMusicCore

final class FreeMusicCoreTests: XCTestCase {
    func testTraditionalToSimplifiedNormalization() {
        XCTAssertEqual(TrackRanker.normalize("劉德華 - 男兒志 (Official MV)"), "刘德华男儿志officialmv")
        XCTAssertEqual(TrackRanker.normalize("周杰倫 晴天"), "周杰伦晴天")
    }

    func testVideoIDExtraction() {
        XCTAssertEqual(TrackRanker.extractVideoID(from: "DYptgVvkVLQ"), "DYptgVvkVLQ")
        XCTAssertEqual(TrackRanker.extractVideoID(from: "https://www.youtube.com/watch?v=DYptgVvkVLQ&t=12s"), "DYptgVvkVLQ")
        XCTAssertEqual(TrackRanker.extractVideoID(from: "https://youtu.be/DYptgVvkVLQ"), "DYptgVvkVLQ")
        XCTAssertEqual(TrackRanker.extractVideoID(from: "https://music.youtube.com/watch?v=DYptgVvkVLQ"), "DYptgVvkVLQ")
        XCTAssertEqual(TrackRanker.extractVideoID(from: "https://www.youtube.com/shorts/DYptgVvkVLQ"), "DYptgVvkVLQ")
        XCTAssertNil(TrackRanker.extractVideoID(from: "https://example.com/watch?v=DYptgVvkVLQ"))
    }

    func testTrackRankingPrefersOfficialOriginalOverLiveAndCover() {
        let live = YouTubeCandidate(
            videoId: "AAAAAAAAAAA",
            title: "劉德華 - 男兒志 紅館演唱會 Live",
            channel: "Fan Channel",
            duration: 260,
            isLive: false
        )
        let cover = YouTubeCandidate(
            videoId: "BBBBBBBBBBB",
            title: "男兒志 劉德華 翻唱 Cover",
            channel: "Guitar Covers",
            duration: 230,
            isLive: false
        )
        let official = YouTubeCandidate(
            videoId: "DYptgVvkVLQ",
            title: "劉德華 - 男兒志 Official Music Video",
            channel: "劉德華 Andy Lau 官方頻道",
            duration: 245,
            isLive: false
        )
        let liveStream = YouTubeCandidate(
            videoId: "CCCCCCCCCCC",
            title: "劉德華 男兒志 24/7 直播",
            channel: "Music Radio",
            duration: nil,
            isLive: true
        )

        let ranked = TrackRanker.rankCandidates([live, cover, official, liveStream], query: "刘德华 男儿志")
        XCTAssertEqual(ranked.count, 3)
        XCTAssertEqual(ranked.first?.videoId, "DYptgVvkVLQ")
        XCTAssertGreaterThan(ranked[0].score ?? 0, ranked[1].score ?? 0)
    }

    func testLibraryRepositoryPersistenceAndPlaylistManagement() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("freemusic-test-\(UUID().uuidString)", isDirectory: true)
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

        // Reload from disk to verify persistence
        let reloaded = try LibraryRepository(baseDirectory: tmpDir)
        XCTAssertEqual(reloaded.allTracks().count, 1)
        XCTAssertEqual(reloaded.searchTracks(query: "劉德華 男兒志").first?.videoId, "DYptgVvkVLQ")
        XCTAssertEqual(reloaded.tracks(inPlaylistName: "粤语经典").count, 1)
        XCTAssertEqual(reloaded.totalStorageBytes(), 3_800_000)

        XCTAssertTrue(try reloaded.removeTrack(videoId: "DYptgVvkVLQ"))
        XCTAssertTrue(reloaded.allTracks().isEmpty)
        XCTAssertTrue(reloaded.tracks(inPlaylistName: "粤语经典").isEmpty)
    }
}
