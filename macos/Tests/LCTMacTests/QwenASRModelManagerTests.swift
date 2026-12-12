import XCTest
import Combine
import AudioCommon
@testable import LCTMac

/// Offline stub for the HuggingFace download seam. Materializes fake weight
/// files so the real on-disk availability checks pass without network.
private final class StubQwenFetcher: QwenModelFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var _started = false
    private var _released = false
    private var _downloaded: [String] = []

    var hangUntilReleased = false
    var failure: Error?
    var fractions: [Double] = [0.3, 0.6, 1.0]

    var started: Bool {
        lock.withLock { _started }
    }

    var downloaded: [String] {
        lock.withLock { _downloaded }
    }

    func release() {
        lock.withLock { _released = true }
    }

    func downloadWeights(
        modelId: String,
        to directory: URL,
        additionalFiles: [String],
        progressHandler: ((Double) -> Void)?
    ) async throws {
        lock.withLock { _started = true }

        if let failure { throw failure }
        if hangUntilReleased {
            while true {
                let released = lock.withLock { _released }
                if released { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        for fraction in fractions {
            try Task.checkCancellation()
            progressHandler?(fraction)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        fm.createFile(atPath: directory.appendingPathComponent("model.safetensors").path, contents: Data([0]))
        if additionalFiles.contains("vocab.json") {
            fm.createFile(atPath: directory.appendingPathComponent("vocab.json").path, contents: Data("{}".utf8))
        }
        lock.withLock { _downloaded.append(modelId) }
    }
}

@MainActor
final class QwenASRModelManagerTests: XCTestCase {
    private var root: URL!
    private var store: QwenModelStore!
    private var cancellables = Set<AnyCancellable>()

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("qwen-manager-tests-\(UUID().uuidString)", isDirectory: true)
        store = QwenModelStore(root: root)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        cancellables.removeAll()
    }

    func testDownload_Success_ProgressMonotonicAndComplete() async throws {
        let fetcher = StubQwenFetcher()
        let manager = QwenASRModelManager(fetcher: fetcher, store: store)
        var progressValues: [Double] = []
        manager.$progress.sink { progressValues.append($0) }.store(in: &cancellables)

        try await manager.download()

        XCTAssertEqual(manager.progress, 1.0)
        XCTAssertTrue(manager.isDownloaded)
        XCTAssertNil(manager.lastError)
        XCTAssertEqual(fetcher.downloaded, [QwenModelStore.asrModelId, QwenModelStore.vadModelId])
        XCTAssertEqual(progressValues, progressValues.sorted(),
                       "out-of-order progress callbacks must never move the published fraction backwards")
    }

    func testDownload_AlreadyInFlight_ThrowsAlreadyDownloading() async throws {
        let fetcher = StubQwenFetcher()
        fetcher.hangUntilReleased = true
        let manager = QwenASRModelManager(fetcher: fetcher, store: store)

        let first = Task { try await manager.download() }
        let started = await waitForCondition { fetcher.started }
        XCTAssertTrue(started)

        do {
            try await manager.download()
            XCTFail("a second concurrent download must be rejected")
        } catch {
            XCTAssertEqual(error as? QwenASRModelError, .alreadyDownloading)
        }

        fetcher.release()
        try await first.value
    }

    func testDownload_Cancel_ThrowsCancellationAndResetsState() async throws {
        let fetcher = StubQwenFetcher()
        fetcher.hangUntilReleased = true
        let manager = QwenASRModelManager(fetcher: fetcher, store: store)

        let task = Task { try await manager.download() }
        let started = await waitForCondition { fetcher.started }
        XCTAssertTrue(started)

        manager.cancelDownload()

        do {
            try await task.value
            XCTFail("a cancelled download must throw CancellationError")
        } catch is CancellationError {
            // expected
        }
        XCTAssertFalse(manager.isDownloading)
        XCTAssertEqual(manager.progress, 0)
        XCTAssertEqual(manager.status, "Cancelled")
        XCTAssertFalse(manager.isDownloaded)
    }

    func testDownload_Failure_SurfacesError() async {
        let fetcher = StubQwenFetcher()
        fetcher.failure = URLError(.notConnectedToInternet)
        let manager = QwenASRModelManager(fetcher: fetcher, store: store)

        do {
            try await manager.download()
            XCTFail("a failed download must throw")
        } catch {
            XCTAssertNotNil(manager.lastError)
        }
        XCTAssertFalse(manager.isDownloading)
        XCTAssertFalse(manager.isDownloaded)
    }

    func testDeleteModel_RemovesBothDirectories() async throws {
        let manager = QwenASRModelManager(fetcher: StubQwenFetcher(), store: store)
        try await manager.download()
        XCTAssertTrue(manager.isDownloaded)

        try manager.deleteModel()

        XCTAssertFalse(manager.isDownloaded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.asrDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.vadDirectory.path))
    }

    func testStore_IsDownloaded_RequiresASRTokenizer() throws {
        let fm = FileManager.default
        XCTAssertFalse(store.isDownloaded)

        // Weights alone are not enough: the ASR bundle also needs vocab.json,
        // and the VAD bundle must be present too.
        try fm.createDirectory(at: store.asrDirectory, withIntermediateDirectories: true)
        fm.createFile(atPath: store.asrDirectory.appendingPathComponent("model.safetensors").path, contents: Data([0]))
        XCTAssertFalse(store.isDownloaded)

        fm.createFile(atPath: store.asrDirectory.appendingPathComponent("vocab.json").path, contents: Data("{}".utf8))
        XCTAssertFalse(store.isDownloaded, "VAD weights are still missing")

        try fm.createDirectory(at: store.vadDirectory, withIntermediateDirectories: true)
        fm.createFile(atPath: store.vadDirectory.appendingPathComponent("model.safetensors").path, contents: Data([0]))
        XCTAssertTrue(store.isDownloaded)
    }

    func testApplyMirrorEndpoint_TogglesHFEndpointEnv() {
        addTeardownBlock { unsetenv("HF_ENDPOINT") }

        QwenModelStore.applyMirrorEndpoint(true)
        XCTAssertEqual(ProcessInfo.processInfo.environment["HF_ENDPOINT"], "https://hf-mirror.com")

        QwenModelStore.applyMirrorEndpoint(false)
        XCTAssertNil(ProcessInfo.processInfo.environment["HF_ENDPOINT"])
    }
}