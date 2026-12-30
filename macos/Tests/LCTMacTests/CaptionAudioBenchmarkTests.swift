import AVFoundation
import Combine
import XCTest
@testable import LCTMac

/// Opt-in, warm English → Chinese replay. Feed the real engine directly:
/// never open the microphone, tap system audio, or start/install services.
@MainActor
final class CaptionAudioBenchmarkTests: XCTestCase {
    func testAudioReplay_QwenToOllama_PublishesTranslatedCaptions() async throws {
        guard let path = ProcessInfo.processInfo.environment["LCT_CAPTION_AUDIO"], !path.isEmpty else {
            throw XCTSkip("Set LCT_CAPTION_AUDIO to a local English speech file for real-time replay.")
        }
        let referencePath = ProcessInfo.processInfo.environment["LCT_CAPTION_REFERENCE"]
        let reference = try referencePath.map { try String(contentsOfFile: $0, encoding: .utf8) } ?? ""
        if referencePath != nil && reference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return XCTFail("The requested English reference is empty.")
        }
        let (audio, duration) = try SelfTestAudio.loadAndConvert(url: URL(fileURLWithPath: path))
        let chunks = SelfTestAudio.chunk(audio)
        guard !chunks.isEmpty else { return XCTFail("Empty audio fixture") }
        let silence = try XCTUnwrap(SelfTestAudio.makeSilenceChunk())

        var settings = AppSettings()
        settings.sourceLanguage = .english
        settings.targetLanguage = .chinese
        settings.historyEnabled = false
        settings.ollamaHost = "localhost"
        settings.ollamaModel = "qwen3.5:4b-mlx"
        let service = OllamaService(settings: settings)
        let models = try await service.getAvailableModels()
        guard models.contains(settings.ollamaModel) else { return XCTFail("Missing local qwen3.5:4b-mlx") }
        _ = try await service.prewarmModel()
        let engine = Qwen3ASREngine(language: .english)
        Caption.reset()
        defer { Caption.reset() }
        let vm = TranscriptionViewModel(settings: settings, ollamaService: service, speechEngine: engine)
        vm.startMemoryMonitoring()
        try await engine.start(sources: [.system], languages: [.system: .english])

        // Observe the values used by the caption window, before display-card trimming.
        // Times start at the first audio frame, including any silence in the file.
        var subscriptions = Set<AnyCancellable>()
        defer { subscriptions.removeAll() }
        let clock = ContinuousClock()
        let start = clock.now
        func elapsedMs() -> Int {
            let parts = start.duration(to: clock.now).components
            return Int(parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000)
        }
        var firstASR: Int?
        var firstTranslation: Int?
        var opened: [UUID: Int] = [:]
        var firstToken: [UUID: Int] = [:]
        var previousIDs = Set<UUID>()
        var revoked = 0
        var revokedWithTranslation = 0
        var currentTurn: UUID?
        var starts: [UUID: Int] = [:]
        var recognized: [UUID: Int] = [:]
        var firstVisible: [UUID: Int] = [:]
        var owner: [UUID: UUID] = [:]
        var backlogEvents = 0
        var memoryWarnings = 0
        let forward = engine.onTranscription
        engine.onTranscription = { result in
            currentTurn = result.id
            if starts[result.id] == nil {
                starts[result.id] = Int((result.startTime * 1000).rounded())
                recognized[result.id] = elapsedMs()
            }
            forward?(result)
        }
        let onBacklog = engine.onBacklogChanged
        engine.onBacklogChanged = { behind in
            if behind { backlogEvents += 1 }
            onBacklog?(behind)
        }
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { memoryWarnings += 1 }
        pressure.activate()
        defer { pressure.cancel() }
        func visible(turn: UUID?, at now: Int) {
            if firstTranslation == nil { firstTranslation = now }
            if let turn, firstVisible[turn] == nil { firstVisible[turn] = now }
        }
        vm.$liveSourceText.sink { text in
            if firstASR == nil, !text.isEmpty { firstASR = elapsedMs() }
        }.store(in: &subscriptions)
        vm.$liveTranslation.sink { text in
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                visible(turn: currentTurn, at: elapsedMs())
            }
        }.store(in: &subscriptions)
        vm.$segments.sink { rows in
            let now = elapsedMs()
            if firstASR == nil, !rows.isEmpty { firstASR = now }
            for row in rows where firstToken[row.id] == nil {
                if opened[row.id] == nil {
                    opened[row.id] = now
                    owner[row.id] = currentTurn
                }
                guard row.state != .failed,
                      !row.translatedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                firstToken[row.id] = now
                visible(turn: owner[row.id], at: now)
            }
        }.store(in: &subscriptions)
        vm.$sessionTranscript.sink { record in
            let ids = Set(record.entries.map(\.id))
            let removed = previousIDs.subtracting(ids)
            revoked += removed.count
            revokedWithTranslation += removed.filter { firstToken[$0] != nil }.count
            previousIDs = ids
        }.store(in: &subscriptions)

        // Absolute deadlines avoid accumulating sleep jitter. Trailing silence lets VAD close the last turn.
        for i in 0..<(chunks.count + SelfTestAudio.silenceChunkCount) {
            try await clock.sleep(until: start + .seconds(Double(i) * SelfTestAudio.chunkDuration))
            engine.appendAudioBuffer(i < chunks.count ? chunks[i] : silence, source: .system)
        }
        await engine.stop()
        let deadline = clock.now + .seconds(30)
        while clock.now < deadline && vm.sessionTranscript.entries.contains(where: { $0.translatedText.isEmpty }) {
            try await Task.sleep(for: .milliseconds(50))
        }

        let rows = vm.sessionTranscript.entries
        let incomplete = rows.filter { $0.translatedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
        let short = rows.filter { $0.sourceText.split(whereSeparator: \.isWhitespace).count <= 2 }.count
        let rowWaits = rows.compactMap { row -> Int? in
            guard let begin = opened[row.id], let token = firstToken[row.id] else { return nil }
            return token - begin
        }.sorted()
        var boundaries = 0
        var insideCuts = 0
        for (left, right) in zip(rows, rows.dropFirst()) where owner[left.id] == owner[right.id] {
            boundaries += 1
            if let end = left.sourceText.last, !".!?。！？".contains(end) { insideCuts += 1 }
        }
        let checks = rows.enumerated().map { index, row in
            TranslationQuality.evaluate(source: row.sourceText, translation: row.translatedText,
                                        context: rows[..<index].suffix(5).map(\.sourceText))
        }
        // Report timing only. No speech, transcript or model text leaves the test.
        let turns = starts.map { id, start in
            [start, (recognized[id] ?? start) - start, firstVisible[id].map { $0 - start } ?? -1]
        }.sorted { $0[0] < $1[0] }
        let waits = turns.map { $0[2] }.filter { $0 >= 0 }.sorted()
        let timing = try JSONSerialization.data(withJSONObject: turns)
        print("LCT_CAPTION_TURNS " + String(decoding: timing, as: UTF8.self))
        func percentile(_ p: Double, in sorted: [Int]) -> Int {
            sorted.isEmpty ? -1 : sorted[Int(ceil(p * Double(sorted.count))) - 1]
        }
        let recognitionWaits = turns.map { $0[1] }.sorted()
        let afterRecognition = turns.filter { $0[2] >= 0 }.map { $0[2] - $0[1] }.sorted()
        let alignment = CaptionReference(sentences: reference, captions: rows.map(\.sourceText))
        let metrics: [String: Int] = [
            "referenceCuts": alignment.cuts, "referenceBoundaries": alignment.boundaries,
            "matchedWords": alignment.matchedWords, "referenceWords": alignment.referenceWords,
            "turns": turns.count, "turnsWithTranslation": waits.count,
            "turnASRP50Ms": percentile(0.50, in: recognitionWaits),
            "turnAfterASRP50Ms": percentile(0.50, in: afterRecognition),
            "turnFirstP50Ms": percentile(0.50, in: waits), "turnFirstP90Ms": percentile(0.90, in: waits),
            "turnFirstP95Ms": percentile(0.95, in: waits), "turnFirstMaxMs": waits.last ?? -1,
            "turnsUnder2s": waits.filter { $0 < 2000 }.count,
            "turnsOver3s": waits.filter { $0 > 3000 }.count,
            "revokedWithTranslation": revokedWithTranslation, "boundaries": boundaries,
            "insideCuts": insideCuts, "sourceEchoes": checks.filter(\.isSourceEcho).count,
            "termRows": checks.filter(\.hasRecognizedTerm).count,
            "termMismatches": checks.filter(\.hasTermMismatch).count,
            "backlogEvents": backlogEvents, "memoryWarnings": memoryWarnings,
            "audioMs": Int(duration * 1000), "firstASRMs": firstASR ?? -1,
            "firstTranslationMs": firstTranslation ?? -1, "rows": rows.count,
            "rowsWithVisibleTranslation": rowWaits.count,
            "rowFirstTokenMaxMs": rowWaits.last ?? -1,
            "rowFirstTokenP50Ms": rowWaits.isEmpty ? -1 : rowWaits[(rowWaits.count - 1) / 2],
            "shortRows": short, "revoked": revoked, "incomplete": incomplete,
            "asrErrors": engine.statsSnapshot()[.system]?.errorCount ?? 0,
        ]
        let data = try JSONSerialization.data(withJSONObject: metrics, options: .sortedKeys)
        print("LCT_CAPTION_AUDIO " + String(decoding: data, as: UTF8.self))
        XCTAssertEqual(metrics["sourceEchoes"], 0)
        XCTAssertEqual(metrics["termMismatches"], 0)
        XCTAssertNotNil(firstASR)
        XCTAssertNotNil(firstTranslation)
        XCTAssertFalse(rows.isEmpty, "No finalized captions")
        XCTAssertEqual(rowWaits.count, rows.count, "A translation arrived after its row left the display")
        XCTAssertTrue(vm.liveSourceText.isEmpty, "Uncommitted tail after ASR stopped")
        XCTAssertEqual(incomplete, 0, "Missing final translations after queue drain")
        XCTAssertEqual(metrics["asrErrors"], 0)
    }
}
