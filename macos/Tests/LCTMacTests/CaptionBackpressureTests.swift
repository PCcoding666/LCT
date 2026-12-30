import XCTest
@testable import LCTMac

@MainActor
final class CaptionBackpressureTests: XCTestCase {
    private final class Service: OllamaService {
        var inputs: [String] = []
        var previews: [Bool] = []
        var held = false
        var failOnce = false
        var networkFailure = false
        var timeout: TimeInterval = 2
        override var requestTimeout: TimeInterval { timeout }

        override func translateStreaming(
            text: String, context: [TranslationEntry], isPreview: Bool, onUpdate: @escaping @MainActor (String) -> Void
        ) async throws -> Int {
            inputs.append(text)
            previews.append(isPreview)
            if networkFailure {
                networkFailure = false
                throw OllamaError.networkError(URLError(.cannotConnectToHost))
            }
            if failOnce {
                failOnce = false
                throw OllamaError.timeout
            }
            if held {
                // Simulate a delayed final callback even after the request timed out.
                held = false
                try? await Task.sleep(for: .seconds(3))
                onUpdate("late")
                return 3000
            }
            onUpdate("完成")
            return 1
        }
    }

    private func waitUntil(_ ready: () -> Bool) async {
        let until = ContinuousClock.now + .seconds(2)
        while !ready(), ContinuousClock.now < until { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(ready())
    }

    func testTimeout_SlowFinalFailsOnce_NextFinalSurvivesAndLateUpdateIsIgnored() async {
        let service = Service(settings: AppSettings())
        service.timeout = 0.18
        service.held = true
        let queue = TranslationQueue(ollamaService: service, maxTaskAge: 0.03, backlogThreshold: 0.06)
        var load: [Bool] = []
        var results: [TranslationQueueResult] = []
        var updates: [String] = []
        queue.onBacklogChanged = { load.append($0) }
        queue.onTranslationComplete = { results.append($0) }
        queue.onStreamingUpdate = { _, text in updates.append(text) }
        queue.enqueue(segmentId: UUID(), text: "One.")
        queue.enqueue(segmentId: UUID(), text: "Two.")
        await waitUntil { !queue.isProcessing }
        XCTAssertEqual(service.inputs, ["One.", "Two."])
        XCTAssertEqual(results.map(\.success), [false, true])
        XCTAssertEqual(updates, ["完成"])
        XCTAssertEqual(load, [true, false])
        XCTAssertEqual(queue.droppedCount, 0)
    }

    func testPressure_StopsExtraDrafts_StillTranslatesFinalAndRecovers() async {
        let service = Service(settings: AppSettings())
        let queue = TranslationQueue(ollamaService: service, draftInterval: 0.01)
        let draft = UUID()
        queue.enqueue(segmentId: draft, text: "I", isFinal: false)
        queue.setPreviewsSuspended(true)
        queue.enqueue(segmentId: draft, text: "I need", isFinal: false)
        queue.enqueue(segmentId: UUID(), text: "First sentence.")
        await waitUntil { !queue.isProcessing }
        queue.setPreviewsSuspended(false)
        queue.enqueue(segmentId: draft, text: "Next thought", isFinal: false)
        await waitUntil { service.inputs.count == 2 }
        XCTAssertEqual(service.inputs, ["First sentence.", "Next thought"])
    }

    func testOverflow_ReportsFailedFinalInsteadOfLeavingCardPending() async {
        let service = Service(settings: AppSettings())
        let queue = TranslationQueue(ollamaService: service, maxPendingTasks: 1)
        var results: [TranslationQueueResult] = []
        queue.onTranslationComplete = { results.append($0) }
        for n in 1...3 { queue.enqueue(segmentId: UUID(), text: "Sentence \(n)") }
        await waitUntil { !queue.isProcessing }
        XCTAssertEqual(results.count, 3)
        XCTAssertEqual(results.filter { !$0.success }.count, 1)
        XCTAssertEqual(Set(results.map(\.segmentId)).count, 3)
    }

    func testRetry_FailedRowReusesIdentityAndNeverRestartsCapture() async throws {
        let service = Service(settings: AppSettings())
        service.failOnce = true
        let engine = SpeechAnalyzerService(language: .english)
        let vm = TranscriptionViewModel(settings: AppSettings(), ollamaService: service, speechEngine: engine)
        defer { vm.clear() }
        engine.onTranscription?(.init(text: "A real sentence."))
        await waitUntil { vm.segments.first?.state == .failed }
        let id = try XCTUnwrap(vm.segments.first?.id)
        XCTAssertEqual(vm.notice?.actions.first, .retryTranslations)
        XCTAssertTrue(vm.translationHistory.isEmpty)
        vm.perform(.retryTranslations)
        vm.perform(.retryTranslations)
        await waitUntil { vm.sessionTranscript.entries.first?.translatedText == "完成" }
        XCTAssertEqual(vm.sessionTranscript.entries.map(\.id), [id])
        XCTAssertEqual(vm.captureState, .idle)
        XCTAssertEqual(service.inputs.count, 2)
        XCTAssertEqual(vm.translationHistory.count, 1)
    }

    func testStart_UnavailableQwenReportsSettingsWithoutSelectingApple() async {
        var settings = AppSettings()
        settings.speechEnginePreference = .qwen3
        settings.ollamaModel = "test-model:1b"
        let intel = HardwareProfile(isAppleSilicon: false, physicalMemoryBytes: 16 << 30, chipName: "Intel")
        let vm = TranscriptionViewModel(settings: settings, hardwareProfile: intel)
        await vm.start()
        XCTAssertEqual(vm.captureState, .idle)
        XCTAssertEqual(vm.settings.speechEnginePreference, .qwen3)
        XCTAssertTrue(vm.notice?.message.contains("Qwen3-ASR") == true)
        XCTAssertEqual(vm.notice?.actions, [.openAppSettings])
    }

    func testPause_HiddenRowsAndDeferredRetry_ResumeExactlyOnce() async throws {
        var settings = AppSettings()
        settings.maxDisplayCards = 1
        let service = Service(settings: settings)
        service.failOnce = true
        let engine = SpeechAnalyzerService(language: .english)
        let vm = TranscriptionViewModel(settings: settings, ollamaService: service, speechEngine: engine)
        defer { vm.clear() }
        engine.onTranscription?(.init(text: "First."))
        await waitUntil { vm.segments.first?.state == .failed }
        vm.togglePause()
        engine.onTranscription?(.init(text: "Second."))
        engine.onTranscription?(.init(text: "Third."))
        XCTAssertEqual(vm.segments.count, 1)
        vm.perform(.retryTranslations)
        vm.perform(.retryTranslations)
        XCTAssertEqual(service.inputs.count, 1)
        vm.togglePause()
        await waitUntil { vm.sessionTranscript.entries.allSatisfy { !$0.translatedText.isEmpty } }
        XCTAssertEqual(service.inputs, ["First.", "First.", "Second.", "Third."])
        XCTAssertEqual(vm.sessionTranscript.entries.count, 3)
    }

    func testNetworkRetry_SettingsChangedDuringBackoff_RequiresExplicitRetry() async {
        var settings = AppSettings()
        let service = Service(settings: settings)
        service.networkFailure = true
        let engine = SpeechAnalyzerService(language: .english)
        let vm = TranscriptionViewModel(settings: settings, ollamaService: service, speechEngine: engine)
        defer { vm.clear() }
        engine.onTranscription?(.init(text: "Try once."))
        await waitUntil { service.inputs.count == 1 }
        settings.ollamaModel = "another-local-model"
        service.updateSettings(settings)
        await waitUntil { vm.segments.first?.state == .failed }
        XCTAssertEqual(service.inputs.count, 1)
        vm.perform(.retryTranslations)
        vm.perform(.retryTranslations)
        await waitUntil { vm.segments.first?.state == .translated }
        XCTAssertEqual(service.inputs.count, 2)
    }

    func testPreview_OnlyMatchingCompletedDraftIsReused() async {
        let service = Service(settings: AppSettings())
        let engine = SpeechAnalyzerService(language: .english)
        let vm = TranscriptionViewModel(settings: AppSettings(), ollamaService: service, speechEngine: engine)
        defer { vm.clear() }
        let first = UUID()
        engine.onTranscription?(.init(id: first, text: "We need time", isVolatile: true))
        await waitUntil { !vm.liveTranslation.isEmpty }
        XCTAssertTrue(vm.sessionTranscript.entries.isEmpty)
        engine.onTranscription?(.init(id: first, text: "We need time"))
        XCTAssertEqual(vm.sessionTranscript.entries.first?.translatedText, "完成")
        let second = UUID()
        engine.onTranscription?(.init(id: second, text: "We need time", isVolatile: true))
        await waitUntil { !vm.liveTranslation.isEmpty }
        engine.onTranscription?(.init(id: second, text: "We need help."))
        await waitUntil { vm.translationHistory.count == 2 }
        XCTAssertEqual(service.inputs, ["We need time", "We need time", "We need help."])
        XCTAssertEqual(vm.sessionTranscript.entries.last?.sourceText, "We need help.")
    }

    func testOverdueDraft_NoticePersistsUntilFinalPreemptsIt() async {
        let service = Service(settings: AppSettings())
        service.held = true
        let queue = TranslationQueue(ollamaService: service, draftInterval: 0.01, backlogThreshold: 0.05)
        var events: [Bool] = []
        queue.onBacklogChanged = { [weak queue] behind in
            events.append(behind)
            queue?.setPreviewsSuspended(behind, cancelInFlight: false)
        }
        let lane = UUID()
        queue.enqueue(segmentId: lane, text: "Working", isFinal: false)
        await waitUntil { !events.isEmpty }
        XCTAssertTrue(queue.isBacklogged)
        queue.enqueue(segmentId: lane, text: "Working late", isFinal: false)
        queue.enqueue(segmentId: lane, text: "Working late.")
        await waitUntil { !queue.isProcessing }
        XCTAssertEqual(service.inputs, ["Working", "Working late."])
        XCTAssertEqual(events, [true, false])
    }

    func testCriticalPressure_PreservesChosenEngineAndContinuesFinals() async {
        var settings = AppSettings()
        settings.speechEnginePreference = .qwen3
        let service = Service(settings: settings)
        let engine = Qwen3ASREngine(language: .english)
        let vm = TranscriptionViewModel(settings: settings, ollamaService: service, speechEngine: engine)
        defer { vm.clear() }
        vm.handleMemoryPressure(.warning)
        XCTAssertEqual(engine.previewMode, .reduced)
        vm.handleMemoryPressure(.critical)
        XCTAssertEqual(engine.previewMode, .suspended)
        XCTAssertTrue(vm.notice?.message.contains("memory") == true)
        XCTAssertEqual(vm.notice?.actions, [.openAppSettings])
        XCTAssertEqual(vm.settings.speechEnginePreference, .qwen3)
        let id = UUID()
        engine.onTranscription?(.init(id: id, text: "This is a draft", isVolatile: true))
        engine.onTranscription?(.init(id: id, text: "This is a final."))
        await waitUntil { vm.segments.first?.state == .translated }
        XCTAssertEqual(service.inputs, ["This is a final."])
        vm.handleMemoryPressure(.normal)
        XCTAssertEqual(engine.previewMode, .normal)
        XCTAssertNil(vm.notice)
    }

    func testQwen_ProvisionalPeriodAndRewrite_DoNotRevokeAnAlreadyTranslatedRow() async {
        let service = Service(settings: AppSettings())
        let engine = Qwen3ASREngine(language: .english)
        let vm = TranscriptionViewModel(settings: AppSettings(), ollamaService: service, speechEngine: engine)
        defer { vm.clear() }
        let id = UUID()
        let provisional = "We can share the full report with the committee. Before Friday"
        let final = "We can share the full report with the committee before Friday."
        engine.onTranscription?(.init(id: id, text: provisional, isVolatile: true))
        await waitUntil { !vm.liveTranslation.isEmpty }
        XCTAssertTrue(vm.segments.isEmpty)
        XCTAssertTrue(vm.sessionTranscript.entries.isEmpty)
        XCTAssertTrue(vm.translationHistory.isEmpty)
        engine.onTranscription?(.init(id: id, text: final))
        await waitUntil { vm.segments.first?.state == .translated }
        XCTAssertEqual(vm.sessionTranscript.entries.map(\.sourceText), [final])
        XCTAssertEqual(vm.translationHistory.count, 1)
        XCTAssertEqual(service.inputs, [provisional, final])
    }

    func testQwen_CompactPreview_NeverBecomesAContextAwareFinal() async {
        let service = Service(settings: AppSettings())
        let engine = Qwen3ASREngine(language: .english)
        let vm = TranscriptionViewModel(settings: AppSettings(), ollamaService: service, speechEngine: engine)
        defer { vm.clear() }
        let id = UUID()
        engine.onTranscription?(.init(id: id, text: "We need time.", isVolatile: true))
        await waitUntil { !vm.liveTranslation.isEmpty }
        XCTAssertTrue(vm.sessionTranscript.entries.isEmpty)
        engine.onTranscription?(.init(id: id, text: "We need time."))
        await waitUntil { vm.segments.first?.state == .translated }
        XCTAssertEqual(service.previews, [true, false])
        XCTAssertEqual(vm.translationHistory.count, 1)
    }
}
