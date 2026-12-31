import Foundation

/// Swift port of tingge.py's Traditional->Simplified ICU normalization and official-original song scoring.
public enum TrackRanker {
    private static let penaltyModifiers: [String] = [
        "live", "现场", "演唱会", "翻唱", "cover", "伴奏", "remix", "加速", "slowed"
    ]

    /// Converts Traditional Chinese to Simplified, applies NFKC compatibility normalization,
    /// case-folds, and strips punctuation/whitespace.
    public static func normalize(_ text: String) -> String {
        let nfkc = text.precomposedStringWithCompatibilityMapping
        let simplified = nfkc.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? nfkc
        let lowered = simplified.lowercased()
        let allowed = CharacterSet.alphanumerics
        let scalars = lowered.unicodeScalars.filter { allowed.contains($0) }
        return String(String.UnicodeScalarView(scalars))
    }

    public static func tokens(_ query: String) -> [String] {
        query
            .components(separatedBy: .whitespacesAndNewlines)
            .map(normalize)
            .filter { !$0.isEmpty }
    }

    /// Extracts an 11-character YouTube video ID from a raw ID or HTTPS YouTube URL.
    public static func extractVideoID(from input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if isValidVideoID(trimmed) {
            return trimmed
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host?.lowercased() else {
            return nil
        }

        let allowedHosts: Set<String> = [
            "youtube.com", "www.youtube.com", "m.youtube.com",
            "music.youtube.com", "youtu.be", "www.youtu.be"
        ]
        guard allowedHosts.contains(host) else { return nil }

        let parts = url.pathComponents.filter { $0 != "/" }
        if host.hasSuffix("youtu.be") {
            if let first = parts.first, isValidVideoID(first) { return first }
            return nil
        }

        if url.path == "/watch",
           let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let v = components.queryItems?.first(where: { $0.name == "v" })?.value,
           isValidVideoID(v) {
            return v
        }

        if parts.count >= 2, ["shorts", "embed", "live"].contains(parts[0]), isValidVideoID(parts[1]) {
            return parts[1]
        }

        return nil
    }

    public static func isValidVideoID(_ value: String) -> Bool {
        guard value.count == 11 else { return false }
        for scalar in value.unicodeScalars {
            let v = scalar.value
            let isUpper = v >= 65 && v <= 90
            let isLower = v >= 97 && v <= 122
            let isDigit = v >= 48 && v <= 57
            let isExtra = v == 45 || v == 95 // '-' or '_'
            if !(isUpper || isLower || isDigit || isExtra) {
                return false
            }
        }
        return true
    }

    /// Scores one YouTube search candidate against the query. Returns nil if disqualified (live/unmatched).
    public static func score(candidate: YouTubeCandidate, query: String) -> Int? {
        if candidate.isLive { return nil }
        let normTitle = normalize(candidate.title)
        let normChannel = normalize(candidate.channel)
        let combined = normTitle + normChannel
        let wanted = tokens(query)
        guard !wanted.isEmpty, wanted.allSatisfy({ combined.contains($0) }) else {
            return nil
        }

        let normQuery = normalize(query)
        var total = 0

        for modifier in penaltyModifiers {
            if normTitle.contains(modifier) && !normQuery.contains(modifier) {
                total -= 40
            }
        }

        if normTitle.contains("official") || normTitle.contains("官方") {
            total += 30
        }

        if wanted.contains(where: { normChannel.contains($0) }) {
            total += 15
        }

        if let duration = candidate.duration, duration < 60 || duration > 900 {
            total -= 50
        }

        return total
    }

    /// Ranks and sorts candidates descending by score. Falls back to unfiltered candidates
    /// (with negative fallback scores) if strict token match filtered out everything.
    public static func rankCandidates(_ candidates: [YouTubeCandidate], query: String) -> [YouTubeCandidate] {
        var matched: [YouTubeCandidate] = []
        for var c in candidates {
            if let s = score(candidate: c, query: query) {
                c.score = s
                matched.append(c)
            }
        }
        if !matched.isEmpty {
            return matched.sorted { ($0.score ?? Int.min) > ($1.score ?? Int.min) }
        }
        // Soft fallback so DSH can still inspect non-exact YouTube titles (e.g., English-only titles)
        return candidates
            .filter { !$0.isLive }
            .map { c in
                var copy = c
                copy.score = -100
                return copy
            }
    }

    /// Parses YouTube duration strings like "4:05" or "1:02:30" into seconds.
    public static func parseDurationText(_ text: String?) -> TimeInterval? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        let parts = text.split(separator: ":").compactMap { Int($0) }
        guard !parts.isEmpty else { return nil }
        var seconds = 0
        for part in parts {
            seconds = seconds * 60 + part
        }
        return TimeInterval(seconds)
    }
}
