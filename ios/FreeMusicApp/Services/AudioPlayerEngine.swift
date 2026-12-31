import AVFoundation
import Combine
import Foundation
import FreeMusicCore
import MediaPlayer
#if canImport(UIKit)
import UIKit
#endif

@MainActor
final class AudioPlayerEngine: ObservableObject {
    @Published private(set) var currentTrack: LocalTrack?
    @Published private(set) var queue: [LocalTrack] = []
    @Published private(set) var currentIndex: Int = -1
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published var playbackMode: PlaybackMode = .repeatAll
    @Published private(set) var sleepTimerEndDate: Date?
    @Published private(set) var sleepAfterCurrentTrack: Bool = false

    private let player = AVPlayer()
    private let repository: LibraryRepository
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var sleepCheckTimer: Timer?

    init(repository: LibraryRepository) {
        self.repository = repository
        configureAudioSession()
        configureRemoteCommands()
        observePlaybackProgress()
    }

    deinit {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        sleepCheckTimer?.invalidate()
    }

    func configureAudioSessionForPlayback() {
        configureAudioSession()
    }

    private func configureAudioSession() {
        #if os(iOS)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            print("[AudioPlayerEngine] Failed to configure AVAudioSession: \(error)")
        }
        #endif
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }
        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }
        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }
            return .success
        }
        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor in self?.seek(to: posEvent.positionTime) }
            return .success
        }
    }

    private func observePlaybackProgress() {
        let interval = CMTime(seconds: 0.25, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let sec = time.seconds
                if sec.isFinite && sec >= 0 {
                    self.currentTime = sec
                }
                if let itemDur = self.player.currentItem?.duration.seconds, itemDur.isFinite && itemDur > 0 {
                    self.duration = itemDur
                }
                self.isPlaying = self.player.timeControlStatus == .playing
                self.updateNowPlayingInfo()
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                guard let self,
                      let item = notification.object as? AVPlayerItem,
                      item === self.player.currentItem else { return }
                self.handleTrackEnded()
            }
        }
    }

    private func handleTrackEnded() {
        if sleepAfterCurrentTrack {
            sleepAfterCurrentTrack = false
            pause()
            return
        }
        if playbackMode == .repeatOne, let current = currentTrack {
            seek(to: 0)
            player.play()
            isPlaying = true
            try? repository.incrementPlayCount(videoId: current.videoId)
            return
        }
        next()
    }

    func cyclePlaybackMode() {
        playbackMode = playbackMode.nextMode
    }

    func setPlaybackMode(_ mode: PlaybackMode) {
        playbackMode = mode
    }

    func setSleepTimer(minutes: Int?, afterCurrent: Bool = false) {
        sleepCheckTimer?.invalidate()
        sleepCheckTimer = nil
        sleepTimerEndDate = nil
        sleepAfterCurrentTrack = afterCurrent

        if afterCurrent {
            return
        }
        guard let minutes, minutes > 0 else {
            return
        }
        let endDate = Date().addingTimeInterval(TimeInterval(minutes * 60))
        sleepTimerEndDate = endDate
        sleepCheckTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let target = self.sleepTimerEndDate else { return }
                if Date() >= target {
                    self.sleepTimerEndDate = nil
                    self.sleepCheckTimer?.invalidate()
                    self.sleepCheckTimer = nil
                    self.pause()
                }
            }
        }
    }

    var sleepTimerStatusText: String? {
        if sleepAfterCurrentTrack { return "播完当前停止" }
        guard let end = sleepTimerEndDate else { return nil }
        let rem = max(0, Int(end.timeIntervalSinceNow.rounded()))
        let m = rem / 60
        let s = rem % 60
        return String(format: "%d:%02d 后停止", m, s)
    }

    func playTrack(_ track: LocalTrack, inQueue newQueue: [LocalTrack]? = nil) {
        configureAudioSession()
        if let newQueue {
            queue = newQueue
            currentIndex = newQueue.firstIndex(where: { $0.videoId == track.videoId }) ?? 0
        } else if let existingIdx = queue.firstIndex(where: { $0.videoId == track.videoId }) {
            currentIndex = existingIdx
        } else {
            let insertPos = min(max(0, currentIndex + 1), queue.count)
            queue.insert(track, at: insertPos)
            currentIndex = insertPos
        }
        startItem(track)
    }

    func playAll(_ tracks: [LocalTrack], shuffled: Bool = false) {
        guard !tracks.isEmpty else { return }
        if shuffled {
            playbackMode = .shuffle
            let mixed = tracks.shuffled()
            playTrack(mixed[0], inQueue: mixed)
        } else {
            playTrack(tracks[0], inQueue: tracks)
        }
    }

    func insertNext(_ track: LocalTrack) {
        if queue.isEmpty {
            playTrack(track, inQueue: [track])
            return
        }
        let currentId = currentTrack?.videoId
        queue.removeAll { $0.videoId == track.videoId }
        if let currentId, let idx = queue.firstIndex(where: { $0.videoId == currentId }) {
            currentIndex = idx
        }
        let insertAt = min(currentIndex + 1, queue.count)
        queue.insert(track, at: insertAt)
    }

    func enqueue(_ track: LocalTrack) {
        if queue.isEmpty {
            playTrack(track, inQueue: [track])
            return
        }
        if !queue.contains(where: { $0.videoId == track.videoId }) {
            queue.append(track)
        }
    }

    func clearQueue(keepCurrent: Bool = true) {
        if keepCurrent, let cur = currentTrack {
            queue = [cur]
            currentIndex = 0
        } else {
            pause()
            player.replaceCurrentItem(with: nil)
            queue = []
            currentTrack = nil
            currentIndex = -1
            currentTime = 0
            duration = 0
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
    }

    func refreshTrackMetadata(_ updated: LocalTrack) {
        if currentTrack?.videoId == updated.videoId {
            currentTrack = updated
            updateNowPlayingInfo()
        }
        if let idx = queue.firstIndex(where: { $0.videoId == updated.videoId }) {
            queue[idx] = updated
        }
    }

    private func startItem(_ track: LocalTrack) {
        let fileURL = repository.absoluteURL(forRelativePath: track.audioRelativePath)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            print("[AudioPlayerEngine] Audio file missing at \(fileURL.path)")
            return
        }

        let item = AVPlayerItem(url: fileURL)
        player.replaceCurrentItem(with: item)
        currentTrack = track
        currentTime = 0
        duration = track.duration
        player.play()
        isPlaying = true
        try? repository.incrementPlayCount(videoId: track.videoId)
        updateNowPlayingInfo()
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            resume()
        }
    }

    func pause() {
        player.pause()
        isPlaying = false
        updateNowPlayingInfo()
    }

    func resume() {
        configureAudioSession()
        if currentTrack == nil, let first = queue.first ?? repository.allTracks().first {
            playTrack(first, inQueue: queue.isEmpty ? repository.allTracks() : queue)
            return
        }
        player.play()
        isPlaying = true
        updateNowPlayingInfo()
    }

    func next() {
        guard !queue.isEmpty else { return }
        if playbackMode == .shuffle && queue.count > 1 {
            var candidates = Array(queue.indices)
            candidates.removeAll { $0 == currentIndex }
            if let picked = candidates.randomElement() {
                currentIndex = picked
                startItem(queue[picked])
                return
            }
        }
        let nextIdx = (currentIndex + 1) % queue.count
        currentIndex = nextIdx
        startItem(queue[nextIdx])
    }

    func previous() {
        guard !queue.isEmpty else { return }
        if currentTime > 3 {
            seek(to: 0)
            return
        }
        let prevIdx = (currentIndex - 1 + queue.count) % queue.count
        currentIndex = prevIdx
        startItem(queue[prevIdx])
    }

    func seek(to seconds: TimeInterval) {
        let clamped = max(0, min(seconds, max(duration, 1)))
        let target = CMTime(seconds: clamped, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        player.seek(to: target)
        currentTime = clamped
        updateNowPlayingInfo()
    }

    func handleTrackDeleted(videoId: String) {
        queue.removeAll { $0.videoId == videoId }
        if currentTrack?.videoId == videoId {
            player.pause()
            player.replaceCurrentItem(with: nil)
            currentTrack = nil
            isPlaying = false
            currentTime = 0
            duration = 0
            currentIndex = -1
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        } else if let curId = currentTrack?.videoId,
                  let idx = queue.firstIndex(where: { $0.videoId == curId }) {
            currentIndex = idx
        }
    }

    private func updateNowPlayingInfo() {
        guard let track = currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyPlaybackDuration: max(duration, track.duration),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]

        #if canImport(UIKit)
        if let coverRel = track.coverRelativePath {
            let coverURL = repository.absoluteURL(forRelativePath: coverRel)
            if let img = UIImage(contentsOfFile: coverURL.path) {
                info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
            }
        }
        #endif

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
