import Foundation

public enum MusicSourceError: Error, LocalizedError {
    case searchFailed(MusicSource, String)
    case extractionFailed(MusicSource, String)

    public var errorDescription: String? {
        switch self {
        case .searchFailed(let src, let reason):
            return "\(src.displayName) 搜索失败: \(reason)"
        case .extractionFailed(let src, let reason):
            return "\(src.displayName) 音轨提取失败: \(reason)"
        }
    }
}

/// Pure Swift Bilibili music client: domestic China direct access, 192kbps native AAC DASH (.m4a) with zero transcoding.
public actor BilibiliClient {
    private let session: URLSession
    private var didWarmupCookie = false
    private static let browserUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    public init() {
        let cfg = URLSessionConfiguration.default
        cfg.httpCookieAcceptPolicy = .always
        cfg.httpShouldSetCookies = true
        cfg.timeoutIntervalForRequest = 18
        self.session = URLSession(configuration: cfg)
    }

    private func ensureCookie() async {
        guard !didWarmupCookie else { return }
        var req = URLRequest(url: URL(string: "https://www.bilibili.com/")!)
        req.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        _ = try? await session.data(for: req)
        didWarmupCookie = true
    }

    public static func extractBVID(from input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("bili_") {
            let sub = String(trimmed.dropFirst(5))
            if sub.hasPrefix("BV") && sub.count >= 12 { return sub }
        }
        guard let regex = try? NSRegularExpression(pattern: #"(BV[0-9A-Za-z]{10})"#),
              let m = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let range = Range(m.range(at: 1), in: trimmed) else {
            return nil
        }
        return String(trimmed[range])
    }

    public func search(query: String, limit: Int = 6) async throws -> [MusicSearchCandidate] {
        await ensureCookie()
        var comps = URLComponents(string: "https://api.bilibili.com/x/web-interface/search/type")!
        comps.queryItems = [
            URLQueryItem(name: "search_type", value: "video"),
            URLQueryItem(name: "keyword", value: query),
            URLQueryItem(name: "page_size", value: String(max(8, limit)))
        ]
        var req = URLRequest(url: comps.url!)
        req.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")

        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw MusicSourceError.searchFailed(.bilibili, "HTTP \(http.statusCode)")
        }

        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = root["data"] as? [String: Any],
              let items = dataObj["result"] as? [[String: Any]] else {
            throw MusicSourceError.searchFailed(.bilibili, "未找到匹配视频")
        }

        var raw: [MusicSearchCandidate] = []
        for item in items {
            guard let bvid = item["bvid"] as? String, !bvid.isEmpty else { continue }
            let rawTitle = (item["title"] as? String) ?? ""
            let title = Self.stripHTML(rawTitle)
            let author = (item["author"] as? String) ?? "B站UP主"
            let dur = TrackRanker.parseDurationText(item["duration"] as? String)
            var pic = (item["pic"] as? String) ?? ""
            if pic.hasPrefix("//") { pic = "https:\(pic)" }

            let ytEquiv = YouTubeCandidate(
                videoId: "00000000000",
                title: title,
                channel: author,
                duration: dur,
                isLive: false,
                thumbnailURL: pic.isEmpty ? nil : pic
            )
            var score = TrackRanker.score(candidate: ytEquiv, query: query) ?? -20
            let lowTitle = title.lowercased()
            if lowTitle.contains("hi-res") || lowTitle.contains("无损") || lowTitle.contains("纯享") {
                score += 15
            }

            raw.append(MusicSearchCandidate(
                trackId: "bili_\(bvid)",
                sourceId: bvid,
                source: .bilibili,
                title: title,
                artist: author,
                duration: dur,
                thumbnailURL: pic.isEmpty ? nil : pic,
                watchURL: "https://www.bilibili.com/video/\(bvid)",
                score: score
            ))
        }

        guard !raw.isEmpty else {
            throw MusicSourceError.searchFailed(.bilibili, "搜索结果为空")
        }
        return Array(raw.sorted { $0.score > $1.score }.prefix(max(1, min(limit, 10))))
    }

    public func extractAudioStream(bvidOrURL: String) async throws -> ExtractedAudioStream {
        await ensureCookie()
        guard let bvid = Self.extractBVID(from: bvidOrURL) else {
            throw MusicSourceError.extractionFailed(.bilibili, "无效的 B站 BV 号或链接: \(bvidOrURL)")
        }

        // 1. Fetch video metadata + cid
        var viewReq = URLRequest(url: URL(string: "https://api.bilibili.com/x/web-interface/view?bvid=\(bvid)")!)
        viewReq.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        viewReq.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        let (viewData, _) = try await session.data(for: viewReq)
        guard let viewRoot = try JSONSerialization.jsonObject(with: viewData) as? [String: Any],
              let viewInfo = viewRoot["data"] as? [String: Any],
              let cid = viewInfo["cid"] as? Int else {
            throw MusicSourceError.extractionFailed(.bilibili, "无法获取视频信息 (\(bvid))")
        }

        let title = (viewInfo["title"] as? String) ?? bvid
        let owner = ((viewInfo["owner"] as? [String: Any])?["name"] as? String) ?? "B站"
        let duration = TimeInterval((viewInfo["duration"] as? Int) ?? 0)
        var picStr = (viewInfo["pic"] as? String) ?? ""
        if picStr.hasPrefix("http://") { picStr = picStr.replacingOccurrences(of: "http://", with: "https://") }
        let thumbURL = URL(string: picStr)

        // 2. Fetch DASH audio stream
        var playReq = URLRequest(url: URL(string: "https://api.bilibili.com/x/player/playurl?bvid=\(bvid)&cid=\(cid)&fnval=16")!)
        playReq.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        playReq.setValue("https://www.bilibili.com/video/\(bvid)", forHTTPHeaderField: "Referer")
        let (playData, _) = try await session.data(for: playReq)
        guard let playRoot = try JSONSerialization.jsonObject(with: playData) as? [String: Any],
              let playInfo = playRoot["data"] as? [String: Any],
              let dash = playInfo["dash"] as? [String: Any],
              let audios = dash["audio"] as? [[String: Any]],
              !audios.isEmpty else {
            throw MusicSourceError.extractionFailed(.bilibili, "未获取到 DASH 音频流")
        }

        // Prefer highest bandwidth AAC stream (usually 30280 ~192kbps mp4a.40.2)
        let best = audios.max { (($0["bandwidth"] as? Int) ?? 0) < (($1["bandwidth"] as? Int) ?? 0) }!
        let urlStr = (best["baseUrl"] as? String) ?? (best["base_url"] as? String) ?? ""
        guard let audioURL = URL(string: urlStr) else {
            throw MusicSourceError.extractionFailed(.bilibili, "DASH 音频链接为空")
        }

        return ExtractedAudioStream(
            videoId: "bili_\(bvid)",
            title: title,
            author: owner,
            duration: duration,
            audioURL: audioURL,
            mimeType: (best["mimeType"] as? String) ?? "audio/mp4",
            itag: (best["id"] as? Int) ?? 30280,
            fileExtension: "m4a",
            contentLength: nil,
            thumbnailURL: thumbURL,
            requestHeaders: [
                "User-Agent": Self.browserUA,
                "Referer": "https://www.bilibili.com/video/\(bvid)"
            ]
        )
    }

    private static func stripHTML(_ raw: String) -> String {
        let stripped = raw.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        return stripped
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
