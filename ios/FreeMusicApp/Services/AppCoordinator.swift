import Combine
import Foundation
import FreeMusicCore
import SwiftUI

@MainActor
final class AppCoordinator: ObservableObject {
    let repository: LibraryRepository
    let chatMemoryStore: ChatMemoryStore
    let musicClient: MultiSourceMusicClient
    let lyricsService: LyricsService
    let downloadManager: TrackDownloadManager
    let player: AudioPlayerEngine
    let dshBridge: DSHWebViewBridge

    @Published var tracks: [LocalTrack] = []
    @Published var playlists: [LocalPlaylist] = []
    @Published var messages: [ChatBubbleMessage] = []
    @Published var memories: [UserMemoryItem] = []
    @Published var isAgentRunning: Bool = false
    @Published var isDSHReady: Bool = false

    @Published var currentLyricsLines: [LyricLine] = []
    @Published var isLoadingLyrics: Bool = false
    @Published var currentLyricsTrackId: String?

    @AppStorage("dsh_base_url") var apiBaseURL: String = "https://api.deepseek.com/v1"
    @AppStorage("dsh_model") var apiModel: String = "deepseek-chat"

    private var cancellables = Set<AnyCancellable>()

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let baseDir = docs.appendingPathComponent("FreeMusic", isDirectory: true)
        let repo = try! LibraryRepository(baseDirectory: baseDir)
        self.repository = repo
        self.chatMemoryStore = ChatMemoryStore(baseDirectory: baseDir)
        self.musicClient = MultiSourceMusicClient()
        self.lyricsService = LyricsService()
        self.downloadManager = TrackDownloadManager(repository: repo)
        self.player = AudioPlayerEngine(repository: repo)
        self.dshBridge = DSHWebViewBridge()

        reloadLibrary()
        self.memories = chatMemoryStore.loadMemories()
        let savedMessages = chatMemoryStore.loadMessages()
        if savedMessages.isEmpty {
            self.messages = [Self.welcomeMessage()]
        } else {
            self.messages = savedMessages
        }

        wireDSHBridge()
        observeCurrentTrackForLyrics()
    }

    private static func welcomeMessage() -> ChatBubbleMessage {
        ChatBubbleMessage(
            role: .assistant,
            text: "嗨！我是「妞妞音乐」内置的 DSH 音乐助手。\n你可以按住下方按钮直接说话，或者轻点打字告诉我：\n「帮我下首周杰伦的晴天」「全库随机播放」「记住我喜欢粤语原版」"
        )
    }

    private func persistChatMessages() {
        chatMemoryStore.saveMessages(messages)
    }

    func addMemory(_ fact: String) {
        let trimmed = fact.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !memories.contains(where: { $0.fact == trimmed }) {
            memories.insert(UserMemoryItem(fact: trimmed), at: 0)
            chatMemoryStore.saveMemories(memories)
            syncContextToDSH(includePriorTurns: false)
        }
    }

    func deleteMemory(id: String) {
        memories.removeAll { $0.id == id }
        chatMemoryStore.saveMemories(memories)
        syncContextToDSH(includePriorTurns: false)
    }

    private func syncContextToDSH(includePriorTurns: Bool) {
        let memStrings = memories.map(\.fact)
        let turns: [[String: String]]
        if includePriorTurns {
            turns = messages
                .filter { ($0.role == .user || $0.role == .assistant) && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .suffix(16)
                .map { msg in
                    [
                        "role": msg.role == .user ? "user" : "assistant",
                        "text": msg.text
                    ]
                }
        } else {
            turns = []
        }
        dshBridge.hydrateContext(memories: memStrings, recentTurns: turns)
    }

    private func observeCurrentTrackForLyrics() {
        player.$currentTrack
            .removeDuplicates(by: { $0?.videoId == $1?.videoId })
            .sink { [weak self] track in
                guard let self else { return }
                guard let track else {
                    self.currentLyricsTrackId = nil
                    self.currentLyricsLines = []
                    return
                }
                Task { @MainActor in
                    await self.loadOrFetchLyrics(for: track, forceRefresh: false)
                }
            }
            .store(in: &cancellables)
    }

    func loadOrFetchLyrics(for track: LocalTrack, forceRefresh: Bool) async {
        currentLyricsTrackId = track.videoId
        if !forceRefresh, let raw = repository.loadLyrics(for: track) {
            currentLyricsLines = LRCParser.parse(raw)
            return
        }

        isLoadingLyrics = true
        currentLyricsLines = []
        let fetched = await lyricsService.fetchLyrics(
            title: track.title,
            artist: track.artist,
            duration: track.duration
        )
        // Guard against track changing while awaiting network
        guard currentLyricsTrackId == track.videoId else {
            isLoadingLyrics = false
            return
        }

        if let fetched {
            if let updated = try? repository.saveLyrics(videoId: track.videoId, content: fetched.content) {
                player.refreshTrackMetadata(updated)
                reloadLibrary()
            }
            currentLyricsLines = LRCParser.parse(fetched.content)
        } else {
            currentLyricsLines = []
        }
        isLoadingLyrics = false
    }

    func reloadLibrary() {
        tracks = repository.allTracks()
        playlists = repository.allPlaylists()
    }

    func syncSettingsToDSH() {
        dshBridge.configure(baseURL: apiBaseURL, model: apiModel)
    }

    func sendUserMessage(_ rawText: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        messages.append(ChatBubbleMessage(role: .user, text: trimmed))
        messages.append(ChatBubbleMessage(role: .assistant, text: ""))

        var deviceContext: [String: Any] = [
            "localTrackCount": tracks.count,
            "playbackMode": player.playbackMode.displayName,
            "playlists": playlists.map { ["name": $0.name, "count": $0.trackIds.count] },
            "userMemories": memories.map(\.fact),
            "recentTracks": tracks.prefix(15).map { [
                "videoId": $0.videoId,
                "title": $0.title,
                "artist": $0.artist
            ] }
        ]
        if let sleepText = player.sleepTimerStatusText {
            deviceContext["sleepTimer"] = sleepText
        }
        if let np = player.currentTrack {
            deviceContext["nowPlaying"] = [
                "videoId": np.videoId,
                "title": np.title,
                "artist": np.artist,
                "isPlaying": player.isPlaying,
                "currentTime": Int(player.currentTime),
                "duration": Int(max(player.duration, np.duration))
            ]
        }

        persistChatMessages()
        dshBridge.sendMessage(trimmed, deviceContext: deviceContext)
    }

    func cancelAgent() {
        dshBridge.cancel()
        persistChatMessages()
    }

    func resetChat() {
        dshBridge.resetSession()
        chatMemoryStore.clearMessages()
        messages = [
            ChatBubbleMessage(
                role: .assistant,
                text: "已开启新会话（你的长期听歌记忆依然保留）。按住说话或轻点打字，想听什么尽管吩咐我～"
            )
        ]
        syncContextToDSH(includePriorTurns: false)
    }

    func deleteTrack(_ track: LocalTrack) {
        _ = try? repository.removeTrack(videoId: track.videoId)
        player.handleTrackDeleted(videoId: track.videoId)
        reloadLibrary()
    }

    // MARK: - Wiring DSH Runtime Events & Native Tool Execution

    private func wireDSHBridge() {
        dshBridge.onEvent = { [weak self] event in
            guard let self else { return }
            self.handleDSHEvent(event)
        }

        dshBridge.onInvokeTool = { [weak self] name, args in
            guard let self else { return ["error": "AppCoordinator unavailable"] }
            return try await self.executeNativeTool(name: name, args: args)
        }
    }

    private func ensureAssistantBubbleIndex() -> Int {
        if let lastIdx = messages.indices.last, messages[lastIdx].role == .assistant {
            return lastIdx
        }
        messages.append(ChatBubbleMessage(role: .assistant, text: ""))
        return messages.count - 1
    }

    private func handleDSHEvent(_ event: DSHBridgeEvent) {
        switch event {
        case .ready:
            isDSHReady = true
            syncSettingsToDSH()
            syncContextToDSH(includePriorTurns: messages.count > 1)

        case .status(let status):
            isAgentRunning = (status == "running")
            if status == "idle" {
                persistChatMessages()
            }

        case .textDelta(let delta):
            let idx = ensureAssistantBubbleIndex()
            messages[idx].text += delta

        case .reasoningDelta(let delta):
            let idx = ensureAssistantBubbleIndex()
            messages[idx].reasoning += delta

        case .toolStart(let callId, let name, let args):
            let idx = ensureAssistantBubbleIndex()
            let card = makeToolCard(callId: callId, name: name, args: args)
            messages[idx].toolCards.append(card)

        case .toolEnd(let callId, let name, let result, let isError):
            let idx = ensureAssistantBubbleIndex()
            if let cardIdx = messages[idx].toolCards.firstIndex(where: { $0.id == callId }) {
                messages[idx].toolCards[cardIdx].status = isError ? .failed : .success
                if let dict = result as? [String: Any] {
                    if let title = dict["title"] as? String, let artist = dict["artist"] as? String {
                        messages[idx].toolCards[cardIdx].title = "\(title) — \(artist)"
                        messages[idx].toolCards[cardIdx].subtitle = (dict["played"] as? Bool == true)
                            ? "已落盘本地并开始播放"
                            : (dict["message"] as? String ?? "已保存到本地曲库")
                        messages[idx].toolCards[cardIdx].videoId = dict["videoId"] as? String
                    } else if let count = (dict["candidates"] as? [Any])?.count {
                        messages[idx].toolCards[cardIdx].subtitle = "找到 \(count) 个匹配音源"
                    } else if let count = (dict["matched"] as? [Any])?.count {
                        messages[idx].toolCards[cardIdx].subtitle = "返回 \(count) 首本地曲目"
                    } else if let msg = dict["message"] as? String {
                        messages[idx].toolCards[cardIdx].subtitle = msg
                    }
                } else if isError {
                    messages[idx].toolCards[cardIdx].subtitle = "\(name) 执行失败"
                }
            }

        case .assistantMessage:
            persistChatMessages()

        case .error(let msg):
            isAgentRunning = false
            messages.append(ChatBubbleMessage(role: .systemError, text: msg))
            persistChatMessages()
        }
    }

    private func makeToolCard(callId: String, name: String, args: [String: Any]) -> ToolCardItem {
        switch name {
        case "library_search":
            let q = (args["query"] as? String) ?? ""
            return ToolCardItem(
                id: callId,
                name: name,
                title: "检索本地曲库",
                subtitle: q.isEmpty ? "读取全部离线曲目" : "查找「\(q)」",
                status: .running
            )
        case "music_search", "yt_search":
            let q = (args["query"] as? String) ?? ""
            let src = (args["source"] as? String) ?? "auto"
            let srcLabel = src == "auto" ? "B站 + YouTube" : src
            return ToolCardItem(
                id: callId,
                name: name,
                title: "多源搜歌 (\(srcLabel))",
                subtitle: "「\(q)」",
                status: .running
            )
        case "music_download_and_play", "yt_download_and_play":
            let title = (args["clean_title"] as? String) ?? (args["track_id"] as? String ?? args["video_id"] as? String ?? "")
            let artist = (args["clean_artist"] as? String) ?? ""
            let src = (args["source"] as? String) ?? ""
            let srcTag = src.isEmpty ? "" : "[\(src)] "
            return ToolCardItem(
                id: callId,
                name: name,
                title: artist.isEmpty ? title : "\(title) — \(artist)",
                subtitle: "\(srcTag)提取高音质离线音轨、封面与歌词...",
                status: .running,
                videoId: (args["track_id"] as? String) ?? (args["video_id"] as? String)
            )
        case "player_control":
            let action = (args["action"] as? String) ?? ""
            return ToolCardItem(id: callId, name: name, title: "播放器控制", subtitle: action, status: .running)
        case "playlist_manage":
            let action = (args["action"] as? String) ?? ""
            let pl = (args["playlist_name"] as? String) ?? ""
            return ToolCardItem(id: callId, name: name, title: "歌单管理", subtitle: pl.isEmpty ? action : "\(action) · \(pl)", status: .running)
        case "track_update":
            return ToolCardItem(id: callId, name: name, title: "更新歌曲信息", subtitle: "修改歌名/歌手...", status: .running)
        case "fetch_lyrics":
            return ToolCardItem(id: callId, name: name, title: "匹配滚动歌词", subtitle: "从 LRCLIB 拉取时间轴歌词...", status: .running)
        case "memory_manage":
            let act = (args["action"] as? String) ?? ""
            let title = act == "save" ? "记录听歌偏好" : (act == "delete" ? "清理听歌记忆" : "读取听歌记忆")
            return ToolCardItem(id: callId, name: name, title: title, subtitle: (args["fact"] as? String) ?? "同步本地记忆库...", status: .running)
        default:
            return ToolCardItem(id: callId, name: name, title: name, subtitle: "执行中...", status: .running)
        }
    }

    // MARK: - 7 Full-Capability Native Tools

    private func executeNativeTool(name: String, args: [String: Any]) async throws -> Any {
        switch name {
        case "library_search":
            let query = (args["query"] as? String) ?? ""
            let sortBy = (args["sort_by"] as? String) ?? "recent"
            let limit = intArg(args["limit"]) ?? 200
            let matched = repository.searchTracks(query: query, sortBy: sortBy)
            let items: [[String: Any]] = matched.prefix(max(1, min(limit, 500))).map { t in
                [
                    "videoId": t.videoId,
                    "title": t.title,
                    "artist": t.artist,
                    "duration": Int(t.duration),
                    "playCount": t.playCount,
                    "hasLyrics": repository.loadLyrics(for: t) != nil
                ]
            }
            let plItems: [[String: Any]] = repository.allPlaylists().map { pl in
                ["name": pl.name, "count": pl.trackIds.count, "createdByAgent": pl.createdByAgent]
            }
            let totalMB = String(format: "%.1f MB", Double(repository.totalStorageBytes()) / (1024 * 1024))
            return [
                "totalLocalTracks": repository.allTracks().count,
                "totalStorage": totalMB,
                "playbackMode": player.playbackMode.rawValue,
                "sleepTimer": player.sleepTimerStatusText ?? "未开启",
                "matched": items,
                "playlists": plItems
            ]

        case "music_search", "yt_search":
            let query = (args["query"] as? String) ?? ""
            let sourceFilter = (args["source"] as? String) ?? (name == "yt_search" ? "youtube" : "auto")
            let limit = intArg(args["limit"]) ?? 6
            let outcome = await musicClient.search(query: query, sourceFilter: sourceFilter, limit: limit)
            let list: [[String: Any]] = outcome.candidates.map { c in
                [
                    "trackId": c.trackId,
                    "source": c.source.rawValue,
                    "sourceName": c.source.displayName,
                    "title": c.title,
                    "artist": c.artist,
                    "duration": c.duration.map(Int.init) ?? 0,
                    "score": c.score,
                    "url": c.watchURL
                ]
            }
            var res: [String: Any] = ["candidates": list]
            if !outcome.errors.isEmpty {
                res["partialErrors"] = outcome.errors
            }
            if list.isEmpty {
                throw MusicSourceError.searchFailed(.youtube, outcome.errors.joined(separator: "；"))
            }
            return res

        case "music_download_and_play", "yt_download_and_play":
            guard let rawId = (args["track_id"] as? String) ?? (args["video_id"] as? String), !rawId.isEmpty else {
                throw YouTubeClientError.invalidVideoID("")
            }
            let explicitSource = args["source"] as? String
            let cleanTitle = (args["clean_title"] as? String) ?? ""
            let cleanArtist = (args["clean_artist"] as? String) ?? ""
            let modeRaw = (args["mode"] as? String) ?? "play_now"
            let mode = PlaybackDispatchMode(rawValue: modeRaw) ?? .playNow
            let playlistName = args["playlist_name"] as? String

            let detectedSource = musicClient.detectSource(idOrURL: rawId, explicitSource: explicitSource)
            let canonicalId: String
            switch detectedSource {
            case .bilibili:
                canonicalId = BilibiliClient.extractBVID(from: rawId).map { "bili_\($0)" } ?? rawId
            case .youtube:
                canonicalId = TrackRanker.extractVideoID(from: rawId) ?? rawId
            case .soundcloud:
                canonicalId = rawId.hasPrefix("sc_") ? rawId : "sc_\(rawId)"
            case .audius:
                canonicalId = rawId.hasPrefix("aud_") ? rawId : "aud_\(rawId)"
            }

            var track: LocalTrack
            let wasCached: Bool
            if let existing = repository.track(forVideoId: canonicalId),
               FileManager.default.fileExists(atPath: repository.absoluteURL(forRelativePath: existing.audioRelativePath).path) {
                track = existing
                wasCached = true
            } else {
                let stream = try await musicClient.extractAudioStream(idOrURL: rawId, explicitSource: explicitSource)
                track = try await downloadManager.downloadTrack(
                    stream: stream,
                    cleanTitle: cleanTitle,
                    cleanArtist: cleanArtist
                )
                wasCached = false
            }

            // Best-effort automatic lyrics match on download
            var hasLyrics = repository.loadLyrics(for: track) != nil
            if !hasLyrics, let fetched = await lyricsService.fetchLyrics(title: track.title, artist: track.artist, duration: track.duration) {
                if let updated = try? repository.saveLyrics(videoId: track.videoId, content: fetched.content) {
                    track = updated
                    hasLyrics = true
                }
            }

            if let playlistName, !playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                _ = try repository.upsertPlaylist(
                    name: playlistName,
                    addingTrackIds: [track.videoId],
                    createdByAgent: true
                )
            }

            reloadLibrary()

            var played = false
            switch mode {
            case .playNow:
                player.playTrack(track)
                played = true
            case .playNext:
                player.insertNext(track)
            case .enqueue:
                player.enqueue(track)
            case .downloadOnly:
                break
            }

            return [
                "downloaded": true,
                "cached": wasCached,
                "played": played,
                "source": detectedSource.displayName,
                "hasLyrics": hasLyrics,
                "mode": mode.rawValue,
                "videoId": track.videoId,
                "title": track.title,
                "artist": track.artist,
                "duration": Int(track.duration),
                "localPath": track.audioRelativePath
            ]

        case "player_control":
            return try handlePlayerControl(args: args)

        case "playlist_manage":
            return try handlePlaylistManage(args: args)

        case "track_update":
            guard let vid = args["video_id"] as? String else {
                return ["ok": false, "message": "缺少 video_id"]
            }
            let title = args["title"] as? String
            let artist = args["artist"] as? String
            guard let updated = try repository.updateTrackMetadata(videoId: vid, title: title, artist: artist) else {
                return ["ok": false, "message": "本地曲库未找到该曲目"]
            }
            player.refreshTrackMetadata(updated)
            reloadLibrary()
            return [
                "ok": true,
                "videoId": updated.videoId,
                "title": updated.title,
                "artist": updated.artist,
                "message": "已更新为《\(updated.title)》— \(updated.artist)"
            ]

        case "fetch_lyrics":
            let targetTrack: LocalTrack?
            if let vid = args["video_id"] as? String, !vid.isEmpty {
                targetTrack = repository.track(forVideoId: vid)
            } else {
                targetTrack = player.currentTrack
            }
            guard let track = targetTrack else {
                return ["ok": false, "message": "未找到目标歌曲或当前没有正在播放的歌曲"]
            }
            guard let fetched = await lyricsService.fetchLyrics(title: track.title, artist: track.artist, duration: track.duration) else {
                return ["ok": false, "message": "暂未在 LRCLIB 找到《\(track.title)》的歌词"]
            }
            if let updated = try repository.saveLyrics(videoId: track.videoId, content: fetched.content) {
                player.refreshTrackMetadata(updated)
                reloadLibrary()
            }
            if player.currentTrack?.videoId == track.videoId {
                currentLyricsLines = LRCParser.parse(fetched.content)
            }
            return [
                "ok": true,
                "videoId": track.videoId,
                "title": track.title,
                "artist": track.artist,
                "synced": fetched.isSynced,
                "lineCount": LRCParser.parse(fetched.content).count,
                "message": fetched.isSynced ? "已匹配并保存时间轴滚动歌词" : "已匹配并保存纯文本歌词"
            ]

        case "memory_manage":
            let action = (args["action"] as? String) ?? "list"
            switch action {
            case "list":
                let list: [[String: Any]] = memories.map { ["id": $0.id, "fact": $0.fact] }
                return ["ok": true, "count": list.count, "memories": list, "message": "共有 \(list.count) 条长期听歌记忆"]
            case "save":
                let fact = ((args["fact"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !fact.isEmpty else {
                    return ["ok": false, "message": "记忆内容不能为空"]
                }
                addMemory(fact)
                return ["ok": true, "message": "已记住：\(fact)"]
            case "delete":
                let targetId = args["memory_id"] as? String
                let targetFact = (args["fact"] as? String) ?? ""
                let before = memories.count
                if let targetId, !targetId.isEmpty {
                    memories.removeAll { $0.id == targetId }
                } else if !targetFact.isEmpty {
                    let norm = TrackRanker.normalize(targetFact)
                    memories.removeAll { TrackRanker.normalize($0.fact).contains(norm) }
                }
                let removed = before - memories.count
                chatMemoryStore.saveMemories(memories)
                syncContextToDSH(includePriorTurns: false)
                return ["ok": removed > 0, "message": removed > 0 ? "已删除 \(removed) 条记忆" : "未找到匹配的记忆"]
            default:
                return ["ok": false, "message": "未知记忆动作: \(action)"]
            }

        default:
            return ["ok": false, "message": "未知工具: \(name)"]
        }
    }

    private func handlePlayerControl(args: [String: Any]) throws -> Any {
        let action = (args["action"] as? String) ?? ""
        switch action {
        case "play_local":
            guard let vid = args["video_id"] as? String,
                  let track = repository.track(forVideoId: vid) else {
                return ["ok": false, "message": "本地曲库中未找到指定曲目"]
            }
            player.playTrack(track, inQueue: repository.allTracks())
            return ["ok": true, "played": true, "videoId": track.videoId, "title": track.title, "artist": track.artist]

        case "play_next_local":
            guard let vid = args["video_id"] as? String,
                  let track = repository.track(forVideoId: vid) else {
                return ["ok": false, "message": "本地曲库中未找到指定曲目"]
            }
            player.insertNext(track)
            return ["ok": true, "videoId": track.videoId, "title": track.title, "artist": track.artist, "message": "已将《\(track.title)》设为下一首播放"]

        case "enqueue_local":
            guard let vid = args["video_id"] as? String,
                  let track = repository.track(forVideoId: vid) else {
                return ["ok": false, "message": "本地曲库中未找到指定曲目"]
            }
            player.enqueue(track)
            return ["ok": true, "videoId": track.videoId, "title": track.title, "artist": track.artist, "message": "已将《\(track.title)》加入播放队列"]

        case "play_all":
            let all = repository.allTracks()
            guard !all.isEmpty else { return ["ok": false, "message": "本地曲库为空"] }
            player.playAll(all, shuffled: false)
            return ["ok": true, "played": true, "message": "开始顺序播放全部 \(all.count) 首歌曲"]

        case "shuffle_all":
            let all = repository.allTracks()
            guard !all.isEmpty else { return ["ok": false, "message": "本地曲库为空"] }
            player.playAll(all, shuffled: true)
            return ["ok": true, "played": true, "message": "开始随机播放全部 \(all.count) 首歌曲，当前：\(player.currentTrack?.title ?? "")"]

        case "pause":
            player.pause()
            return ["ok": true, "message": "已暂停播放"]

        case "resume":
            player.resume()
            return ["ok": true, "message": "已继续播放"]

        case "next":
            player.next()
            return ["ok": true, "message": "已切到下一首：\(player.currentTrack?.title ?? "")"]

        case "previous":
            player.previous()
            return ["ok": true, "message": "已切到上一首：\(player.currentTrack?.title ?? "")"]

        case "seek":
            guard let sec = doubleArg(args["seconds"]) else {
                return ["ok": false, "message": "缺少跳转秒数 seconds"]
            }
            player.seek(to: sec)
            return ["ok": true, "message": "已跳转到 \(TimeFormatter.mmss(sec))"]

        case "set_mode":
            let raw = (args["playback_mode"] as? String) ?? ""
            guard let mode = PlaybackMode(rawValue: raw) else {
                return ["ok": false, "message": "不支持的播放模式: \(raw)"]
            }
            player.setPlaybackMode(mode)
            return ["ok": true, "mode": mode.rawValue, "message": "已切换为「\(mode.displayName)」"]

        case "get_queue":
            let items: [[String: Any]] = player.queue.prefix(50).enumerated().map { idx, t in
                [
                    "index": idx,
                    "isCurrent": idx == player.currentIndex,
                    "videoId": t.videoId,
                    "title": t.title,
                    "artist": t.artist
                ]
            }
            return [
                "ok": true,
                "count": player.queue.count,
                "currentIndex": player.currentIndex,
                "playbackMode": player.playbackMode.displayName,
                "queue": items,
                "message": "当前播放队列共 \(player.queue.count) 首"
            ]

        case "clear_queue":
            player.clearQueue(keepCurrent: true)
            return ["ok": true, "message": "已清空待播队列（保留当前曲目）"]

        case "set_sleep_timer":
            let afterCurrent = (args["after_current"] as? Bool) ?? false
            let minutes = intArg(args["minutes"])
            if afterCurrent {
                player.setSleepTimer(minutes: nil, afterCurrent: true)
                return ["ok": true, "message": "已设为播完当前这首后自动暂停"]
            }
            if let minutes, minutes > 0 {
                player.setSleepTimer(minutes: minutes, afterCurrent: false)
                return ["ok": true, "message": "已开启睡眠定时：\(minutes) 分钟后自动暂停"]
            }
            player.setSleepTimer(minutes: nil, afterCurrent: false)
            return ["ok": true, "message": "已关闭睡眠定时"]

        case "delete_track":
            guard let vid = args["video_id"] as? String else {
                return ["ok": false, "message": "缺少 video_id"]
            }
            let ok = (try? repository.removeTrack(videoId: vid)) ?? false
            player.handleTrackDeleted(videoId: vid)
            reloadLibrary()
            return ["ok": ok, "message": ok ? "已从本地删除" : "未找到该曲目"]

        case "create_playlist":
            guard let plName = args["playlist_name"] as? String else {
                return ["ok": false, "message": "缺少 playlist_name"]
            }
            let ids = (args["track_ids"] as? [String]) ?? []
            let pl = try repository.upsertPlaylist(name: plName, addingTrackIds: ids, createdByAgent: true)
            reloadLibrary()
            return ["ok": true, "message": "已创建歌单「\(pl.name)」（\(pl.trackIds.count) 首）"]

        case "play_playlist":
            guard let plName = args["playlist_name"] as? String else {
                return ["ok": false, "message": "缺少 playlist_name"]
            }
            let list = repository.tracks(inPlaylistName: plName)
            guard !list.isEmpty else {
                return ["ok": false, "message": "歌单「\(plName)」为空或不存在"]
            }
            player.playAll(list, shuffled: false)
            return ["ok": true, "played": true, "message": "开始播放歌单「\(plName)」"]

        default:
            return ["ok": false, "message": "未知播控指令: \(action)"]
        }
    }

    private func handlePlaylistManage(args: [String: Any]) throws -> Any {
        let action = (args["action"] as? String) ?? ""
        let name = (args["playlist_name"] as? String) ?? ""
        let trackIds = (args["track_ids"] as? [String]) ?? []

        switch action {
        case "list":
            let pls: [[String: Any]] = repository.allPlaylists().map { pl in
                ["name": pl.name, "count": pl.trackIds.count, "createdByAgent": pl.createdByAgent]
            }
            return ["ok": true, "playlists": pls, "message": "共有 \(pls.count) 个本地歌单"]

        case "get":
            let list = repository.tracks(inPlaylistName: name)
            let items: [[String: Any]] = list.map { t in
                ["videoId": t.videoId, "title": t.title, "artist": t.artist, "duration": Int(t.duration)]
            }
            return ["ok": true, "playlist": name, "count": items.count, "tracks": items, "message": "歌单「\(name)」共 \(items.count) 首"]

        case "create", "add_tracks":
            guard !name.isEmpty else { return ["ok": false, "message": "缺少 playlist_name"] }
            let pl = try repository.upsertPlaylist(name: name, addingTrackIds: trackIds, createdByAgent: true)
            reloadLibrary()
            return ["ok": true, "message": "歌单「\(pl.name)」现有 \(pl.trackIds.count) 首歌"]

        case "remove_tracks":
            guard !name.isEmpty else { return ["ok": false, "message": "缺少 playlist_name"] }
            guard let updated = try repository.removeTrackIds(trackIds, fromPlaylistName: name) else {
                return ["ok": false, "message": "未找到歌单「\(name)」"]
            }
            reloadLibrary()
            return ["ok": true, "message": "已从「\(updated.name)」移除，剩余 \(updated.trackIds.count) 首"]

        case "rename":
            guard let newName = args["new_name"] as? String, !newName.isEmpty else {
                return ["ok": false, "message": "缺少 new_name"]
            }
            guard let updated = try repository.renamePlaylist(oldName: name, newName: newName) else {
                return ["ok": false, "message": "未找到歌单「\(name)」"]
            }
            reloadLibrary()
            return ["ok": true, "message": "歌单已重命名为「\(updated.name)」"]

        case "delete":
            let ok = try repository.deletePlaylist(name: name)
            reloadLibrary()
            return ["ok": ok, "message": ok ? "已删除歌单「\(name)」" : "未找到歌单「\(name)」"]

        case "play":
            let list = repository.tracks(inPlaylistName: name)
            guard !list.isEmpty else { return ["ok": false, "message": "歌单「\(name)」为空或不存在"] }
            let shuffled = (args["shuffled"] as? Bool) ?? false
            player.playAll(list, shuffled: shuffled)
            return ["ok": true, "played": true, "message": "开始\(shuffled ? "随机" : "")播放歌单「\(name)」"]

        default:
            return ["ok": false, "message": "未知歌单动作: \(action)"]
        }
    }

    private func intArg(_ raw: Any?) -> Int? {
        if let i = raw as? Int { return i }
        if let d = raw as? Double { return Int(d) }
        if let s = raw as? String { return Int(s) }
        return nil
    }

    private func doubleArg(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d }
        if let i = raw as? Int { return Double(i) }
        if let s = raw as? String { return Double(s) }
        return nil
    }
}
