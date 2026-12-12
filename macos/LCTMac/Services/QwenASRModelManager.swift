import Foundation
import AudioCommon

/// Filesystem layout and on-disk availability for the downloadable Qwen3-ASR
/// engine assets (ASR weights + Silero VAD). Shared by the download manager,
/// the engine, and engine selection so they all agree on what "downloaded"
/// means.
struct QwenModelStore {
    static let asrModelId = "aufklarer/Qwen3-ASR-1.7B-MLX-8bit"
    static let vadModelId = "aufklarer/Silero-VAD-v6.2.1-MLX"
    /// Measured HuggingFace repo sizes (model.safetensors + tokenizer files).
    static let asrDownloadBytes: Int64 = 2_470_000_000
    static let vadDownloadBytes: Int64 = 1_300_000

    let root: URL

    init(root: URL) {
        self.root = root
    }

    static var `default`: QwenModelStore {
        QwenModelStore(root: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LCTMac/Models", isDirectory: true))
    }

    var asrDirectory: URL {
        root.appendingPathComponent(Self.asrModelId.replacingOccurrences(of: "/", with: "__"), isDirectory: true)
    }

    var vadDirectory: URL {
        root.appendingPathComponent(Self.vadModelId.replacingOccurrences(of: "/", with: "__"), isDirectory: true)
    }

    /// Both repos must have complete weights on disk. The ASR repo also needs
    /// its tokenizer files, which `weightsExist` does not check.
    var isDownloaded: Bool {
        HuggingFaceDownloader.weightsExist(in: asrDirectory)
            && HuggingFaceDownloader.weightsExist(in: vadDirectory)
            && FileManager.default.fileExists(atPath: asrDirectory.appendingPathComponent("vocab.json").path)
    }

    /// Point the speech-swift downloader at the hf-mirror.com China mirror
    /// (or back at the official Hub) by setting HF_ENDPOINT, which the library
    /// reads at download time. GUI apps don't inherit a shell's HF_ENDPOINT,
    /// so the Settings toggle drives it here.
    static func applyMirrorEndpoint(_ enabled: Bool) {
        if enabled {
            setenv("HF_ENDPOINT", "https://hf-mirror.com", 1)
        } else {
            unsetenv("HF_ENDPOINT")
        }
    }
}

/// Download seam so manager tests never touch the network or the real
/// Application Support directory.
protocol QwenModelFetching: Sendable {
    func downloadWeights(
        modelId: String,
        to directory: URL,
        additionalFiles: [String],
        progressHandler: ((Double) -> Void)?
    ) async throws
}

/// Production adapter over the speech-swift downloader (honors HF_ENDPOINT
/// and the system proxy via URLSession's default configuration).
struct HuggingFaceModelFetcher: QwenModelFetching {
    func downloadWeights(
        modelId: String,
        to directory: URL,
        additionalFiles: [String],
        progressHandler: ((Double) -> Void)?
    ) async throws {
        try await HuggingFaceDownloader.downloadWeights(
            modelId: modelId,
            to: directory,
            additionalFiles: additionalFiles,
            progressHandler: progressHandler
        )
    }
}

enum QwenASRModelError: LocalizedError, Equatable {
    case alreadyDownloading
    case insufficientDiskSpace(required: Int64, available: Int64)
    case diskSpaceUnavailable
    case deleteFailed(String)

    var errorDescription: String? {
        switch self {
        case .alreadyDownloading:
            return "A Qwen3-ASR download is already in progress."
        case .insufficientDiskSpace(let required, let available):
            return "Not enough disk space: need \(ByteFormatting.string(required)) free, have \(ByteFormatting.string(available))."
        case .diskSpaceUnavailable:
            return "Could not determine available disk space."
        case .deleteFailed(let reason):
            return "Failed to delete the Qwen3-ASR model: \(reason)"
        }
    }
}

/// Downloads and deletes the Qwen3-ASR engine assets. Mirrors
/// OllamaModelManager's published-state / single-flight / cancel pattern, but
/// fetches from HuggingFace instead of Ollama.
@MainActor
final class QwenASRModelManager: ObservableObject {
    @Published private(set) var isDownloading = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var status: String = ""
    @Published private(set) var lastError: String?
    @Published private(set) var isDownloaded: Bool

    let store: QwenModelStore
    private let fetcher: QwenModelFetching
    private var downloadTask: Task<Void, Error>?
    private static let freeSpaceBufferBytes: Int64 = 2_000_000_000

    init(fetcher: QwenModelFetching = HuggingFaceModelFetcher(), store: QwenModelStore = .default) {
        self.fetcher = fetcher
        self.store = store
        isDownloaded = store.isDownloaded
    }

    func refresh() {
        isDownloaded = store.isDownloaded
    }

    /// Download the ASR weights (0–95% of progress) then the Silero VAD
    /// weights (95–100%). Throws `CancellationError` after `cancelDownload()`.
    /// `useMirror` defaults to the saved setting; the Settings sheet passes its
    /// live (possibly unsaved) toggle so Download honors it immediately.
    func download(useMirror: Bool = AppSettings.load().useHuggingFaceMirror) async throws {
        guard !isDownloading else {
            throw QwenASRModelError.alreadyDownloading
        }
        try ensureSufficientDiskSpace()
        QwenModelStore.applyMirrorEndpoint(useMirror)

        isDownloading = true
        progress = 0
        status = "Starting download..."
        lastError = nil

        let task = Task { try await performDownload() }
        downloadTask = task

        defer {
            downloadTask = nil
            isDownloading = false
            refresh()
        }

        do {
            try await task.value
            progress = 1.0
            status = "Download complete!"
        } catch is CancellationError {
            status = "Cancelled"
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            status = "Cancelled"
            throw CancellationError()
        } catch {
            status = "Download failed"
            lastError = error.localizedDescription
            throw error
        }
    }

    private func performDownload() async throws {
        try await fetcher.downloadWeights(
            modelId: QwenModelStore.asrModelId,
            to: store.asrDirectory,
            additionalFiles: ["vocab.json", "merges.txt", "tokenizer_config.json"]
        ) { @Sendable [weak self] fraction in
            let scaled = min(max(fraction, 0), 1) * 0.95
            Task { @MainActor in
                self?.setProgress(scaled, status: "Downloading Qwen3-ASR weights...")
            }
        }
        try Task.checkCancellation()
        try await fetcher.downloadWeights(
            modelId: QwenModelStore.vadModelId,
            to: store.vadDirectory,
            additionalFiles: []
        ) { @Sendable [weak self] fraction in
            let scaled = 0.95 + min(max(fraction, 0), 1) * 0.05
            Task { @MainActor in
                self?.setProgress(scaled, status: "Downloading voice activity detector...")
            }
        }
    }

    /// Progress callbacks arrive off-main and possibly out of order; keep the
    /// published fraction monotonic.
    private func setProgress(_ fraction: Double, status: String) {
        guard isDownloading else { return }
        progress = max(progress, min(fraction, 1.0))
        self.status = status
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        isDownloading = false
        progress = 0
        status = "Cancelled"
    }

    func deleteModel() throws {
        guard !isDownloading else {
            throw QwenASRModelError.deleteFailed("a download is in progress")
        }
        do {
            let fm = FileManager.default
            for directory in [store.asrDirectory, store.vadDirectory] where fm.fileExists(atPath: directory.path) {
                try fm.removeItem(at: directory)
            }
        } catch {
            throw QwenASRModelError.deleteFailed(error.localizedDescription)
        }
        refresh()
    }

    // MARK: - Disk Space

    func availableDiskSpaceBytes() throws -> Int64 {
        let homeURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let values = try homeURL.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ])
        if let importantUsage = values.volumeAvailableCapacityForImportantUsage {
            return importantUsage
        }
        if let availableCapacity = values.volumeAvailableCapacity {
            return Int64(availableCapacity)
        }
        throw QwenASRModelError.diskSpaceUnavailable
    }

    func ensureSufficientDiskSpace() throws {
        let required = QwenModelStore.asrDownloadBytes + QwenModelStore.vadDownloadBytes + Self.freeSpaceBufferBytes
        let available = try availableDiskSpaceBytes()
        guard available >= required else {
            throw QwenASRModelError.insufficientDiskSpace(required: required, available: available)
        }
    }
}