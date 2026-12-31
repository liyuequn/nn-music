import Foundation

public enum YouTubeClientError: Error, LocalizedError {
    case invalidVideoID(String)
    case httpError(Int, String)
    case noSearchResults
    case noPlayableAudioStream(String)
    case unplayable(String)

    public var errorDescription: String? {
        switch self {
        case .invalidVideoID(let v):
            return "无效的 YouTube 视频链接或 ID: \(v)"
        case .httpError(let code, let detail):
            return "YouTube 请求失败 (HTTP \(code)): \(detail)"
        case .noSearchResults:
            return "未在 YouTube 找到匹配的音乐结果"
        case .noPlayableAudioStream(let reason):
            return "未能提取到可直接播放的音轨: \(reason)"
        case .unplayable(let reason):
            return "该视频当前无法播放: \(reason)"
        }
    }
}

/// Pure Swift YouTube InnerTube client using VISIONOS HLS audio extraction (bypasses 403 on ANDROID_VR/IOS).
public final class YouTubeClient: Sendable {
    private let session: URLSession
    private static let safariUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    public init(session: URLSession = .shared) {
        self.session = session
    }

    // MARK: - Search via InnerTube WEB client

    public func search(query: String, limit: Int = 6) async throws -> [YouTubeCandidate] {
        let endpoint = URL(string: "https://www.youtube.com/youtubei/v1/search?prettyPrint=false")!
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 18
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.safariUA, forHTTPHeaderField: "User-Agent")
        request.setValue("1", forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue("2.20241126.01.00", forHTTPHeaderField: "X-YouTube-Client-Version")

        let payload: [String: Any] = [
            "context": [
                "client": [
                    "clientName": "WEB",
                    "clientVersion": "2.20241126.01.00",
                    "hl": "zh-CN",
                    "gl": "US"
                ]
            ],
            "query": query
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw YouTubeClientError.httpError(http.statusCode, String(body.prefix(240)))
        }

        let json = try JSONSerialization.jsonObject(with: data)
        var rawCandidates: [YouTubeCandidate] = []
        var seenIds = Set<String>()
        collectVideoRenderers(in: json, seen: &seenIds, out: &rawCandidates)

        guard !rawCandidates.isEmpty else {
            throw YouTubeClientError.noSearchResults
        }

        let ranked = TrackRanker.rankCandidates(rawCandidates, query: query)
        return Array(ranked.prefix(max(1, min(limit, 10))))
    }

    // MARK: - Audio Stream Extraction via VISIONOS (HLS audio primary, direct m4a fallback)

    public func extractAudioStream(videoIDOrURL: String) async throws -> ExtractedAudioStream {
        guard let videoId = TrackRanker.extractVideoID(from: videoIDOrURL) else {
            throw YouTubeClientError.invalidVideoID(videoIDOrURL)
        }

        let bootstrap = try await fetchWatchBootstrap(videoId: videoId)
        return try await fetchVisionOSStream(videoId: videoId, bootstrap: bootstrap)
    }

    private struct WatchBootstrap {
        let apiKey: String?
        let visitorData: String?
    }

    private func fetchWatchBootstrap(videoId: String) async throws -> WatchBootstrap {
        let watchURL = URL(string: "https://www.youtube.com/watch?v=\(videoId)")!
        var req = URLRequest(url: watchURL)
        req.timeoutInterval = 15
        req.setValue(Self.safariUA, forHTTPHeaderField: "User-Agent")
        let (data, _) = try await session.data(for: req)
        let html = String(data: data, encoding: .utf8) ?? ""
        let apiKey = firstRegexCapture(pattern: #""INNERTUBE_API_KEY":"([^"]+)""#, in: html)
        let visitorData = firstRegexCapture(pattern: #""VISITOR_DATA":"([^"]+)""#, in: html)
        return WatchBootstrap(apiKey: apiKey, visitorData: visitorData)
    }

    private func fetchVisionOSStream(videoId: String, bootstrap: WatchBootstrap) async throws -> ExtractedAudioStream {
        let endpoint = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 18
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.safariUA, forHTTPHeaderField: "User-Agent")
        request.setValue("101", forHTTPHeaderField: "X-Youtube-Client-Name")
        request.setValue("1.02", forHTTPHeaderField: "X-Youtube-Client-Version")
        request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        if let visitor = bootstrap.visitorData, !visitor.isEmpty {
            request.setValue(visitor, forHTTPHeaderField: "X-Goog-Visitor-Id")
        }

        var clientObj: [String: Any] = [
            "clientName": "VISIONOS",
            "clientVersion": "1.02",
            "deviceMake": "Apple",
            "deviceModel": "RealityDevice17,1",
            "userAgent": Self.safariUA,
            "osName": "visionOS",
            "osVersion": "26.5.23O471",
            "hl": "en",
            "timeZone": "UTC",
            "utcOffsetMinutes": 0
        ]
        if let visitor = bootstrap.visitorData, !visitor.isEmpty {
            clientObj["visitorData"] = visitor
        }

        let payload: [String: Any] = [
            "videoId": videoId,
            "contentCheckOk": true,
            "racyCheckOk": true,
            "context": ["client": clientObj]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw YouTubeClientError.httpError(http.statusCode, String(text.prefix(200)))
        }

        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw YouTubeClientError.noPlayableAudioStream("无效的 JSON 响应")
        }

        if let playability = root["playabilityStatus"] as? [String: Any],
           let status = playability["status"] as? String,
           status != "OK" {
            let reason = (playability["reason"] as? String) ?? status
            throw YouTubeClientError.unplayable(reason)
        }

        let details = root["videoDetails"] as? [String: Any] ?? [:]
        let title = (details["title"] as? String) ?? videoId
        let author = (details["author"] as? String) ?? "Unknown Artist"
        let duration = TimeInterval(Int(details["lengthSeconds"] as? String ?? "") ?? 0)
        let thumbURL = extractBestThumbnailURL(from: details["thumbnail"] as? [String: Any])

        guard let streamingData = root["streamingData"] as? [String: Any] else {
            throw YouTubeClientError.noPlayableAudioStream("缺少 streamingData")
        }

        let dlHeaders = ["User-Agent": Self.safariUA]

        // 1. Primary: VISIONOS HLS audio-only playlist (zero 403, fast parallel segment download -> native .aac)
        if let hlsStr = streamingData["hlsManifestUrl"] as? String,
           let masterURL = URL(string: hlsStr),
           let audioPlaylistURL = try? await resolveBestHLSAudioPlaylist(masterURL: masterURL, headers: dlHeaders) {
            return ExtractedAudioStream(
                videoId: videoId,
                title: title,
                author: author,
                duration: duration,
                audioURL: audioPlaylistURL,
                mimeType: "application/x-mpegURL",
                itag: 234,
                fileExtension: "aac",
                contentLength: nil,
                thumbnailURL: thumbURL,
                requestHeaders: dlHeaders
            )
        }

        // 2. Fallback: direct audio/mp4 adaptive format
        let adaptiveFormats = (streamingData["adaptiveFormats"] as? [[String: Any]]) ?? []
        let audioCandidates = adaptiveFormats.filter { fmt in
            guard let mime = fmt["mimeType"] as? String,
                  let urlStr = fmt["url"] as? String,
                  !urlStr.isEmpty else { return false }
            return mime.lowercased().hasPrefix("audio/mp4")
        }

        if let fmt = audioCandidates.first(where: { ($0["itag"] as? Int) == 140 }) ?? audioCandidates.first,
           let urlStr = fmt["url"] as? String,
           let streamURL = URL(string: urlStr) {
            return ExtractedAudioStream(
                videoId: videoId,
                title: title,
                author: author,
                duration: duration,
                audioURL: streamURL,
                mimeType: (fmt["mimeType"] as? String) ?? "audio/mp4",
                itag: (fmt["itag"] as? Int) ?? 140,
                fileExtension: "m4a",
                contentLength: Int64(fmt["contentLength"] as? String ?? ""),
                thumbnailURL: thumbURL,
                requestHeaders: dlHeaders
            )
        }

        throw YouTubeClientError.noPlayableAudioStream("VISIONOS 未返回可用音频流")
    }

    private func resolveBestHLSAudioPlaylist(masterURL: URL, headers: [String: String]) async throws -> URL? {
        var req = URLRequest(url: masterURL)
        req.timeoutInterval = 15
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            return nil
        }
        let text = String(data: data, encoding: .utf8) ?? ""
        let audioLines = text.components(separatedBy: .newlines).filter { $0.contains("TYPE=AUDIO") }
        // YouTube lists audio renditions in ascending quality (233 low -> 234 high); pick the last / highest
        for line in audioLines.reversed() {
            if let uri = firstRegexCapture(pattern: #"URI="([^"]+)""#, in: line),
               let resolved = URL(string: uri, relativeTo: masterURL)?.absoluteURL {
                return resolved
            }
        }
        return nil
    }

    private func firstRegexCapture(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range])
    }

    // MARK: - JSON Traversal Helpers

    private func collectVideoRenderers(
        in node: Any,
        seen: inout Set<String>,
        out: inout [YouTubeCandidate]
    ) {
        if let dict = node as? [String: Any] {
            for key in ["videoRenderer", "compactVideoRenderer", "videoWithContextRenderer"] {
                if let renderer = dict[key] as? [String: Any],
                   let candidate = parseVideoRenderer(renderer),
                   !seen.contains(candidate.videoId) {
                    seen.insert(candidate.videoId)
                    out.append(candidate)
                    return
                }
            }
            for value in dict.values {
                collectVideoRenderers(in: value, seen: &seen, out: &out)
            }
        } else if let array = node as? [Any] {
            for element in array {
                collectVideoRenderers(in: element, seen: &seen, out: &out)
            }
        }
    }

    private func parseVideoRenderer(_ dict: [String: Any]) -> YouTubeCandidate? {
        guard let videoId = dict["videoId"] as? String,
              TrackRanker.isValidVideoID(videoId) else { return nil }

        let title = readYouTubeText(dict["title"]).isEmpty
            ? readYouTubeText(dict["headline"])
            : readYouTubeText(dict["title"])
        guard !title.isEmpty else { return nil }

        let channel = readYouTubeText(dict["ownerText"]).isEmpty
            ? (readYouTubeText(dict["longBylineText"]).isEmpty ? readYouTubeText(dict["shortBylineText"]) : readYouTubeText(dict["longBylineText"]))
            : readYouTubeText(dict["ownerText"])

        let lengthStr = readYouTubeText(dict["lengthText"])
        let duration = TrackRanker.parseDurationText(lengthStr)

        var isLive = false
        if let badges = dict["badges"] as? [[String: Any]] {
            for badge in badges {
                let style = (badge["metadataBadgeRenderer"] as? [String: Any])?["style"] as? String ?? ""
                let label = ((badge["metadataBadgeRenderer"] as? [String: Any])?["label"] as? String ?? "").lowercased()
                if style.contains("LIVE") || label == "live" || label == "直播" {
                    isLive = true
                }
            }
        }
        if duration == nil && lengthStr.isEmpty {
            if let upcoming = dict["upcomingEventData"], !(upcoming is NSNull) {
                isLive = true
            }
        }

        let thumbURL = extractBestThumbnailURL(from: dict["thumbnail"] as? [String: Any])?.absoluteString

        return YouTubeCandidate(
            videoId: videoId,
            title: title,
            channel: channel,
            duration: duration,
            isLive: isLive,
            thumbnailURL: thumbURL
        )
    }

    private func readYouTubeText(_ obj: Any?) -> String {
        guard let dict = obj as? [String: Any] else { return "" }
        if let simple = dict["simpleText"] as? String {
            return simple
        }
        if let runs = dict["runs"] as? [[String: Any]] {
            return runs.compactMap { $0["text"] as? String }.joined()
        }
        return ""
    }

    private func extractBestThumbnailURL(from thumbObj: [String: Any]?) -> URL? {
        guard let thumbs = thumbObj?["thumbnails"] as? [[String: Any]] else { return nil }
        let best = thumbs.max { (($0["width"] as? Int) ?? 0) < (($1["width"] as? Int) ?? 0) }
        guard let raw = best?["url"] as? String else { return nil }
        let normalized = raw.hasPrefix("//") ? "https:\(raw)" : raw
        return URL(string: normalized)
    }
}
