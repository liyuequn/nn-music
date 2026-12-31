import Foundation

/// Pure Swift SoundCloud music client with automatic public client_id discovery.
public actor SoundCloudClient {
    private let session: URLSession
    private var cachedClientId: String?
    private static let browserUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    public init(session: URLSession = .shared) {
        self.session = session
    }

    private func resolveClientId() async throws -> String {
        if let existing = cachedClientId { return existing }

        var homeReq = URLRequest(url: URL(string: "https://soundcloud.com")!)
        homeReq.timeoutInterval = 15
        homeReq.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        let (homeData, _) = try await session.data(for: homeReq)
        let html = String(data: homeData, encoding: .utf8) ?? ""

        let scriptRegex = try NSRegularExpression(pattern: #"https://a-v2\.sndcdn\.com/assets/[^"]+\.js"#)
        let matches = scriptRegex.matches(in: html, range: NSRange(html.startIndex..., in: html))
        let scriptURLs = matches.compactMap { m -> String? in
            guard let r = Range(m.range, in: html) else { return nil }
            return String(html[r])
        }

        let cidRegex = try NSRegularExpression(pattern: #"client_id:"([A-Za-z0-9]{20,40})""#)
        for urlStr in scriptURLs.suffix(5).reversed() {
            guard let u = URL(string: urlStr) else { continue }
            var req = URLRequest(url: u)
            req.timeoutInterval = 12
            req.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
            guard let (jsData, _) = try? await session.data(for: req),
                  let js = String(data: jsData, encoding: .utf8),
                  let m = cidRegex.firstMatch(in: js, range: NSRange(js.startIndex..., in: js)),
                  let r = Range(m.range(at: 1), in: js) else { continue }
            let cid = String(js[r])
            cachedClientId = cid
            return cid
        }
        throw MusicSourceError.searchFailed(.soundcloud, "无法获取 SoundCloud 公开 client_id")
    }

    public func search(query: String, limit: Int = 6) async throws -> [MusicSearchCandidate] {
        let cid = try await resolveClientId()
        var comps = URLComponents(string: "https://api-v2.soundcloud.com/search/tracks")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "client_id", value: cid),
            URLQueryItem(name: "limit", value: String(max(8, limit)))
        ]
        var req = URLRequest(url: comps.url!)
        req.timeoutInterval = 15
        req.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")

        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            cachedClientId = nil
            throw MusicSourceError.searchFailed(.soundcloud, "HTTP \(http.statusCode)")
        }

        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let collection = root["collection"] as? [[String: Any]] else {
            throw MusicSourceError.searchFailed(.soundcloud, "搜索结果为空")
        }

        var out: [MusicSearchCandidate] = []
        for item in collection {
            guard let idNum = item["id"] as? Int else { continue }
            // Skip 30s Go+ preview snippets
            let policy = (item["policy"] as? String) ?? ""
            if policy == "SNIP" { continue }

            let title = (item["title"] as? String) ?? ""
            guard !title.isEmpty else { continue }
            let user = ((item["user"] as? [String: Any])?["username"] as? String) ?? "SoundCloud"
            let durMs = (item["duration"] as? Int) ?? 0
            let durSec = TimeInterval(durMs) / 1000.0
            if durSec < 45 { continue }

            let rawArt = (item["artwork_url"] as? String) ?? ((item["user"] as? [String: Any])?["avatar_url"] as? String)
            let hiArt = rawArt?.replacingOccurrences(of: "-large", with: "-t500x500")
            let permalink = (item["permalink_url"] as? String) ?? "https://soundcloud.com"

            let ytEquiv = YouTubeCandidate(videoId: "00000000000", title: title, channel: user, duration: durSec)
            let score = TrackRanker.score(candidate: ytEquiv, query: query) ?? -10

            out.append(MusicSearchCandidate(
                trackId: "sc_\(idNum)",
                sourceId: String(idNum),
                source: .soundcloud,
                title: title,
                artist: user,
                duration: durSec,
                thumbnailURL: hiArt,
                watchURL: permalink,
                score: score
            ))
        }

        guard !out.isEmpty else {
            throw MusicSourceError.searchFailed(.soundcloud, "没有找到完整版音频")
        }
        return Array(out.sorted { $0.score > $1.score }.prefix(max(1, min(limit, 10))))
    }

    public func extractAudioStream(trackId: String) async throws -> ExtractedAudioStream {
        let cid = try await resolveClientId()
        let rawId = trackId.hasPrefix("sc_") ? String(trackId.dropFirst(3)) : trackId

        let infoURL = URL(string: "https://api-v2.soundcloud.com/tracks/\(rawId)?client_id=\(cid)")!
        var req = URLRequest(url: infoURL)
        req.timeoutInterval = 15
        req.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        let (data, _) = try await session.data(for: req)
        guard let item = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let media = item["media"] as? [String: Any],
              let transcodings = media["transcodings"] as? [[String: Any]] else {
            throw MusicSourceError.extractionFailed(.soundcloud, "未找到可用流信息")
        }

        let title = (item["title"] as? String) ?? rawId
        let artist = ((item["user"] as? [String: Any])?["username"] as? String) ?? "SoundCloud"
        let duration = TimeInterval((item["duration"] as? Int) ?? 0) / 1000.0
        let rawArt = (item["artwork_url"] as? String)?.replacingOccurrences(of: "-large", with: "-t500x500")
        let thumbURL = rawArt.flatMap(URL.init(string:))

        // Prefer direct progressive MP3, fallback to HLS MP3/AAC
        let progressive = transcodings.first { t in
            let proto = ((t["format"] as? [String: Any])?["protocol"] as? String) ?? ""
            return proto == "progressive"
        }
        let hls = transcodings.first { t in
            let proto = ((t["format"] as? [String: Any])?["protocol"] as? String) ?? ""
            let mime = ((t["format"] as? [String: Any])?["mime_type"] as? String) ?? ""
            return proto == "hls" && (mime.contains("mpeg") || mime.contains("mp4"))
        }

        guard let chosen = progressive ?? hls,
              let transcodeURLStr = chosen["url"] as? String else {
            throw MusicSourceError.extractionFailed(.soundcloud, "没有兼容的 MP3/AAC 流")
        }

        let sep = transcodeURLStr.contains("?") ? "&" : "?"
        guard let resolveURL = URL(string: "\(transcodeURLStr)\(sep)client_id=\(cid)") else {
            throw MusicSourceError.extractionFailed(.soundcloud, "流地址格式错误")
        }
        var rReq = URLRequest(url: resolveURL)
        rReq.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        let (rData, _) = try await session.data(for: rReq)
        guard let rObj = try JSONSerialization.jsonObject(with: rData) as? [String: Any],
              let finalURLStr = rObj["url"] as? String,
              let finalURL = URL(string: finalURLStr) else {
            throw MusicSourceError.extractionFailed(.soundcloud, "未能解析最终音频直链")
        }

        let isHLS = (((chosen["format"] as? [String: Any])?["protocol"] as? String) == "hls")
        let fmtMime = ((chosen["format"] as? [String: Any])?["mime_type"] as? String) ?? "audio/mpeg"
        let ext = fmtMime.contains("mp4") ? "m4a" : "mp3"

        return ExtractedAudioStream(
            videoId: "sc_\(rawId)",
            title: title,
            author: artist,
            duration: duration,
            audioURL: finalURL,
            mimeType: isHLS ? "application/x-mpegURL" : fmtMime,
            itag: 0,
            fileExtension: ext,
            contentLength: nil,
            thumbnailURL: thumbURL,
            requestHeaders: ["User-Agent": Self.browserUA]
        )
    }
}
