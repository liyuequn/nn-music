import Foundation

public enum LRCParser {
    private static let timestampRegex = try! NSRegularExpression(
        pattern: #"\[(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?\]"#
    )
    private static let metaTagRegex = try! NSRegularExpression(
        pattern: #"^\[(ti|ar|al|by|offset|re|ve):.*\]$"#,
        options: .caseInsensitive
    )

    public static func parse(_ raw: String) -> [LyricLine] {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let rawLines = normalized.components(separatedBy: "\n")

        var timedEntries: [(TimeInterval, String)] = []
        var plainEntries: [String] = []

        for line in rawLines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            let nsRange = NSRange(trimmed.startIndex..., in: trimmed)
            if metaTagRegex.firstMatch(in: trimmed, range: nsRange) != nil {
                continue
            }

            let matches = timestampRegex.matches(in: trimmed, range: nsRange)
            if !matches.isEmpty {
                let text = timestampRegex
                    .stringByReplacingMatches(in: trimmed, range: nsRange, withTemplate: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty { continue }

                for m in matches {
                    guard let minR = Range(m.range(at: 1), in: trimmed),
                          let secR = Range(m.range(at: 2), in: trimmed),
                          let minutes = Double(trimmed[minR]),
                          let seconds = Double(trimmed[secR]) else { continue }
                    var frac: Double = 0
                    if m.range(at: 3).location != NSNotFound,
                       let fracR = Range(m.range(at: 3), in: trimmed) {
                        let fracStr = String(trimmed[fracR])
                        if let val = Double(fracStr) {
                            frac = fracStr.count == 3 ? val / 1000.0 : (fracStr.count == 2 ? val / 100.0 : val / 10.0)
                        }
                    }
                    timedEntries.append((minutes * 60.0 + seconds + frac, text))
                }
            } else {
                plainEntries.append(trimmed)
            }
        }

        if !timedEntries.isEmpty {
            timedEntries.sort { $0.0 < $1.0 }
            return timedEntries.enumerated().map { idx, item in
                LyricLine(id: idx, time: item.0, text: item.1)
            }
        }

        return plainEntries.enumerated().map { idx, text in
            LyricLine(id: idx, time: nil, text: text)
        }
    }

    public static func activeLineIndex(in lines: [LyricLine], at currentTime: TimeInterval) -> Int? {
        var active: Int?
        for (idx, line) in lines.enumerated() {
            guard let t = line.time else { continue }
            if t <= currentTime + 0.15 {
                active = idx
            } else {
                break
            }
        }
        return active
    }
}

public struct FetchedLyrics: Sendable {
    public let content: String
    public let isSynced: Bool
    public let source: String

    public init(content: String, isSynced: Bool, source: String) {
        self.content = content
        self.isSynced = isSynced
        self.source = source
    }
}

/// Fetches synchronized LRC (or fallback plain) lyrics from LRCLIB (free, open, no API key required).
public final class LyricsService: Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func fetchLyrics(title: String, artist: String, duration: TimeInterval) async -> FetchedLyrics? {
        let cleanTitle = stripDecorators(title)
        let cleanArtist = primaryArtist(artist)

        // 1. Exact lookup via /api/get
        if let exact = await queryGet(title: cleanTitle, artist: cleanArtist, duration: duration) {
            return exact
        }

        // 2. Search via /api/search with title + artist
        if let searched = await querySearch(query: "\(cleanTitle) \(cleanArtist)", targetTitle: cleanTitle, targetDuration: duration) {
            return searched
        }

        // 3. Fallback search with title only
        if !cleanArtist.isEmpty,
           let byTitle = await querySearch(query: cleanTitle, targetTitle: cleanTitle, targetDuration: duration) {
            return byTitle
        }

        return nil
    }

    private func queryGet(title: String, artist: String, duration: TimeInterval) async -> FetchedLyrics? {
        var comps = URLComponents(string: "https://lrclib.net/api/get")!
        var items = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist)
        ]
        if duration > 10 {
            items.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded()))))
        }
        comps.queryItems = items
        guard let url = comps.url else { return nil }

        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.setValue("NiuNiuMusic/0.2 (iOS)", forHTTPHeaderField: "User-Agent")

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        if let synced = obj["syncedLyrics"] as? String, !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return FetchedLyrics(content: synced, isSynced: true, source: "lrclib")
        }
        if let plain = obj["plainLyrics"] as? String, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return FetchedLyrics(content: plain, isSynced: false, source: "lrclib")
        }
        return nil
    }

    private func querySearch(query: String, targetTitle: String, targetDuration: TimeInterval) async -> FetchedLyrics? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var comps = URLComponents(string: "https://lrclib.net/api/search")!
        comps.queryItems = [URLQueryItem(name: "q", value: trimmed)]
        guard let url = comps.url else { return nil }

        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.setValue("NiuNiuMusic/0.2 (iOS)", forHTTPHeaderField: "User-Agent")

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              !array.isEmpty else {
            return nil
        }

        let normTarget = TrackRanker.normalize(targetTitle)
        let scored: [(Int, FetchedLyrics)] = array.compactMap { item in
            let synced = (item["syncedLyrics"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let plain = (item["plainLyrics"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !synced.isEmpty || !plain.isEmpty else { return nil }

            let name = (item["trackName"] as? String) ?? ""
            let normName = TrackRanker.normalize(name)
            var score = 0
            if !synced.isEmpty { score += 50 }
            if normName == normTarget { score += 40 }
            else if normName.contains(normTarget) || normTarget.contains(normName) { score += 20 }

            if let dur = item["duration"] as? Double, targetDuration > 10 {
                let diff = abs(dur - targetDuration)
                if diff <= 5 { score += 30 }
                else if diff <= 15 { score += 15 }
                else if diff > 45 { score -= 25 }
            }

            let lyrics = !synced.isEmpty
                ? FetchedLyrics(content: synced, isSynced: true, source: "lrclib")
                : FetchedLyrics(content: plain, isSynced: false, source: "lrclib")
            return (score, lyrics)
        }

        return scored.max(by: { $0.0 < $1.0 })?.1
    }

    private func stripDecorators(_ raw: String) -> String {
        var s = raw
        let patterns = [#"\([^)]*\)"#, #"（[^）]*）"#, #"\[[^\]]*\]"#, #"【[^】]*】"#]
        for p in patterns {
            if let rx = try? NSRegularExpression(pattern: p) {
                s = rx.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
            }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func primaryArtist(_ raw: String) -> String {
        let separators = CharacterSet(charactersIn: "/、,&")
        let first = raw.components(separatedBy: separators).first ?? raw
        return stripDecorators(first)
    }
}
