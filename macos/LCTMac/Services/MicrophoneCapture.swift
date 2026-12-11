@preconcurrency import AVFoundation

/// The microphone lane shared by the direct distribution and App Store targets.
enum MicrophoneCapture {
    enum SetupError: LocalizedError {
        case noInput
        case converterUnavailable
        case engineStartFailed(Error)

        var errorDescription: String? {
            switch self {
            case .noInput:
                return "No usable microphone input device"
            case .converterUnavailable:
                return "Could not create microphone format converter"
            case .engineStartFailed(let error):
                return "Could not start audio engine: \(error.localizedDescription)"
            }
        }
    }

    static func ensurePermission() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        appLog("[MicrophoneCapture] Microphone authorization status: \(status.rawValue)")
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            appLog("[MicrophoneCapture] Microphone permission request result: \(granted)")
            return granted
        default:
            return false
        }
    }

    /// Call after microphone authorization and any input-device selection.
    static func start(
        engine: AVAudioEngine,
        sampleRate: Double = 16000,
        channelCount: Int = 1,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws {
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw SetupError.noInput
        }
        appLog("[MicrophoneCapture] Native input: \(inputFormat.sampleRate)Hz, \(inputFormat.channelCount) channels")

        guard let converter = MicrophoneFormatConverter(
            inputFormat: inputFormat,
            targetSampleRate: sampleRate,
            targetChannels: channelCount
        ) else {
            throw SetupError.converterUnavailable
        }

        // Tap the native input directly. The tap runs off the main actor and
        // nothing is routed to the speakers.
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, _ in
            guard let converted = converter.convert(buffer) else { return }
            onBuffer(converted)
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            throw SetupError.engineStartFailed(error)
        }
    }

    static func stop(engine: AVAudioEngine) {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}
