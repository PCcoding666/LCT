import Foundation

/// Ollama API error types
enum OllamaError: Error, LocalizedError {
    case invalidURL
    case networkError(Error)
    case invalidResponse
    case httpError(Int)
    case decodingError(Error)
    case timeout
    case serverNotRunning
    case modelNotLoaded

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid Ollama API URL"
        case .networkError(let error):
            return "Network error: \(error.localizedDescription)"
        case .invalidResponse:
            return "Invalid response from Ollama"
        case .httpError(let code):
            return "HTTP error: \(code)"
        case .decodingError(let error):
            return "Failed to decode response: \(error.localizedDescription)"
        case .timeout:
            return "Request timed out"
        case .serverNotRunning:
            return "Ollama server is not running"
        case .modelNotLoaded:
            return "Model not loaded"
        }
    }
}

/// Ollama API response structures
struct OllamaMessage: Codable {
    let role: String
    let content: String
}

struct OllamaChatRequest: Codable {
    let model: String
    let messages: [OllamaMessage]
    let stream: Bool
    let temperature: Double?
    let keepAlive: String?
    let think: Bool?

    enum CodingKeys: String, CodingKey {
        case model, messages, stream, temperature
        case keepAlive = "keep_alive"
        case think
    }
}

struct OllamaChatResponse: Codable {
    let message: OllamaMessage?
    let done: Bool
    let totalDuration: Int64?
    let loadDuration: Int64?
    let promptEvalCount: Int?
    let promptEvalDuration: Int64?
    let evalCount: Int?
    let evalDuration: Int64?

    enum CodingKeys: String, CodingKey {
        case message, done
        case totalDuration = "total_duration"
        case loadDuration = "load_duration"
        case promptEvalCount = "prompt_eval_count"
        case promptEvalDuration = "prompt_eval_duration"
        case evalCount = "eval_count"
        case evalDuration = "eval_duration"
    }
}

struct OllamaHealthResponse: Codable {
    let status: String?
}

/// Body for loading a model into memory via /api/generate: no prompt, so no
/// inference runs — Ollama only maps the model into memory.
struct OllamaLoadRequest: Codable {
    let model: String
    let keepAlive: String

    enum CodingKeys: String, CodingKey {
        case model
        case keepAlive = "keep_alive"
    }
}

/// Body for unloading a model via /api/generate: `keep_alive: 0` is Ollama's
/// documented "unload immediately" form and runs no inference.
struct OllamaUnloadRequest: Codable {
    let model: String
    let keepAlive: Int

    enum CodingKeys: String, CodingKey {
        case model
        case keepAlive = "keep_alive"
    }
}

/// Response of `GET /api/ps` (models currently loaded in memory).
struct OllamaPSResponse: Decodable {
    struct Model: Decodable {
        let name: String?
        let model: String?
    }
    let models: [Model]
}

/// Service for interacting with local Ollama API
@MainActor
class OllamaService: ObservableObject {
    @Published private(set) var isConnected: Bool = false
    @Published private(set) var isTranslating: Bool = false
    @Published private(set) var lastError: String?

    private var settings: AppSettings
    private(set) var settingsRevision: UInt64 = 0
    private var session: URLSession
    private let injectedSession: URLSession?

    /// Validated chat endpoint; nil when the configured endpoint is invalid or
    /// the remote opt-in is missing, so no request can be created.
    private var chatEndpointURL: URL? {
        settings.validatedOllamaEndpoint?.baseURL.appendingPathComponent("api/chat")
    }

    private var tagsEndpointURL: URL? {
        settings.validatedOllamaEndpoint?.baseURL.appendingPathComponent("api/tags")
    }

    private var generateEndpointURL: URL? {
        settings.validatedOllamaEndpoint?.baseURL.appendingPathComponent("api/generate")
    }

    private var psEndpointURL: URL? {
        settings.validatedOllamaEndpoint?.baseURL.appendingPathComponent("api/ps")
    }

    /// The `keep_alive` value every model-loading request shares, from settings.
    private var keepAliveValue: String {
        settings.modelKeepAlive.ollamaValue
    }

    init(settings: AppSettings = .load(), session: URLSession? = nil) {
        self.settings = settings
        self.injectedSession = session
        self.session = session ?? Self.makeSession(for: settings)
    }

    private static func makeSession(for settings: AppSettings) -> URLSession {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = TimeInterval(settings.ollamaTimeout)
        config.timeoutIntervalForResource = TimeInterval(settings.ollamaTimeout * 2)
        return URLSession(configuration: config)
    }

    /// Update settings
    func updateSettings(_ newSettings: AppSettings) {
        if settings != newSettings { settingsRevision &+= 1 }
        let shouldRebuildSession = settings.ollamaTimeout != newSettings.ollamaTimeout
        self.settings = newSettings

        guard shouldRebuildSession, injectedSession == nil else { return }

        session.invalidateAndCancel()
        session = Self.makeSession(for: newSettings)
    }

    /// Load the configured model before the first translation so the UI can show explicit progress.
    func prewarmModel() async throws -> Int {
        let startTime = Date()

        guard let url = chatEndpointURL else {
            throw OllamaError.invalidURL
        }

        let request = OllamaChatRequest(
            model: settings.ollamaModel,
            messages: [OllamaMessage(role: "user", content: "hi")],
            stream: false,
            temperature: 0.1,
            keepAlive: keepAliveValue,
            think: false
        )

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONEncoder().encode(request)
        urlRequest.timeoutInterval = TimeInterval(max(settings.ollamaTimeout * 2, 60))

        do {
            let (_, response) = try await session.data(for: urlRequest)

            guard let httpResponse = response as? HTTPURLResponse else {
                throw OllamaError.invalidResponse
            }

            guard httpResponse.statusCode == 200 else {
                if httpResponse.statusCode == 404 {
                    throw OllamaError.modelNotLoaded
                }
                throw OllamaError.httpError(httpResponse.statusCode)
            }

            lastError = nil
            return Int(Date().timeIntervalSince(startTime) * 1000)
        } catch let error as OllamaError {
            lastError = error.localizedDescription
            throw error
        } catch let error as URLError {
            let mappedError = mapURLError(error)
            lastError = mappedError.localizedDescription
            throw mappedError
        } catch {
            lastError = error.localizedDescription
            throw OllamaError.networkError(error)
        }
    }

    /// Check if Ollama server is running
    func checkHealth() async -> Bool {
        guard let url = tagsEndpointURL else {
            return false
        }

        do {
            let (_, response) = try await session.data(from: url)
            if let httpResponse = response as? HTTPURLResponse {
                isConnected = httpResponse.statusCode == 200
                return isConnected
            }
            return false
        } catch {
            // A health check is a probe, not a failure report: every caller
            // handles `false` itself (status indicator, launch prewarm,
            // start()'s own notice). Setting `lastError` here surfaced a
            // "Cannot connect to Ollama" error notice at launch while LCT was
            // already starting Ollama.
            isConnected = false
            return false
        }
    }

    /// Build messages for TranslateGemma model (uses ISO language codes, different format)
    private func buildTranslateGemmaMessages(text: String, context: [TranslationEntry]) -> [OllamaMessage] {
        // TranslateGemma expects a specific format: <2xx> where xx is the target language ISO code
        let targetCode = settings.targetLanguage.isoCode
        let prompt = "<2\(targetCode)> \(text)"
        return [OllamaMessage(role: "user", content: prompt)]
    }

    private var usesTranslateGemma: Bool {
        settings.translationModelType == .translateGemma || settings.ollamaModel.lowercased().contains("translategemma")
    }

    /// Compact previews omit examples and must never be promoted to final translations.
    func usesCompactPreview(for text: String) -> Bool {
        !usesTranslateGemma && settings.customPrompt.isEmpty && !text.isEmpty && text.count <= 80
    }

    private func buildStandardMessages(
        text: String, context: [TranslationEntry], systemPrompt: String
    ) -> [OllamaMessage] {
        var messages = [OllamaMessage(role: "system", content: systemPrompt)]

        // Add context from previous translations (if context-aware)
        if settings.contextAware {
            for entry in context.suffix(max(0, settings.maxContextEntries)) {
                messages.append(OllamaMessage(role: "user", content: "🔤 \(entry.sourceText) 🔤"))
                messages.append(OllamaMessage(role: "assistant", content: entry.translatedText))
            }
        }

        // Add current text to translate
        messages.append(OllamaMessage(role: "user", content: "🔤 \(text) 🔤"))
        return messages
    }

    /// One budget covers the original request and any corrective response.
    var requestTimeout: TimeInterval { TimeInterval(max(settings.ollamaTimeout, 1)) }

    func translate(text: String, context: [TranslationEntry] = []) async throws -> (String, Int) {
        try await performTranslation(text: text, context: context, onUpdate: nil)
    }

    /// Publishes the full visible caption on the MainActor, in stream order.
    /// A revised answer may replace text that has already been displayed.
    func translateStreaming(
        text: String, context: [TranslationEntry] = [], isPreview: Bool = false,
        onUpdate: @escaping @MainActor (String) -> Void
    ) async throws -> Int {
        try await performTranslation(text: text, context: context, isPreview: isPreview, onUpdate: onUpdate).1
    }

    private func performTranslation(
        text: String, context: [TranslationEntry], isPreview: Bool = false, onUpdate: (@MainActor (String) -> Void)?
    ) async throws -> (String, Int) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return ("", 0) }
        guard let url = chatEndpointURL else { throw OllamaError.invalidURL }
        let start = ProcessInfo.processInfo.systemUptime
        let deadline = start + requestTimeout
        let original = settings
        let transport = session
        isTranslating = true
        defer { isTranslating = false }

        let gemma = usesTranslateGemma
        let standard = !gemma && original.customPrompt.isEmpty
        // Even when we omit examples from the request, use the allowed history
        // locally to disambiguate terms in the current fragment.
        let history = original.contextAware ? context.suffix(max(0, original.maxContextEntries)).map(\.sourceText) : []
        let quality = TranslationQuality.Policy(source: text, context: history, target: original.targetLanguage)
        var messages: [OllamaMessage]
        if gemma {
            messages = buildTranslateGemmaMessages(text: text, context: context)
        } else {
            let compact = isPreview && usesCompactPreview(for: text)
            let prompt = compact
                ? "Translate the 🔤 speech fragment into \(original.targetLanguage.displayName). Return only the translation, no markers. Preserve names, terms, numbers and units."
                : original.translationPrompt
            messages = buildStandardMessages(
                text: text, context: compact ? [] : context, systemPrompt: standard ? prompt + quality.glossary : prompt
            )
        }

        do {
            var correcting = false
            while true {
                try Task.checkCancellation()
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw OllamaError.timeout }
                let request = OllamaChatRequest(
                    model: original.ollamaModel, messages: messages, stream: onUpdate != nil,
                    temperature: original.translationModelType == .translateGemma ? 0.1 : original.ollamaTemperature,
                    keepAlive: original.modelKeepAlive.ollamaValue, think: false
                )
                var urlRequest = URLRequest(url: url, timeoutInterval: remaining)
                urlRequest.httpMethod = "POST"
                urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
                urlRequest.httpBody = try JSONEncoder().encode(request)
                let answer = try await readTranslation(
                    urlRequest, transport: transport, quality: quality, onUpdate: onUpdate
                )
                try Task.checkCancellation()
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw OllamaError.timeout }
                guard let issue = quality.check(answer).issue else {
                    lastError = nil
                    return (answer, Int((ProcessInfo.processInfo.systemUptime - start) * 1_000))
                }

                // Never replay content after a settings change or inject chat
                // instructions into custom prompts or a dedicated translator.
                onUpdate?("")
                guard !correcting, standard, settings == original else { throw issue }
                correcting = true
                // Drop examples on this attempt. Do not feed the failed output
                // into the conversation as an example of correct terminology.
                let correction = issue.errorDescription ?? ""
                let instruction = "\n\(correction) Translate the entire marked passage into \(original.targetLanguage.displayName). Output only the corrected translation, keeping all numbers and units."
                messages = [
                    OllamaMessage(role: "system", content: original.translationPrompt + quality.glossary + instruction),
                    OllamaMessage(role: "user", content: "🔤 \(text) 🔤"),
                ]
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as TranslationQualityError {
            // A caption failure is not a connection failure.
            throw error
        } catch let error as OllamaError {
            lastError = error.localizedDescription
            throw error
        } catch let error as URLError {
            let mappedError = mapURLError(error)
            lastError = mappedError.localizedDescription
            throw mappedError
        } catch {
            lastError = error.localizedDescription
            throw OllamaError.networkError(error)
        }
    }

    private func readTranslation(
        _ request: URLRequest, transport: URLSession, quality: TranslationQuality.Policy,
        onUpdate: (@MainActor (String) -> Void)?
    ) async throws -> String {
        var output = OllamaTranslationOutput()
        if let onUpdate {
            let (bytes, response) = try await transport.bytes(for: request)
            try validateChatResponse(response)
            var lastPublished = ""
            var completed = false
            for try await line in bytes.lines {
                try Task.checkCancellation()
                guard let chunk = try? JSONDecoder().decode(OllamaChatResponse.self, from: Data(line.utf8)) else { continue }
                if let content = chunk.message?.content, !content.isEmpty {
                    output.append(content)
                    if output.text != lastPublished && !quality.shouldHold(output.text) {
                        lastPublished = output.text
                        onUpdate(output.text)
                    }
                }
                if chunk.done {
                    completed = true
                    break
                }
            }
            try Task.checkCancellation()
            // The connection can end cleanly between NDJSON chunks. A
            // truncated preview must not enter the session as a final row.
            guard completed else { throw OllamaError.invalidResponse }
            output.flushPartialMarker()
            if output.text != lastPublished, quality.check(output.text).issue == nil {
                onUpdate(output.text)
            }
        } else {
            let (data, response) = try await transport.data(for: request)
            try validateChatResponse(response)
            let reply = try JSONDecoder().decode(OllamaChatResponse.self, from: data)
            guard reply.done else { throw OllamaError.invalidResponse }
            output.append(reply.message?.content ?? "")
            output.flushPartialMarker()
        }
        return output.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func validateChatResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw OllamaError.invalidResponse }
        if http.statusCode == 404 { throw OllamaError.modelNotLoaded }
        guard http.statusCode == 200 else { throw OllamaError.httpError(http.statusCode) }
    }

    /// Unload a model from memory by name. Sends only the model name and
    /// `keep_alive: 0` — no prompt, no inference.
    func unloadModel(_ name: String) async throws {
        guard let url = generateEndpointURL else {
            throw OllamaError.invalidURL
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONEncoder().encode(OllamaUnloadRequest(model: name, keepAlive: 0))
        urlRequest.timeoutInterval = 5

        let (_, response) = try await session.data(for: urlRequest)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw OllamaError.invalidResponse
        }
        appLog("[OllamaService] Model \(name) unloaded")
    }

    /// Load a model into memory by name without running inference. The
    /// `keep_alive` value comes from settings.
    func loadModel(_ name: String) async throws {
        guard let url = generateEndpointURL else {
            throw OllamaError.invalidURL
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONEncoder().encode(OllamaLoadRequest(model: name, keepAlive: keepAliveValue))
        urlRequest.timeoutInterval = 120  // Loading can take time

        let (_, response) = try await session.data(for: urlRequest)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw OllamaError.invalidResponse
        }
    }

    /// Names of the models currently held in memory (`GET /api/ps`).
    func loadedModels() async throws -> [String] {
        guard let url = psEndpointURL else {
            throw OllamaError.invalidURL
        }

        let (data, response) = try await session.data(from: url)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw OllamaError.invalidResponse
        }

        return try Self.parseLoadedModels(from: data)
    }

    /// Parse a `/api/ps` response into model names. Accepts both the `name`
    /// and the `model` field spelling used by different Ollama versions.
    static func parseLoadedModels(from data: Data) throws -> [String] {
        let response = try JSONDecoder().decode(OllamaPSResponse.self, from: data)
        return response.models.compactMap { $0.name ?? $0.model }
    }

    private func mapURLError(_ error: URLError) -> OllamaError {
        switch error.code {
        case .timedOut:
            return .timeout
        case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet:
            return .serverNotRunning
        default:
            return .networkError(error)
        }
    }

    /// Get available models from Ollama
    func getAvailableModels() async throws -> [String] {
        guard let url = tagsEndpointURL else {
            throw OllamaError.invalidURL
        }

        let (data, response) = try await session.data(from: url)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw OllamaError.invalidResponse
        }

        struct TagsResponse: Codable {
            struct Model: Codable {
                let name: String
            }
            let models: [Model]
        }

        let tagsResponse = try JSONDecoder().decode(TagsResponse.self, from: data)
        return tagsResponse.models.map { $0.name }
    }
}
