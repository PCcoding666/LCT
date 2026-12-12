import XCTest
@testable import LCTMac

/// Qwen-engine event sequences driven through the real result mapper and
/// caption segmenter. The engine re-transcribes a growing speech segment for
/// partials and closes it with a final that KEEPS the segment id (rotation
/// happens after emission) — these fixtures pin the downstream contract so a
/// final can never duplicate its own partials as a second caption.
final class QwenSegmentationTests: XCTestCase {
    private func makeResult(
        _ mapper: inout TranscriberResultMapper,
        text: String,
        isFinal: Bool,
        source: AudioSource = .system
    ) -> TranscriptionResult? {
        mapper.map(text: text, isFinal: isFinal, start: 0, end: 1, source: source)
    }

    func testQwenSequence_PartialGrowthThenFinal_CommitsOnceWithoutDuplication() throws {
        var mapper = TranscriberResultMapper()
        let segmenter = CaptionSegmenter(forceCutLength: 500, eagerCutMinLength: 400, quietCutInterval: 100)

        let p1 = try XCTUnwrap(makeResult(&mapper, text: "Hello", isFinal: false))
        let p2 = try XCTUnwrap(makeResult(&mapper, text: "Hello world", isFinal: false))
        let final = try XCTUnwrap(makeResult(&mapper, text: "Hello world.", isFinal: true))
        XCTAssertEqual(p1.id, p2.id, "partials refine one utterance and keep its id")
        XCTAssertEqual(p2.id, final.id, "the final closes the SAME utterance — a fresh id would duplicate the caption")

        let r1 = segmenter.process(result: p1)
        let r2 = segmenter.process(result: p2)
        let r3 = segmenter.process(result: final)
        XCTAssertEqual(r1.liveDraft, "Hello")
        XCTAssertEqual(r2.liveDraft, "Hello world")
        XCTAssertTrue(r3.finalized.contains("Hello world."))
        XCTAssertEqual(r3.liveDraft, "")
        XCTAssertNil(r3.flushedFromPreviousTask)
        XCTAssertEqual(r3.invalidatedTailCount, 0)
    }

    func testQwenSequence_FinalThenNextUtterance_NoLeftoverFlush() throws {
        var mapper = TranscriberResultMapper()
        let segmenter = CaptionSegmenter(forceCutLength: 500, eagerCutMinLength: 400, quietCutInterval: 100)

        _ = makeResult(&mapper, text: "First sentence.", isFinal: false)
        let first = try XCTUnwrap(makeResult(&mapper, text: "First sentence.", isFinal: true))
        let firstOutcome = segmenter.process(result: first)
        XCTAssertEqual(firstOutcome.finalized, ["First sentence."])

        // The mapper rotated the id after the final; the next utterance starts
        // a fresh segment with nothing left over to flush.
        let next = try XCTUnwrap(makeResult(&mapper, text: "Second sentence", isFinal: false))
        XCTAssertNotEqual(next.id, first.id)
        let nextOutcome = segmenter.process(result: next)
        XCTAssertNil(nextOutcome.flushedFromPreviousTask,
                     "a fully-committed final must not re-emit its text as a flushed draft")
        XCTAssertEqual(nextOutcome.liveDraft, "Second sentence")
    }

    func testQwenSequence_NonPrefixRevision_RollsBackStaleSegments() throws {
        var mapper = TranscriberResultMapper()
        // Small cut thresholds make commits deterministic without waiting.
        let segmenter = CaptionSegmenter(forceCutLength: 10, eagerCutMinLength: 1, quietCutInterval: 100, hardWrapLength: 8)

        let p1 = try XCTUnwrap(makeResult(&mapper, text: "AAAA BBBB CCCC", isFinal: false))
        let r1 = segmenter.process(result: p1)
        XCTAssertEqual(r1.finalized, ["AAAA BBBB"], "force-cut commits the head of a long partial")

        // Re-transcription revised already-committed text — the segmenter must
        // invalidate the stale tail instead of silently keeping it. The only
        // committed segment ends past the surviving common prefix, so it is
        // fully rolled back and the whole revised text becomes the draft.
        let p2 = try XCTUnwrap(makeResult(&mapper, text: "AAAA XXXX CCCC DDDD", isFinal: false))
        let r2 = segmenter.process(result: p2)
        XCTAssertEqual(r2.invalidatedTailCount, 1)
        XCTAssertEqual(r2.liveDraft, "AAAA XXXX CCCC DDDD")
    }

    func testQwenSequence_ForceSplit_FinalClosesSegmentAndNextStartsFresh() throws {
        var mapper = TranscriberResultMapper()
        let segmenter = CaptionSegmenter(forceCutLength: 500, eagerCutMinLength: 400, quietCutInterval: 100)

        // A 10s force-split emits a final mid-speech; the continuation is a
        // new utterance with a new id.
        let part1 = try XCTUnwrap(makeResult(&mapper, text: "This is a long utterance", isFinal: true))
        let r1 = segmenter.process(result: part1)
        XCTAssertEqual(r1.finalized, ["This is a long utterance"])

        let part2 = try XCTUnwrap(makeResult(&mapper, text: "that keeps going", isFinal: false))
        XCTAssertNotEqual(part2.id, part1.id)
        let r2 = segmenter.process(result: part2)
        XCTAssertNil(r2.flushedFromPreviousTask)
        XCTAssertEqual(r2.liveDraft, "that keeps going")
    }

    func testQwenMapper_IdenticalPartial_Deduplicated() throws {
        var mapper = TranscriberResultMapper()
        XCTAssertNotNil(makeResult(&mapper, text: "Hello", isFinal: false))
        XCTAssertNil(makeResult(&mapper, text: "Hello", isFinal: false),
                     "re-transcribing the same audio must not spam identical partials")
    }

    func testQwenMapper_EmptyFinal_StillRotatesSegmentId() throws {
        var mapper = TranscriberResultMapper()
        let partial = try XCTUnwrap(makeResult(&mapper, text: "Hmm", isFinal: false))
        XCTAssertNil(makeResult(&mapper, text: "", isFinal: true),
                     "an empty final emits nothing (VAD triggered on noise)")
        let next = try XCTUnwrap(makeResult(&mapper, text: "Real speech", isFinal: false))
        XCTAssertNotEqual(next.id, partial.id,
                         "the empty final still closes the utterance so the next one starts fresh")
    }

    func testQwenMapper_FinalMatchingLastPartial_StillEmitted() throws {
        var mapper = TranscriberResultMapper()
        _ = makeResult(&mapper, text: "Hello world.", isFinal: false)
        let final = try XCTUnwrap(makeResult(&mapper, text: "Hello world.", isFinal: true))
        XCTAssertFalse(final.isVolatile,
                       "a final equal to the last partial must still be emitted so the segment commits")
    }
}