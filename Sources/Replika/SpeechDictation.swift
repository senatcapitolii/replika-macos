import AVFoundation
import Speech

@MainActor
final class SpeechDictation {
    enum Failure: Error {
        case speechPermission, microphonePermission, unavailable, microphone, noSpeech, unfinished

        var key: TextKey {
            switch self {
            case .speechPermission, .microphonePermission: .micPermission
            case .unavailable: .speechNotSupported
            case .microphone: .micError
            case .noSpeech: .noSpeech
            case .unfinished: .speechInterrupted
            }
        }
    }

    // The input tap appends buffers on the audio thread. We stop the tap before ending the request.
    private final class AudioInput: @unchecked Sendable {
        let request: SFSpeechAudioBufferRecognitionRequest

        init(_ request: SFSpeechAudioBufferRecognitionRequest) {
            self.request = request
        }
    }

    private let engine = AVAudioEngine()
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private var recognizer: SFSpeechRecognizer?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var finalizationTimeout: Task<Void, Never>?
    private var hasInputTap = false
    private var transcript = ""
    private let onTranscript: (String) -> Void
    private var onCompletion: ((Result<String, Failure>) -> Void)?

    init(onTranscript: @escaping (String) -> Void, onCompletion: @escaping (Result<String, Failure>) -> Void) {
        self.onTranscript = onTranscript
        self.onCompletion = onCompletion
    }

    static func requestPermissions() async throws {
        var speech = SFSpeechRecognizer.authorizationStatus()
        if speech == .notDetermined {
            speech = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status)
                }
            }
        }
        try Task.checkCancellation()
        guard speech == .authorized else { throw Failure.speechPermission }

        var microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            microphone = await AVCaptureDevice.requestAccess(for: .audio)
        }
        try Task.checkCancellation()
        guard microphone else { throw Failure.microphonePermission }
    }

    private static let supported = SFSpeechRecognizer.supportedLocales().sorted {
        $0.identifier < $1.identifier
    }

    static func locale(for code: String) -> Locale? {
        let matching = supported.filter { AppLanguage.normalizedCode($0.identifier) == code }
        for preferred in Locale.preferredLanguages + ["en-US", "de-DE", "es-ES", "fr-FR", "it-IT", "zh-CN", "zh-TW"] {
            if let result = matching.first(where: { $0.identifier == preferred }) { return result }
        }
        return matching.first
    }

    func start(locale: Locale) throws {
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw Failure.unavailable
        }
        self.recognizer = recognizer
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0 && format.sampleRate > 0 else { throw Failure.microphone }

        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        recognitionTask = recognizer.recognitionTask(with: request) { @Sendable [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failed = error != nil
            Task { @MainActor [weak self] in
                self?.receive(text: text, isFinal: isFinal, failed: failed)
            }
        }

        let audio = AudioInput(request)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable buffer, _ in
            audio.request.append(buffer)
        }
        hasInputTap = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            cancel()
            throw Failure.microphone
        }
    }

    func finish() {
        stopAudio()
        request.endAudio()
        recognitionTask?.finish()
        finalizationTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self else { return }
            complete(.failure(transcript.isEmpty ? .noSpeech : .unfinished))
        }
    }

    func cancel() {
        onCompletion = nil
        finalizationTimeout?.cancel()
        finalizationTimeout = nil
        stopAudio()
        recognitionTask?.cancel()
        recognitionTask = nil
        recognizer = nil
    }

    private func receive(text: String?, isFinal: Bool, failed: Bool) {
        guard onCompletion != nil else { return }
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            transcript = text
            onTranscript(text)
        }
        if isFinal {
            complete(transcript.isEmpty ? .failure(.noSpeech) : .success(transcript))
        } else if failed {
            complete(.failure(transcript.isEmpty ? .noSpeech : .unfinished))
        }
    }

    private func stopAudio() {
        if engine.isRunning { engine.stop() }
        if hasInputTap {
            engine.inputNode.removeTap(onBus: 0)
            hasInputTap = false
        }
    }

    private func complete(_ result: Result<String, Failure>) {
        let callback = onCompletion
        cancel()
        callback?(result)
    }
}
