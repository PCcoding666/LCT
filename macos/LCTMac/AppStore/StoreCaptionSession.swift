import Combine
import Foundation
import os
@preconcurrency import AVFoundation

// Shared speech and capture services log to the unified log in the Store app.
private let captureLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "LCT", category: "capture")

func appLog(_ message: String) {
    captureLog.debug("\(message, privacy: .private)")
}

@MainActor
final class StoreCaptionSession: ObservableObject {
    enum State {
        case idle, starting, listening, stopping

        var label: String {
            switch self {
            case .idle: return "Ready"
            case .starting: return "Preparing captions…"
            case .listening: return "Microphone on"
            case .stopping: return "Stopping…"
            }
        }
    }

    @Published var language: SourceLanguage = .english
    @Published private(set) var state: State = .idle
    @Published private(set) var lines: [TranscriptionResult] = []
    @Published private(set) var message: String?
    @Published private(set) var downloadingLanguage: SourceLanguage?

    private var audioEngine: AVAudioEngine?
    private var speechEngine: (any SpeechRecognitionEngine)?
    private var speechErrors: AnyCancellable?
    private var startup: Task<Void, Never>?

    func start() {
        guard state == .idle else { return }
        state = .starting
        lines.removeAll()
        message = nil

        let selectedLanguage = language
        startup = Task { [self] in
            do {
                try Task.checkCancellation()
                guard await MicrophoneCapture.ensurePermission() else {
                    if !Task.isCancelled {
                        message = "Allow LCT in System Settings → Privacy & Security → Microphone, then start again."
                    }
                    await finish()
                    return
                }
                try Task.checkCancellation()

                let kind = SpeechEngineSelection.engineKind(
                    transcriberEngineAvailable: SpeechEngineAvailability.isTranscriberEngineAvailable
                )
                let speech = SpeechEngineFactory.makeEngine(kind: kind, language: selectedLanguage)
                speechEngine = speech
                speech.onTranscription = { [weak self] result in self?.display(result) }
                speech.onModelDownloadStatus = { [weak self] language in self?.downloadingLanguage = language }
                speechErrors = speech.lastErrorPublisher.compactMap { $0 }.sink { [weak self] error in
                    self?.message = error
                    if self?.state == .listening { self?.stop() }
                }
                try await speech.start(sources: [.microphone], languages: [.microphone: selectedLanguage])
                try Task.checkCancellation()

                let engine = AVAudioEngine()
                try MicrophoneCapture.start(engine: engine) { [weak speech] buffer in
                    speech?.appendAudioBuffer(buffer, source: .microphone)
                }
                audioEngine = engine
                state = .listening
                startup = nil
            } catch {
                if !Task.isCancelled, message == nil {
                    message = error.localizedDescription
                }
                await finish()
            }
        }
    }

    func stop() {
        switch state {
        case .starting:
            state = .stopping
            startup?.cancel()
        case .listening:
            state = .stopping
            Task { await finish() }
        case .stopping, .idle:
            break
        }
    }

    private func finish() async {
        state = .stopping
        speechErrors = nil
        if let audioEngine {
            MicrophoneCapture.stop(engine: audioEngine)
            self.audioEngine = nil
        }
        await speechEngine?.stop()
        speechEngine = nil
        downloadingLanguage = nil
        startup = nil
        state = .idle
    }

    private func display(_ result: TranscriptionResult) {
        if let index = lines.lastIndex(where: { $0.id == result.id }) {
            lines[index] = result
        } else {
            lines.append(result)
            if lines.count > 100 {
                lines.removeFirst()
            }
        }
    }
}
