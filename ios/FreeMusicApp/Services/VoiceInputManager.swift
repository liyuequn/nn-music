import AVFoundation
import Foundation
import Speech

/// Non-isolated audio capture runner so AVAudioEngine's real-time audio thread tap
/// and SFSpeechRecognizer's background callbacks NEVER violate @MainActor isolation in Swift 6 / iOS 26+.
private final class AudioSpeechSession: @unchecked Sendable {
    private let audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var lastLevelReportTime: CFAbsoluteTime = 0
    private let lock = NSLock()
    private var isStopped = false

    func start(
        recognizer: SFSpeechRecognizer,
        onTranscript: @escaping @Sendable (String) -> Void,
        onLevel: @escaping @Sendable (Float) -> Void,
        onFailure: @escaping @Sendable (String) -> Void
    ) throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .measurement,
            options: [.duckOthers, .defaultToSpeaker, .allowBluetoothA2DP]
        )
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        #endif

        let inputNode = audioEngine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw NSError(
                domain: "VoiceInput",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "麦克风音频格式暂不可用，请重试"]
            )
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        self.recognitionRequest = request

        inputNode.removeTap(onBus: 0)
        // Pass format: nil so AVAudioEngine binds the valid hardware format safely
        // and this closure is completely nonisolated (safe on AURemoteIO::IOThread).
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            request.append(buffer)
            guard let self else { return }
            let now = CFAbsoluteTimeGetCurrent()
            if now - self.lastLevelReportTime >= 0.06 {
                self.lastLevelReportTime = now
                let rms = Self.computeRMS(buffer: buffer)
                onLevel(rms)
            }
        }

        audioEngine.prepare()
        try audioEngine.start()

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            self.lock.lock()
            let stopped = self.isStopped
            self.lock.unlock()
            if stopped { return }

            if let result {
                onTranscript(result.bestTranscription.formattedString)
            }
            if let error {
                let nsErr = error as NSError
                // Ignore expected cancellation/end-of-speech codes
                if nsErr.code != 216 && nsErr.code != 203 && nsErr.code != 1110 {
                    onFailure(error.localizedDescription)
                }
            }
        }
    }

    func finishAudioInput() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
    }

    func stopAll() {
        lock.lock()
        isStopped = true
        lock.unlock()

        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    private static func computeRMS(buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<frameCount {
            let s = channelData[i]
            sum += s * s
        }
        let rms = sqrt(sum / Float(frameCount))
        return min(1.0, max(0.0, rms * 10.0))
    }
}

@MainActor
final class VoiceInputManager: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var transcript = ""
    @Published private(set) var audioLevel: Float = 0.0
    @Published var errorMessage: String?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private var activeSession: AudioSpeechSession?

    func ensurePermissions() async -> Bool {
        let speechStatus: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
        guard speechStatus == .authorized else {
            errorMessage = "请在系统设置中开启「妞妞音乐」的语音识别权限"
            return false
        }

        let micGranted: Bool = await AVAudioApplication.requestRecordPermission()
        guard micGranted else {
            errorMessage = "请在系统设置中开启「妞妞音乐」的麦克风权限"
            return false
        }
        return true
    }

    func startRecording() async -> Bool {
        errorMessage = nil
        guard await ensurePermissions() else { return false }
        guard let recognizer, recognizer.isAvailable else {
            errorMessage = "当前设备语音识别服务暂不可用"
            return false
        }

        activeSession?.stopAll()
        activeSession = nil
        transcript = ""
        audioLevel = 0

        let capture = AudioSpeechSession()
        do {
            try capture.start(
                recognizer: recognizer,
                onTranscript: { [weak self] text in
                    Task { @MainActor [weak self] in
                        self?.transcript = text
                    }
                },
                onLevel: { [weak self] level in
                    Task { @MainActor [weak self] in
                        self?.audioLevel = level
                    }
                },
                onFailure: { [weak self] msg in
                    Task { @MainActor [weak self] in
                        guard let self, self.isRecording else { return }
                        self.errorMessage = msg
                    }
                }
            )
            self.activeSession = capture
            self.isRecording = true
            return true
        } catch {
            capture.stopAll()
            errorMessage = "录音启动失败: \(error.localizedDescription)"
            isRecording = false
            return false
        }
    }

    func stopRecording(commit: Bool) async -> String {
        guard isRecording, let capture = activeSession else { return "" }
        capture.finishAudioInput()
        if commit {
            // Brief flush window so the recognizer emits the final words cleanly
            try? await Task.sleep(nanoseconds: 280_000_000)
        }
        let captured = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        capture.stopAll()
        activeSession = nil
        isRecording = false
        audioLevel = 0
        transcript = ""
        return commit ? captured : ""
    }
}
