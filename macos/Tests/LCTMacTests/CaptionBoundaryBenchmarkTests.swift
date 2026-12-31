import XCTest
@testable import LCTMac

/// Replay recognizer callbacks rather than starting either on-device model.
/// Each reference row marks a known sentence boundary, independent of ASR punctuation.
final class CaptionBoundaryBenchmarkTests: XCTestCase {
    func testEnglishReplay_GrowingAndRevisedDrafts_OnlyReferenceCutsSurvive() {
        let first = "Any plan for the next season should account for the previous schedule and the time each team needs to prepare for the preferred treatment."
        let second = "The trainer wants to review every part of the movement before deciding whether the entire group is ready to progress to the next exercise."
        let third = "When planning the afternoon session please take account of the number of participants and leave enough room for each person to move freely."
        let fourth = "Please check the weekly report for our branch in the U.S. before you leave."
        let fixtures: [(partials: [String], final: String)] = [
            ([String(first.dropLast(" treatment.".count)), String(first.dropLast())], first),
            ([second.replacingOccurrences(of: "trainer", with: "coach"), String(second.dropLast())], second),
            ([third.replacingOccurrences(of: "move freely.", with: "move."), third], third),
            ([fourth.replacingOccurrences(of: " leave.", with: "")], fourth),
            ([], "Yes.")
        ]

        let segmenter = CaptionSegmenter()
        var rows: [String] = []
        var revoked = 0
        var clock: TimeInterval = 0
        for fixture in fixtures {
            let id = UUID()
            for (index, text) in (fixture.partials + [fixture.final]).enumerated() {
                clock += 1 // A slow recognizer still produces fresh drafts.
                let partial = index < fixture.partials.count
                let update = segmenter.process(result: .init(id: id, text: text, isVolatile: partial), now: clock)
                XCTAssertNil(update.flushedFromPreviousTask)
                if partial {
                    XCTAssertEqual(update.liveDraft, text, "Keep provisional text visible until it stabilizes")
                } else {
                    XCTAssertTrue(update.liveDraft.isEmpty)
                }
                guard update.invalidatedTailCount <= rows.count else {
                    return XCTFail("Rollback exceeded the number of committed captions")
                }
                revoked += update.invalidatedTailCount
                rows.removeLast(update.invalidatedTailCount)
                rows += update.finalized
            }
        }

        // A sentence-interior cut ends at a word offset not in the reference.
        // Keep real one-word answers in the sample, but exclude them from fragments.
        let reference = fixtures.map(\.final)
        var total = 0
        let ends = Set(reference.map { line -> Int in
            total += line.split(whereSeparator: \.isWhitespace).count
            return total
        })
        var position = 0
        var inside = 0
        var fragments = 0
        for row in rows {
            let count = row.split(whereSeparator: \.isWhitespace).count
            position += count
            if !ends.contains(position) { inside += 1 }
            if count <= 2 && !reference.contains(row) { fragments += 1 }
        }
        let cuts = max(0, rows.count - 1)
        let emitted = rows.count + revoked
        print("LCT_CAPTION_BOUNDARIES inside=\(inside)/\(cuts) revoked=\(revoked)/\(emitted) fragments=\(fragments)/\(rows.count)")
        XCTAssertEqual(inside, 0)
        XCTAssertEqual(revoked, 0)
        XCTAssertEqual(fragments, 0)
        XCTAssertEqual(rows, reference, "Keep all words and the independent short answer")
    }

    func testContinuousSpeech_VeryLongDraft_WrapsAtClauseWithRoomForRevision() {
        let head = "Once all the participants have had a chance to practice the basic movement with a partner and compare their notes,"
        let tail = "the instructor can review the lessons with each group and use their feedback to plan a new schedule for the next session"
        let id = UUID()
        let segmenter = CaptionSegmenter()
        let draft = segmenter.process(result: .init(id: id, text: head + " " + tail, isVolatile: true))
        XCTAssertEqual(draft.finalized, [head])
        XCTAssertEqual(draft.liveDraft, tail)
        let corrected = tail.replacingOccurrences(of: "next session", with: "next two sessions.")
        let final = segmenter.process(result: .init(id: id, text: head + " " + corrected))
        XCTAssertEqual(final.invalidatedTailCount, 0)
        XCTAssertEqual(final.finalized, [corrected])
    }

    func testContinuousSpeech_NoPunctuation_LeavesACompletePhraseInTheDraft() throws {
        let text = Array(repeating: "we can go through the report and review the progress", count: 5).joined(separator: " ")
        let result = CaptionSegmenter().process(result: .init(text: text, isVolatile: true))
        let head = try XCTUnwrap(result.finalized.first)
        XCTAssertLessThanOrEqual(head.count, 160)
        XCTAssertGreaterThanOrEqual(result.liveDraft.split(whereSeparator: \.isWhitespace).count, 4)
        XCTAssertEqual(head + " " + result.liveDraft, text)
    }

    func testChangingPartial_RewrittenHead_WaitsForAStablePrefix() {
        let id = UUID()
        let segmenter = CaptionSegmenter()
        let phrase = "will review the detailed notes and compare the results "
        let original = "We " + String(repeating: phrase, count: 3)
        let revision = "They " + String(repeating: phrase, count: 4)
        _ = segmenter.process(result: .init(id: id, text: original, isVolatile: true))
        let changed = segmenter.process(result: .init(id: id, text: revision, isVolatile: true))
        XCTAssertTrue(changed.finalized.isEmpty)
        let stable = segmenter.process(result: .init(id: id, text: revision + "again", isVolatile: true))
        XCTAssertEqual(stable.finalized.count, 1)
        XCTAssertEqual(stable.invalidatedTailCount, 0)
        XCTAssertEqual((stable.finalized + [stable.liveDraft]).joined(separator: " "), revision + "again")
    }

    func testChangingPartial_PeriodBeforeLowercaseContinuation_StaysProvisional() {
        let id = UUID()
        let segmenter = CaptionSegmenter()
        let head = "This report includes the measurements from the morning"
        let first = segmenter.process(result: .init(id: id, text: head + ". and", isVolatile: true))
        XCTAssertTrue(first.finalized.isEmpty)
        let final = segmenter.process(result: .init(id: id, text: head + " and afternoon."))
        XCTAssertEqual(final.invalidatedTailCount, 0)
        XCTAssertEqual(final.finalized, [head + " and afternoon."])
    }

    func testLongFinal_SeveralSentences_WrapsWithoutDroppingWordsOrWaiting() {
        let sentence = "These observations will be included in the weekly report for the research team."
        let text = Array(repeating: sentence, count: 6).joined(separator: " ")
        let result = CaptionSegmenter().process(result: .init(text: text))
        XCTAssertTrue(result.liveDraft.isEmpty)
        XCTAssertEqual(result.finalized.joined(separator: " "), text)
        XCTAssertTrue(result.finalized.allSatisfy { $0.count <= 200 && $0.hasSuffix(".") })
    }
}
