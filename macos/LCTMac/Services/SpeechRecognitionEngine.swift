import Foundation
import Combine
@preconcurrency import AVFoundation

/// Which concrete recognizer backs a `SpeechRecognitionEngine`.
enum SpeechEngineKind: String, Equatable {
    /// SFSpeechRecognizer lanes (macOS 15+). On-device mode allows only one
    /// active recognition task per process, so two lanes keep cancelling each
    /// other (error 1110) — dual-lane capture is not really concurrent.
    case sfSpeechRecognizer = "sf"
    /// SpeechAnalyzer + SpeechTranscriber (macOS 26+). One analyzer per lane;
    /// lanes recognize truly concurrently and may use different languages.
    case speechTranscriber = "analyzer"
    /// Downloadable Qwen3-ASR-1.7B MLX engine (Apple Silicon). One shared
    /// model, per-lane VAD streams; lanes may use different languages.
    case qwen3ASR = "qwen3"
}

/// Whether on-device recognition can use a language right now, only after a
/// model download, or not at all.
enum LanguageAvailability: Equatable {
    case installed
    case downloadable
    case unsupported

    /// Pure mapping from the Speech framework's answers: `isSupported` means
    /// the engine has a usable locale for the language (a download may still
    /// be required), `isInstalled` means the on-device assets are present.
    init(isSupported: Bool, isInstalled: Bool) {
        if isInstalled {
            self = .installed
        } else if isSupported {
            self = .downloadable
        } else {
            self = .unsupported
        }
    }
}

/// Contract every speech recognition engine fulfills. The view model talks to
/// the selected engine exclusively through this protocol. Sendable so the
/// capture service's @Sendable audio callbacks can hold the engine (the
/// MainActor engines are implicitly Sendable; their cross-thread entry point
/// is the lock-protected appendAudioBuffer).
@MainActor
protocol SpeechRecognitionEngine: AnyObject, Sendable {
    /// Which implementation backs this engine.
    var kind: SpeechEngineKind { get }

    /// Lane-tagged recognition results, delivered on the MainActor.
    var onTranscription: ((TranscriptionResult) -> Void)? { get set }

    /// User-presentable runtime error (nil clears it). Mirrors the old
    /// service's @Published lastError so the VM can keep its existing binding.
    var lastErrorPublisher: AnyPublisher<String?, Never> { get }

    /// Download progress of an on-device speech model: non-nil while a
    /// download for that language is in flight, nil when it ends. The legacy
    /// engine never downloads (it fails fast instead), so it never fires this.
    var onModelDownloadStatus: ((SourceLanguage?) -> Void)? { get set }

    var currentLanguage: SourceLanguage { get }
    func setLanguage(_ language: SourceLanguage)

    /// Start recognition, one independent lane per source. `languages`
    /// optionally overrides the recognition language per source; sources
    /// without an entry use `currentLanguage`.
    func start(sources: [AudioSource], languages: [AudioSource: SourceLanguage]) async throws

    /// Stop all lanes. Async because the SpeechAnalyzer engine's teardown
    /// (flushing final results) completes asynchronously; the legacy engine's
    /// synchronous teardown still satisfies this requirement.
    func stop() async

    /// Restart one lane with a new recognition language, leaving every other
    /// lane running. On failure the lane stays stopped, `lastError` describes
    /// what happened, and the error is rethrown.
    func restartLane(_ source: AudioSource, language: SourceLanguage) async throws

    /// Stop one lane live (muting an input mid-session), flushing its pending
    /// results, while every other lane keeps running. A lane that isn't
    /// running is a no-op.
    func stopLane(_ source: AudioSource) async

    /// Start one lane live while the engine's other lanes keep running —
    /// re-enabling a muted input mid-session. On failure the lane stays
    /// stopped, `lastError` describes what happened, and the error is rethrown.
    func startLane(_ source: AudioSource, language: SourceLanguage) async throws

    /// On-device availability of every source language on this device (which
    /// languages the language menu lists, and which need a model download).
    func languageAvailability() async -> [SourceLanguage: LanguageAvailability]

    /// Append one audio buffer to a lane. Called from realtime audio threads
    /// (two different threads in dual capture) — implementations must be
    /// thread-safe and must not block.
    nonisolated func appendAudioBuffer(_ buffer: AVAudioPCMBuffer, source: AudioSource)

    /// Numbers-only snapshot of the per-lane counters (used by the self-test
    /// report; contains no transcript content).
    func statsSnapshot() -> [AudioSource: LaneStats]

    /// Recent lane-scoped error descriptions for diagnostics (error messages
    /// only, never transcript content). Engines that don't track per-lane
    /// errors report an empty map.
    var laneErrorDescriptions: [AudioSource: [String]] { get }
}

extension SpeechRecognitionEngine {
    /// Default for engines that never download models.
    var onModelDownloadStatus: ((SourceLanguage?) -> Void)? {
        get { nil }
        set {}
    }

    /// Default for engines without per-lane error tracking.
    var laneErrorDescriptions: [AudioSource: [String]] { [:] }
}

/// Pure engine-selection and lane-degradation logic, kept free of any
/// Speech-framework dependency so it can be unit-tested directly.
enum SpeechEngineSelection {
    /// Pick the engine kind: the SpeechAnalyzer engine whenever it is compiled
    /// in and the OS supports it, otherwise the legacy SFSpeechRecognizer one.
    static func engineKind(transcriberEngineAvailable: Bool) -> SpeechEngineKind {
        transcriberEngineAvailable ? .speechTranscriber : .sfSpeechRecognizer
    }

    /// Resolve the user's engine preference against what this device can
    /// actually run. Qwen3 requires the preference, Apple Silicon, and a
    /// completed model download; anything missing falls back to the Apple
    /// engines so capture never dead-ends on an unavailable opt-in.
    static func resolveKind(
        preference: SpeechEnginePreference,
        qwen3Available: Bool,
        transcriberEngineAvailable: Bool
    ) -> SpeechEngineKind {
        if preference == .qwen3, qwen3Available {
            return .qwen3ASR
        }
        return engineKind(transcriberEngineAvailable: transcriberEngineAvailable)
    }

    /// Restrict requested capture lanes to what the engine can actually run.
    /// The legacy engine runs a single on-device task at a time, so a dual
    /// request degrades to the system-audio lane only (system audio is the
    /// primary caption source; the mic lane is the one dropped).
    static func effectiveSources(
        _ requested: [AudioSource],
        for kind: SpeechEngineKind
    ) -> (sources: [AudioSource], droppedMicrophone: Bool) {
        guard kind == .sfSpeechRecognizer,
              requested.contains(.system), requested.contains(.microphone) else {
            return (requested, false)
        }
        return (requested.filter { $0 == .system }, true)
    }
}

/// Whether the SpeechAnalyzer-based engine is usable in this build on this OS.
enum SpeechEngineAvailability {
    static var isTranscriberEngineAvailable: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            return SpeechTranscriberEngine.isAvailableOnThisDevice
        }
        return false
        #else
        return false
        #endif
    }
}

/// Builds the engine for a kind, falling back to the legacy engine when the
/// SpeechAnalyzer engine was requested but is not actually available.
@MainActor
enum SpeechEngineFactory {
    static func makeEngine(kind: SpeechEngineKind, language: SourceLanguage) -> any SpeechRecognitionEngine {
        switch kind {
        case .speechTranscriber:
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                return SpeechTranscriberEngine(language: language)
            }
            #endif
            appLog("[SpeechEngineFactory] SpeechAnalyzer engine unavailable; falling back to SFSpeechRecognizer")
            return SpeechAnalyzerService(language: language)
        case .sfSpeechRecognizer:
            return SpeechAnalyzerService(language: language)
        case .qwen3ASR:
            return Qwen3ASREngine(language: language)
        }
    }
}
