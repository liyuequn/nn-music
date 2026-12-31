import Foundation

/// Pure Swift Audius open-protocol music client (official public API, direct MP3 stream, zero DRM/login).
public final class AudiusClient: Sendable {
    private let session: URLSession
    private static let baseURL = "https://discoveryprovider.audius.co/v1"
    private static let appName = "NiuNiuMusic"

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func search(query: String, limit: Int = 6) async throws -> [MusicSearchCandidate] {
        var comps = URLComponents(string: "\(Self.baseURL)/tracks/search")!
        comps.queryItems = [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "app_name", value: Self.appName),
            URLQueryItem(name: "limit", value: String(max(1, min(limit, 10))))
        ]
        var req = URLRequest(url: comps.url!)
        req.timeoutInterval = 15
        req.setValue("NiuNiuMusic/0.3", forHTTPHeaderField: "User-Agent")

        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw MusicSourceError.searchFailed(.audius, "HTTP \(http.statusCode)")
        }

        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["data"] as? [[String: Any]],
              !items.isEmpty else {
            throw MusicSourceError.searchFailed(.audius, "未找到匹配曲目")
        }

        var out: [MusicSearchCandidate] = []
        for item in items {
            guard let id = item["id"] as? String, !id.isEmpty,
                  let title = item["title"] as? String else { continue }
            let artist = ((item["user"] as? [String: Any])?["name"] as? String) ?? "Audius Artist"
            let duration = TimeInterval((item["duration"] as? Int) ?? 0)
            let artwork = (item["artwork"] as? [String: Any])
            let cover = (artwork?["480x480"] as? String) ?? (artwork?["150x150"] as? String)
            let permalink = (item["permalink"] as? String).map { "https://audius.co\($0)" } ?? "https://audius.co"

            let ytEquiv = YouTubeCandidate(videoId: "00000000000", title: title, channel: artist, duration: duration)
            let score = TrackRanker.score(candidate: ytEquiv, query: query) ?? -15

            out.append(MusicSearchCandidate(
                trackId: "aud_\(id)",
                sourceId: id,
                source: .audius,
                title: title,
                artist: artist,
                duration: duration,
                thumbnailURL: cover,
                watchURL: permalink,
                score: score
            ))
        }
        return out.sorted { $0.score > $1.score }
    }

    public func extractAudioStream(trackId: String) async throws -> ExtractedAudioStream {
        let rawId = trackId.hasPrefix("aud_") ? String(trackId.dropFirst(4)) : trackId
        let metaURL = URL(string: "\(Self.baseURL)/tracks/\(rawId)?app_name=\(Self.appName)")!
        var req = URLRequest(url: metaURL)
        req.timeoutInterval = 15
        let (data, _) = try await session.data(for: req)
        let item = ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [String: Any]) ?? [:]

        let title = (item["title"] as? String) ?? rawId
        let artist = ((item["user"] as? [String: Any])?["name"] as? String) ?? "Audius"
        let duration = TimeInterval((item["duration"] as? Int) ?? 0)
        let artwork = item["artwork"] as? [String: Any]
        let coverStr = (artwork?["480x480"] as? String) ?? (artwork?["150x150"] as? String)
        let streamURL = URL(string: "\(Self.baseURL)/tracks/\(rawId)/stream?app_name=\(Self.appName)")!

        return ExtractedAudioStream(
            videoId: "aud_\(rawId)",
            title: title,
            author: artist,
            duration: duration,
            audioURL: streamURL,
            mimeType: "audio/mpeg",
            itag: 0,
            fileExtension: "mp3",
            contentLength: nil,
            thumbnailURL: coverStr.flatMap(URL.init(string:)),
            requestHeaders: ["User-Agent": "NiuNiuMusic/0.3"]
        )
    }
}
