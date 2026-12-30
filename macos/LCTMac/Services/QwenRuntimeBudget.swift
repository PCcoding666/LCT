import Foundation
import MLX
import os

/// The ASR weights and the translator compete for unified memory. Bound
/// unused MLX buffers on smaller Macs without changing model or precision.
struct QwenRuntimeBudget: Sendable {
    let cacheLimit: Int?
    var releaseOnStop: Bool { cacheLimit != nil }

    init(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) {
        cacheLimit = physicalMemory <= 16 << 30 ? 128 << 20 : nil
    }

    enum PreviewMode: Sendable { case normal, reduced, suspended }

    func shouldPreview(start: Float, last: Float, now: Float, behind: Bool,
                       mode: PreviewMode = .normal, retryEmpty: Bool = false, slow: Bool = false) -> Bool {
        guard !behind, mode != .suspended else { return false }
        if retryEmpty { return now - last >= 0.4 }
        // When even a short preview is expensive, let the recognizer
        // catch up. Never suppress the next utterance's first attempt.
        if slow && last > start && (mode == .reduced || cacheLimit != nil) { return false }
        if last > start && (mode == .reduced || cacheLimit != nil) {
            // Re-decoding the entire growing window can leave the GPU
            // occupied at the start of the next sentence. Keep early
            // feedback, then space out rewrites and leave room for the final.
            guard now - start < QwenCaptionTiming.maximumDuration - 1.5 else { return false }
            let early = last - start < 1.5
            if mode == .reduced { return now - last >= (early ? 2.5 : 4.5) }
            return now - last >= (early ? 2 : 3.5)
        }
        return QwenCaptionTiming.shouldPreview(start: start, last: last, now: now)
    }
}

/// Memory.cacheLimit is process-wide. A retiring core can overlap a new
/// session after a timeout. Restore the caller's ceiling on the last exit.
enum QwenCacheBudget {
    private struct State {
        var owners = 0
        var originalLimit = 0
    }
    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func acquire(_ limit: Int) {
        state.withLock { state in
            if state.owners == 0 { state.originalLimit = Memory.cacheLimit }
            state.owners += 1
            Memory.cacheLimit = min(limit, Memory.cacheLimit)
        }
    }

    static func release(_ limit: Int) {
        state.withLock { state in
            state.owners -= 1
            if state.owners == 0 {
                Memory.clearCache()
                if Memory.cacheLimit == limit { Memory.cacheLimit = state.originalLimit }
            }
        }
    }
}

/// One stream per flush. AsyncStream's iterator exits on cancellation, so
/// the timeout can actually join the waiting task even if the GPU stalls.
struct QwenDrainFence: Sendable {
    private let pair = AsyncStream<Void>.makeStream()

    func acknowledge() {
        pair.continuation.yield(())
        pair.continuation.finish()
    }

    func wait(timeout: Duration) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in pair.stream { return true }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let drained = await group.next() ?? false
            group.cancelAll()
            return drained
        }
    }
}
