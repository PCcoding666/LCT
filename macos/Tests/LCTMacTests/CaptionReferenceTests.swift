import Foundation
import XCTest

/// Align complete captions with a local reference (one sentence per line).
/// Count a cut only if both surrounding words match consecutive reference
/// words. Ignore punctuation guessed by the recognizer, including at VAD ends.
struct CaptionReference {
    let cuts: Int
    let boundaries: Int
    let matchedWords: Int
    let referenceWords: Int

    init(sentences: String, captions: [String]) {
        func words(_ text: String) -> [String] {
            text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        }
        var reference = [String]()
        var ends = Set<Int>()
        for sentence in sentences.split(whereSeparator: \.isNewline) {
            reference += words(String(sentence))
            ends.insert(reference.count)
        }
        referenceWords = reference.count
        guard !reference.isEmpty else {
            cuts = 0
            boundaries = 0
            matchedWords = 0
            return
        }

        var actual = [String]()
        var breaks = Set<Int>()
        for caption in captions {
            actual += words(caption)
            breaks.insert(actual.count)
        }
        // The unchanged subsequence gives monotonic pairs of word offsets.
        let diff = actual.difference(from: reference)
        let removed = Set(diff.removals.compactMap { change -> Int? in
            if case .remove(let index, _, _) = change { return index }
            return nil
        })
        let inserted = Set(diff.insertions.compactMap { change -> Int? in
            if case .insert(let index, _, _) = change { return index }
            return nil
        })
        var aligned = [Int: Int]()
        for (a, r) in zip(actual.indices.lazy.filter({ !inserted.contains($0) }),
                          reference.indices.lazy.filter({ !removed.contains($0) })) {
            aligned[a] = r
        }
        matchedWords = aligned.count
        let comparable = breaks.compactMap { offset -> Int? in
            guard let next = aligned[offset], aligned[offset - 1] == next - 1 else { return nil }
            return next
        }
        boundaries = comparable.count
        cuts = comparable.filter { !ends.contains($0) }.count
    }
}

final class CaptionReferenceTests: XCTestCase {
    func testReference_RecognizerInventsPeriod_MidSentenceCutStillDetected() {
        let score = CaptionReference(sentences: "We need to decide together.\nPlease wait.",
                                     captions: ["We need to.", "Decide together!", "Please wait."])
        XCTAssertEqual(score.referenceWords, 7)
        XCTAssertEqual(score.matchedWords, 7)
        XCTAssertEqual(score.boundaries, 2)
        XCTAssertEqual(score.cuts, 1)
    }

    func testReference_WordMissingAtBoundary_SkipOnlyAmbiguousCut() {
        let score = CaptionReference(sentences: "Turn left at the lights.\nGo home.",
                                     captions: ["Turn left.", "The lights.", "Go home."])
        XCTAssertEqual(score.referenceWords, 7)
        XCTAssertEqual(score.matchedWords, 6)
        XCTAssertEqual(score.boundaries, 1)
        XCTAssertEqual(score.cuts, 0)
    }
}
