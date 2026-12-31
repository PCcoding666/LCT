import XCTest
import Combine
import AVFoundation
@testable import LCTMac

/// Tests for the HUD per-input mute switches: turning the microphone or the
/// system-audio input off/on while capturing must stop/start just that lane
/// live — the session, the transcript, and the sibling lane keep running —
/// and stay in sync with the settings page toggles. Everything is stubbed:
/// no real tap, no microphone engine, no TCC prompt, no network.
@MainActor
final class CaptureInputToggleTests: XCTestCase {

    // MARK: - Fakes

    private final class FakeSpeechEngine: SpeechRecognitionEngine {
        let kind: SpeechEngineKind
        var onTranscription: ((TranscriptionResult) -> Void)?
        private let lastErrorSubject = CurrentValueSubject<String?, Never>(nil)
        var lastErrorPublisher: AnyPublisher<String?, Never> {
            lastErrorSubject.eraseToAnyPublisher()
        }
        var onModelDownloadStatus: ((SourceLanguage?) -> Void)?
        private(set) var currentLanguage: SourceLanguage = .english
        private(set) var stoppedLanes: [AudioSource] = []
        var onStartLane: (() async throws -> Void)?
        private(set) var startedLanes: [(source: AudioSource, language: SourceLanguage)] = []

        init(kind: SpeechEngineKind = .speechTranscriber) {
            self.kind = kind
        }

        func setLanguage(_ language: SourceLanguage) {
            currentLanguage = language
        }

        func start(sources: [AudioSource], languages: [AudioSource: SourceLanguage]) async throws {}

        func stop() async {}

        func restartLane(_ source: AudioSource, language: SourceLanguage) async throws {}

        func stopLane(_ source: AudioSource) async {
            stoppedLanes.append(source)
        }

        func startLane(_ source: AudioSource, language: SourceLanguage) async throws {
            startedLanes.append((source, language))
            try await onStartLane?()
        }

        func languageAvailability() async -> [SourceLanguage: LanguageAvailability] { [:] }

        nonisolated func appendAudioBuffer(_ buffer: AVAudioPCMBuffer, source: AudioSource) {}

        func statsSnapshot() -> [AudioSource: LaneStats] { [:] }
    }

    private final class FakeSystemAudioTap: SystemAudioTapping, @unchecked Sendable {
        var onAudioBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)?
        var onFirstCallback: (@Sendable () -> Void)?
        var errorToThrow: Error?
        private(set) var startCallCount = 0
        private(set) var stopCallCount = 0

        func start() throws {
            startCallCount += 1
            if let errorToThrow { throw errorToThrow }
            // An authorized tap calls back immediately; keeps the watchdog quiet.
            onFirstCallback?()
        }

        func stop() {
            stopCallCount += 1
        }
    }

    // MARK: - Setup

    override func setUp() {
        super.setUp()
        PullMockURLProtocol.requestHandler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/api/version") {
                return .respond(200, Data(#"{"version":"0.0.0-test"}"#.utf8))
            }
            if path.hasSuffix("/api/tags") {
                return .respond(200, Data(#"{"models":[{"name":"test-model:1b"}]}"#.utf8))
            }
            if path.hasSuffix("/api/ps") {
                return .respond(200, Data(#"{"models":[{"name":"test-model:1b"}]}"#.utf8))
            }
            return .respond(200, Data())
        }
        UserDefaults.standard.removeObject(forKey: "LCTMacSettings")
    }

    override func tearDown() {
        PullMockURLProtocol.requestHandler = nil
        PullMockURLProtocol.log = nil
        AppSettings.resetSetupFlag()
        UserDefaults.standard.removeObject(forKey: "LCTMacSettings")
        super.tearDown()
    }

    /// A view model wired to stubbed Ollama and a fake system-audio tap. The
    /// microphone lane is never started for real in these tests.
    private func makeViewModel(
        settings: AppSettings,
        tap: FakeSystemAudioTap = FakeSystemAudioTap(),
        engineKind: SpeechEngineKind = .speechTranscriber,
        screenPermissionChecker: (() async -> Bool)? = nil
    ) -> (TranscriptionViewModel, FakeSpeechEngine, AudioCaptureService) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PullMockURLProtocol.self]
        var settings = settings
        settings.ollamaModel = "test-model:1b"
        settings.ollamaTimeout = 1
        let service = OllamaService(settings: settings, session: URLSession(configuration: config))
        let guardian = OllamaGuardian(
            ollamaPath: "/fake/ollama",
            ollamaURL: "http://localhost:11434",
            session: URLSession(configuration: config),
            launcher: FakeOllamaLauncher(),
            installationDetector: { .cli("/fake/ollama") },
            serveLogFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("LCTMacTests-ollama-\(UUID().uuidString).log"),
            startupPollInterval: 0.01,
            startupMaxAttempts: 5,
            stopGracePeriod: 0.1
        )
        let captureService = AudioCaptureService(
            makeSystemAudioTap: { tap },
            screenPermissionChecker: screenPermissionChecker
        )
        let engine = FakeSpeechEngine(kind: engineKind)
        let viewModel = TranscriptionViewModel(
            settings: settings,
            ollamaService: service,
            ollamaGuardian: guardian,
            audioCaptureService: captureService,
            speechEngine: engine
        )
        return (viewModel, engine, captureService)
    }

    /// A "capturing" view model with the given running lanes, set directly —
    /// no audio hardware is touched.
    private func makeCapturingViewModel(
        settings: AppSettings = AppSettings(),
        sources: [AudioSource] = [.system, .microphone],
        engineKind: SpeechEngineKind = .speechTranscriber,
        tap: FakeSystemAudioTap = FakeSystemAudioTap(),
        screenPermissionChecker: (() async -> Bool)? = nil
    ) -> (TranscriptionViewModel, FakeSpeechEngine, AudioCaptureService) {
        let (viewModel, engine, captureService) = makeViewModel(
            settings: settings,
            tap: tap,
            engineKind: engineKind,
            screenPermissionChecker: screenPermissionChecker
        )
        viewModel.captureState = .capturing
        viewModel.recognitionLanes = sources
        return (viewModel, engine, captureService)
    }

    /// Poll until `condition` holds or the deadline passes; returns the final value.
    private func waitFor(timeout: TimeInterval = 2, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    // MARK: - Idle behavior

    func testSetCaptureEnabled_Idle_PersistsWithoutStarting() {
        var settings = AppSettings()
        settings.captureMicrophone = true
        let (viewModel, engine, _) = makeViewModel(settings: settings)

        viewModel.setCaptureEnabled(false, for: .microphone)

        XCTAssertEqual(viewModel.captureState, .idle)
        XCTAssertFalse(viewModel.settings.captureMicrophone)
        XCTAssertFalse(AppSettings.load().captureMicrophone, "the toggle must persist for the next start()")
        XCTAssertTrue(engine.stoppedLanes.isEmpty)
        XCTAssertTrue(engine.startedLanes.isEmpty)
    }

    func testSetCaptureEnabled_SameValue_NoOp() async {
        let (viewModel, engine, _) = makeCapturingViewModel()

        viewModel.setCaptureEnabled(true, for: .system)
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertTrue(engine.stoppedLanes.isEmpty)
        XCTAssertTrue(engine.startedLanes.isEmpty)
        XCTAssertNil(viewModel.notice)
    }

    // MARK: - Muting live while capturing

    func testSetCaptureEnabled_CapturingMicOff_StopsOnlyMicLane() async {
        let (viewModel, engine, _) = makeCapturingViewModel()

        viewModel.setCaptureEnabled(false, for: .microphone)

        let stopped = await waitFor { engine.stoppedLanes == [.microphone] }
        XCTAssertTrue(stopped, "only the microphone lane stops")
        let lanesUpdated = await waitFor { viewModel.recognitionLanes == [.system] }
        XCTAssertTrue(lanesUpdated)
        XCTAssertEqual(viewModel.captureState, .capturing, "the session keeps running on the sibling lane")
        XCTAssertFalse(viewModel.settings.captureMicrophone)
        XCTAssertFalse(viewModel.notice?.message.contains("need a restart") ?? false,
                       "muting an input applies live — no restart warning")
    }

    func testSetCaptureEnabled_CapturingSystemOff_StopsOnlySystemLane() async {
        let (viewModel, engine, _) = makeCapturingViewModel()

        viewModel.setCaptureEnabled(false, for: .system)

        let stopped = await waitFor { engine.stoppedLanes == [.system] }
        XCTAssertTrue(stopped, "only the system-audio lane stops")
        let lanesUpdated = await waitFor { viewModel.recognitionLanes == [.microphone] }
        XCTAssertTrue(lanesUpdated)
        XCTAssertEqual(viewModel.captureState, .capturing)
        XCTAssertFalse(viewModel.settings.captureSystemAudio)
    }

    func testSetCaptureEnabled_CapturingBothOff_SessionStaysOpen() async {
        let (viewModel, engine, _) = makeCapturingViewModel()

        viewModel.setCaptureEnabled(false, for: .microphone)
        viewModel.setCaptureEnabled(false, for: .system)

        let allStopped = await waitFor { viewModel.recognitionLanes.isEmpty }
        XCTAssertTrue(allStopped, "both lanes stop against the final settings")
        XCTAssertEqual(Set(engine.stoppedLanes), Set([.microphone, .system]))
        XCTAssertEqual(viewModel.captureState, .capturing,
                       "all inputs muted is a live session state, not a stop")
    }

    func testSetCaptureEnabled_CapturingMicOff_FlushesDraftAsCaption() async {
        let (viewModel, engine, _) = makeCapturingViewModel()
        viewModel.isPaused = true  // paused: nothing is enqueued for translation

        engine.onTranscription?(TranscriptionResult(text: "hello world", isVolatile: true, source: .microphone))
        XCTAssertTrue(viewModel.liveSourceText.contains("hello world"), "test setup: the draft must be live")

        viewModel.setCaptureEnabled(false, for: .microphone)

        let flushed = await waitFor {
            viewModel.segments.contains { $0.sourceText == "hello world" && $0.source == .microphone }
        }
        XCTAssertTrue(flushed, "the muted lane's uncommitted draft becomes a caption instead of being dropped")
        let draftReset = await waitFor { viewModel.liveSourceText.isEmpty }
        XCTAssertTrue(draftReset)
    }

    // MARK: - Unmuting live while capturing

    func testSetCaptureEnabled_CapturingUnmuteSystem_StartsLaneLive() async {
        var settings = AppSettings()
        settings.captureSystemAudio = false
        settings.captureMicrophone = false
        let (viewModel, engine, captureService) = makeCapturingViewModel(settings: settings, sources: [])

        viewModel.setCaptureEnabled(true, for: .system)

        let started = await waitFor { viewModel.recognitionLanes == [.system] }
        XCTAssertTrue(started, "the system lane starts without a new session")
        XCTAssertEqual(engine.startedLanes.map(\.source), [.system])
        let captureRunning = await waitFor { captureService.activeSources.contains(.system) }
        XCTAssertTrue(captureRunning, "the capture lane starts too")
        XCTAssertEqual(viewModel.captureState, .capturing)
        XCTAssertTrue(viewModel.settings.captureSystemAudio)
    }

    func testSetCaptureEnabled_CapturingUnmuteSystemFails_RevertsSettingAndNotifies() async {
        var settings = AppSettings()
        settings.captureSystemAudio = false
        settings.captureMicrophone = false
        let tap = FakeSystemAudioTap()
        tap.errorToThrow = AudioCaptureError.captureSetupFailed("test tap failure")
        let (viewModel, engine, _) = makeCapturingViewModel(
            settings: settings,
            sources: [],
            tap: tap,
            screenPermissionChecker: { false }  // no ScreenCaptureKit fallback either
        )

        viewModel.setCaptureEnabled(true, for: .system)

        let reverted = await waitFor { !viewModel.settings.captureSystemAudio }
        XCTAssertTrue(reverted, "a lane that failed to start must not stay 'on' in settings")
        let notified = await waitFor { viewModel.notice?.severity == .error }
        XCTAssertTrue(notified)
        XCTAssertTrue(viewModel.recognitionLanes.isEmpty)
        XCTAssertTrue(engine.startedLanes.isEmpty)
        XCTAssertEqual(viewModel.captureState, .capturing, "the muted session survives a failed unmute")
    }

    func testUnmute_RecognizerFails_StopsNewTapAndKeepsSibling() async {
        var settings = AppSettings()
        settings.captureSystemAudio = false
        settings.captureMicrophone = true
        let tap = FakeSystemAudioTap()
        let (vm, engine, capture) = makeCapturingViewModel(
            settings: settings, sources: [.microphone], engineKind: .qwen3ASR, tap: tap
        )
        engine.onStartLane = { throw Qwen3ASRError.modelNotDownloaded }

        vm.setCaptureEnabled(true, for: .system)
        let failed = await waitFor { vm.notice?.severity == .error }
        XCTAssertTrue(failed)
        XCTAssertEqual(tap.startCallCount, 1)
        XCTAssertEqual(tap.stopCallCount, 1)
        XCTAssertFalse(capture.activeSources.contains(.system))
        XCTAssertFalse(vm.settings.captureSystemAudio)
        XCTAssertEqual(vm.recognitionLanes, [.microphone])
        XCTAssertEqual(vm.captureState, .capturing)
    }

    func testUnmute_MutedAgainDuringRecognitionStartup_RetiresPendingLane() async {
        var settings = AppSettings()
        settings.captureSystemAudio = false
        settings.captureMicrophone = true
        let tap = FakeSystemAudioTap()
        let (vm, engine, capture) = makeCapturingViewModel(
            settings: settings, sources: [.microphone], engineKind: .qwen3ASR, tap: tap
        )
        engine.onStartLane = { [weak vm] in vm?.setCaptureEnabled(false, for: .system) }
        vm.setCaptureEnabled(true, for: .system)
        let muted = await waitFor { engine.stoppedLanes == [.system] }
        XCTAssertTrue(muted)
        XCTAssertEqual(tap.stopCallCount, 1)
        XCTAssertFalse(capture.activeSources.contains(.system))
        XCTAssertFalse(vm.settings.captureSystemAudio)
        XCTAssertEqual(vm.recognitionLanes, [.microphone])
    }

    // MARK: - Legacy engine degradation

    func testSetCaptureEnabled_LegacyEngine_DualRequestDropsMicWithWarning() async {
        var settings = AppSettings()
        settings.captureMicrophone = false
        let (viewModel, engine, _) = makeCapturingViewModel(
            settings: settings,
            sources: [.system],
            engineKind: .sfSpeechRecognizer
        )

        viewModel.setCaptureEnabled(true, for: .microphone)

        let warned = await waitFor { viewModel.notice?.message.contains("macOS 26") ?? false }
        XCTAssertTrue(warned, "the legacy single-task engine explains the degradation")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(viewModel.recognitionLanes, [.system], "the mic lane is dropped, mirroring start()")
        XCTAssertTrue(engine.startedLanes.isEmpty)
        XCTAssertTrue(viewModel.settings.captureMicrophone,
                      "the intent survives in settings, exactly like a degraded start()")
    }

    // MARK: - Settings-page sync

    func testUpdateSettings_CapturingSystemToggleOff_StopsSystemLaneLive() async {
        let (viewModel, engine, _) = makeCapturingViewModel()

        var newSettings = viewModel.settings
        newSettings.captureSystemAudio = false
        viewModel.updateSettings(newSettings)

        let stopped = await waitFor { engine.stoppedLanes == [.system] }
        XCTAssertTrue(stopped, "the settings page and the HUD switch share the live path")
        XCTAssertFalse(viewModel.notice?.message.contains("need a restart") ?? false)
    }
}
