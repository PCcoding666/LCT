import XCTest
import AVFoundation
import os
@testable import LCTMac

final class QwenRuntimeTests: XCTestCase {
    func testMemoryBudget_SmallMac_ReducesOnlySpareCacheAndReleasesAtStop() {
        let small = QwenRuntimeBudget(physicalMemory: 16 << 30)
        let large = QwenRuntimeBudget(physicalMemory: 24 << 30)
        XCTAssertEqual(small.cacheLimit, 128 << 20)
        XCTAssertTrue(small.releaseOnStop)
        XCTAssertNil(large.cacheLimit)
        XCTAssertFalse(large.releaseOnStop)
    }

    func testPreview_ConstrainedMac_KeepsFirstDeadlineAndReducesRepeatedDecodes() {
        let small = QwenRuntimeBudget(physicalMemory: 16 << 30)
        let large = QwenRuntimeBudget(physicalMemory: 24 << 30)
        func schedule(_ budget: QwenRuntimeBudget) -> [Int] {
            var times: [Int] = []
            var last: Float = 0
            for frame in 1...312 {
                let now = Float(frame) * 0.032
                if budget.shouldPreview(start: 0, last: last, now: now, behind: false) {
                    times.append(frame * 32)
                    last = now
                }
            }
            return times
        }
        let constrained = schedule(small)
        let normal = schedule(large)
        print("LCT_CAPTION_BUDGET 16GB=\(constrained) 24GB=\(normal)")
        XCTAssertEqual(constrained.first, 512)
        XCTAssertEqual(normal.first, constrained.first)
        XCTAssertEqual(constrained, [512, 2528, 6048, 9568])
        XCTAssertEqual(normal.count, 10)
        XCTAssertFalse(small.shouldPreview(start: 0, last: 0, now: 2, behind: true))
        XCTAssertFalse(large.shouldPreview(start: 0, last: 1, now: 3, behind: true))
    }

    func testFirstPreview_SameFrameAtNonzeroOnsetAndEmptyRetryRespectsPressure() {
        let budget = QwenRuntimeBudget(physicalMemory: 16 << 30)
        for start: Float in [0, 9.6, 295.68, 3600] {
            XCTAssertFalse(budget.shouldPreview(start: start, last: start, now: start + 0.480, behind: false))
            XCTAssertTrue(budget.shouldPreview(start: start, last: start, now: start + 0.512, behind: false))
        }
        XCTAssertFalse(budget.shouldPreview(start: 0, last: 0.512, now: 0.896, behind: false, retryEmpty: true))
        XCTAssertTrue(budget.shouldPreview(start: 0, last: 0.512, now: 0.928, behind: false, retryEmpty: true))
        XCTAssertFalse(budget.shouldPreview(start: 0, last: 0.512, now: 0.928, behind: true, retryEmpty: true))
        XCTAssertFalse(budget.shouldPreview(start: 0, last: 0.512, now: 0.928, behind: false, mode: .suspended, retryEmpty: true))
    }

    func testSlowDecode_DropsOnlyRefreshesAndBoundsDrainTime() throws {
        let small = QwenRuntimeBudget(physicalMemory: 16 << 30)
        XCTAssertTrue(small.shouldPreview(start: 9, last: 9, now: 9.512, behind: false, slow: true))
        XCTAssertFalse(small.shouldPreview(start: 0, last: 0.512, now: 3, behind: false, slow: true))
        XCTAssertTrue(small.shouldPreview(start: 0, last: 0.512, now: 1, behind: false, retryEmpty: true, slow: true))

        let box = QwenLaneBox(generation: 1) { _ in }
        let chunk = try XCTUnwrap(SelfTestAudio.makeSilenceChunk())
        XCTAssertTrue(box.canPreview)
        XCTAssertEqual(box.drainTimeout, .seconds(2))
        for _ in 0..<25 { box.append(chunk) }
        XCTAssertFalse(box.canPreview)
        _ = box.takePending()
        XCTAssertTrue(box.canPreview)
        for _ in 0..<25 { box.append(chunk) }
        XCTAssertEqual(box.drainTimeout, .seconds(3))
        for _ in 0..<250 { box.append(chunk) }
        XCTAssertEqual(box.drainTimeout, .seconds(6))
        box.finishInput()
        _ = box.takePending()
        XCTAssertFalse(box.canPreview)
    }

    func testPressure_KeepEarlyPreviewsButAvoidRepeatedLongDecodes() {
        let budget = QwenRuntimeBudget(physicalMemory: 16 << 30)
        var events = [Int]()
        var last: Float = 0
        for frame in 1...312 {
            let now = Float(frame) * 0.032
            if budget.shouldPreview(start: 0, last: last, now: now, behind: false, mode: .reduced) {
                events.append(frame * 32)
                last = now
            }
        }
        XCTAssertEqual(events, [512, 3040, 7552])
        XCTAssertFalse(budget.shouldPreview(start: 0, last: 0, now: 1, behind: false, mode: .suspended))
    }

    func testPendingAudio_OneWakePerBatch_PressureIncludesInFlightAudioAndRecovers() throws {
        let signals = OSAllocatedUnfairLock(initialState: [QwenLaneBox.Signal]())
        let box = QwenLaneBox(generation: 4) { signal in
            signals.withLock { $0.append(signal) }
        }
        let frame = try XCTUnwrap(SelfTestAudio.makeSilenceChunk())
        for _ in 0..<250 { box.append(frame) }
        XCTAssertEqual(box.takePending().count, 80_000)
        for _ in 0..<249 { box.append(frame) }
        XCTAssertFalse(box.isBehind)
        box.append(frame)
        XCTAssertTrue(box.isBehind)
        box.didProcessBatch()
        XCTAssertTrue(box.isBehind, "Do not flap while five seconds of audio are still pending")
        XCTAssertEqual(box.takePending().count, 80_000)
        box.didProcessBatch()
        XCTAssertFalse(box.isBehind)
        XCTAssertEqual(signals.withLock { $0 }, [.ready, .ready, .backlog(true), .backlog(false)])
    }

    func testOverflow_StalledInference_ReportsGapOnceAndStillDrainsAtStop() throws {
        let signals = OSAllocatedUnfairLock(initialState: [QwenLaneBox.Signal]())
        let box = QwenLaneBox(generation: 1) { signal in
            signals.withLock { $0.append(signal) }
        }
        let frame = try XCTUnwrap(SelfTestAudio.makeSilenceChunk())
        for _ in 0..<1_520 { box.append(frame) }
        box.finishInput()
        XCTAssertEqual(box.takePending().count, 480_000)
        box.didProcessBatch()
        box.append(frame)
        XCTAssertTrue(box.takePending().isEmpty)
        XCTAssertEqual(signals.withLock { $0 }, [.ready, .backlog(true), .overflow, .backlog(false)])
    }

    @MainActor
    func testDrainFence_TimeoutReturnsAndLatePongCannotReleaseNextWaiter() async {
        let first = QwenDrainFence()
        let second = QwenDrainFence()
        let timeout = await first.wait(timeout: .milliseconds(20))
        XCTAssertFalse(timeout)
        first.acknowledge()
        let other = await second.wait(timeout: .milliseconds(20))
        XCTAssertFalse(other)
        let ready = QwenDrainFence()
        ready.acknowledge()
        let success = await ready.wait(timeout: .seconds(1))
        XCTAssertTrue(success)
    }
}
