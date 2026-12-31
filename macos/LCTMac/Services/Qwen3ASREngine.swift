import Foundation
import Combine
@preconcurrency import AVFoundation
import os
import AudioCommon
import Qwen3ASR
import SpeechVAD
import MLX

/// Keep the live lane and offline timing replays on the same VAD and preview policy.
enum QwenCaptionTiming {
    /// Allow a long sentence to finish, while bounding re-decoding work.
    static let maximumDuration: Float = 14
    static let maximumSamples = Int(maximumDuration) * 16_000

    /// Expose the pause already being evaluated by Silero without a
    /// second model call. Each lane owns its own activity and VAD state.
    final class Activity: StreamingVADProvider {
        private let provider: any StreamingVADProvider
        private(set) var isQuiet = true
        private var processed = 0
        private var quietStart = 0
        private var lastPause: Int?
        var inputSampleRate: Int { provider.inputSampleRate }
        var chunkSize: Int { provider.chunkSize }

        init(_ provider: any StreamingVADProvider) {
            self.provider = provider
        }

        func processChunk(_ samples: [Float]) -> Float {
            let score = provider.processChunk(samples)
            if !isQuiet && score < VADConfig.sileroDefault.offset {
                quietStart = processed
                isQuiet = true
            }
            if isQuiet && score >= VADConfig.sileroDefault.onset {
                // Remember the middle of a hesitation, not a breath
                // inside a single word. Use it only at the hard limit.
                if processed - quietStart >= 5 * chunkSize {
                    lastPause = (quietStart + processed) / 2
                }
                isQuiet = false
            }
            processed += chunkSize
            return score
        }

        /// Only force a split after 14 s. Look back up to two seconds
        /// for a pause. The buffered suffix belongs to the next window.
        func splitPoint(start: Int) -> Int? {
            let limit = start + maximumSamples
            guard processed >= limit else { return nil }
            if isQuiet && quietStart <= limit { return limit }
            if let lastPause, (limit - 2 * inputSampleRate...limit).contains(lastPause) {
                return lastPause
            }
            return limit
        }

        func resetState() {
            provider.resetState()
            processed = 0
            lastPause = nil
            quietStart = 0
            isQuiet = true
        }
    }

    static func makeDetector(provider: any StreamingVADProvider) -> StreamingVADProcessor {
        // The 100 ms Silero default closes on ordinary pauses between words.
        // Keep the audio together through short hesitations, without merging
        // the already-translated rows of separate speakers or turns.
        var config = VADConfig.sileroDefault
        // One additional 32 ms frame leaves short within-clause pauses
        // open, while keeping confirmation below 450 ms.
        config.minSilenceDuration = 0.41
        return StreamingVADProcessor(provider: provider, config: config)
    }

    static func shouldPreview(start: Float, last: Float, now: Float) -> Bool {
        // Spend less time waiting for the first draft, but don't double the
        // steady-state cost of re-decoding the growing audio window.
        let frames = Int(((now - last) / 0.032).rounded())
        return frames >= (last == start ? 16 : 32)
    }
}

enum Qwen3ASRError: LocalizedError, Equatable {
    case modelNotDownloaded
    case appleSiliconRequired
    case loadFailed(String)
    case loadTimeout

    var errorDescription: String? {
        switch self {
        case .modelNotDownloaded:
            return "The Qwen3-ASR model is not downloaded yet. Open Settings → Speech Recognition to download it (2.5 GB)."
        case .appleSiliconRequired:
            return "Qwen3-ASR requires Apple Silicon. Switch back to the Apple engine in Settings → Speech Recognition."
        case .loadFailed(let reason):
            return "Failed to load Qwen3-ASR: \(reason)"
        case .loadTimeout:
            return "Loading Qwen3-ASR timed out. Try again, or switch back to the Apple engine in Settings."
        }
    }
}

/// Lane state shared between the MainActor (start/stop) and the audio threads
/// (appendAudioBuffer). Audio threads only copy samples in; all VAD/ASR work
/// happens on the inference loop. Lock-protected, non-blocking.
final class QwenLaneBox: @unchecked Sendable {
    enum Signal: Equatable, Sendable {
        case ready
        case backlog(Bool)
        case overflow
    }

    let generation: Int
    /// The handler just yields to an AsyncStream, never touching this box.
    private let signal: @Sendable (Signal) -> Void
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private struct State {
        var pending: [Float] = []
        var inFlight = 0
        var behind = false
        var overflow = false
        var acceptingInput = true
    }

    private static let maxPendingSamples = 30 * 16_000

    init(generation: Int, signal: @escaping @Sendable (Signal) -> Void) {
        self.generation = generation
        self.signal = signal
    }

    var isBehind: Bool { lock.withLock { $0.behind } }
    /// Do not start GPU work on a stale partial when a fresher
    /// half-second of audio has already arrived during the last decode.
    var canPreview: Bool { lock.withLock { $0.acceptingInput && $0.pending.count < 8_000 } }

    /// At stop, allow extra time only for audio already waiting on the GPU.
    var drainTimeout: Duration {
        lock.withLock { state in
            let seconds = (state.inFlight + state.pending.count) / 16_000
            return .seconds(2 + min(4, seconds))
        }
    }

    /// At most one queued wake per lane. Keep counting the batch currently
    /// being decoded until it really completes, even if the GPU is stalled.
    func append(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        lock.withLock { state in
            guard state.acceptingInput, let channel = buffer.floatChannelData?[0] else { return }
            let wake = state.pending.isEmpty
            let count = Int(buffer.frameLength)
            let accepted = min(count, Self.maxPendingSamples - state.pending.count)
            state.pending.append(contentsOf: UnsafeBufferPointer(start: channel, count: accepted))
            if wake { signal(.ready) }
            if !state.behind && state.pending.count + state.inFlight >= 10 * 16_000 {
                state.behind = true
                signal(.backlog(true))
            }
            if accepted < count && !state.overflow {
                // Keep FIFO order and avoid shifting a 30s array on every frame.
                state.overflow = true
                signal(.overflow)
            }
        }
    }

    func finishInput() {
        lock.withLock { $0.acceptingInput = false }
    }

    func takePending() -> [Float] {
        lock.withLock { state in
            let samples = state.pending
            state.pending = []
            state.inFlight = samples.count
            state.overflow = false
            return samples
        }
    }

    func didProcessBatch() {
        lock.withLock { state in
            state.inFlight = 0
            if state.behind && state.pending.count < 16_000 {
                state.behind = false
                signal(.backlog(false))
            }
        }
    }
}

/// Lock-protected map of the active lane boxes, readable from any thread.
/// Written on the MainActor (start/stop), read from audio threads (append)
/// and from the inference loop (takePending).
private final class LockedQwenLaneBoxes: @unchecked Sendable {
    private var _lock = os_unfair_lock()
    private var _boxes: [AudioSource: QwenLaneBox] = [:]

    func box(for source: AudioSource) -> QwenLaneBox? {
        os_unfair_lock_lock(&_lock)
        defer { os_unfair_lock_unlock(&_lock) }
        return _boxes[source]
    }

    func set(_ box: QwenLaneBox, for source: AudioSource) {
        os_unfair_lock_lock(&_lock)
        defer { os_unfair_lock_unlock(&_lock) }
        _boxes[source] = box
    }

    func remove(for source: AudioSource) {
        os_unfair_lock_lock(&_lock)
        defer { os_unfair_lock_unlock(&_lock) }
        _boxes[source] = nil
    }

    func removeAll() {
        os_unfair_lock_lock(&_lock)
        defer { os_unfair_lock_unlock(&_lock) }
        _boxes.removeAll()
    }
}

/// Owns every piece of MLX state (one shared Qwen3ASRModel, per-lane Silero
/// VAD streams) and confines it to a single command loop — the model is not
/// thread-safe and GPU work must be serialized across lanes. The MainActor
/// side only sends commands and consumes ordered events.
private final class QwenInferenceCore: @unchecked Sendable {
    enum Command {
        case load
        case previewMode(QwenRuntimeBudget.PreviewMode)
        case configureLane(AudioSource, hint: String?, generation: Int)
        case removeLane(AudioSource)
        case audioAvailable(AudioSource, generation: Int)
        case flushLane(AudioSource, generation: Int)
        case ping(QwenDrainFence)
    }

    enum Event {
        case ready
        case loadFailed(String)
        case pong(QwenDrainFence)
        case backlog(AudioSource, generation: Int, behind: Bool)
        case transcript(source: AudioSource, generation: Int, text: String, isFinal: Bool, start: TimeInterval, end: TimeInterval)
        case laneError(source: AudioSource, generation: Int, message: String)
    }

    /// Per-lane inference state, confined to the command loop.
    private struct LaneState {
        let processor: StreamingVADProcessor
        let activity: QwenCaptionTiming.Activity
        var hint: String?
        var generation: Int
        /// Rolling audio window: the current segment when speech is active,
        /// otherwise the last ~1s (VAD onsets are backdated, so segment audio
        /// must reach back before the speechStarted event).
        var history: [Float] = []
        /// Absolute sample index of history[0].
        var historyStart = 0
        var fedSamples = 0
        /// Absolute sample index where the current segment starts; nil when
        /// no speech is active.
        var segmentStart: Int?
        var segmentStartTime: Float = 0
        var lastPartialTime: Float = 0
        var retryEmptyPreview = false
        var slowPreview = false
    }

    private let budget = QwenRuntimeBudget()
    private let store: QwenModelStore
    private let boxes: LockedQwenLaneBoxes
    private let commands: AsyncStream<Command>.Continuation
    private let events: AsyncStream<Event>.Continuation
    private var loopTask: Task<Void, Never>?

    // Read and written only on the command loop that owns the model.
    private var previewMode: QwenRuntimeBudget.PreviewMode = .normal
    private static let idleHistorySamples = 16_000

    init(
        store: QwenModelStore,
        boxes: LockedQwenLaneBoxes,
        events: AsyncStream<Event>.Continuation
    ) {
        self.store = store
        self.boxes = boxes
        self.events = events
        var commandContinuation: AsyncStream<Command>.Continuation!
        let commandStream = AsyncStream(Command.self) { commandContinuation = $0 }
        self.commands = commandContinuation
        self.loopTask = Task { [weak self] in
            guard let self else { return }
            await self.run(commandStream)
        }
    }

    func setPreviewMode(_ mode: QwenRuntimeBudget.PreviewMode) { commands.yield(.previewMode(mode)) }
    func requestLoad() { commands.yield(.load) }
    func configureLane(_ source: AudioSource, hint: String?, generation: Int) {
        commands.yield(.configureLane(source, hint: hint, generation: generation))
    }
    func removeLane(_ source: AudioSource) { commands.yield(.removeLane(source)) }
    func notify(_ signal: QwenLaneBox.Signal, source: AudioSource, generation: Int) {
        switch signal {
        case .ready:
            commands.yield(.audioAvailable(source, generation: generation))
        case .backlog(let behind):
            events.yield(.backlog(source, generation: generation, behind: behind))
        case .overflow:
            events.yield(.laneError(
                source: source, generation: generation,
                message: "Qwen3-ASR could not keep up. Some audio was lost after 30 seconds of backlog. Free memory or select Apple in Settings."
            ))
        }
    }
    func flushLane(_ source: AudioSource, generation: Int) {
        commands.yield(.flushLane(source, generation: generation))
    }
    func ping(_ fence: QwenDrainFence) { commands.yield(.ping(fence)) }

    /// End the command loop and release the model. Safe from any thread.
    func shutdown() {
        loopTask?.cancel()
        commands.finish()
    }

    // MARK: - Command loop (all MLX work happens here)

    private func run(_ stream: AsyncStream<Command>) async {
        var model: Qwen3ASRModel?
        var baseVAD: SileroVADModel?
        var lanes: [AudioSource: LaneState] = [:]
        if let limit = budget.cacheLimit { QwenCacheBudget.acquire(limit) }
        defer {
            // Lane VAD streams share the base model's weights; unloading the
            // base once releases them all.
            lanes.removeAll()
            baseVAD?.unload()
            model?.unload()
            if let limit = budget.cacheLimit { QwenCacheBudget.release(limit) }
        }

        for await command in stream {
            if Task.isCancelled { break }
            do {
                switch command {
                case .previewMode(let mode):
                    previewMode = mode
                    if mode != .normal { MLX.Memory.clearCache() }
                case .load:
                    do {
                        let loaded = try await Qwen3ASRModel.fromPretrained(
                            modelId: QwenModelStore.asrModelId,
                            cacheDir: store.asrDirectory,
                            offlineMode: true
                        )
                        let vad = try await SileroVADModel.fromPretrained(
                            modelId: QwenModelStore.vadModelId,
                            cacheDir: store.vadDirectory,
                            offlineMode: true
                        )
                        // Warm up the Metal pipeline so the first real utterance
                        // doesn't pay JIT compilation latency.
                        _ = try loaded.transcribeCheckingCancellation(
                            audio: [Float](repeating: 0, count: 8_192), sampleRate: 16_000,
                            options: Qwen3DecodingOptions(maxTokens: 2)
                        )
                        if budget.cacheLimit != nil { MLX.Memory.clearCache() }
                        model = loaded
                        baseVAD = vad
                        events.yield(.ready)
                    } catch {
                        events.yield(.loadFailed(error.localizedDescription))
                    }
                case .configureLane(let source, let hint, let generation):
                    guard let baseVAD else { break }
                    let activity = QwenCaptionTiming.Activity(baseVAD.makeIndependentStream())
                    lanes[source] = LaneState(
                        processor: QwenCaptionTiming.makeDetector(provider: activity),
                        activity: activity,
                        hint: hint,
                        generation: generation
                    )
                case .removeLane(let source):
                    lanes[source] = nil
                case .audioAvailable(let source, let generation):
                    guard let model, lanes[source]?.generation == generation else { break }
                    try drainLane(source, model: model, lanes: &lanes)
                case .flushLane(let source, let generation):
                    guard let model, var state = lanes[source], state.generation == generation else { break }
                    try drainLane(source, model: model, lanes: &lanes)
                    guard let flushed = lanes[source] else { break }
                    state = flushed
                    for event in state.processor.flush() {
                        switch event {
                        case .speechStarted(let time):
                            // flush() can confirm a still-pending onset; open
                            // the segment so its speechEnded below commits.
                            state.segmentStart = max(0, Int(time * 16_000))
                            state.segmentStartTime = time
                        case .speechEnded(let segment):
                            try closeSegment(source, segmentEnd: segment.endTime, model: model, state: &state)
                        }
                    }
                    lanes[source] = state
                case .ping(let fence):
                    events.yield(.pong(fence))
                }
            } catch is CancellationError {
                break
            } catch {
                // A command failed outside a lane context; the load path has
                // its own reporting, so nothing else can throw here today.
                appLog("[QwenInferenceCore] command failed: \(error.localizedDescription)")
            }
        }
    }

    /// Feed one lane's pending audio through VAD and emit segment results.
    /// Rethrows CancellationError so the command loop exits; other errors
    /// become lane-scoped events and leave the lane usable.
    private func drainLane(_ source: AudioSource, model: Qwen3ASRModel, lanes: inout [AudioSource: LaneState]) throws {
        guard let box = boxes.box(for: source), lanes[source]?.generation == box.generation,
              var state = lanes.removeValue(forKey: source) else { return }
        defer {
            lanes[source] = state
            box.didProcessBatch()
        }
        let samples = box.takePending()
        // A stalled GPU can leave many seconds queued. Advance VAD in
        // bounded steps to keep inference windows short while catching up.
        let step = 5_120 // ten 32 ms Silero frames
        for offset in stride(from: 0, to: samples.count, by: step) {
            try Task.checkCancellation()
            let end = min(offset + step, samples.count)
            let batch = samples.count <= step ? samples : Array(samples[offset..<end])
            state.history.append(contentsOf: batch)
            state.fedSamples += batch.count
            for event in state.processor.process(samples: batch) {
                switch event {
                case .speechStarted(let time):
                    state.segmentStart = max(0, Int(time * 16_000))
                    state.segmentStartTime = time
                    state.lastPartialTime = time
                    state.retryEmptyPreview = false
                case .speechEnded(let segment):
                    try closeSegment(source, segmentEnd: segment.endTime, model: model, state: &state)
                }
            }

            if let start = state.segmentStart {
                let now = state.processor.currentTime
                if let cut = state.activity.splitPoint(start: start) {
                    let boundary = Float(cut) / 16_000
                    try transcribeSegment(source, endSample: cut, endTime: boundary, isFinal: true, model: model, state: &state)
                    state.segmentStart = cut
                    state.segmentStartTime = boundary
                    state.lastPartialTime = boundary
                    state.retryEmptyPreview = false
                } else if end == samples.count, box.canPreview, state.fedSamples - start >= 8_000,
                          !state.activity.isQuiet || state.lastPartialTime == state.segmentStartTime,
                          budget.shouldPreview(start: state.segmentStartTime, last: state.lastPartialTime,
                                               now: now, behind: box.isBehind, mode: previewMode,
                                               retryEmpty: state.retryEmptyPreview, slow: state.slowPreview) {
                    state.retryEmptyPreview = false
                    let began = ContinuousClock.now
                    try transcribeSegment(source, endSample: state.fedSamples, endTime: now, isFinal: false, model: model, state: &state)
                    state.slowPreview = began.duration(to: .now) >= .milliseconds(750)
                    state.lastPartialTime = now
                }
            }
            trimHistory(&state)
        }
    }

    /// Close the active segment at a VAD-detected end and emit its final.
    private func closeSegment(_ source: AudioSource, segmentEnd: Float, model: Qwen3ASRModel, state: inout LaneState) throws {
        guard let start = state.segmentStart else { return }
        let endSample = min(Int(segmentEnd * 16_000), state.fedSamples)
        defer {
            state.segmentStart = nil
            state.segmentStartTime = 0
        }
        // After a force-split the VAD segment's start predates our segment;
        // an empty span means everything was already emitted.
        guard endSample > start else { return }
        try transcribeSegment(source, endSample: endSample, endTime: segmentEnd, isFinal: true, model: model, state: &state)
    }

    /// Transcribe history[start..<endSample] and emit one result. Empty text
    /// is still emitted: the mapper skips it but rotates the id on finals.
    private func transcribeSegment(
        _ source: AudioSource,
        endSample: Int,
        endTime: Float,
        isFinal: Bool,
        model: Qwen3ASRModel,
        state: inout LaneState
    ) throws {
        guard let start = state.segmentStart else { return }
        let lower = max(0, start - state.historyStart)
        let upper = min(endSample - state.historyStart, state.history.count)
        guard lower < upper else { return }
        let audio = Array(state.history[lower..<upper])
        let text: String
        do {
            text = try model.transcribeCheckingCancellation(
                audio: audio, sampleRate: 16_000,
                options: Qwen3DecodingOptions(language: state.hint)
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // One failed decode must not discard later speech in this batch.
            events.yield(.laneError(source: source, generation: state.generation, message: error.localizedDescription))
            return
        }
        // A first half-second can contain only a breath. Retry just
        // that empty decode once, without changing steady-state cadence.
        if !isFinal && state.lastPartialTime == state.segmentStartTime && !TextUtils.hasSpeechContent(text) {
            state.retryEmptyPreview = true
            return
        }
        events.yield(.transcript(
            source: source,
            generation: state.generation,
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            isFinal: isFinal,
            start: TimeInterval(state.segmentStartTime),
            end: TimeInterval(endTime)
        ))
    }

    private func trimHistory(_ state: inout LaneState) {
        let keepFrom = state.segmentStart ?? max(0, state.fedSamples - Self.idleHistorySamples)
        let drop = min(max(0, keepFrom - state.historyStart), state.history.count)
        if drop > 0 {
            state.history.removeFirst(drop)
            state.historyStart += drop
        }
    }
}

/// Speech recognition engine backed by the downloadable Qwen3-ASR-1.7B MLX
/// model (Apple Silicon only). One shared model serves both capture lanes;
/// per-lane Silero VAD streams segment speech, and a single inference loop
/// serializes GPU work. Drafts use a lower cadence on small Macs. Finals
/// land on VAD end-of-speech or a 14s force-split.
@MainActor
final class Qwen3ASREngine: SpeechRecognitionEngine {
    // MARK: - SpeechRecognitionEngine

    let kind: SpeechEngineKind = .qwen3ASR
    @Published private(set) var lastError: String?
    @Published private(set) var currentLanguage: SourceLanguage
    var onTranscription: ((TranscriptionResult) -> Void)?
    var onBacklogChanged: ((Bool) -> Void)?
    var previewMode: QwenRuntimeBudget.PreviewMode = .normal {
        didSet {
            if oldValue != previewMode { core?.setPreviewMode(previewMode) }
        }
    }
    private var backloggedLanes: Set<AudioSource> = []
    /// Never fires: the Qwen model is downloaded explicitly in Settings, not
    /// implicitly on first use.
    var onModelDownloadStatus: ((SourceLanguage?) -> Void)?

    var lastErrorPublisher: AnyPublisher<String?, Never> {
        $lastError.eraseToAnyPublisher()
    }

    // MARK: - Private state

    private struct LaneContext {
        var mapper: TranscriberResultMapper
        var stats: LaneStats
        var generation: Int
    }

    private var lanes: [AudioSource: LaneContext] = [:]
    private var lastSessionStats: [AudioSource: LaneStats] = [:]
    private var isRunning = false
    private var laneGenerations: [AudioSource: Int] = [:]
    private var laneErrors: [AudioSource: [String]] = [:]
    private static let maxLaneErrorsKept = 20

    private let laneBoxes = LockedQwenLaneBoxes()
    private let store: QwenModelStore
    private var core: QwenInferenceCore?
    private var eventContinuation: AsyncStream<QwenInferenceCore.Event>.Continuation?
    private var eventTask: Task<Void, Never>?
    private var loadContinuation: CheckedContinuation<Void, Error>?
    private var loadError: Error?

    init(language: SourceLanguage = .english, store: QwenModelStore = .default) {
        self.currentLanguage = language
        self.store = store
    }

    deinit {
        core?.shutdown()
        eventContinuation?.finish()
        eventTask?.cancel()
    }

    // MARK: - Language

    func setLanguage(_ language: SourceLanguage) {
        guard language != currentLanguage else { return }
        currentLanguage = language
        // Mirrors the SpeechAnalyzer engine: changing the language mid-session
        // tears the lanes down; the caller decides whether to restart.
        if isRunning {
            Task { await self.stop() }
        }
    }

    // MARK: - Recognition control

    private func readyCore() async throws -> QwenInferenceCore {
        guard HardwareProfile.current().isAppleSilicon else {
            lastError = Qwen3ASRError.appleSiliconRequired.localizedDescription
            throw Qwen3ASRError.appleSiliconRequired
        }
        guard store.isDownloaded else {
            lastError = Qwen3ASRError.modelNotDownloaded.localizedDescription
            throw Qwen3ASRError.modelNotDownloaded
        }

        // Larger Macs keep a warm core. A small Mac releases it at stop.
        if let core { return core }
        let fresh = makeCore()
        core = fresh
        fresh.setPreviewMode(previewMode)
        do {
            try await loadModel(fresh)
            return fresh
        } catch {
            if core === fresh { shutdownCore() }
            lastError = error.localizedDescription
            throw error
        }
    }

    func start(sources: [AudioSource], languages: [AudioSource: SourceLanguage]) async throws {
        appLog("[Qwen3ASREngine] start() called for lanes: \(sources.map { $0.rawValue })")
        if isRunning { await stop() }
        let core = try await readyCore()

        for source in sources {
            let language = languages[source] ?? currentLanguage
            let generation = laneGenerations[source] ?? 0
            lanes[source] = LaneContext(mapper: TranscriberResultMapper(), stats: LaneStats(), generation: generation)
            core.configureLane(source, hint: language.isoCode, generation: generation)
            laneBoxes.set(makeBox(source: source, generation: generation, core: core), for: source)
        }
        isRunning = true
        lastError = nil
        appLog("[Qwen3ASREngine] ✅ Recognition started for \(sources.count) lane(s)")
    }

    func stop() async {
        let activeLanes = lanes
        isRunning = false
        // Stop accepting audio right away; the boxes stay registered until
        // the flush drains their queued samples.
        for source in activeLanes.keys {
            laneBoxes.box(for: source)?.finishInput()
            laneGenerations[source, default: 0] += 1
        }

        if let core {
            for (source, lane) in activeLanes {
                core.flushLane(source, generation: lane.generation)
            }
            let timeout = activeLanes.keys.compactMap { laneBoxes.box(for: $0)?.drainTimeout }.max() ?? .seconds(2)
            let drained = await waitForIdle(core, timeout: timeout)
            if !drained {
                for source in activeLanes.keys {
                    reportLaneError(source, message: "Qwen3-ASR took too long to stop. The last words may be missing. Free memory or select Apple in Settings.")
                }
            }
            if !drained || QwenRuntimeBudget().releaseOnStop {
                shutdownCore()
            } else {
                for source in activeLanes.keys { core.removeLane(source) }
            }
        }

        laneBoxes.removeAll()
        if !activeLanes.isEmpty {
            lastSessionStats = lanes.mapValues { $0.stats }
            let summary = lanes
                .sorted { $0.key.rawValue < $1.key.rawValue }
                .map { source, lane in
                    "\(source.rawValue) results=\(lane.stats.resultCount) finals=\(lane.stats.finalCount) errors=\(lane.stats.errorCount)"
                }
                .joined(separator: " | ")
            appLog("[Qwen3ASREngine] stop() summary: \(summary)")
        }
        lanes.removeAll()
        if !backloggedLanes.isEmpty {
            backloggedLanes.removeAll()
            onBacklogChanged?(false)
        }
    }

    func restartLane(_ source: AudioSource, language: SourceLanguage) async throws {
        let generation = (laneGenerations[source] ?? 0) + 1
        laneGenerations[source] = generation
        appLog("[Qwen3ASREngine] [\(source.rawValue)] lane restart requested (language: \(language.rawValue))")

        // Flush the old segment before resetting so its final still lands
        // (the old generation is accepted until the context is replaced).
        if let core, let lane = lanes[source] {
            laneBoxes.box(for: source)?.finishInput()
            core.flushLane(source, generation: lane.generation)
            let drained = await waitForIdle(core, timeout: .seconds(2))
            guard isRunning, laneGenerations[source] == generation else { return }
            if !drained {
                reportLaneError(source, message: "Qwen3-ASR could not finish the previous language in time. The last words may be missing.")
            }
            updateBacklog(source, behind: false)
            laneBoxes.remove(for: source)
            core.removeLane(source)
        }

        // A stop() or a newer restart ran while we were awaiting.
        guard isRunning, laneGenerations[source] == generation, let core else {
            appLog("[Qwen3ASREngine] ⏭ [\(source.rawValue)] lane restart superseded")
            return
        }

        var stats = lanes[source]?.stats ?? LaneStats()
        stats.restartCount += 1
        lanes[source] = LaneContext(mapper: TranscriberResultMapper(), stats: stats, generation: generation)
        // Configure before exposing the new box to a live audio thread.
        // Otherwise its only wake can arrive while the lane is still absent.
        core.configureLane(source, hint: language.isoCode, generation: generation)
        laneBoxes.set(makeBox(source: source, generation: generation, core: core), for: source)
        appLog("[Qwen3ASREngine] ✅ [\(source.rawValue)] lane restarted (language: \(language.rawValue))")
    }

    /// Mute one input live: flush the lane's open segment, then drop just
    /// this lane's box and core state. Sibling lanes keep recognizing.
    func stopLane(_ source: AudioSource) async {
        guard let lane = lanes[source] else { return }
        // A language restart may already have advanced the operation
        // counter. Keep accepting the old lane's final while it drains.
        let operation = (laneGenerations[source] ?? 0) + 1
        laneGenerations[source] = operation
        let box = laneBoxes.box(for: source)
        box?.finishInput()
        if let core {
            core.flushLane(source, generation: lane.generation)
            let drained = await waitForIdle(core, timeout: box?.drainTimeout ?? .seconds(2))
            guard laneGenerations[source] == operation, lanes[source]?.generation == lane.generation else { return }
            if !drained {
                reportLaneError(source, message: "Qwen3-ASR could not finish before muting. The last words may be missing.")
            }
        }
        updateBacklog(source, behind: false)
        laneBoxes.remove(for: source)
        core?.removeLane(source)
        lastSessionStats[source] = lanes[source]?.stats
        lanes[source] = nil
        if lanes.isEmpty {
            isRunning = false
        }
        appLog("[Qwen3ASREngine] [\(source.rawValue)] lane stopped (input muted)")
    }

    /// Re-enable one input live: reuse the loaded core (or load the model
    /// once) and configure just this lane. Sibling lanes keep running.
    func startLane(_ source: AudioSource, language: SourceLanguage) async throws {
        guard lanes[source] == nil else { return }
        let core = try await readyCore()
        let generation = laneGenerations[source] ?? 0
        lanes[source] = LaneContext(mapper: TranscriberResultMapper(), stats: LaneStats(), generation: generation)
        core.configureLane(source, hint: language.isoCode, generation: generation)
        laneBoxes.set(makeBox(source: source, generation: generation, core: core), for: source)
        isRunning = true
        lastError = nil
        appLog("[Qwen3ASREngine] ✅ [\(source.rawValue)] lane started (input unmuted)")
    }

    /// The model is multilingual (all 14 source languages): availability is
    /// engine-level, gated on the one-time download, not per-language assets.
    func languageAvailability() async -> [SourceLanguage: LanguageAvailability] {
        guard HardwareProfile.current().isAppleSilicon else {
            return Dictionary(uniqueKeysWithValues: SourceLanguage.allCases.map { ($0, .unsupported) })
        }
        let availability: LanguageAvailability = store.isDownloaded ? .installed : .downloadable
        return Dictionary(uniqueKeysWithValues: SourceLanguage.allCases.map { ($0, availability) })
    }

    nonisolated func appendAudioBuffer(_ buffer: AVAudioPCMBuffer, source: AudioSource) {
        laneBoxes.box(for: source)?.append(buffer)
    }

    private func makeBox(source: AudioSource, generation: Int, core: QwenInferenceCore) -> QwenLaneBox {
        QwenLaneBox(generation: generation) { [weak core] signal in
            core?.notify(signal, source: source, generation: generation)
        }
    }

    private func updateBacklog(_ source: AudioSource, behind: Bool) {
        let wasBehind = !backloggedLanes.isEmpty
        if behind { backloggedLanes.insert(source) } else { backloggedLanes.remove(source) }
        let isBehind = !backloggedLanes.isEmpty
        if wasBehind != isBehind { onBacklogChanged?(isBehind) }
    }

    func statsSnapshot() -> [AudioSource: LaneStats] {
        lanes.isEmpty ? lastSessionStats : lanes.mapValues { $0.stats }
    }

    var laneErrorDescriptions: [AudioSource: [String]] {
        laneErrors
    }

    // MARK: - Core lifecycle

    private func makeCore() -> QwenInferenceCore {
        var continuation: AsyncStream<QwenInferenceCore.Event>.Continuation!
        let stream = AsyncStream(QwenInferenceCore.Event.self) { continuation = $0 }
        eventContinuation = continuation
        let core = QwenInferenceCore(store: store, boxes: laneBoxes, events: continuation)
        // Created on the MainActor: events are handled here in stream order,
        // so partials can never overtake their final.
        eventTask = Task { [weak self] in
            for await event in stream {
                guard !Task.isCancelled else { break }
                self?.handleCoreEvent(event)
            }
        }
        return core
    }

    private func shutdownCore() {
        core?.shutdown()
        core = nil
        eventContinuation?.finish()
        eventContinuation = nil
        eventTask?.cancel()
        eventTask = nil
        loadContinuation?.resume(throwing: Qwen3ASRError.loadTimeout)
        loadContinuation = nil
    }

    private func loadModel(_ core: QwenInferenceCore) async throws {
        loadError = nil
        let loaded: Bool = await withTaskGroup(of: Bool.self) { group in
            group.addTask { [weak self] in
                guard let self else { return false }
                return await self.awaitLoadSignal(core)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 120_000_000_000)
                return false
            }
            let first = await group.next() ?? false
            if !first {
                // Unblock the load waiter so the group can finish; a load
                // still in flight is torn down by the caller's shutdownCore.
                self.loadContinuation?.resume(throwing: Qwen3ASRError.loadTimeout)
                self.loadContinuation = nil
            }
            group.cancelAll()
            while await group.next() != nil {}
            return first
        }
        if !loaded {
            throw loadError ?? Qwen3ASRError.loadTimeout
        }
    }

    /// Park on the MainActor until the core reports the model ready or failed.
    private func awaitLoadSignal(_ core: QwenInferenceCore) async -> Bool {
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.loadContinuation = continuation
                core.requestLoad()
            }
            return true
        } catch {
            return false
        }
    }

    /// Wait until the inference loop has processed every queued command
    /// (ping/pong rides the same ordered event stream as transcripts, so a
    /// pong means all preceding flush results were already delivered).
    private func waitForIdle(_ core: QwenInferenceCore, timeout: Duration) async -> Bool {
        let fence = QwenDrainFence()
        core.ping(fence)
        return await fence.wait(timeout: timeout)
    }

    // MARK: - Events

    private func handleCoreEvent(_ event: QwenInferenceCore.Event) {
        switch event {
        case .ready:
            loadContinuation?.resume()
            loadContinuation = nil
        case .loadFailed(let message):
            let error = Qwen3ASRError.loadFailed(message)
            loadError = error
            loadContinuation?.resume(throwing: error)
            loadContinuation = nil
        case .pong(let fence):
            fence.acknowledge()
        case .backlog(let source, let generation, let behind):
            guard isRunning, lanes[source]?.generation == generation else { return }
            updateBacklog(source, behind: behind)
        case .transcript(let source, let generation, let text, let isFinal, let start, let end):
            guard var lane = lanes[source], lane.generation == generation else { return }
            lane.stats.resultCount += 1
            if isFinal {
                lane.stats.finalCount += 1
            }
            if let mapped = lane.mapper.map(text: text, isFinal: isFinal, start: start, end: end, source: source) {
                onTranscription?(mapped)
            }
            lanes[source] = lane
        case .laneError(let source, let generation, let message):
            guard lanes[source]?.generation == generation else { return }
            reportLaneError(source, message: message)
        }
    }

    private func reportLaneError(_ source: AudioSource, message: String) {
        lanes[source]?.stats.errorCount += 1
        var errors = laneErrors[source] ?? []
        errors.append(message)
        if errors.count > Self.maxLaneErrorsKept {
            errors.removeFirst(errors.count - Self.maxLaneErrorsKept)
        }
        laneErrors[source] = errors
        lastError = message
        appLog("[Qwen3ASREngine] ⚠️ [\(source.rawValue)] inference error: \(message)")
    }
}
