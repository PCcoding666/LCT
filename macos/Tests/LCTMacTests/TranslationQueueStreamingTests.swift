import XCTest
@testable import LCTMac

/// Exercise the queue with real Ollama response framing, including fast streams
/// and models that put reasoning markers in the translation content.
@MainActor
final class TranslationQueueStreamingTests: XCTestCase {

    /// Serves a fixed NDJSON body for `/api/chat`, all at once.
    private final class InstantStreamProtocol: URLProtocol {
        nonisolated(unsafe) static var body = Data()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.body)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    override func tearDown() {
        InstantStreamProtocol.body = Data()
        super.tearDown()
    }

    private func makeQueue() -> TranslationQueue {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [InstantStreamProtocol.self]
        var settings = AppSettings()
        settings.ollamaTimeout = 5
        let service = OllamaService(settings: settings, session: URLSession(configuration: config))
        return TranslationQueue(ollamaService: service)
    }

    private func ndjson(_ lines: [String]) -> Data {
        Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    private func translate(_ queue: TranslationQueue) async -> TranslationQueueResult? {
        let completed = expectation(description: "translation completes")
        var result: TranslationQueueResult?
        queue.onTranslationComplete = { completedResult in
            result = completedResult
            completed.fulfill()
        }
        queue.enqueue(segmentId: UUID(), text: "你好世界", priority: .high, isFinal: true)
        await fulfillment(of: [completed], timeout: 5)
        return result
    }

    func testStreaming_ContentAndDoneInOneResponse_FinalResultHasFullText() async {
        InstantStreamProtocol.body = ndjson([
            #"{"message":{"role":"assistant","content":"Hello"},"done":false}"#,
            #"{"message":{"role":"assistant","content":", world"},"done":false}"#,
            #"{"message":{"role":"assistant","content":""},"done":true}"#,
        ])
        let queue = makeQueue()

        let result = await translate(queue)

        XCTAssertEqual(result?.success, true)
        XCTAssertEqual(result?.translatedText, "Hello, world",
                       "every streamed token must be in the final result, not just the ones that landed before completion")
    }

    func testStreaming_SingleChunkWithDone_FinalResultIsNotEmpty() async {
        InstantStreamProtocol.body = ndjson([
            #"{"message":{"role":"assistant","content":"Hi"},"done":false}"#,
            #"{"message":{"role":"assistant","content":""},"done":true}"#,
        ])
        let queue = makeQueue()

        let result = await translate(queue)

        XCTAssertEqual(result?.translatedText, "Hi")
    }

    /// Replay the same server output as NDJSON and as a single chat response.
    /// Snapshots are taken at the callback used by the native caption window.
    private func checkTranslation(
        chunks: [String],
        expected: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> [String] {
        var snapshots: [String] = []
        for streaming in [true, false] {
            let contents = streaming ? chunks : [chunks.joined()]
            var body = Data()
            for (index, content) in contents.enumerated() {
                let json: [String: Any] = [
                    "message": ["role": "assistant", "content": content],
                    "done": index == contents.count - 1,
                ]
                body.append(try JSONSerialization.data(withJSONObject: json))
                body.append(0x0A)
            }
            InstantStreamProtocol.body = body
            let queue = makeQueue()
            queue.useStreaming = streaming
            queue.onStreamingUpdate = { _, text in snapshots.append(text) }
            let result = await translate(queue)
            XCTAssertEqual(result?.success, true, "streaming=\(streaming)", file: file, line: line)
            XCTAssertEqual(result?.translatedText, expected, "streaming=\(streaming)", file: file, line: line)
        }
        XCTAssertEqual(snapshots.last, expected, file: file, line: line)
        return snapshots
    }

    func testTranslation_UnmatchedCloseBeforeRevisedAnswer_ReplacesFirstTranslation() async throws {
        let first = "我在学院读了六个月。"
        let revised = "我在里德学院读了六个月。"
        let snapshots = try await checkTranslation(
            chunks: [first, " </th", "ink>", "\n", "我在里德学院", "读了六个月。"],
            expected: revised
        )
        for snapshot in snapshots {
            let visible = snapshot.trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertTrue(first.hasPrefix(visible) || revised.hasPrefix(visible), snapshot)
        }
    }

    func testTranslation_UnmatchedCloseAtEnd_KeepsJapaneseAnswer() async throws {
        let answer = "三つの話です。"
        let snapshots = try await checkTranslation(chunks: [answer, " </", "think>", " \n"], expected: answer)
        for snapshot in snapshots {
            XCTAssertTrue(answer.hasPrefix(snapshot.trimmingCharacters(in: .whitespacesAndNewlines)), snapshot)
        }
    }

    func testTranslation_SplitReasoningBlocks_NeverAppearInCaptionUpdates() async throws {
        let answer = "Avant. Après."
        let snapshots = try await checkTranslation(
            chunks: ["Avant.", "<th", "ink>hidden", "</thi", "nk>", "[think", "ing]secret", "[/think", "ing]", " Après."],
            expected: answer
        )
        for snapshot in snapshots {
            XCTAssertTrue(answer.hasPrefix(snapshot), snapshot)
        }
    }

    func testTranslation_LiteralBracketsAndComparisons_PreservesText() async throws {
        for ending in ["<", "["] {
            _ = try await checkTranslation(
                chunks: ["2 <", " 5, [", "reference], <t", "ime>. ", ending],
                expected: "2 < 5, [reference], <time>. " + ending
            )
        }
    }

    func testTranslation_CombiningAccentAfterEachMarker_IsIndependentOfChunkBoundaries() async throws {
        let answer = "Cafe\u{0301} noir"
        for chunks in [
            ["Cafe<think>\u{0301}hidden", "</think>\u{0301} noir"],
            ["Cafe<think>", "\u{0301}hidden</think>", "\u{0301} noir"],
        ] {
            let snapshots = try await checkTranslation(chunks: chunks, expected: answer)
            for snapshot in snapshots {
                // The unaccented "Cafe" is a valid intermediate scalar prefix.
                XCTAssertTrue(answer.unicodeScalars.starts(with: snapshot.unicodeScalars), snapshot)
            }
        }
    }
}
