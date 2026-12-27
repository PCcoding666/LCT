import Foundation
import Combine
@preconcurrency import AVFoundation
import os
import AudioCommon
import Qwen3ASR
import SpeechVAD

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
private final class QwenLaneBox: @unchecked Sendable {
    let source: AudioSource
    /// Signals the inference loop that new audio is queued. Captures the core
    /// weakly so a box never keeps a torn-down engine alive.
    private let onAppend: @Sendable () -> Void
    private var _lock = os_unfair_lock()
    private var _pending: [Float] = []
    private var _isActive = true
    /// Bound memory if inference stalls: ~30s of 16kHz audio, oldest dropped.
    private static let maxPendingSamples = 480_000

    init(source: AudioSource, onAppend: @escaping @Sendable () -> Void) {
        self.source = source
        self.onAppend = onAppend
    }

    /// Called from realtime audio threads. The pipeline delivers 16kHz mono
    /// Float32 non-interleaved buffers.
    func append(_ buffer: AVAudioPCMBuffer) {
        os_unfair_lock_lock(&_lock)
        guard _isActive, let channel = buffer.floatChannelData?[0] else {
            os_unfair_lock_unlock(&_lock)
            return
        }
        let count = Int(buffer.frameLength)
        if count > 0 {
            _pending.append(contentsOf: UnsafeBufferPointer(start: channel, count: count))
            if _pending.count > Self.maxPendingSamples {
                _pending.removeFirst(_pending.count - Self.maxPendingSamples)
            }
        }
        os_unfair_lock_unlock(&_lock)
        onAppend()
    }

    /// Stop accepting new audio. takePending() still drains what is queued.
    func finishInput() {
        os_unfair_lock_lock(&_lock)
        defer { os_unfair_lock_unlock(&_lock) }
        _isActive = false
    }

    func takePending() -> [Float] {
        os_unfair_lock_lock(&_lock)
        defer { os_unfair_lock_unlock(&_lock) }
        let samples = _pending
        _pending = []
        return samples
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
        case configureLane(AudioSource, hint: String?, generation: Int)
        case removeLane(AudioSource)
        case audioAvailable
        case flushLane(AudioSource, generation: Int)
        case ping
    }

    enum Event {
        case ready
        case loadFailed(String)
        case pong
        case transcript(source: AudioSource, generation: Int, text: String, isFinal: Bool, start: TimeInterval, end: TimeInterval)
        case laneError(source: AudioSource, generation: Int, message: String)
    }

    /// Per-lane inference state, confined to the command loop.
    private struct LaneState {
        let processor: StreamingVADProcessor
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
    }

    private let store: QwenModelStore
    private let boxes: LockedQwenLaneBoxes
    private let commands: AsyncStream<Command>.Continuation
    private let events: AsyncStream<Event>.Continuation
    private var loopTask: Task<Void, Never>?

    /// Force-split long utterances so a single GPU job stays bounded.
    private static let maxSegmentDuration: Float = 10
    private static let partialInterval: Float = 1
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

    func requestLoad() { commands.yield(.load) }
    func configureLane(_ source: AudioSource, hint: String?, generation: Int) {
        commands.yield(.configureLane(source, hint: hint, generation: generation))
    }
    func removeLane(_ source: AudioSource) { commands.yield(.removeLane(source)) }
    func audioAvailable() { commands.yield(.audioAvailable) }
    func flushLane(_ source: AudioSource, generation: Int) {
        commands.yield(.flushLane(source, generation: generation))
    }
    func ping() { commands.yield(.ping) }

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
        defer {
            // Lane VAD streams share the base model's weights; unloading the
            // base once releases them all.
            baseVAD?.unload()
            model?.unload()
        }

        for await command in stream {
            if Task.isCancelled { break }
            do {
                switch command {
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
                        _ = loaded.transcribe(audio: [Float](repeating: 0, count: 16_000), sampleRate: 16_000)
                        model = loaded
                        baseVAD = vad
                        events.yield(.ready)
                    } catch {
                        events.yield(.loadFailed(error.localizedDescription))
                    }
                case .configureLane(let source, let hint, let generation):
                    guard let baseVAD else { break }
                    lanes[source] = LaneState(
                        processor: StreamingVADProcessor(model: baseVAD.makeIndependentStream(), config: .sileroDefault),
                        hint: hint,
                        generation: generation
                    )
                case .removeLane(let source):
                    lanes[source] = nil
                case .audioAvailable:
                    guard let model else { break }
                    for source in lanes.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
                        try drainLane(source, model: model, lanes: &lanes)
                    }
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
                case .ping:
                    events.yield(.pong)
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
        guard var state = lanes[source], let box = boxes.box(for: source) else { return }
        let samples = box.takePending()
        guard !samples.isEmpty else { return }

        state.history.append(contentsOf: samples)
        state.fedSamples += samples.count

        do {
            for event in state.processor.process(samples: samples) {
                switch event {
                case .speechStarted(let time):
                    state.segmentStart = max(0, Int(time * 16_000))
                    state.segmentStartTime = time
                    state.lastPartialTime = time
                case .speechEnded(let segment):
                    try closeSegment(source, segmentEnd: segment.endTime, model: model, state: &state)
                }
            }

            if state.segmentStart != nil {
                let currentTime = state.processor.currentTime
                if currentTime - state.segmentStartTime >= Self.maxSegmentDuration {
                    // Force-split: close this segment and continue speech as
                    // a new one so a single GPU job stays bounded.
                    try transcribeSegment(source, endSample: state.fedSamples, endTime: currentTime, isFinal: true, model: model, state: &state)
                    state.segmentStart = state.fedSamples
                    state.segmentStartTime = currentTime
                    state.lastPartialTime = currentTime
                } else if currentTime - state.lastPartialTime >= Self.partialInterval,
                          let start = state.segmentStart, state.fedSamples - start >= 8_000 {
                    try transcribeSegment(source, endSample: state.fedSamples, endTime: currentTime, isFinal: false, model: model, state: &state)
                    state.lastPartialTime = currentTime
                }
            }
        } catch is CancellationError {
            trimHistory(&state)
            lanes[source] = state
            throw CancellationError()
        } catch {
            events.yield(.laneError(source: source, generation: state.generation, message: error.localizedDescription))
        }

        trimHistory(&state)
        lanes[source] = state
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
        let text = try model.transcribeCheckingCancellation(
            audio: audio,
            sampleRate: 16_000,
            options: Qwen3DecodingOptions(language: state.hint)
        )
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
/// serializes all GPU work. Partials re-transcribe the growing segment about
/// once a second; finals land on VAD end-of-speech or a 10s force-split.
@MainActor
final class Qwen3ASREngine: SpeechRecognitionEngine {
    // MARK: - SpeechRecognitionEngine

    let kind: SpeechEngineKind = .qwen3ASR
    @Published private(set) var lastError: String?
    @Published private(set) var currentLanguage: SourceLanguage
    var onTranscription: ((TranscriptionResult) -> Void)?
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
    private var idleContinuation: CheckedContinuation<Void, Never>?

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

    func start(sources: [AudioSource], languages: [AudioSource: SourceLanguage]) async throws {
        appLog("[Qwen3ASREngine] start() called for lanes: \(sources.map { $0.rawValue })")
        guard HardwareProfile.current().isAppleSilicon else {
            lastError = Qwen3ASRError.appleSiliconRequired.localizedDescription
            throw Qwen3ASRError.appleSiliconRequired
        }
        guard store.isDownloaded else {
            lastError = Qwen3ASRError.modelNotDownloaded.localizedDescription
            throw Qwen3ASRError.modelNotDownloaded
        }

        if isRunning {
            await stop()
        }

        // Reuse the running core (model stays loaded across stop/start for a
        // fast restart); only a fresh or torn-down core pays the load cost.
        let core: QwenInferenceCore
        if let existing = self.core {
            core = existing
        } else {
            let fresh = makeCore()
            self.core = fresh
            do {
                try await loadModel(fresh)
            } catch {
                shutdownCore()
                lastError = error.localizedDescription
                throw error
            }
            core = fresh
        }

        for source in sources {
            let language = languages[source] ?? currentLanguage
            let generation = laneGenerations[source] ?? 0
            laneBoxes.set(makeBox(source: source, core: core), for: source)
            lanes[source] = LaneContext(mapper: TranscriberResultMapper(), stats: LaneStats(), generation: generation)
            core.configureLane(source, hint: language.isoCode, generation: generation)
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
            let drained = await waitForIdle(core, timeout: 2)
            if !drained {
                appLog("[Qwen3ASREngine] ⚠️ flush did not drain within 2s; shutting down inference")
                shutdownCore()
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
            _ = await waitForIdle(core, timeout: 2)
            laneBoxes.remove(for: source)
            core.removeLane(source)
        }

        // A stop() or a newer restart ran while we were awaiting.
        guard isRunning, laneGenerations[source] == generation, let core else {
            appLog("[Qwen3ASREngine] ⏭ [\(source.rawValue)] lane restart superseded")
            return
        }

        laneBoxes.set(makeBox(source: source, core: core), for: source)
        lanes[source] = LaneContext(mapper: TranscriberResultMapper(), stats: LaneStats(), generation: generation)
        lanes[source]?.stats.restartCount += 1
        core.configureLane(source, hint: language.isoCode, generation: generation)
        lastError = nil
        appLog("[Qwen3ASREngine] ✅ [\(source.rawValue)] lane restarted (language: \(language.rawValue))")
    }

    /// Mute one input live: flush the lane's open segment, then drop just
    /// this lane's box and core state. Sibling lanes keep recognizing.
    func stopLane(_ source: AudioSource) async {
        guard let lane = lanes[source] else { return }
        let generation = lane.generation
        // Invalidate an in-flight restart of this lane so it cannot rebuild
        // behind the mute.
        laneGenerations[source, default: 0] += 1
        laneBoxes.box(for: source)?.finishInput()
        if let core {
            core.flushLane(source, generation: generation)
            _ = await waitForIdle(core, timeout: 2)
        }
        // A stop() or a newer lane operation replaced this lane while we
        // were awaiting: leave its state alone.
        guard laneGenerations[source] == generation + 1,
              let current = lanes[source], current.generation == generation else {
            appLog("[Qwen3ASREngine] ⏭ [\(source.rawValue)] lane mute superseded")
            return
        }
        laneBoxes.remove(for: source)
        core?.removeLane(source)
        lastSessionStats[source] = current.stats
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
        guard HardwareProfile.current().isAppleSilicon else {
            lastError = Qwen3ASRError.appleSiliconRequired.localizedDescription
            throw Qwen3ASRError.appleSiliconRequired
        }
        guard store.isDownloaded else {
            lastError = Qwen3ASRError.modelNotDownloaded.localizedDescription
            throw Qwen3ASRError.modelNotDownloaded
        }
        let core: QwenInferenceCore
        if let existing = self.core {
            core = existing
        } else {
            let fresh = makeCore()
            self.core = fresh
            do {
                try await loadModel(fresh)
            } catch {
                shutdownCore()
                lastError = error.localizedDescription
                throw error
            }
            core = fresh
        }
        let generation = laneGenerations[source] ?? 0
        laneBoxes.set(makeBox(source: source, core: core), for: source)
        lanes[source] = LaneContext(mapper: TranscriberResultMapper(), stats: LaneStats(), generation: generation)
        core.configureLane(source, hint: language.isoCode, generation: generation)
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

    private func makeBox(source: AudioSource, core: QwenInferenceCore) -> QwenLaneBox {
        QwenLaneBox(source: source) { [weak core] in
            core?.audioAvailable()
        }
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
        idleContinuation?.resume()
        idleContinuation = nil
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
    private func waitForIdle(_ core: QwenInferenceCore, timeout seconds: Double) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { [weak self] in
                guard let self else { return false }
                await self.awaitIdleSignal(core)
                return true
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            while await group.next() != nil {}
            if !first {
                self.idleContinuation?.resume()
                self.idleContinuation = nil
            }
            return first
        }
    }

    /// Park on the MainActor until the core's pong rides the event stream in.
    private func awaitIdleSignal(_ core: QwenInferenceCore) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.idleContinuation = continuation
            core.ping()
        }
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
        case .pong:
            idleContinuation?.resume()
            idleContinuation = nil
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
            guard isRunning, var lane = lanes[source], lane.generation == generation else { return }
            lane.stats.errorCount += 1
            lanes[source] = lane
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
}