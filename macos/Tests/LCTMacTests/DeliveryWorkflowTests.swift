import XCTest
import Foundation

/// Guards the macOS delivery workflow contract in
/// `.github/workflows/macos-build.yml` using local, static checks only
/// (no credentials, no network, no GitHub API).
final class DeliveryWorkflowTests: XCTestCase {

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/LCTMacTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // macos
            .deletingLastPathComponent() // repo root
    }

    private func workflowSource() throws -> String {
        let url = repoRoot.appendingPathComponent(".github/workflows/macos-build.yml")
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testContinuousJobsRunWithoutSecrets() throws {
        let source = try workflowSource()
        XCTAssertTrue(source.contains("push:"), "normal pushes must trigger the workflow")
        XCTAssertTrue(source.contains("pull_request:"), "pull requests must trigger the workflow")
        XCTAssertTrue(source.contains("fetch-depth: 1"), "must not check out git history")
        XCTAssertFalse(source.contains("fetch-depth: 0"), "must not check out full git history")
        XCTAssertFalse(source.contains("git describe"), "must never derive versions from git")
    }

    func testDeliveryUsesSecretsAndTemporaryKeychain() throws {
        let source = try workflowSource()
        XCTAssertTrue(source.contains("secrets.LCT_DEVELOPER_ID_CERTIFICATE"), "must import the Developer ID certificate from GitHub Secrets")
        XCTAssertTrue(source.contains("secrets.LCT_DEVELOPER_ID_CERTIFICATE_PASSWORD"), "must unlock the certificate with its secret password")
        XCTAssertTrue(source.contains("secrets.LCT_NOTARY_PROFILE"), "must store the notarytool keychain profile from secrets")
        XCTAssertTrue(source.contains("create-keychain"), "must use a temporary keychain")
        XCTAssertTrue(source.contains("security import"), "must import the .p12 into the temporary keychain")
        XCTAssertTrue(source.contains("LCT_SIGN_IDENTITY"), "must package with LCT_SIGN_IDENTITY")
        XCTAssertTrue(source.contains("store-credentials"), "must store notarytool credentials as a keychain profile, never on the command line")
    }

    func testOnlyManualDispatchCanDeliverAfterPassingAllGates() throws {
        let source = try workflowSource()
        let jobs = source.components(separatedBy: "\n  deliver:")
        XCTAssertEqual(jobs.count, 2)
        let continuous = try XCTUnwrap(jobs.first)
        XCTAssertFalse(continuous.contains("secrets."))
        XCTAssertTrue(continuous.contains("python3 tools/check_repo.py"))
        var remaining = try XCTUnwrap(jobs.last)[...]
        for step in ["needs: build-test", "if: github.event_name == 'workflow_dispatch'",
                     "./package-app.sh", "check_repo.py --release", "Scripts/create-dmg.sh",
                     "codesign --timestamp --sign", "Scripts/notarize-dmg.sh",
                     "Scripts/verify-release-dmg.sh", "actions/upload-artifact@"] {
            let match = try XCTUnwrap(remaining.range(of: step), "Expected ordered step \(step)")
            remaining = remaining[match.upperBound...]
        }
    }

    func testDeliveryPipelineUsesExistingScriptsOnly() throws {
        let source = try workflowSource()
        XCTAssertTrue(source.contains("./package-app.sh"), "package-app.sh lives at the macos root and must be invoked as ./package-app.sh")
        XCTAssertFalse(source.contains("Scripts/package-app.sh"), "Scripts/package-app.sh does not exist")
        XCTAssertTrue(source.contains("create-dmg.sh"), "must build the DMG via Scripts/create-dmg.sh")
        XCTAssertTrue(source.contains("notarize-dmg.sh"), "must notarize and staple via Scripts/notarize-dmg.sh")
        XCTAssertTrue(source.contains("verify-release-dmg.sh"), "must Gatekeeper-verify via Scripts/verify-release-dmg.sh")
    }

    func testMacOsCompatibleTooling() throws {
        let source = try workflowSource()
        XCTAssertTrue(source.contains("base64 -D"), "macOS BSD base64 requires -D to decode")
        XCTAssertFalse(source.contains("--decode"), "GNU-only base64 --decode fails on macOS runners")
        XCTAssertTrue(source.contains("check_repo.py --release LCTMac.app"))
        XCTAssertTrue(source.contains("plutil -extract CFBundleShortVersionString"))
    }

    func testVersionSourcesAndArtifactContract() throws {
        let source = try workflowSource()
        XCTAssertTrue(source.contains("RELEASE_VERSION=$version"))
        XCTAssertTrue(source.contains("release-version"), "an explicit release-version workflow input must override the version")
        XCTAssertTrue(source.contains(".dmg"), "must produce and upload a DMG")
        XCTAssertFalse(source.contains("zip"), "must never produce ZIP artifacts")
        XCTAssertFalse(source.contains("action-gh-release"), "must never create GitHub Releases")
    }

    func testCredentialHygiene() throws {
        let source = try workflowSource()
        XCTAssertFalse(source.contains("echo ${{ secrets"), "must never echo secrets")
        XCTAssertTrue(source.contains("delete-keychain"), "must delete the temporary keychain")
        XCTAssertFalse(source.contains("delete-credentials"))
        XCTAssertTrue(source.contains("--keychain \"$HOME/Library/Keychains/$KEYCHAIN_NAME\""))
        XCTAssertTrue(source.contains("LCT_NOTARY_KEYCHAIN="))
        XCTAssertTrue(source.contains("if: always()"), "cleanup must run even when delivery steps fail")
    }

    func testIfConditions_AnyLine_NeverReferenceSecrets() throws {
        let source = try workflowSource()
        for (index, line) in source.components(separatedBy: .newlines).enumerated() {
            guard line.contains("if:") else { continue }
            XCTAssertFalse(
                line.contains("secrets."),
                "line \(index + 1) uses the secrets context in an if condition, which GitHub Actions forbids: \(line)"
            )
        }
    }

    func testRunnerImage_EachJob_UsesMacOS15() throws {
        let source = try workflowSource()
        let runsOnLines = source.components(separatedBy: .newlines).filter { $0.contains("runs-on:") }
        XCTAssertEqual(runsOnLines.count, 2, "both jobs must declare runs-on, got: \(runsOnLines)")
        for line in runsOnLines {
            XCTAssertTrue(line.contains("macos-15"), "every job must run on macos-15, got: \(line)")
        }
        XCTAssertFalse(
            source.contains("macos-14"),
            "macos-14 ships Apple Swift 5.10, which cannot build swift-tools-version 6.0"
        )
    }

    func testXcode26Selection_BothJobs_RunsBeforeShowToolchain() throws {
        let source = try workflowSource()
        let stepName = "- name: Select newest Xcode 26 if present"
        XCTAssertEqual(
            source.components(separatedBy: stepName).count - 1, 2,
            "both jobs must select the newest Xcode 26 (macOS 26 SDK) when the runner has one"
        )
        XCTAssertTrue(source.contains("/Applications/Xcode_26*.app"),
                      "the selection step must look for /Applications/Xcode_26*.app")
        XCTAssertTrue(source.contains("xcode-select -s"),
                      "the selection step must switch the active developer directory")
        XCTAssertTrue(source.contains("DEVELOPER_DIR"),
                      "the selection step must export DEVELOPER_DIR so later script steps inherit it")
        XCTAssertTrue(source.contains("using the default toolchain"),
                      "runners without Xcode 26 must keep the default toolchain instead of failing")

        guard let deliverStart = source.range(of: "\n  deliver:") else {
            XCTFail("deliver job must exist")
            return
        }
        let jobs: [(name: String, source: Substring)] = [
            ("build-test", source[..<deliverStart.lowerBound]),
            ("deliver", source[deliverStart.upperBound...]),
        ]
        for job in jobs {
            guard let selectStep = job.source.range(of: stepName) else {
                XCTFail("\(job.name) job must contain the Xcode 26 selection step")
                continue
            }
            guard let showToolchain = job.source.range(of: "- name: Show toolchain") else {
                XCTFail("\(job.name) job must contain the Show toolchain step")
                continue
            }
            XCTAssertLessThan(
                job.source.distance(from: job.source.startIndex, to: selectStep.lowerBound),
                job.source.distance(from: job.source.startIndex, to: showToolchain.lowerBound),
                "\(job.name): the Xcode 26 selection step must run before Show toolchain"
            )
        }
    }

    func testDeliverJob_MissingSigningSecrets_FailsFastListingMissingNames() throws {
        let source = try workflowSource()
        guard let deliverStart = source.range(of: "\n  deliver:") else {
            XCTFail("deliver job must exist")
            return
        }
        let deliverSource = String(source[deliverStart.upperBound...])
        guard let checkStart = deliverSource.range(of: "- name: Check required signing secrets") else {
            XCTFail("deliver job must open with a step that checks the required signing secrets")
            return
        }
        guard let checkoutStart = deliverSource.range(of: "- name: Checkout code") else {
            XCTFail("deliver job must check out the code")
            return
        }
        XCTAssertLessThan(
            deliverSource.distance(from: deliverSource.startIndex, to: checkStart.lowerBound),
            deliverSource.distance(from: deliverSource.startIndex, to: checkoutStart.lowerBound),
            "the secrets check must be the first step, before checkout"
        )
        let remainder = deliverSource[checkStart.upperBound...]
        let stepEnd = remainder.range(of: "\n      - ")?.lowerBound ?? remainder.endIndex
        let stepSource = String(deliverSource[checkStart.lowerBound..<stepEnd])
        let requiredSecrets = [
            "LCT_DEVELOPER_ID_CERTIFICATE",
            "LCT_DEVELOPER_ID_CERTIFICATE_PASSWORD",
            "LCT_SIGN_IDENTITY",
            "LCT_NOTARY_PROFILE",
            "LCT_APPLE_ID",
            "LCT_APPLE_ID_PASSWORD",
            "LCT_TEAM_ID",
        ]
        for name in requiredSecrets {
            XCTAssertTrue(stepSource.contains(name), "secrets check step must verify \(name)")
        }
    }
}
