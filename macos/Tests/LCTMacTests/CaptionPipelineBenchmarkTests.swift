import AudioCommon
import Combine
import SpeechVAD
import XCTest
@testable import LCTMac

/// Fixed inputs, no recording, model download or external service. Run as part
/// of swift test, or with --filter CaptionPipelineBenchmarkTests for metrics.
@MainActor
final class CaptionPipelineBenchmarkTests: XCTestCase {
    /// Replace only the model score. Exercise the same streaming state machine
    /// as the Qwen lane, in 32 ms frames including whole silent intervals.
    private final class SpeechScores: StreamingVADProvider {
        let inputSampleRate = 16_000
        let chunkSize = 512
        func processChunk(_ samples: [Float]) -> Float { samples[0] }
        func resetState() {}
    }

    func testPauses_WithinAndBetweenSentences_OnlyRealBoundariesClose() {
        let vad = QwenCaptionTiming.makeDetector(provider: SpeechScores())
        var boundaries: [Int] = []
        var waits: [Int] = []
        func feed(_ frames: Int, speaking: Bool) {
            let samples = [Float](repeating: speaking ? 0.95 : 0.05, count: 512)
            for _ in 0..<frames {
                for case let .speechEnded(segment) in vad.process(samples: samples) {
                    boundaries.append(Int((segment.endTime * 1_000).rounded()))
                    waits.append(Int(((vad.currentTime - segment.endTime) * 1_000).rounded()))
                }
            }
        }

        // Sentence 1: 640 ms speech, 192 ms gap, 640 ms speech, 288 ms gap,
        // 640 ms speech. Sentence 2 is a genuine 320 ms short reply.
        feed(20, speaking: true)
        feed(6, speaking: false)
        feed(20, speaking: true)
        feed(9, speaking: false)
        feed(20, speaking: true)
        feed(20, speaking: false)
        feed(10, speaking: true)
        feed(20, speaking: false)

        print("LCT_CAPTION_VAD boundariesMs=\(boundaries) confirmationMs=\(waits)")
        XCTAssertEqual(boundaries, [2_400, 3_360], "No extra cut inside the sentence or missing short reply")
        XCTAssertLessThanOrEqual(waits.max() ?? .max, 450, "Do not buy fewer segments with an unbounded hold")
    }

    func testEnglish_384msHesitationStaysOpen_IndependentAnswerSurvives() {
        let vad = QwenCaptionTiming.makeDetector(provider: SpeechScores())
        var ends = [Int]()
        for (frames, score): (Int, Float) in [(20, 1), (12, 0), (20, 1), (15, 0), (10, 1), (20, 0)] {
            for _ in 0..<frames {
                for case let .speechEnded(segment) in vad.process(samples: Array(repeating: score, count: 512)) {
                    ends.append(Int((segment.endTime * 1000).rounded()))
                }
            }
        }
        XCTAssertEqual(ends, [1664, 2464])
    }

    func testLongSpeech_OnlyAtLimitPreferRecentHesitationAndKeepSuffix() {
        let activity = QwenCaptionTiming.Activity(SpeechScores())
        let vad = QwenCaptionTiming.makeDetector(provider: activity)
        func feed(_ frames: Int, _ score: Float) {
            _ = vad.process(samples: Array(repeating: score, count: frames * 512))
        }

        feed(400, 1)  // 12.8 seconds without a break
        XCTAssertNil(activity.splitPoint(start: 0))
        feed(6, 0)    // 192 ms hesitation, too short to end the turn
        feed(31, 1)
        XCTAssertNil(activity.splitPoint(start: 0))
        feed(8, 1)    // a delayed batch extends beyond 14 seconds
        let cut = activity.splitPoint(start: 0)
        XCTAssertEqual(cut, 403 * 512)
        XCTAssertNil(activity.splitPoint(start: 403 * 512))
        vad.reset()
        feed(445, 1)
        XCTAssertEqual(activity.splitPoint(start: 0), 14 * 16_000)
    }

    func testQuietFrames_NoRedundantPassWhileWaitingForASpeechBoundary() {
        let activity = QwenCaptionTiming.Activity(SpeechScores())
        let vad = QwenCaptionTiming.makeDetector(provider: activity)
        func feed(_ score: Float, count: Int) {
            for _ in 0..<count {
                _ = vad.process(samples: Array(repeating: score, count: 512))
            }
        }
        feed(1, count: 20)
        XCTAssertFalse(activity.isQuiet)
        feed(0.1, count: 5)
        XCTAssertTrue(activity.isQuiet)
        feed(0.4, count: 2)
        XCTAssertTrue(activity.isQuiet)
        feed(0.9, count: 1)
        XCTAssertFalse(activity.isQuiet)
        activity.resetState()
        XCTAssertTrue(activity.isQuiet)
    }

    func testQwen_ContinuousSpeech_FirstPreviewEarlyWithoutDoublingWork() {
        var last: Float = 0
        var previews: [Int] = []
        for frame in 1...125 {
            let time = Float(frame) * 0.032
            if QwenCaptionTiming.shouldPreview(start: 0, last: last, now: time) {
                last = time
                previews.append(frame * 32)
            }
        }
        print("LCT_CAPTION_ASR previewScheduleMs=\(previews)")
        XCTAssertEqual(previews.first, 512)
        XCTAssertEqual(previews.count, 4, "Keep the steady-state cadence near one inference per second")
    }

    func testChangingPartial_SlowRecognizer_DoesNotPublishSpeculativePunctuation() {
        let id = UUID()
        let segmenter = CaptionSegmenter()
        let first = segmenter.process(result: .init(id: id, text: "我们", isVolatile: true), now: 1)
        let growing = segmenter.process(result: .init(id: id, text: "我们今天。", isVolatile: true), now: 2)
        let final = segmenter.process(result: .init(id: id, text: "我们今天一起看这份报告。"), now: 3)
        let published = first.finalized + growing.finalized + final.finalized
        print("LCT_CAPTION_REVISION emitted=\(published.count) revoked=\(final.invalidatedTailCount) tail=\(final.liveDraft.count)")
        XCTAssertEqual(published, ["我们今天一起看这份报告。"])
        XCTAssertEqual(final.invalidatedTailCount, 0)
        XCTAssertTrue(final.liveDraft.isEmpty)
    }

    func testRevision_FinalCorrectsCommittedPrefix_PublishesOnSameCallback() {
        let id = UUID()
        let segmenter = CaptionSegmenter()
        let draft = "We are presenting the quarterly financial report. Next"
        let first = segmenter.process(result: .init(id: id, text: draft, isVolatile: true))
        XCTAssertEqual(first.finalized.count, 1)
        let corrected = "We are presenting the annual financial report."
        let final = segmenter.process(result: .init(id: id, text: corrected))
        XCTAssertEqual(final.invalidatedTailCount, 1)
        XCTAssertEqual(final.finalized, [corrected])
        XCTAssertTrue(final.liveDraft.isEmpty)
        XCTAssertNil(segmenter.process(result: .init(text: "Thank you.")).flushedFromPreviousTask)
    }

    func testNumericDraft_VersionNumber_DoesNotSplitAtDecimalPoint() {
        let draft = "We have already deployed the new production version 3.14 to all devices"
        let result = CaptionSegmenter().process(result: .init(text: draft, isVolatile: true))
        XCTAssertTrue(result.finalized.isEmpty)
        XCTAssertEqual(result.liveDraft, draft)
    }

    /// Local NDJSON replaces only the HTTP response. The app's queue, stream
    /// parser, draft routing, session export and published UI state are real.
    private final class LocalResponse: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let body = request.url?.path == "/api/chat" ? """
                {"message":{"role":"assistant","content":"进行"},"done":false}
                {"message":{"role":"assistant","content":"中"},"done":true}
                """ : #"{"models":[]}"#
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func pipeline() -> (TranscriptionViewModel, SpeechAnalyzerService) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LocalResponse.self]
        let session = URLSession(configuration: config)
        var settings = AppSettings()
        settings.contextAware = false
        let engine = SpeechAnalyzerService()
        let vm = TranscriptionViewModel(
            settings: settings,
            ollamaService: OllamaService(settings: settings, session: session),
            ollamaGuardian: OllamaGuardian(session: session),
            speechEngine: engine
        )
        return (vm, engine)
    }

    func testContinuousSpeech_FirstVisibleDraft_BeforeSpeakerStops() async throws {
        let (vm, engine) = pipeline()
        defer { vm.clear() }
        let id = UUID()
        var firstMs: Int?
        let start = ProcessInfo.processInfo.systemUptime
        let observer = vm.$liveTranslation.sink { text in
            if firstMs == nil, !text.isEmpty {
                firstMs = Int((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            }
        }
        defer { observer.cancel() }
        var text = ""
        for word in "We will review the report with the team before the meeting tomorrow".split(separator: " ") {
            text += " " + word
            engine.onTranscription?(.init(id: id, text: text, isVolatile: true))
            try await Task.sleep(for: .milliseconds(100))
        }
        print("LCT_CAPTION_STREAM firstDraftMs=\(firstMs ?? -1) beforeFinal=\(firstMs != nil)")
        let first = try XCTUnwrap(firstMs, "No draft translation appeared during continuous speech")
        XCTAssertLessThanOrEqual(first, 700, "A changing draft cannot wait for a pause")
        XCTAssertTrue(vm.sessionTranscript.entries.isEmpty, "Draft updates are not finalized rows")
        XCTAssertTrue(vm.translationHistory.isEmpty)

        engine.onTranscription?(.init(id: id, text: text + "."))
        XCTAssertTrue(vm.liveTranslation.isEmpty)
        let translated = await wait { vm.sessionTranscript.entries.first?.translatedText == "进行中" }
        XCTAssertTrue(translated)
        XCTAssertEqual(vm.sessionTranscript.entries.count, 1)
    }

    func testOverlay_LivePreview_DoesNotWaitForFinal() async {
        let (vm, engine) = pipeline()
        defer { vm.clear() }
        engine.onTranscription?(.init(text: "Work in progress", isVolatile: true))
        let visible = await wait { vm.liveTranslation == "进行中" }
        XCTAssertTrue(visible)
        XCTAssertEqual(OverlayView(viewModel: vm).livePair.translated, "进行中")
    }

    func testDualLane_FinalAndRepeatedWords_DoNotCancelOtherLane() async throws {
        let (vm, engine) = pipeline()
        defer { vm.clear() }
        let mic = UUID()
        engine.onTranscription?(.init(id: mic, text: "Good", isVolatile: true, source: .microphone))
        engine.onTranscription?(.init(text: "Good.", source: .system))
        let both = await wait { !vm.liveTranslation.isEmpty && vm.segments.first?.state == .translated }
        XCTAssertTrue(both, "A system final must not discard the microphone preview")
        engine.onTranscription?(.init(id: mic, text: "Good.", source: .microphone))
        let translated = await wait { vm.sessionTranscript.entries.map(\.translatedText) == ["进行中", "进行中"] }
        XCTAssertTrue(translated, "Repeated speech on distinct rows needs a translation on each row")
        XCTAssertEqual(vm.sessionTranscript.entries.map(\.source), [.system, .microphone])
        XCTAssertTrue(vm.liveTranslation.isEmpty)
    }

    private final class BusyService: OllamaService {
        var blocked = true

        override func translateStreaming(
            text: String, context: [TranslationEntry], isPreview: Bool, onUpdate: @escaping @MainActor (String) -> Void
        ) async throws -> Int {
            while blocked { try await Task.sleep(for: .milliseconds(5)) }
            onUpdate("ready")
            return 0
        }
    }

    func testBusyQueue_RecognitionRewrites_OnlyLatestDraftRemains() async throws {
        let service = BusyService(settings: AppSettings())
        let queue = TranslationQueue(ollamaService: service, draftInterval: 0.01)
        defer { queue.cancelAll() }
        var processed: [String] = []
        queue.onTranslationComplete = { processed.append($0.originalText) }
        queue.enqueue(segmentId: UUID(), text: "Previous sentence.", priority: .high)
        let id = UUID()
        let latest = "We are meeting the entire team next Tuesday"
        for text in ["We need", "We are", "We are meeting the entire team on Monday", latest] {
            queue.enqueue(segmentId: id, text: text, isFinal: false)
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertEqual(queue.pendingCount, 1)
        service.blocked = false
        let drained = await wait { !queue.isProcessing }
        XCTAssertTrue(drained)
        XCTAssertEqual(processed, ["Previous sentence.", latest])
    }

    func testClear_WhileWaiting_NoDraftReappears() async throws {
        let (vm, engine) = pipeline()
        engine.onTranscription?(.init(text: "Outdated preview", isVolatile: true))
        vm.clear()
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertTrue(vm.liveTranslation.isEmpty)
        XCTAssertTrue(vm.translationHistory.isEmpty)
    }

    func testRevision_PunctuationOnly_RetiresPreviousDraft() async throws {
        let (vm, engine) = pipeline()
        defer { vm.clear() }
        let id = UUID()
        engine.onTranscription?(.init(id: id, text: "Hello", isVolatile: true))
        engine.onTranscription?(.init(id: id, text: "…", isVolatile: true))
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertTrue(vm.liveTranslation.isEmpty)
    }

    func testStop_DuringFinalWithTrailingDraft_TranslatesBothOnce() async {
        let (vm, engine) = pipeline()
        defer { vm.clear() }
        vm.captureState = .capturing
        engine.onTranscription?(.init(text: "First sentence."))
        engine.onTranscription?(.init(text: "Last words", isVolatile: true))
        await vm.stop()
        XCTAssertEqual(vm.sessionTranscript.entries.map(\.sourceText), ["First sentence.", "Last words"])
        let finished = await wait { vm.sessionTranscript.entries.map(\.translatedText) == ["进行中", "进行中"] }
        XCTAssertTrue(finished)
        XCTAssertTrue(vm.liveTranslation.isEmpty)
        XCTAssertTrue(vm.liveSourceText.isEmpty)
    }

    func testDualLane_InFlightPreview_ResumesAfterOtherLaneFinal() async {
        let service = BusyService(settings: AppSettings())
        let queue = TranslationQueue(ollamaService: service, draftInterval: 0)
        defer { queue.cancelAll() }
        var completed: [UUID] = []
        queue.onTranslationComplete = { completed.append($0.segmentId) }
        let draft = UUID()
        let final = UUID()
        queue.enqueue(segmentId: draft, text: "Mic draft", isFinal: false)
        let started = await wait { queue.isProcessing }
        XCTAssertTrue(started)
        queue.enqueue(segmentId: final, text: "System final.", priority: .high)
        service.blocked = false
        let drained = await wait { !queue.isProcessing }
        XCTAssertTrue(drained)
        XCTAssertEqual(completed, [final, draft])
    }

    private func wait(until condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}
