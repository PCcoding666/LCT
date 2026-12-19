import Speech
import XCTest
@testable import LCTMac

@MainActor
final class SpeechAuthorizationTests: XCTestCase {
    func testFirstPromptCanReplyOnABackgroundQueue() async {
        for decision in [SFSpeechRecognizerAuthorizationStatus.authorized, .denied, .restricted] {
            let result = await SpeechAuthorization.request(current: .notDetermined) { reply in
                DispatchQueue.global().async {
                    dispatchPrecondition(condition: .notOnQueue(.main))
                    reply(decision)
                }
            }
            MainActor.assertIsolated()
            XCTAssertEqual(result, decision)
        }
    }

    func testExistingDecisionDoesNotPromptAgain() async {
        for decision in [SFSpeechRecognizerAuthorizationStatus.authorized, .denied, .restricted] {
            let result = await SpeechAuthorization.request(current: decision) { reply in
                XCTFail("Unexpected second speech prompt")
                reply(.notDetermined)
            }
            XCTAssertEqual(result, decision)
        }
    }
}
