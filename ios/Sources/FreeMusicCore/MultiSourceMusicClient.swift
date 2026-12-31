import Foundation

/// Unified multi-source search & audio stream extraction across Bilibili, YouTube, SoundCloud, and Audius.
public final class MultiSourceMusicClient: Sendable {
    public let youtube = YouTubeClient()
    public let bilibili = BilibiliClient()
    public let soundcloud = SoundCloudClient()
    public let audius = AudiusClient()

    public init() {}

    public func search(
        query: String,
        sourceFilter: String = "auto",
        limit: Int = 6
    ) async -> (candidates: [MusicSearchCandidate], errors: [String]) {
        let targets: [MusicSource]
        switch sourceFilter.lowercased() {
        case "bilibili", "b站", "bili":
            targets = [.bilibili]
        case "youtube", "yt":
            targets = [.youtube]
        case "soundcloud", "sc":
            targets = [.soundcloud]
        case "audius":
            targets = [.audius]
        case "all":
            targets = [.bilibili, .youtube, .soundcloud, .audius]
        default:
            // "auto": query Bilibili (domestic fast 192k) + YouTube in parallel!
            targets = [.bilibili, .youtube]
        }

        let perSource = targets.count == 1 ? limit : max(4, (limit + 1) / 2 + 1)
        var allCandidates: [MusicSearchCandidate] = []
        var errors: [String] = []

        await withTaskGroup(of: (MusicSource, Result<[MusicSearchCandidate], Error>).self) { group in
            for src in targets {
                group.addTask {
                    do {
                        let list = try await self.searchSingle(source: src, query: query, limit: perSource)
                        return (src, .success(list))
                    } catch {
                        return (src, .failure(error))
                    }
                }
            }
            for await (src, result) in group {
                switch result {
                case .success(let list):
                    allCandidates.append(contentsOf: list)
                case .failure(let err):
                    errors.append("\(src.displayName): \(err.localizedDescription)")
                }
            }
        }

        // Sort descending by score; prefer Bilibili slightly on ties for domestic speed & 192k quality
        let sorted = allCandidates.sorted { a, b in
            if a.score != b.score { return a.score > b.score }
            return a.source == .bilibili && b.source != .bilibili
        }
        return (Array(sorted.prefix(max(1, min(limit * 2, 14)))), errors)
    }

    private func searchSingle(source: MusicSource, query: String, limit: Int) async throws -> [MusicSearchCandidate] {
        switch source {
        case .bilibili:
            return try await bilibili.search(query: query, limit: limit)
        case .youtube:
            let yt = try await youtube.search(query: query, limit: limit)
            return yt.map { c in
                MusicSearchCandidate(
                    trackId: c.videoId,
                    sourceId: c.videoId,
                    source: .youtube,
                    title: c.title,
                    artist: c.channel,
                    duration: c.duration,
                    thumbnailURL: c.thumbnailURL,
                    watchURL: c.watchURL,
                    score: c.score ?? 0
                )
            }
        case .soundcloud:
            return try await soundcloud.search(query: query, limit: limit)
        case .audius:
            return try await audius.search(query: query, limit: limit)
        }
    }

    /// Detects source from explicit source parameter, trackId prefix (bili_/sc_/aud_), or full URL,
    /// and extracts a directly downloadable audio stream.
    public func extractAudioStream(idOrURL: String, explicitSource: String? = nil) async throws -> ExtractedAudioStream {
        let trimmed = idOrURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = detectSource(idOrURL: trimmed, explicitSource: explicitSource)

        switch source {
        case .bilibili:
            return try await bilibili.extractAudioStream(bvidOrURL: trimmed)
        case .youtube:
            return try await youtube.extractAudioStream(videoIDOrURL: trimmed)
        case .soundcloud:
            return try await soundcloud.extractAudioStream(trackId: trimmed)
        case .audius:
            return try await audius.extractAudioStream(trackId: trimmed)
        }
    }

    public func detectSource(idOrURL: String, explicitSource: String? = nil) -> MusicSource {
        if let exp = explicitSource?.lowercased() {
            if exp == "bilibili" || exp == "b站" || exp == "bili" { return .bilibili }
            if exp == "youtube" || exp == "yt" { return .youtube }
            if exp == "soundcloud" || exp == "sc" { return .soundcloud }
            if exp == "audius" { return .audius }
        }
        if idOrURL.hasPrefix("bili_") || idOrURL.contains("bilibili.com") || BilibiliClient.extractBVID(from: idOrURL) != nil {
            return .bilibili
        }
        if idOrURL.hasPrefix("sc_") || idOrURL.contains("soundcloud.com") {
            return .soundcloud
        }
        if idOrURL.hasPrefix("aud_") || idOrURL.contains("audius.co") {
            return .audius
        }
        return .youtube
    }
}
