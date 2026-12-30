import XCTest
@testable import LCTMac

final class TranslationQualityTests: XCTestCase {
    func testEnglishToChinese_RegressionCorpus_RejectsRepetitionAndWrongTermDirections() {
        let lecture = "As the team reviews the figures, remember to compare the two versions."
        let fixtures: [(String, String, TranslationQualityError?)] = [
            (lecture, "🔤 " + lecture.uppercased() + " 🔤", .sourceEcho),
            (lecture, "as the team reviews the figures remember to compare the two versions", .sourceEcho),
            (lecture, "团队审核数据时，请记得比较两个版本。", nil),
            ("A PCL injury", "前交叉韧带损伤", .termMismatch),
            ("A PCL injury", "腘窝韧带（PCL）损伤", .termMismatch),
            ("An ACL tear", "後十字韌帶撕裂", .termMismatch),
            ("Anterior cruciate ligament", "后交叉韧带", .termMismatch),
            ("The ACL and the PCL are knee ligaments.", "前交叉韧带（PCL）和后交叉韧带（ACL）", .termMismatch),
            ("The ACL and the PCL are knee ligaments.", "前交叉韧带和后交叉韧带", nil),
            ("PCL rehabilitation", "後十字韌帶復健", nil),
            ("PCL surgery in 2025", "2025 年的 PCL 手术", nil),
            ("ACL reconstruction", "前交叉韧带重建", nil),
            ("Ready?", " 🔤  ", .empty),
        ]
        var echoes = 0
        var terms = 0
        var mismatches = 0
        for (source, output, issue) in fixtures {
            let check = TranslationQuality.evaluate(source: source, translation: output)
            XCTAssertEqual(check.issue, issue, source)
            if check.isSourceEcho { echoes += 1 }
            if check.hasRecognizedTerm { terms += 1 }
            if check.hasTermMismatch { mismatches += 1 }
        }
        // Deliberately corrupted fixtures must be detected, clean ones must still pass.
        print("LCT_CAPTION_QUALITY fixtures=\(fixtures.count) echoesDetected=\(echoes) termErrorsDetected=\(mismatches) termRows=\(terms)")
        XCTAssertEqual(echoes, 2)
        XCTAssertEqual(terms, 9)
        XCTAssertEqual(mismatches, 5)
    }

    func testQuality_LanguageAndDomain_AvoidsFalseAlarms() {
        let history = ["The knee ligaments are important."]
        XCTAssertTrue(TranslationQuality.evaluate(source: "PCL", translation: "前交叉韧带", context: history).hasTermMismatch)
        for text in ["ACL access control list", "PCL printer driver", "An ACL rule for the firewall", "MyPCL knee model"] {
            XCTAssertFalse(TranslationQuality.evaluate(source: text, translation: "配置", context: history).hasRecognizedTerm)
        }
        for text in ["PCL", "3.14", "API URL CPU GPU", "https://example.org/one/two/three/four",
                     "今天在讨论 Apple Silicon GPU", "New York Stock Exchange"] {
            XCTAssertNil(TranslationQuality.evaluate(source: text, translation: text).issue)
        }
        XCTAssertNil(TranslationQuality.evaluate(
            source: "Both ACL and PCL injuries", translation: "ACL 是前交叉韧带，PCL 是后交叉韧带", context: history
        ).issue)
        let english = "Please keep this in English."
        XCTAssertNil(TranslationQuality.evaluate(source: english, translation: english, target: .english).issue)
        XCTAssertNil(TranslationQuality.evaluate(source: "ACL surgery", translation: "前交叉靱帯", target: .japanese).issue)
        XCTAssertEqual(TranslationQuality.evaluate(source: "好", translation: "   ", target: .english).issue, .empty)
    }
}

/// The real service parses the fixture in both NDJSON and single-response mode.
@MainActor
final class TranslationQualityServiceTests: XCTestCase {
    private final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var attempts: [URLRequest] = []
        private var replies: [String] = []
        private var done = true

        var requests: [URLRequest] { lock.withLock { attempts } }

        func reset(_ strings: [String], done: Bool = true) {
            lock.withLock {
                attempts = []
                replies = strings
                self.done = done
            }
        }

        func reply(to request: URLRequest) -> (String, Bool) {
            lock.withLock {
                attempts.append(request)
                return (replies.isEmpty ? "unexpected request" : replies.removeFirst(), done)
            }
        }
    }

    private final class Fixture: URLProtocol {
        static let script = Script()
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let (content, done) = Self.script.reply(to: request)
            let chunk: [String: Any] = ["message": ["role": "assistant", "content": content], "done": done]
            let body = try! JSONSerialization.data(withJSONObject: chunk)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body + Data([10]))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func service(_ replies: [String], settings: AppSettings = AppSettings()) -> OllamaService {
        Fixture.script.reset(replies)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Fixture.self]
        return OllamaService(settings: settings, session: URLSession(configuration: config))
    }

    private func body(_ request: URLRequest) throws -> OllamaChatRequest {
        if let data = request.httpBody {
            return try JSONDecoder().decode(OllamaChatRequest.self, from: data)
        }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        let obj = try JSONSerialization.jsonObject(with: stream)
        return try JSONDecoder().decode(OllamaChatRequest.self, from: JSONSerialization.data(withJSONObject: obj))
    }

    func testEcho_OneCorrection_NoSourcePublishedOrDigitsRewritten() async throws {
        let source = "We reviewed the 2025 budget on Tuesday."
        let corrected = "我们在周二审查了 2025 年预算。"
        let client = service([source, corrected])
        var updates: [String] = []
        _ = try await client.translateStreaming(text: source) { updates.append($0) }
        XCTAssertEqual(updates.filter { !$0.isEmpty }, [corrected])
        let attempts = Fixture.script.requests
        XCTAssertEqual(attempts.count, 2)
        let initial = try body(XCTUnwrap(attempts.first))
        let retry = try body(XCTUnwrap(attempts.last))
        XCTAssertNotEqual(initial.messages.first?.content, retry.messages.first?.content)
        XCTAssertEqual(initial.messages.last?.content, retry.messages.last?.content)
        XCTAssertEqual(retry.model, initial.model)
        XCTAssertEqual(attempts.first?.url, attempts.last?.url)
        XCTAssertLessThanOrEqual(try XCTUnwrap(attempts.last?.timeoutInterval), client.requestTimeout)
    }

    func testTermConflict_BothResponsesInvalid_FailsWithoutNetworkNotice() async throws {
        for streaming in [false, true] {
            let client = service(["前交叉韧带损伤", "腘窝韧带损伤"])
            var snapshots: [String] = []
            do {
                if streaming {
                    _ = try await client.translateStreaming(text: "PCL injury") { snapshots.append($0) }
                } else {
                    _ = try await client.translate(text: "PCL injury")
                }
                XCTFail("A rejected translation must not be committed")
            } catch let error as TranslationQualityError {
                XCTAssertEqual(error, .termMismatch)
            }
            XCTAssertTrue(snapshots.allSatisfy(\.isEmpty))
            XCTAssertNil(client.lastError)
            XCTAssertEqual(Fixture.script.requests.count, 2)
            let initial = try body(XCTUnwrap(Fixture.script.requests.first))
            XCTAssertTrue(initial.messages.first?.content.contains("PCL = 后交叉韧带") == true)
        }
    }

    func testCompactPreview_UsesHistoryForGlossaryOnly_ThenFinalSendsExamples() async throws {
        let history = [
            TranslationEntry(sourceText: "The knee is stable.", translatedText: "膝盖稳定。", targetLanguage: "Chinese"),
            TranslationEntry(sourceText: "One more detail.", translatedText: "还有一个细节。", targetLanguage: "Chinese"),
        ]
        let client = service(["前交叉韧带", "后交叉韧带", "后交叉韧带"])
        var updates: [String] = []
        _ = try await client.translateStreaming(text: "PCL", context: history, isPreview: true) { updates.append($0) }
        XCTAssertEqual(updates.filter { !$0.isEmpty }, ["后交叉韧带"])
        _ = try await client.translateStreaming(text: "PCL", context: history) { _ in }

        let requests = try Fixture.script.requests.map { try body($0) }
        guard requests.count == 3 else { return XCTFail("Expected preview, correction and final") }
        let preview = requests[0]
        let correction = requests[1]
        let final = requests[2]
        let fullPrompt = AppSettings().translationPrompt
        let brief = try XCTUnwrap(preview.messages.first?.content)
        XCTAssertTrue(preview.stream)
        XCTAssertEqual(preview.model, final.model)
        XCTAssertEqual(preview.messages.map(\.role), ["system", "user"])
        XCTAssertEqual(preview.messages.last?.content, "🔤 PCL 🔤")
        XCTAssertLessThan(brief.count, fullPrompt.count)
        XCTAssertTrue(brief.contains("Chinese"))
        XCTAssertFalse(brief.contains(history[0].sourceText))
        for request in requests {
            XCTAssertTrue(request.messages.first?.content.contains("PCL = 后交叉韧带") == true)
        }
        XCTAssertTrue(correction.messages.first?.content.hasPrefix(fullPrompt) == true)
        XCTAssertEqual(correction.messages.count, 2)
        XCTAssertTrue(final.messages.first?.content.hasPrefix(fullPrompt) == true)
        XCTAssertEqual(final.messages.dropFirst().map(\.content),
                       ["🔤 The knee is stable. 🔤", "膝盖稳定。", "🔤 One more detail. 🔤", "还有一个细节。", "🔤 PCL 🔤"])
    }

    func testCompactPreview_RespectsLengthAndContextSettings() async throws {
        let history = [TranslationEntry(sourceText: "Knee injury.", translatedText: "膝伤。", targetLanguage: "Chinese")]
        var settings = AppSettings()
        settings.contextAware = false
        let client = service(["PCL", "译文"], settings: settings)
        XCTAssertTrue(client.usesCompactPreview(for: String(repeating: "a", count: 80)))
        let long = String(repeating: "a", count: 81)
        XCTAssertFalse(client.usesCompactPreview(for: long))
        _ = try await client.translateStreaming(text: "PCL", context: history, isPreview: true) { _ in }
        _ = try await client.translateStreaming(text: long, context: history, isPreview: true) { _ in }
        let preview = try body(XCTUnwrap(Fixture.script.requests.first))
        XCTAssertFalse(try XCTUnwrap(preview.messages.first?.content).contains("后交叉韧带"))
        let full = try body(XCTUnwrap(Fixture.script.requests.last))
        XCTAssertEqual(full.messages.first?.content, settings.translationPrompt)
    }

    func testCustomPromptAndDedicatedTranslator_KeepRequestFormat() async throws {
        var settings = AppSettings()
        settings.customPrompt = "Only translate to {TARGET_LANGUAGE}."
        for gemma in [false, true] {
            if gemma {
                settings.customPrompt = ""
                settings.ollamaModel = "translategemma:4b"
            }
            let client = service(["后交叉韧带", "后交叉韧带"], settings: settings)
            XCTAssertFalse(client.usesCompactPreview(for: "PCL injury"))
            _ = try await client.translate(text: "PCL injury")
            _ = try await client.translateStreaming(text: "PCL injury", isPreview: true) { _ in }
            let expected = gemma ? "<2zh> PCL injury" : "Only translate to Chinese."
            XCTAssertEqual(Fixture.script.requests.count, 2)
            for request in Fixture.script.requests {
                XCTAssertEqual(try body(request).messages.first?.content, expected)
            }
        }
    }

    func testStream_EarlyEOF_RejectsPartialResponse() async throws {
        let client = service([])
        Fixture.script.reset(["只有部分"], done: false)
        do {
            _ = try await client.translateStreaming(text: "Part of the answer") { _ in }
            XCTFail("A partial response is not a finished translation")
        } catch OllamaError.invalidResponse {
            XCTAssertEqual(Fixture.script.requests.count, 1)
        }
    }

    func testCorrection_EndpointChangedDuringStream_DoesNotResendText() async throws {
        let client = service(["", "unexpected response"])
        var replacement = AppSettings()
        replacement.ollamaPort = 11435
        do {
            _ = try await client.translateStreaming(text: "Please translate the complete sentence.") { _ in
                client.updateSettings(replacement)
            }
            XCTFail("An empty translation must not pass")
        } catch let error as TranslationQualityError {
            XCTAssertEqual(error, .empty)
        }
        XCTAssertEqual(Fixture.script.requests.count, 1)
    }
}
