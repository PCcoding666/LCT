import AppKit
import AVFoundation
import Foundation

// This entry point is compiled only in a disposable benchmark checkout.
private final class FileTap: SystemAudioTapping, @unchecked Sendable {
    var onAudioBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)?
    var onFirstCallback: (@Sendable () -> Void)?
    func start() throws { onFirstCallback?() }
    func stop() { onAudioBuffer = nil }
}

private struct Sample: Encodable {
    var started = false
    var complete = false
    var beforeStop = [String]()
    var afterStop = [String]()
    var startMs: Int?
    var loadMs: Int?
    var firstSourceMs: Int?
    var firstTranslationMs: Int?
    var source = ""
    var translated = ""
    var failure: String?
}

@main @MainActor
enum ProductReplay {
    // Applied only to this temporary process. Refuse to label a run offline
    // unless the OS rejects an actual TCP connection with EPERM.
    private static func blockIP() -> Bool {
        typealias SandboxInit = @convention(c) (UnsafePointer<CChar>, UInt64,
            UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "sandbox_init") else { return false }
        let apply = unsafeBitCast(symbol, to: SandboxInit.self)
        let rules = #"(version 1)(allow default)(deny network-outbound (remote ip "*:*") (with no-log))"#
        guard apply(rules, 0, nil) == 0 else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return errno == EPERM }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(11434).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t($0.pointee.sa_len)) < 0 && errno == EPERM
            }
        }
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            let args = CommandLine.arguments
            if let options = SpeechSelfTestOptions.parse(arguments: args) {
                await SpeechSelfTestRunner().run(options: options)
                return
            }
            guard let i = args.firstIndex(of: "--replay"), args.count >= i + 3 else { exit(2) }
            let path = args[i + 1]
            let output = URL(fileURLWithPath: args[i + 2])
            var sample = Sample()
            if args.contains("--offline"), !blockIP() { exit(4) }
            do {
                try await replay(path: path, live: args.contains("--live"), output: output, sample: &sample)
            } catch {
                sample.failure = String(describing: type(of: error))
            }
            do { try JSONEncoder().encode(sample).write(to: output, options: .atomic) }
            catch { exit(3) }
            app.terminate(nil)
        }
        app.run()
    }

    private static func replay(path: String, live: Bool, output: URL, sample: inout Sample) async throws {
        let (pcm, duration) = try SelfTestAudio.loadAndConvert(url: URL(fileURLWithPath: path))
        guard QwenModelStore.default.isDownloaded, HardwareProfile.current().isAppleSilicon else {
            throw SelfTestEngineError.qwen3Unavailable
        }
        var settings = AppSettings()
        settings.captureSystemAudio = true
        settings.captureMicrophone = false
        settings.historyEnabled = false
        settings.speechEnginePreference = .qwen3
        settings.sourceLanguage = .english
        settings.targetLanguage = .chinese
        settings.ollamaTemperature = 0
        let tap = FileTap()
        let capture = live
            ? AudioCaptureService(screenPermissionChecker: { false })
            : AudioCaptureService(makeSystemAudioTap: { tap })
        let clock = ContinuousClock()
        func elapsed(_ since: ContinuousClock.Instant) -> Int {
            let parts = since.duration(to: clock.now).components
            return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
        }
        // Model readiness is timed separately from the Start button.
        #if HAS_EMBEDDED_ENGINE
        settings.translationEnabled = true
        let vm = TranscriptionViewModel(settings: settings, audioCaptureService: capture)
        let load = clock.now
        await vm.prepareTranslation()
        sample.loadMs = elapsed(load)
        #else
        // Use an existing local service when reachable, never launch one.
        let guardian = OllamaGuardian(ollamaPath: "/nonexistent", installationDetector: { .none })
        let vm = TranscriptionViewModel(settings: settings, ollamaGuardian: guardian, audioCaptureService: capture)
        #endif
        let start = clock.now
        await vm.start()
        sample.startMs = elapsed(start)
        sample.started = vm.isCapturing
        guard sample.started else {
            sample.failure = vm.notice?.actions.contains(.startOllama) == true ? "ollama" : "capture"
            return
        }
        let chunks = SelfTestAudio.chunk(pcm)
        let silence = SelfTestAudio.makeSilenceChunk()
        if live { try Data().write(to: output.appendingPathExtension("ready")) }
        let origin = clock.now
        let total = Int(ceil((duration + 10) / SelfTestAudio.chunkDuration))
        for tick in 0..<total {
            if !live, let chunk = tick < chunks.count ? chunks[tick] : silence {
                tap.onAudioBuffer?(chunk)
            }
            if sample.firstSourceMs == nil, !vm.liveSourceText.isEmpty || !vm.segments.isEmpty {
                sample.firstSourceMs = elapsed(origin)
            }
            if sample.firstTranslationMs == nil,
               !vm.liveTranslation.isEmpty || vm.segments.contains(where: { !$0.translatedText.isEmpty }) {
                sample.firstTranslationMs = elapsed(origin)
            }
            try await clock.sleep(until: origin.advanced(by: .milliseconds((tick + 1) * 20)))
        }
        sample.beforeStop = vm.segments.map { $0.state.rawValue }
        await vm.stop()
        sample.afterStop = vm.segments.map { $0.state.rawValue }
        // The display retains only five cards. Score the same complete record
        // that export uses, including any translations completed off screen.
        let entries = vm.sessionTranscript.entries
        sample.source = entries.map(\.sourceText).joined(separator: " ")
        sample.translated = entries.map(\.translatedText).joined(separator: " ")
        sample.complete = !entries.isEmpty && vm.segments.allSatisfy { $0.state == .translated }
            && entries.allSatisfy { $0.translatedText.range(of: "[一-鿿]", options: .regularExpression) != nil }
        if !sample.complete { sample.failure = sample.source.isEmpty ? "speech" : "translation" }
    }
}
