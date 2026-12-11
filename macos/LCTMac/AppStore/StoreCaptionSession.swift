import Combine
import Foundation
import os

// The Store app uses the shared capture services without the direct build's file logger.
private let captureLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "LCT", category: "capture")

func appLog(_ message: String) {
    captureLog.debug("\(message, privacy: .private)")
}

@MainActor
final class StoreCaptionSession: ObservableObject {
    enum State {
        case idle, starting, recording, stopping

        var label: String {
            switch self {
            case .idle: return "Ready"
            case .starting: return "Preparing captions…"
            case .recording: return "Listening"
            case .stopping: return "Stopping…"
            }
        }
    }

    @Published var source: AudioSource = .system
    @Published var language: SourceLanguage = .english
    @Published private(set) var state: State = .idle
    @Published private(set) var lines: [TranscriptionResult] = []
    @Published private(set) var message: String?

    var isCapturing: Bool { state != .idle }

    private let capture = AudioCaptureService(config: AudioCaptureConfig(allowsScreenCaptureFallback: false))
    private var engine: (any SpeechRecognitionEngine)?
    private var speechErrors: AnyCancellable?
    private var startup: Task<Void, Never>?

    func start() {
        guard state == .idle else { return }
        state = .starting
        lines.removeAll()
        message = nil
        let selectedSource = source
        let selectedLanguage = language
        let kind = SpeechEngineSelection.engineKind(transcriberEngineAvailable: SpeechEngineAvailability.isTranscriberEngineAvailable)
        let speech = SpeechEngineFactory.makeEngine(kind: kind, language: selectedLanguage)
        engine = speech
        speech.onTranscription = { [weak self] result in self?.display(result) }
        speech.onModelDownloadStatus = { [weak self] language in
            self?.message = language.map { "Downloading the on-device speech model for \($0.displayName)…" }
        }
        speechErrors = speech.lastErrorPublisher.compactMap { $0 }.sink { [weak self] error in
            self?.message = error
            self?.stop()
        }
        capture.onSystemAudioAuthorizationDenied = { [weak self] _ in
            self?.message = "Allow LCT in System Settings → Privacy & Security → Screen & System Audio Recording, then start again."
            self?.stop()
        }
        capture.onAudioBuffer = { [weak speech] buffer, source in
            speech?.appendAudioBuffer(buffer, source: source)
        }

        startup = Task {
            do {
                try Task.checkCancellation()
                try await speech.start(sources: [selectedSource], languages: [selectedSource: selectedLanguage])
                try Task.checkCancellation()
                switch selectedSource {
                case .system: try await capture.startCapture()
                case .microphone: try await capture.startMicrophoneOnlyCapture()
                }
                try Task.checkCancellation()
                startup = nil
                state = .recording
            } catch {
                startup = nil
                if !Task.isCancelled {
                    if let tapError = error as? SystemAudioTapError {
                        message = "Mac audio could not start (\(tapError)). Check System Audio Recording access or select Microphone."
                    } else {
                        message = error.localizedDescription
                    }
                }
                await finish()
            }
        }
    }

    func stop() {
        switch state {
        case .starting:
            state = .stopping
            startup?.cancel() // The startup task tears down after any pending system prompt.
        case .recording:
            state = .stopping
            Task { await finish() }
        case .stopping, .idle:
            break
        }
    }

    private func finish() async {
        state = .stopping
        speechErrors = nil
        await capture.stopCapture()
        await engine?.stop() // Drain final caption revisions before releasing the engine.
        capture.onAudioBuffer = nil
        capture.onSystemAudioAuthorizationDenied = nil
        engine = nil
        state = .idle
    }

    private func display(_ result: TranscriptionResult) {
        if lines.last?.id == result.id {
            lines[lines.count - 1] = result
        } else {
            lines.append(result)
        }
    }
}
