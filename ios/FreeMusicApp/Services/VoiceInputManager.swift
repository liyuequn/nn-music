import AVFoundation
import Foundation
import Speech

@MainActor
final class VoiceInputManager: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var transcript = ""
    @Published private(set) var audioLevel: Float = 0.0
    @Published var errorMessage: String?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private let audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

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

        stopEngineOnly()
        transcript = ""
        audioLevel = 0

        #if os(iOS)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.duckOthers, .defaultToSpeaker, .allowBluetoothHFP]
            )
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            errorMessage = "麦克风启动失败: \(error.localizedDescription)"
            return false
        }
        #endif

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        self.recognitionRequest = request

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            request.append(buffer)
            let rms = Self.computeRMS(buffer: buffer)
            Task { @MainActor [weak self] in
                self?.audioLevel = rms
            }
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            stopEngineOnly()
            errorMessage = "录音引擎启动失败: \(error.localizedDescription)"
            return false
        }

        isRecording = true

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let result {
                    self.transcript = result.bestTranscription.formattedString
                }
                if error != nil {
                    self.stopEngineOnly()
                }
            }
        }
        return true
    }

    func stopRecording(commit: Bool) async -> String {
        guard isRecording else { return "" }
        recognitionRequest?.endAudio()
        if commit {
            // Brief flush window so the recognizer emits the final words cleanly
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        let captured = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        stopEngineOnly()
        transcript = ""
        return commit ? captured : ""
    }

    private func stopEngineOnly() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        isRecording = false
        audioLevel = 0
    }

    private nonisolated static func computeRMS(buffer: AVAudioPCMBuffer) -> Float {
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
