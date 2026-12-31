import Foundation

/// Translation task priority
enum TranslationPriority: Int, Comparable {
    case low = 0
    case normal = 1
    case high = 2

    static func < (lhs: TranslationPriority, rhs: TranslationPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Translation task
struct TranslationTask: Identifiable {
    let id: UUID = UUID()
    let segmentId: UUID
    let text: String
    let context: [TranslationEntry]
    let priority: TranslationPriority
    let timestamp: Date = Date()
    let enqueuedAt = ContinuousClock.now
    let isFinal: Bool  // Whether this is a final (non-volatile) transcription

    init(segmentId: UUID, text: String, context: [TranslationEntry] = [], priority: TranslationPriority = .normal, isFinal: Bool = true) {
        self.segmentId = segmentId
        self.text = text
        self.context = context
        self.priority = priority
        self.isFinal = isFinal
    }
}

/// Translation result
struct TranslationQueueResult {
    let taskId: UUID
    let segmentId: UUID
    let originalText: String
    let translatedText: String
    let latencyMs: Int
    let success: Bool
    let error: Error?

    init(taskId: UUID = UUID(), segmentId: UUID, originalText: String, translatedText: String, latencyMs: Int, success: Bool, error: Error? = nil) {
        self.taskId = taskId
        self.segmentId = segmentId
        self.originalText = originalText
        self.translatedText = translatedText
        self.latencyMs = latencyMs
        self.success = success
        self.error = error
    }
}

/// Serial translation queue with per-draft throttling and final-caption priority
@MainActor
class TranslationQueue: ObservableObject {
    // MARK: - Published Properties
    @Published private(set) var isProcessing: Bool = false
    @Published private(set) var pendingCount: Int = 0
    @Published private(set) var droppedCount: Int = 0
    @Published private(set) var lastResult: TranslationQueueResult?
    @Published private(set) var streamingText: String = ""  // Current streaming output

    // MARK: - Callbacks
    var onTranslationComplete: ((TranslationQueueResult) -> Void)?
    var onStreamingUpdate: ((UUID, String) -> Void)?  // Full caption whenever the visible text changes

    var onBacklogChanged: ((Bool) -> Void)?
    private(set) var isBacklogged = false
    private let backlogThreshold: Duration
    private var backlogTimer: Task<Void, Never>?
    private var deadlineTimer: Task<Void, Never>?
    private var previewsSuspended = false
    private var lastDraftStart: [UUID: ContinuousClock.Instant] = [:]
    var previewRefreshInterval: TimeInterval = 0
    var useLowLatencyPreviews = false

    // MARK: - Configuration
    private let draftInterval: TimeInterval
    private let maxRetries: Int
    private let maxPendingTasks: Int
    private let maxTaskAge: TimeInterval
    private let ollamaService: OllamaService
    var useStreaming: Bool = true  // Enable streaming by default

    // MARK: - Private Properties
    private var pendingTasks: [TranslationTask] = []
    private var currentTask: TranslationTask?
    private var processingTask: Task<Void, Never>?
    private var waitingDrafts: [UUID: TranslationTask] = [:]
    private var draftTimers: [UUID: Task<Void, Never>] = [:]

    /// Each new task invalidates streaming updates from earlier tasks.
    private var generation: UInt64 = 0

    // MARK: - Initialization

    init(
        ollamaService: OllamaService,
        draftInterval: TimeInterval = 0.18,
        maxRetries: Int = 2,
        maxPendingTasks: Int = 20,
        maxTaskAge: TimeInterval = 12,
        backlogThreshold: TimeInterval = 10
    ) {
        self.ollamaService = ollamaService
        self.draftInterval = max(0, draftInterval)
        self.maxRetries = maxRetries
        self.maxPendingTasks = max(1, maxPendingTasks)
        self.maxTaskAge = maxTaskAge
        self.backlogThreshold = .seconds(max(0, backlogThreshold))
    }

    // MARK: - Public Methods

    /// Each ASR update is a complete replacement for the previous snapshot.
    /// A lane keeps its first deadline even while the speaker keeps talking.
    func enqueue(segmentId: UUID, text: String, context: [TranslationEntry] = [], priority: TranslationPriority = .normal, isFinal: Bool = true) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isFinal || !previewsSuspended else { return }
        let task = TranslationTask(segmentId: segmentId, text: trimmed, context: context, priority: priority, isFinal: isFinal)

        if currentTask?.segmentId == segmentId, currentTask?.isFinal == true { return }
        if let index = pendingTasks.firstIndex(where: { $0.segmentId == segmentId }) {
            guard !pendingTasks[index].isFinal else { return }
            // Already eligible to run. Replace even a non-prefix rewrite in place.
            if !isFinal {
                pendingTasks[index] = task
                return
            }
            pendingTasks.remove(at: index)
        }

        if isFinal {
            cancelWaitingDraft(segmentId)
            lastDraftStart[segmentId] = nil
            if let current = currentTask, !current.isFinal {
                cancelCurrent()
                // The VM cancels its own obsolete draft before committing a row.
                // Preserve work preempted on the other lane, unless a fresher
                // snapshot is already waiting.
                if current.segmentId != segmentId, waitingDrafts[current.segmentId] == nil,
                   !pendingTasks.contains(where: { $0.segmentId == current.segmentId }) {
                    pendingTasks.append(current)
                }
            }
            enqueueTask(task)
            return
        }

        if useLowLatencyPreviews && lastDraftStart[segmentId] == nil {
            enqueueTask(task)
            return
        }
        waitingDrafts[segmentId] = task
        guard draftTimers[segmentId] == nil else { return }
        // The first preview always gets the short deadline. On constrained Macs
        // coalesce subsequent rewrites of the same draft during model inference.
        let now = ContinuousClock.now
        let refresh = (lastDraftStart[segmentId] ?? now) + .seconds(
            lastDraftStart[segmentId] == nil ? 0 : previewRefreshInterval
        )
        let due = max(now + .seconds(draftInterval), refresh)
        draftTimers[segmentId] = Task { [weak self] in
            do {
                try await ContinuousClock().sleep(until: due)
            } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.draftTimers[segmentId] = nil
            if let latest = self.waitingDrafts.removeValue(forKey: segmentId) {
                self.enqueueTask(latest)
            }
        }
    }

    func setPreviewsSuspended(_ suspended: Bool, cancelInFlight: Bool = true) {
        guard previewsSuspended != suspended || (suspended && cancelInFlight) else { return }
        previewsSuspended = suspended
        guard suspended else { return }
        var ids = Set(waitingDrafts.keys)
        for draft in pendingTasks where !draft.isFinal { ids.insert(draft.segmentId) }
        if let currentTask, !currentTask.isFinal {
            if cancelInFlight {
                ids.insert(currentTask.segmentId)
            } else {
                // A slow preview is itself the backlog. Discard queued
                // rewrites without cancelling the request that owns the timer.
                ids.remove(currentTask.segmentId)
                cancelWaitingDraft(currentTask.segmentId)
                pendingTasks.removeAll { $0.segmentId == currentTask.segmentId }
                pendingCount = pendingTasks.count
            }
        }
        cancel(segmentIds: ids)
    }

    private func cancelWaitingDraft(_ id: UUID) {
        draftTimers.removeValue(forKey: id)?.cancel()
        waitingDrafts[id] = nil
    }

    private func cancelCurrent() {
        deadlineTimer?.cancel()
        deadlineTimer = nil
        backlogTimer?.cancel()
        backlogTimer = nil
        processingTask?.cancel()
        processingTask = nil
        currentTask = nil
        isProcessing = false
        streamingText = ""
        generation &+= 1
    }

    func cancelAll() {
        for timer in draftTimers.values { timer.cancel() }
        draftTimers.removeAll()
        waitingDrafts.removeAll()
        cancelCurrent()
        pendingTasks.removeAll()
        pendingCount = 0
        lastDraftStart.removeAll()
        setBacklogged(false)
    }

    /// Cancel queued or in-flight work for specific UI segments.
    func cancel(segmentIds: Set<UUID>) {
        guard !segmentIds.isEmpty else { return }
        for id in segmentIds {
            cancelWaitingDraft(id)
            lastDraftStart[id] = nil
        }
        pendingTasks.removeAll { segmentIds.contains($0.segmentId) }
        pendingCount = pendingTasks.count
        if let currentTask, segmentIds.contains(currentTask.segmentId) {
            cancelCurrent()
        }
        processNextIfNeeded()
    }

    // MARK: - Private Methods

    private func enqueueTask(_ task: TranslationTask) {
        pruneStalePendingTasks()
        // Different rows may genuinely contain identical speech.
        pendingTasks.append(task)

        // Sort by priority (higher priority first) and timestamp (older first for same priority)
        pendingTasks.sort {
            if $0.priority != $1.priority {
                return $0.priority > $1.priority
            }
            return $0.timestamp < $1.timestamp
        }
        enforcePendingLimit()

        pendingCount = pendingTasks.count

        // Start processing if not already running
        processNextIfNeeded()
    }

    private func processNextIfNeeded() {
        pruneStalePendingTasks()
        pendingCount = pendingTasks.count

        guard !isProcessing else { return }
        guard let task = pendingTasks.first else {
            setBacklogged(false)
            return
        }
        pendingTasks.removeFirst()
        pendingCount = pendingTasks.count

        currentTask = task
        isProcessing = true
        streamingText = ""

        // Bump generation for this new task
        generation &+= 1
        let taskGeneration = generation

        if !task.isFinal { lastDraftStart[task.segmentId] = .now }
        let timeout = ollamaService.requestTimeout
        let deadline = ContinuousClock.now + .seconds(timeout)
        // Keep the timer outside of the request task. A hung transport might
        // ignore cancellation, and must not hold up the next final caption.
        deadlineTimer = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            guard let self, generation == taskGeneration else { return }
            processingTask?.cancel()
            finish(task, generation: taskGeneration, latency: Int(timeout * 1_000), error: OllamaError.timeout)
        }
        processingTask = Task { [weak self] in
            await self?.process(task, generation: taskGeneration, deadline: deadline)
        }

        // Include time spent waiting behind another caption in the 10s budget.
        let due = task.enqueuedAt + backlogThreshold
        if due <= .now {
            setBacklogged(true)
        } else {
            backlogTimer = Task { [weak self] in
                do { try await ContinuousClock().sleep(until: due) } catch { return }
                guard let self, generation == taskGeneration else { return }
                setBacklogged(true)
            }
            setBacklogged(false)
        }
    }

    private func setBacklogged(_ value: Bool) {
        guard isBacklogged != value else { return }
        isBacklogged = value
        onBacklogChanged?(value)
    }

    private func pruneStalePendingTasks() {
        guard maxTaskAge > 0 else { return }

        let now = ContinuousClock.now
        let beforeCount = pendingTasks.count
        pendingTasks.removeAll { !$0.isFinal && $0.enqueuedAt.duration(to: now) > .seconds(maxTaskAge) }
        let removedCount = beforeCount - pendingTasks.count
        if removedCount > 0 {
            droppedCount += removedCount
        }
    }

    private func enforcePendingLimit() {
        while pendingTasks.count > maxPendingTasks {
            // Drafts are replaceable. If even the final-only queue is full,
            // explicitly fail the newest row so it can be retried from the session.
            let index = pendingTasks.lastIndex { !$0.isFinal } ?? pendingTasks.count - 1
            let task = pendingTasks.remove(at: index)
            droppedCount += 1
            if task.isFinal {
                publish(task, text: "", latency: 0, error: QueueFailure.full)
            }
        }
    }

    private enum QueueFailure: LocalizedError {
        case full
        var errorDescription: String? { "Translation queue is full. Retry after it catches up." }
    }

    private func process(_ task: TranslationTask, generation expected: UInt64,
                         deadline: ContinuousClock.Instant) async {
        let start = ContinuousClock.now
        let revision = ollamaService.settingsRevision
        var retries = 0
        while !Task.isCancelled, generation == expected, ContinuousClock.now < deadline {
            do {
                let text: String
                let latency: Int
                if useStreaming {
                    streamingText = ""
                    latency = try await ollamaService.translateStreaming(
                        text: task.text, context: task.context, isPreview: useLowLatencyPreviews && !task.isFinal
                    ) { [weak self] visibleText in
                        guard let self, self.generation == expected, !Task.isCancelled else { return }
                        self.streamingText = visibleText
                        self.onStreamingUpdate?(task.segmentId, visibleText)
                    }
                    text = streamingText
                } else {
                    (text, latency) = try await ollamaService.translate(text: task.text, context: task.context)
                }
                guard !Task.isCancelled, ContinuousClock.now < deadline else { return }
                finish(task, generation: expected, text: text, latency: latency)
                return
            } catch {
                guard !Task.isCancelled, generation == expected, ContinuousClock.now < deadline else { return }
                // Do not replay speech automatically to a changed endpoint.
                // An explicit row retry always starts with fresh settings.
                if task.isFinal, retries < maxRetries, case OllamaError.networkError = error,
                   ollamaService.settingsRevision == revision {
                    let delay = Duration.seconds(pow(2.0, Double(retries)) * 0.5)
                    if ContinuousClock.now + delay < deadline {
                        retries += 1
                        do { try await Task.sleep(for: delay) } catch { return }
                        if ollamaService.settingsRevision == revision { continue }
                    }
                }
                let elapsed = start.duration(to: .now).components
                let latency = Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
                finish(task, generation: expected, latency: latency, error: error)
                return
            }
        }
    }

    private func finish(_ task: TranslationTask, generation expected: UInt64, text: String = "",
                        latency: Int, error: Error? = nil) {
        guard generation == expected else { return }
        processingTask = nil
        cancelCurrent()
        publish(task, text: text, latency: latency, error: error)
        processNextIfNeeded()
    }

    private func publish(_ task: TranslationTask, text: String, latency: Int, error: Error?) {
        let result = TranslationQueueResult(
            taskId: task.id, segmentId: task.segmentId, originalText: task.text,
            translatedText: error?.localizedDescription ?? text,
            latencyMs: latency, success: error == nil, error: error
        )
        lastResult = result
        onTranslationComplete?(result)
    }
}
