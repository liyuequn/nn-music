import Foundation

/// Thread-safe persistent offline library repository storing tracks, playlists, covers, and LRC lyrics.
public final class LibraryRepository: @unchecked Sendable {
    public let baseDirectory: URL
    public let tracksDirectory: URL
    public let coversDirectory: URL
    public let lyricsDirectory: URL
    private let indexFileURL: URL
    private let lock = NSLock()
    private var snapshot: LibrarySnapshot

    public init(baseDirectory: URL) throws {
        self.baseDirectory = baseDirectory
        self.tracksDirectory = baseDirectory.appendingPathComponent("Media/Tracks", isDirectory: true)
        self.coversDirectory = baseDirectory.appendingPathComponent("Media/Covers", isDirectory: true)
        self.lyricsDirectory = baseDirectory.appendingPathComponent("Media/Lyrics", isDirectory: true)
        self.indexFileURL = baseDirectory.appendingPathComponent("library.json")

        let fm = FileManager.default
        try fm.createDirectory(at: tracksDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: coversDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: lyricsDirectory, withIntermediateDirectories: true)

        if fm.fileExists(atPath: indexFileURL.path) {
            let data = try Data(contentsOf: indexFileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            self.snapshot = (try? decoder.decode(LibrarySnapshot.self, from: data)) ?? LibrarySnapshot()
        } else {
            self.snapshot = LibrarySnapshot()
        }
    }

    public func absoluteURL(forRelativePath relativePath: String) -> URL {
        baseDirectory.appendingPathComponent(relativePath)
    }

    public func allTracks() -> [LocalTrack] {
        lock.lock()
        defer { lock.unlock() }
        return snapshot.tracks.sorted { $0.createdAt > $1.createdAt }
    }

    public func allPlaylists() -> [LocalPlaylist] {
        lock.lock()
        defer { lock.unlock() }
        return snapshot.playlists.sorted { $0.createdAt > $1.createdAt }
    }

    public func track(forVideoId videoId: String) -> LocalTrack? {
        lock.lock()
        defer { lock.unlock() }
        return snapshot.tracks.first { $0.videoId == videoId }
    }

    public func searchTracks(query: String, sortBy: String = "recent") -> [LocalTrack] {
        let wanted = TrackRanker.tokens(query)
        let base = allTracks()
        let filtered: [LocalTrack]
        if wanted.isEmpty {
            filtered = base
        } else {
            filtered = base.filter { track in
                let combined = TrackRanker.normalize(track.title + " " + track.artist + " " + track.videoId)
                return wanted.allSatisfy { combined.contains($0) }
            }
        }
        switch sortBy {
        case "most_played":
            return filtered.sorted { ($0.playCount, $0.createdAt) > ($1.playCount, $1.createdAt) }
        case "title":
            return filtered.sorted { $0.title.localizedCompare($1.title) == .orderedAscending }
        default:
            return filtered
        }
    }

    @discardableResult
    public func upsertTrack(_ track: LocalTrack) throws -> LocalTrack {
        lock.lock()
        defer { lock.unlock() }
        if let idx = snapshot.tracks.firstIndex(where: { $0.videoId == track.videoId }) {
            snapshot.tracks[idx] = track
        } else {
            snapshot.tracks.insert(track, at: 0)
        }
        try persistLocked()
        return track
    }

    @discardableResult
    public func updateTrackMetadata(videoId: String, title: String?, artist: String?) throws -> LocalTrack? {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = snapshot.tracks.firstIndex(where: { $0.videoId == videoId }) else {
            return nil
        }
        if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            snapshot.tracks[idx].title = t
        }
        if let a = artist?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty {
            snapshot.tracks[idx].artist = a
        }
        try persistLocked()
        return snapshot.tracks[idx]
    }

    @discardableResult
    public func saveLyrics(videoId: String, content: String) throws -> LocalTrack? {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let rel = "Media/Lyrics/\(videoId).lrc"
        let dest = absoluteURL(forRelativePath: rel)
        try trimmed.write(to: dest, atomically: true, encoding: .utf8)

        lock.lock()
        defer { lock.unlock() }
        guard let idx = snapshot.tracks.firstIndex(where: { $0.videoId == videoId }) else {
            return nil
        }
        snapshot.tracks[idx].lyricsRelativePath = rel
        try persistLocked()
        return snapshot.tracks[idx]
    }

    public func loadLyrics(for track: LocalTrack) -> String? {
        let candidates: [URL] = [
            track.lyricsRelativePath.map { absoluteURL(forRelativePath: $0) },
            lyricsDirectory.appendingPathComponent("\(track.videoId).lrc")
        ].compactMap { $0 }

        for url in candidates {
            if FileManager.default.fileExists(atPath: url.path),
               let text = try? String(contentsOf: url, encoding: .utf8),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
        }
        return nil
    }

    public func incrementPlayCount(videoId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if let idx = snapshot.tracks.firstIndex(where: { $0.videoId == videoId }) {
            snapshot.tracks[idx].playCount += 1
            try persistLocked()
        }
    }

    @discardableResult
    public func removeTrack(videoId: String) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = snapshot.tracks.firstIndex(where: { $0.videoId == videoId }) else {
            return false
        }
        let removed = snapshot.tracks.remove(at: idx)
        for i in snapshot.playlists.indices {
            snapshot.playlists[i].trackIds.removeAll { $0 == videoId }
        }
        try persistLocked()

        let fm = FileManager.default
        try? fm.removeItem(at: baseDirectory.appendingPathComponent(removed.audioRelativePath))
        if let coverRel = removed.coverRelativePath {
            try? fm.removeItem(at: baseDirectory.appendingPathComponent(coverRel))
        }
        if let lrcRel = removed.lyricsRelativePath {
            try? fm.removeItem(at: baseDirectory.appendingPathComponent(lrcRel))
        }
        return true
    }

    public func playlist(named name: String) -> LocalPlaylist? {
        lock.lock()
        defer { lock.unlock() }
        return snapshot.playlists.first { TrackRanker.normalize($0.name) == TrackRanker.normalize(name) }
    }

    @discardableResult
    public func upsertPlaylist(name: String, addingTrackIds: [String], createdByAgent: Bool = false) throws -> LocalPlaylist {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        defer { lock.unlock() }

        if let idx = snapshot.playlists.firstIndex(where: { TrackRanker.normalize($0.name) == TrackRanker.normalize(trimmed) }) {
            var existing = snapshot.playlists[idx]
            for tid in addingTrackIds where !existing.trackIds.contains(tid) {
                existing.trackIds.append(tid)
            }
            snapshot.playlists[idx] = existing
            try persistLocked()
            return existing
        } else {
            let uniqueIds = addingTrackIds.reduce(into: [String]()) { acc, id in
                if !acc.contains(id) { acc.append(id) }
            }
            let created = LocalPlaylist(name: trimmed, trackIds: uniqueIds, createdByAgent: createdByAgent)
            snapshot.playlists.insert(created, at: 0)
            try persistLocked()
            return created
        }
    }

    @discardableResult
    public func removeTrackIds(_ trackIds: [String], fromPlaylistName name: String) throws -> LocalPlaylist? {
        let removeSet = Set(trackIds)
        lock.lock()
        defer { lock.unlock() }
        guard let idx = snapshot.playlists.firstIndex(where: { TrackRanker.normalize($0.name) == TrackRanker.normalize(name) }) else {
            return nil
        }
        snapshot.playlists[idx].trackIds.removeAll { removeSet.contains($0) }
        try persistLocked()
        return snapshot.playlists[idx]
    }

    @discardableResult
    public func renamePlaylist(oldName: String, newName: String) throws -> LocalPlaylist? {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let idx = snapshot.playlists.firstIndex(where: { TrackRanker.normalize($0.name) == TrackRanker.normalize(oldName) }) else {
            return nil
        }
        snapshot.playlists[idx].name = trimmed
        try persistLocked()
        return snapshot.playlists[idx]
    }

    @discardableResult
    public func deletePlaylist(name: String) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let before = snapshot.playlists.count
        snapshot.playlists.removeAll { TrackRanker.normalize($0.name) == TrackRanker.normalize(name) }
        guard snapshot.playlists.count != before else { return false }
        try persistLocked()
        return true
    }

    public func tracks(inPlaylistName name: String) -> [LocalTrack] {
        lock.lock()
        defer { lock.unlock() }
        guard let playlist = snapshot.playlists.first(where: { TrackRanker.normalize($0.name) == TrackRanker.normalize(name) }) else {
            return []
        }
        let map = Dictionary(uniqueKeysWithValues: snapshot.tracks.map { ($0.videoId, $0) })
        return playlist.trackIds.compactMap { map[$0] }
    }

    public func totalStorageBytes() -> Int64 {
        allTracks().reduce(0) { $0 + $1.fileSizeBytes }
    }

    private func persistLocked() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snapshot)
        try data.write(to: indexFileURL, options: .atomic)
    }
}
