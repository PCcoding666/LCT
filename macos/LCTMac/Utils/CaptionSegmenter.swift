import Foundation

class CaptionSegmenter {
    private static let sentenceEnders: Set<Character> = [".", "!", "?", "。", "！", "？"]

    // A 120-character English draft often ends one word short of a sentence.
    // Keep translating the preview, then wrap inside the utterance if it grows
    // beyond 200 characters. Leave the last few words free for ASR revisions.
    private static let wordDraftLimit = 200
    private static let wordWrapTarget = 160
    private static let revisionLimit = 240
    private static let cjkDraftLimit = 120
    /// An explicit limit overrides the script-specific defaults.
    private let forceCutLength: Int?
    /// Minimum completed-sentence length required to cut while speech continues
    private let eagerCutMinLength: Int
    /// Cut at a trailing sentence end once the draft has been quiet this long
    private let quietCutInterval: TimeInterval
    /// Fallback wrap point when force-cutting text that has no punctuation
    private let hardWrapLength: Int

    /// Recognizers with bounded utterances already signal when a row
    /// is stable. Partial punctuation is only a preview in this mode.
    private let waitForFinal: Bool
    private var currentTaskId: UUID?
    private var committedLength: Int = 0
    private var committedText: String = ""
    /// End offset (in characters of the full ASR text) of each emitted segment,
    /// in order. Parallel to the segments the caller created for this task.
    private var committedSegmentEnds: [Int] = []
    private var lastText: String = ""
    /// The live draft returned by the most recent process() call — the part of
    /// the ASR text not yet committed to a segment.
    private var lastLiveDraft: String = ""
    private var lastUpdateTime: TimeInterval = 0

    init(
        forceCutLength: Int? = nil,
        eagerCutMinLength: Int = 40,
        quietCutInterval: TimeInterval = 0.8,
        hardWrapLength: Int = 100,
        waitForFinal: Bool = false
    ) {
        self.forceCutLength = forceCutLength
        self.eagerCutMinLength = eagerCutMinLength
        self.quietCutInterval = quietCutInterval
        self.hardWrapLength = hardWrapLength
        self.waitForFinal = waitForFinal
    }

    /// Process incoming ASR text. Returns newly finalized segments, the current
    /// live draft, how many trailing previously-emitted segments were
    /// invalidated by an ASR revision (0 when no rollback happened), and —
    /// when the recognizer started a new task — the previous task's last
    /// uncommitted draft, flushed as a completed caption instead of dropped.
    ///
    /// The flushed text belongs to the FINISHED task: the caller must emit it
    /// as a normal segment but keep it out of the new task's rollback
    /// bookkeeping (segments of a finished task can no longer be revised).
    func process(
        result: TranscriptionResult,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> (finalized: [String], liveDraft: String, invalidatedTailCount: Int, flushedFromPreviousTask: String?) {
        var flushedFromPreviousTask: String? = nil
        if currentTaskId != result.id {
            // The previous recognition task ended without committing its last
            // draft (no final result) — keep that draft as a caption rather
            // than losing whatever the speaker just said.
            let leftover = lastLiveDraft.trimmingCharacters(in: .whitespaces)
            if !leftover.isEmpty {
                flushedFromPreviousTask = leftover
            }
            currentTaskId = result.id
            committedLength = 0
            committedText = ""
            committedSegmentEnds = []
            lastText = ""
            lastLiveDraft = ""
            lastUpdateTime = now
        }

        let text = result.text
        var invalidated = 0

        if !committedText.isEmpty && !text.hasPrefix(committedText) {
            // A correction can itself be the final callback. Commit that
            // replacement now, without waiting for another utterance.
            invalidated = handleRollback(newText: text)
        }

        let startIndex = text.index(text.startIndex, offsetBy: committedLength)
        var uncommittedText = String(text[startIndex...])

        var newlyFinalized: [String] = []
        var liveDraft = uncommittedText.trimmingCharacters(in: .whitespaces)

        // Qwen callbacks can be a second apart even during continuous
        // speech. Only an unchanged draft has actually been stable.
        if result.isVolatile && uncommittedText != lastText {
            lastText = uncommittedText
            lastUpdateTime = now
        }

        // Recognizers can also deliver an entire paragraph in one callback.
        // Only wrap a final when it exceeds the limit, never delay a short reply.
        while (!result.isVolatile || invalidated == 0),
              let cutPos = cutPosition(in: uncommittedText, now: now, isFinal: !result.isVolatile) {
            let segment = String(uncommittedText[..<cutPos]).trimmingCharacters(in: .whitespaces)
            committedLength += uncommittedText.distance(from: uncommittedText.startIndex, to: cutPos)
            let committedEnd = text.index(text.startIndex, offsetBy: committedLength)
            committedText = String(text[..<committedEnd])
            uncommittedText = String(text[committedEnd...])
            liveDraft = uncommittedText.trimmingCharacters(in: .whitespaces)
            if !segment.isEmpty {
                newlyFinalized.append(segment)
                committedSegmentEnds.append(committedLength)
            }
            if result.isVolatile { break }
        }
        if !result.isVolatile {
            // isFinal == true, commit the rest
            let segment = uncommittedText.trimmingCharacters(in: .whitespaces)
            committedLength = text.count
            committedText = text
            liveDraft = ""
            lastText = ""

            if !segment.isEmpty {
                newlyFinalized.append(segment)
                committedSegmentEnds.append(committedLength)
            }
        }

        lastLiveDraft = liveDraft
        return (newlyFinalized, liveDraft, invalidated, flushedFromPreviousTask)
    }

    func reset() {
        currentTaskId = nil
        committedLength = 0
        committedText = ""
        committedSegmentEnds = []
        lastText = ""
        lastLiveDraft = ""
    }

    // MARK: - Cut decision

    private func cutPosition(in text: String, now: TimeInterval, isFinal: Bool) -> String.Index? {
        if waitForFinal && !isFinal { return nil }
        let count = text.count
        let cjk = count > Self.cjkDraftLimit && TextUtils.isPrimarilyCJK(text)
        let limit = forceCutLength ?? (cjk ? Self.cjkDraftLimit : Self.wordDraftLimit)
        let force = count > limit
        let wrapWords = forceCutLength == nil && !cjk
        if isFinal && !(force && wrapWords) { return nil }

        // A long callback may contain several complete sentences. Prefer the
        // last one that fits the card rather than committing all but one word.
        let search = wrapWords ? text.prefix(limit) : text[...]
        for index in search.indices.reversed() where Self.sentenceEnders.contains(text[index]) {
            let after = text.index(after: index)
            if text[index] == "." {
                // Dots within versions, domains and initialisms are not sentence breaks.
                if after < text.endIndex, text[after].isLetter || text[after].isNumber { continue }
                let ending = text[..<index].suffix(2)
                if ending.first == "." && ending.last?.isLetter == true { continue }
                // A fresh period followed by lower-case speech is often a
                // provisional pause. Keep it revisable until the ASR settles.
                if !isFinal && now - lastUpdateTime < quietCutInterval,
                   text[after...].first(where: { !$0.isWhitespace })?.isLowercase == true { continue }
            }
            let substantial = text.distance(from: text.startIndex, to: after) >= eagerCutMinLength
            let continued = TextUtils.hasSpeechContent(String(text[after...]))
            if (substantial && continued) || (!isFinal && now - lastUpdateTime >= quietCutInterval) {
                return after
            }
        }
        guard force, count > hardWrapLength else { return nil }
        if wrapWords {
            guard let boundary = wordBreak(in: text) else { return nil }
            // The recognizer just rewrote the proposed head. Give it another
            // callback to stabilize, but bound how much speech stays provisional.
            if !isFinal, !lastLiveDraft.isEmpty, count <= Self.revisionLimit,
               !lastLiveDraft.hasPrefix(text[..<boundary].trimmingCharacters(in: .whitespaces)) {
                return nil
            }
            return boundary
        }
        if let lastSpace = text.lastIndex(where: { $0.isWhitespace }) {
            return text.index(after: lastSpace)
        }
        if hardWrapLength > 0, TextUtils.containsCJK(text) {
            return text.index(text.startIndex, offsetBy: min(hardWrapLength, count))
        }
        return nil
    }

    /// Prefer the last clause boundary in a useful range. Never freeze the last
    /// word of a partial as an isolated caption, or split an individual token.
    private func wordBreak(in text: String) -> String.Index? {
        let target = text.index(text.startIndex, offsetBy: Self.wordWrapTarget)
        let words = text.split(whereSeparator: \.isWhitespace)
        let candidates = words.dropLast(4).prefix { $0.endIndex <= target }
        guard let fallback = candidates.last else { return nil }
        let minimum = text.index(text.startIndex, offsetBy: Self.wordWrapTarget / 2)
        let clause = candidates.last { word in
            word.endIndex >= minimum && word.last.map { ",;:—".contains($0) } == true
        }
        return (clause ?? fallback).endIndex
    }

    // MARK: - Rollback

    private func handleRollback(newText text: String) -> Int {
        let prefixLength = commonPrefixLength(committedText, text)

        // Segments fully inside the unchanged prefix survive; the rest are stale
        let survivingEnds = committedSegmentEnds.prefix(while: { $0 <= prefixLength })
        let staleCount = committedSegmentEnds.count - survivingEnds.count

        committedSegmentEnds = Array(survivingEnds)
        committedLength = survivingEnds.last ?? 0
        let committedEnd = text.index(text.startIndex, offsetBy: committedLength)
        committedText = String(text[..<committedEnd])

        lastText = ""
        return staleCount
    }

    private func commonPrefixLength(_ a: String, _ b: String) -> Int {
        var count = 0
        for (ca, cb) in zip(a, b) {
            if ca != cb { break }
            count += 1
        }
        return count
    }
}
