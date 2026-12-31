import Foundation

public struct LocalTrack: Codable, Identifiable, Hashable, Sendable {
    public var id: String { videoId }
    public let videoId: String
    public var title: String
    public var artist: String
    public var duration: TimeInterval
    /// Sandbox-relative path (e.g. "Media/Tracks/DYptgVvkVLQ.m4a") so app container UUID changes stay safe.
    public var audioRelativePath: String
    public var coverRelativePath: String?
    public var lyricsRelativePath: String?
    public var sourceURL: String
    public var fileSizeBytes: Int64
    public var createdAt: Date
    public var playCount: Int

    public init(
        videoId: String,
        title: String,
        artist: String,
        duration: TimeInterval,
        audioRelativePath: String,
        coverRelativePath: String? = nil,
        lyricsRelativePath: String? = nil,
        sourceURL: String,
        fileSizeBytes: Int64 = 0,
        createdAt: Date = Date(),
        playCount: Int = 0
    ) {
        self.videoId = videoId
        self.title = title
        self.artist = artist
        self.duration = duration
        self.audioRelativePath = audioRelativePath
        self.coverRelativePath = coverRelativePath
        self.lyricsRelativePath = lyricsRelativePath
        self.sourceURL = sourceURL
        self.fileSizeBytes = fileSizeBytes
        self.createdAt = createdAt
        self.playCount = playCount
    }
}

public struct LocalPlaylist: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public var name: String
    public var trackIds: [String]
    public var createdByAgent: Bool
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String,
        trackIds: [String] = [],
        createdByAgent: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.trackIds = trackIds
        self.createdByAgent = createdByAgent
        self.createdAt = createdAt
    }
}

public enum PlaybackMode: String, Codable, CaseIterable, Sendable {
    case repeatAll = "repeat_all"
    case repeatOne = "repeat_one"
    case shuffle = "shuffle"

    public var displayName: String {
        switch self {
        case .repeatAll: return "列表循环"
        case .repeatOne: return "单曲循环"
        case .shuffle: return "随机播放"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .repeatAll: return "repeat"
        case .repeatOne: return "repeat.1"
        case .shuffle: return "shuffle"
        }
    }

    public var nextMode: PlaybackMode {
        switch self {
        case .repeatAll: return .repeatOne
        case .repeatOne: return .shuffle
        case .shuffle: return .repeatAll
        }
    }
}

public struct LyricLine: Identifiable, Hashable, Sendable {
    public let id: Int
    public let time: TimeInterval?
    public let text: String

    public init(id: Int, time: TimeInterval?, text: String) {
        self.id = id
        self.time = time
        self.text = text
    }
}

public enum MusicSource: String, Codable, CaseIterable, Sendable {
    case bilibili = "bilibili"
    case youtube = "youtube"
    case soundcloud = "soundcloud"
    case audius = "audius"

    public var displayName: String {
        switch self {
        case .bilibili: return "B站"
        case .youtube: return "YouTube"
        case .soundcloud: return "SoundCloud"
        case .audius: return "Audius"
        }
    }
}

public struct MusicSearchCandidate: Codable, Identifiable, Hashable, Sendable {
    public var id: String { trackId }
    /// Globally unique local storage ID (e.g. "DYptgVvkVLQ", "bili_BV1...", "sc_12345", "aud_YmJWK")
    public let trackId: String
    /// Native ID on the upstream platform (e.g. "BV1BZbSzZEGT", "DYptgVvkVLQ")
    public let sourceId: String
    public let source: MusicSource
    public let title: String
    public let artist: String
    public let duration: TimeInterval?
    public let thumbnailURL: String?
    public let watchURL: String
    public var score: Int

    public init(
        trackId: String,
        sourceId: String,
        source: MusicSource,
        title: String,
        artist: String,
        duration: TimeInterval? = nil,
        thumbnailURL: String? = nil,
        watchURL: String,
        score: Int = 0
    ) {
        self.trackId = trackId
        self.sourceId = sourceId
        self.source = source
        self.title = title
        self.artist = artist
        self.duration = duration
        self.thumbnailURL = thumbnailURL
        self.watchURL = watchURL
        self.score = score
    }
}

public struct YouTubeCandidate: Codable, Identifiable, Hashable, Sendable {
    public var id: String { videoId }
    public let videoId: String
    public let title: String
    public let channel: String
    public let duration: TimeInterval?
    public let isLive: Bool
    public let thumbnailURL: String?
    public var score: Int?

    public var watchURL: String {
        "https://www.youtube.com/watch?v=\(videoId)"
    }

    public init(
        videoId: String,
        title: String,
        channel: String,
        duration: TimeInterval? = nil,
        isLive: Bool = false,
        thumbnailURL: String? = nil,
        score: Int? = nil
    ) {
        self.videoId = videoId
        self.title = title
        self.channel = channel
        self.duration = duration
        self.isLive = isLive
        self.thumbnailURL = thumbnailURL
        self.score = score
    }
}

public struct ExtractedAudioStream: Codable, Sendable {
    public let videoId: String
    public let title: String
    public let author: String
    public let duration: TimeInterval
    public let audioURL: URL
    public let mimeType: String
    public let itag: Int
    public let fileExtension: String
    public let contentLength: Int64?
    public let thumbnailURL: URL?
    public let requestHeaders: [String: String]

    public init(
        videoId: String,
        title: String,
        author: String,
        duration: TimeInterval,
        audioURL: URL,
        mimeType: String,
        itag: Int,
        fileExtension: String = "m4a",
        contentLength: Int64? = nil,
        thumbnailURL: URL? = nil,
        requestHeaders: [String: String] = [:]
    ) {
        self.videoId = videoId
        self.title = title
        self.author = author
        self.duration = duration
        self.audioURL = audioURL
        self.mimeType = mimeType
        self.itag = itag
        self.fileExtension = fileExtension
        self.contentLength = contentLength
        self.thumbnailURL = thumbnailURL
        self.requestHeaders = requestHeaders
    }
}

public enum PlaybackDispatchMode: String, Codable, Sendable {
    case playNow = "play_now"
    case playNext = "play_next"
    case enqueue = "enqueue"
    case downloadOnly = "download_only"
}

public struct LibrarySnapshot: Codable, Sendable {
    public var tracks: [LocalTrack]
    public var playlists: [LocalPlaylist]

    public init(tracks: [LocalTrack] = [], playlists: [LocalPlaylist] = []) {
        self.tracks = tracks
        self.playlists = playlists
    }
}
