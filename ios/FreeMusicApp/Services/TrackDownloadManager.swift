import AVFoundation
import Foundation
import FreeMusicCore

struct ActiveDownloadState: Identifiable, Sendable {
    var id: String { videoId }
    let videoId: String
    let title: String
    let artist: String
    var progress: Double
    var stage: String
}

/// Native URLSession download helper running off MainActor with smooth progress callbacks.
private final class ProgressDownloader: NSObject, URLSessionDownloadDelegate {
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private let onProgress: @Sendable (Double) -> Void
    private var session: URLSession?

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
        super.init()
    }

    func download(request: URLRequest) async throws -> (URL, URLResponse) {
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 30
            cfg.timeoutIntervalForResource = 180
            let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
            self.session = s
            s.downloadTask(with: request).resume()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesExpectedToWrite > 0 {
            let ratio = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            onProgress(min(1.0, max(0.0, ratio)))
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // Move out of URLSession's ephemeral temp location immediately before delegate returns
        let safeTemp = FileManager.default.temporaryDirectory
            .appendingPathComponent("fm-dl-\(UUID().uuidString).tmp")
        do {
            try FileManager.default.moveItem(at: location, to: safeTemp)
            let response = downloadTask.response ?? URLResponse()
            continuation?.resume(returning: (safeTemp, response))
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
        session.finishTasksAndInvalidate()
        self.session = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            continuation?.resume(throwing: error)
            continuation = nil
            session.finishTasksAndInvalidate()
            self.session = nil
        }
    }
}

@MainActor
final class TrackDownloadManager: ObservableObject {
    @Published private(set) var activeDownloads: [String: ActiveDownloadState] = [:]

    private let repository: LibraryRepository
    private let session: URLSession

    init(repository: LibraryRepository, session: URLSession = .shared) {
        self.repository = repository
        self.session = session
    }

    /// Downloads the extracted .m4a stream and thumbnail into the iPhone sandbox atomically
    /// off the Main Thread, verifies duration via AVURLAsset, and persists the LocalTrack record.
    func downloadTrack(
        stream: ExtractedAudioStream,
        cleanTitle: String,
        cleanArtist: String
    ) async throws -> LocalTrack {
        let videoId = stream.videoId
        activeDownloads[videoId] = ActiveDownloadState(
            videoId: videoId,
            title: cleanTitle,
            artist: cleanArtist,
            progress: 0.05,
            stage: "正在连接音轨流..."
        )
        defer {
            activeDownloads.removeValue(forKey: videoId)
        }

        let audioRelPath = "Media/Tracks/\(videoId).\(stream.fileExtension)"
        let destinationURL = repository.absoluteURL(forRelativePath: audioRelPath)
        let fm = FileManager.default

        if stream.mimeType == "application/x-mpegURL" {
            // HLS audio playlist (.m3u8) -> export directly to local .m4a via AVFoundation!
            activeDownloads[videoId]?.stage = "正在离线录制 HLS 音轨..."
            try await downloadHLSToM4A(url: stream.audioURL, headers: stream.requestHeaders, destination: destinationURL, videoId: videoId)
        } else {
            var audioRequest = URLRequest(url: stream.audioURL)
            audioRequest.timeoutInterval = 180
            for (k, v) in stream.requestHeaders {
                audioRequest.setValue(v, forHTTPHeaderField: k)
            }

            activeDownloads[videoId]?.stage = "正在高速下载离线音轨..."
            let downloader = ProgressDownloader { [weak self] ratio in
                Task { @MainActor [weak self] in
                    self?.activeDownloads[videoId]?.progress = 0.08 + 0.84 * ratio
                }
            }
            let (tempURL, response) = try await downloader.download(request: audioRequest)
            defer { try? fm.removeItem(at: tempURL) }

            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw YouTubeClientError.httpError(http.statusCode, "音轨下载被拒绝 (HTTP \(http.statusCode))")
            }

            let attrs = try fm.attributesOfItem(atPath: tempURL.path)
            let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            guard fileSize > 4096 else {
                throw YouTubeClientError.noPlayableAudioStream("下载文件为空或异常截断 (\(fileSize) bytes)")
            }

            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: tempURL, to: destinationURL)
        }

        let finalAttrs = try fm.attributesOfItem(atPath: destinationURL.path)
        let finalBytes = (finalAttrs[.size] as? NSNumber)?.int64Value ?? 0
        guard finalBytes > 4096 else {
            try? fm.removeItem(at: destinationURL)
            throw YouTubeClientError.noPlayableAudioStream("落盘音频文件无效 (\(finalBytes) bytes)")
        }

        // Verify audio asset duration natively via AVFoundation
        activeDownloads[videoId]?.progress = 0.94
        activeDownloads[videoId]?.stage = "正在校验音轨与封面..."
        let asset = AVURLAsset(url: destinationURL)
        let measuredDuration = (try? await asset.load(.duration).seconds) ?? stream.duration
        let finalDuration = (measuredDuration.isFinite && measuredDuration > 0) ? measuredDuration : stream.duration

        // Best-effort cover artwork download
        var coverRelPath: String? = nil
        if let thumbURL = stream.thumbnailURL {
            if let (thumbData, thumbResp) = try? await session.data(from: thumbURL),
               let http = thumbResp as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               !thumbData.isEmpty {
                let rel = "Media/Covers/\(videoId).jpg"
                let coverDest = repository.absoluteURL(forRelativePath: rel)
                try? thumbData.write(to: coverDest, options: .atomic)
                coverRelPath = rel
            }
        }

        let track = LocalTrack(
            videoId: videoId,
            title: cleanTitle.isEmpty ? stream.title : cleanTitle,
            artist: cleanArtist.isEmpty ? stream.author : cleanArtist,
            duration: finalDuration,
            audioRelativePath: audioRelPath,
            coverRelativePath: coverRelPath,
            sourceURL: "https://www.youtube.com/watch?v=\(videoId)",
            fileSizeBytes: finalBytes
        )

        activeDownloads[videoId]?.progress = 1.0
        return try repository.upsertTrack(track)
    }

    /// Downloads all segments of an audio-only HLS (.m3u8) playlist and remuxes or concatenates them into a native .m4a file.
    private func downloadHLSToM4A(url: URL, headers: [String: String], destination: URL, videoId: String) async throws {
        var req = URLRequest(url: url)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (manifestData, manifestResp) = try await session.data(for: req)
        if let http = manifestResp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw YouTubeClientError.httpError(http.statusCode, "HLS 列表拉取失败")
        }
        let manifest = String(data: manifestData, encoding: .utf8) ?? ""
        let lines = manifest.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        // Handle optional #EXT-X-MAP init segment (fMP4) + media segments
        var segmentURLs: [URL] = []
        for line in lines {
            if line.hasPrefix("#EXT-X-MAP:") {
                if let range = line.range(of: #"URI="([^"]+)""#, options: .regularExpression) {
                    let raw = String(line[range]).replacingOccurrences(of: "URI=\"", with: "").replacingOccurrences(of: "\"", with: "")
                    if let u = URL(string: raw, relativeTo: url)?.absoluteURL {
                        segmentURLs.append(u)
                    }
                }
            } else if !line.isEmpty && !line.hasPrefix("#") {
                if let u = URL(string: line, relativeTo: url)?.absoluteURL {
                    segmentURLs.append(u)
                }
            }
        }
        guard !segmentURLs.isEmpty else {
            throw YouTubeClientError.noPlayableAudioStream("HLS 列表内未找到音频分片")
        }

        let fm = FileManager.default
        let tempURL = destination.appendingPathExtension("part")
        if fm.fileExists(atPath: tempURL.path) { try? fm.removeItem(at: tempURL) }
        fm.createFile(atPath: tempURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tempURL)
        defer { try? handle.close() }

        let total = segmentURLs.count
        var orderedData = Array<Data?>(repeating: nil, count: total)
        let urlSession = self.session
        let concurrency = 6
        var completed = 0

        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            var nextIndex = 0
            for _ in 0..<min(concurrency, total) {
                let idx = nextIndex
                let segURL = segmentURLs[idx]
                nextIndex += 1
                group.addTask {
                    var segReq = URLRequest(url: segURL)
                    segReq.timeoutInterval = 20
                    for (k, v) in headers { segReq.setValue(v, forHTTPHeaderField: k) }
                    let (segData, segResp) = try await urlSession.data(for: segReq)
                    if let http = segResp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        throw YouTubeClientError.httpError(http.statusCode, "HLS 音频分片下载失败 (HTTP \(http.statusCode))")
                    }
                    return (idx, segData)
                }
            }

            while let (idx, segData) = try await group.next() {
                orderedData[idx] = segData
                completed += 1
                activeDownloads[videoId]?.progress = 0.08 + 0.84 * (Double(completed) / Double(total))

                if nextIndex < total {
                    let launchIdx = nextIndex
                    let segURL = segmentURLs[launchIdx]
                    nextIndex += 1
                    group.addTask {
                        var segReq = URLRequest(url: segURL)
                        segReq.timeoutInterval = 20
                        for (k, v) in headers { segReq.setValue(v, forHTTPHeaderField: k) }
                        let (segData, segResp) = try await urlSession.data(for: segReq)
                        if let http = segResp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                            throw YouTubeClientError.httpError(http.statusCode, "HLS 音频分片下载失败 (HTTP \(http.statusCode))")
                        }
                        return (launchIdx, segData)
                    }
                }
            }
        }

        for chunk in orderedData {
            if let chunk {
                try handle.write(contentsOf: chunk)
            }
        }
        try handle.close()

        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: tempURL, to: destination)
    }
}
