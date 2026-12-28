import AppKit
import XCTest
@testable import FusionMac

@MainActor
final class NativeUpdateControllerTests: XCTestCase {
    func testSignedBundleOnlyAcceptsConfiguredOwnerStableLatest() throws {
        let publicURL = NativeUpdateFeed.GitHubRelease.publicRelease.feedURL.absoluteString
        let root = try feedBundle(publicURL)
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = try XCTUnwrap(Bundle(url: root))
        XCTAssertEqual(NativeUpdateController.productionFeedURL(in: bundle)?.absoluteString, publicURL)

        for value in [nil, "http://example.invalid/latest",
                      "https://private-gitea.example.invalid/api/v1/repos/owner/fusion/releases/latest",
                      "https://github.com/OTHER/fusion/releases/latest/download/fusion-macos-update.json",
                      "https://github.com/MntDew1031/fusion/releases/download/macos-beta-latest/fusion-macos-update.json",
                      "https://github.com/MntDew1031/fusion/releases/latest/download/other.json",
                      "https:///fusion-macos-update.json",
                      "https://updates.example.invalid:bad/fusion-macos-update.json",
                      "https://updates.example.invalid/./fusion-macos-update.json",
                      "https://updates.example.invalid/../fusion-macos-update.json",
                      "https://updates.example.invalid/other/releases/latest"] {
            let fixture = try feedBundle(value)
            defer { try? FileManager.default.removeItem(at: fixture) }
            XCTAssertNil(NativeUpdateController.productionFeedURL(in: try XCTUnwrap(Bundle(url: fixture))))
        }
    }

    func testApprovalDocumentationFollowsTheSelectedRepository() {
        let publicFeed = URL(string: "https://github.com/OWNER/fusion/releases/latest/download/fusion-macos-update.json")
        let privateFeed = URL(string: "https://gitea.example.invalid/api/v1/repos/fixture/fusion/releases/latest")
        XCTAssertEqual(NativeAgentApprovalPicker.documentationURL(feed: publicFeed)?.absoluteString,
            "https://github.com/OWNER/fusion/blob/main/docs/macos/agent-approval-modes.md")
        XCTAssertEqual(NativeAgentApprovalPicker.documentationURL(feed: privateFeed)?.absoluteString,
            "https://gitea.example.invalid/fixture/fusion/src/branch/main/docs/macos/agent-approval-modes.md")
        XCTAssertNil(NativeAgentApprovalPicker.documentationURL(feed: nil))
    }

    func testDirectFeedRejectsCrossOriginDMGBeforeDownload() async throws {
        let suiteName = "FusionUpdateDirect-\(UUID())"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let server = try await AdmissionLoopbackServer(body:
            #"{"version":"0.1.399","build":431,"dmg_url":"https://other.example.invalid/Fusion-0.1.399.dmg","dmg_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","dmg_size":1,"minimum_macos":"14.0","release_notes":""}"#)
        let updates = checkController(server: server, defaults: suite, enforcesDirectFeedBinding: true)
        await updates.checkNow()
        XCTAssertEqual(updates.status, "Couldn't check for updates. Try again later.")
        XCTAssertEqual(server.requestCount, 1)
    }

    func testDirectFeedAcceptsExpectedSiblingDMG() throws {
        let feedURL = URL(string: "https://updates.example.invalid/fusion-macos-update.json")!
        let manifest = try NativeUpdateFeed.parse(Data(#"{"version":"0.1.399","build":431,"dmg_url":"https://updates.example.invalid/Fusion-0.1.399.dmg","dmg_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","dmg_size":1,"minimum_macos":"14.0","release_notes":""}"#.utf8))
        XCTAssertEqual(NativeUpdateController.directDMGURL(for: manifest, feedURL: feedURL), manifest.dmgURL)
    }

    private func feedBundle(_ value: String?) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fusion-feed-\(UUID()).bundle")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        var info: [String: Any] = ["CFBundleIdentifier": "test.fusion.feed.\(UUID().uuidString)"]
        info["FusionUpdateFeedURL"] = value
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: root.appendingPathComponent("Info.plist"))
        return root
    }

    func testToolbarAppearsOnlyForVerifiedStageAndPresentsBoundedNotes() async throws {
        let root = FileManager.default.temporaryDirectory
        let suiteName = "FusionUpdateTest-\(UUID())"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let updates = NativeUpdateController(feed: NativeUpdateFeed(), feedURL: nil,
            installedAppURL: root, stagingParent: root, updaterScript: nil,
            defaults: suite, terminate: {})
        XCTAssertNil(updates.readyPresentation)
        await updates.checkNow()
        XCTAssertNil(updates.readyPresentation)
        XCTAssertEqual(updates.status, "Updates are not available yet.")

        let manifest = try NativeUpdateFeed.parse(JSONSerialization.data(withJSONObject: [
            "version": "1.2.3", "build": 999999, "dmg_url": "https://example.com/update.dmg",
            "dmg_sha256": String(repeating: "a", count: 64), "dmg_size": 1,
            "minimum_macos": "14.0", "release_notes": "**One** [link](https://example.com)\nTwo\nThree\nFour"
        ]))
        updates.stageForTesting(manifest, in: root)
        let ready = try XCTUnwrap(updates.readyPresentation)
        XCTAssertEqual(ready.build, 999999)
        XCTAssertEqual(ready.accessibilityLabel, "Update ready: Fusion 1.2.3")
        XCTAssertEqual(ready.title, "Fusion 1.2.3 is ready")
        XCTAssertEqual(ready.notes, "**One** [link](https://example.com)\nTwo\nThree")
        XCTAssertEqual(NativeUpdateReadyPresentation(version: "1", build: 1, releaseNotes:
            String(repeating: "é", count: 301)).notes.count, 300)
        XCTAssertEqual(NativeUpdateReadyPresentation(version: "1", build: 1, releaseNotes: "  \n").notes, "")
    }

    func testFailedCheckPreservesLastSuccessAndRelaunchBackoffAllowsManualRetry() async throws {
        let suiteName = "FusionUpdateTest-\(UUID())"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let accepted = try await upToDateFeed()
        let failure = try await AdmissionLoopbackServer(body: "not a manifest")
        let acceptedController = checkController(server: accepted, defaults: suite)
        await acceptedController.checkNow()
        let lastSuccess = try XCTUnwrap(acceptedController.lastCheck)

        let updates = checkController(server: failure, defaults: suite)
        await updates.checkNow()
        XCTAssertEqual(updates.lastCheck, lastSuccess)
        XCTAssertEqual(updates.status, "Couldn't check for updates. Try again later.")
        XCTAssertEqual(failure.requestCount, 1)

        let relaunched = checkController(server: failure, defaults: suite)
        await relaunched.checkIfDue()
        XCTAssertEqual(relaunched.lastCheck, lastSuccess)
        XCTAssertNil(relaunched.status)
        XCTAssertEqual(failure.requestCount, 1, "Relaunch must preserve the failed check's backoff")
        await relaunched.checkNow()
        XCTAssertEqual(relaunched.status, "Couldn't check for updates. Try again later.")
        XCTAssertEqual(failure.requestCount, 2, "Explicit manual retries remain available during backoff")

        let recovered = checkController(server: accepted, defaults: suite)
        await recovered.checkNow()
        XCTAssertEqual(recovered.status, "Fusion is up to date.")
        XCTAssertEqual(accepted.requestCount, 2)
        let recent = checkController(server: accepted, defaults: suite)
        await recent.checkIfDue()
        XCTAssertEqual(accepted.requestCount, 2, "A success clears the pending retry")
    }

    func testUpToDateCheckRecordsAndPersistsLastCheck() async throws {
        let suiteName = "FusionUpdateTest-\(UUID())"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let server = try await upToDateFeed()
        let updates = checkController(server: server, defaults: suite)
        XCTAssertNil(updates.lastCheck)

        let before = Date()
        await updates.checkNow()
        let recorded = try XCTUnwrap(updates.lastCheck)
        XCTAssertGreaterThanOrEqual(recorded, before)
        XCTAssertLessThanOrEqual(recorded, Date())
        XCTAssertEqual(updates.status, "Fusion is up to date.")
        XCTAssertNil(updates.readyPresentation)
        XCTAssertEqual(checkController(server: server, defaults: suite).lastCheck, recorded)
    }

    func testLegacyAttemptTimestampIsNotShownAsASuccessfulCheck() throws {
        let suiteName = "FusionUpdateTest-\(UUID())"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        suite.set(Date(), forKey: "fusion.native.updates.lastCheck")
        let root = FileManager.default.temporaryDirectory
        let updates = NativeUpdateController(feed: NativeUpdateFeed(), feedURL: nil,
            installedAppURL: root, stagingParent: root, updaterScript: nil, defaults: suite, terminate: {})
        XCTAssertNil(updates.lastCheck)
    }

    private func checkController(server: AdmissionLoopbackServer, defaults: UserDefaults,
                                 enforcesDirectFeedBinding: Bool = false) -> NativeUpdateController {
        let root = FileManager.default.temporaryDirectory
        return NativeUpdateController(feed: NativeUpdateFeed(),
            feedURL: URL(string: "http://127.0.0.1:\(server.port)/manifest"), installedAppURL: root,
            stagingParent: root, updaterScript: nil, defaults: defaults, currentBuild: 431,
            enforcesDirectFeedBinding: enforcesDirectFeedBinding, terminate: {})
    }

    private func upToDateFeed() async throws -> AdmissionLoopbackServer {
        try await AdmissionLoopbackServer(body:
            #"{"version":"0.1.399","build":431,"dmg_url":"https://example.com/update.dmg","dmg_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","dmg_size":1,"minimum_macos":"14.0","release_notes":""}"#)
    }

    func testInterruptedDownloadReportsDownloadAndCanBeRetried() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = directory.appendingPathComponent("Fusion.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        defer { _ = try? FileManager.default.trashItem(at: directory, resultingItemURL: nil) }
        let script = directory.appendingPathComponent("verify.sh")
        try "exit 0".write(to: script, atomically: true, encoding: .utf8)
        let download = try await AdmissionLoopbackServer(body: "half", declaredContentLength: 8)
        let manifest = try await AdmissionLoopbackServer(body:
            """
            {"version":"1.0.0","build":490,"dmg_url":"http://127.0.0.1:\(download.port)/dmg",
             "dmg_sha256":"\(String(repeating: "a", count: 64))","dmg_size":8,"minimum_macos":"14.0","release_notes":""}
            """)
        let suiteName = "FusionUpdateTest-\(UUID())"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let updates = NativeUpdateController(feed: NativeUpdateFeed(),
            feedURL: URL(string: "http://127.0.0.1:\(manifest.port)/manifest"), installedAppURL: app,
            stagingParent: directory, updaterScript: script, defaults: suite, currentBuild: 489, terminate: {})

        await updates.checkNow()
        XCTAssertEqual(updates.status, "The download stopped before it finished. Try again.")
        XCTAssertNil(updates.readyPresentation)
        XCTAssertNil(updates.updateProblem)
        XCTAssertNil(updates.lastCheck)
        XCTAssertFalse(updates.isChecking)
        await updates.checkNow()
        XCTAssertEqual(manifest.requestCount, 2)
        XCTAssertGreaterThanOrEqual(download.requestCount, 2)
        XCTAssertEqual(updates.status, "The download stopped before it finished. Try again.")
    }

    func testFeedFailureReportsHTTPStatusWithoutDisplayingTheResponse() async throws {
        let suiteName = "FusionUpdateTest-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let server = try await AdmissionLoopbackServer(body: "fixture response body", statusLine: "503 Service Unavailable")
        let updates = checkController(server: server, defaults: defaults)
        await updates.checkNow()
        XCTAssertEqual(updates.status, "The update server answered 503. Try again.")
        XCTAssertEqual(server.requestCount, 1)
        XCTAssertNil(updates.readyPresentation)
    }

    func testFeedTimeoutReportsTheCheckStage() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TimedOutUpdateFeed.self]
        let suiteName = "FusionUpdateTest-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let root = FileManager.default.temporaryDirectory
        let updates = NativeUpdateController(feed: NativeUpdateFeed(configuration: config),
            feedURL: URL(string: "https://updates.example.test/manifest"), installedAppURL: root,
            stagingParent: root, updaterScript: nil, defaults: defaults, terminate: {})
        await updates.checkNow()
        XCTAssertEqual(updates.status, "The update server took too long to answer. Try again.")
        XCTAssertNil(updates.readyPresentation)
    }

    func testUpdateReportsLocalStagingFailureAndThenSucceedsOnRetry() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = dir.appendingPathComponent("Fusion.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let staging = dir.appendingPathComponent("staging")
        let script = dir.appendingPathComponent("verify.sh")
        try #"[[ "$1" == --verify && "$(/bin/cat "$2/update.dmg")" == dmg ]]"#
            .write(to: script, atomically: true, encoding: .utf8)
        let download = try await AdmissionLoopbackServer(body: "dmg")
        let manifest = try await AdmissionLoopbackServer(body:
            """
            {"version":"1.2.3","build":999999,"dmg_url":"http://127.0.0.1:\(download.port)/dmg",
             "dmg_sha256":"\(String(repeating: "a", count: 64))","dmg_size":3,"minimum_macos":"14.0","release_notes":"Ready"}
            """)
        let name = "FusionUpdateTest-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let updates = NativeUpdateController(feed: NativeUpdateFeed(),
            feedURL: URL(string: "http://127.0.0.1:\(manifest.port)/manifest"),
            installedAppURL: app, stagingParent: staging, updaterScript: script, defaults: defaults, terminate: {})

        await updates.checkNow()
        XCTAssertEqual(updates.status, "Fusion couldn’t prepare its local update folder. Try again.")
        XCTAssertNil(updates.readyPresentation)
        XCTAssertEqual(download.requestCount, 0)

        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        await updates.checkNow()
        XCTAssertEqual(updates.readyPresentation?.build, 999999)
        XCTAssertNil(updates.status)
        XCTAssertEqual(manifest.requestCount, 2)
        XCTAssertEqual(download.requestCount, 1)
    }

    func testDownloadedUpdateStaysHiddenUntilVerificationSucceeds() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { _ = try? FileManager.default.trashItem(at: dir, resultingItemURL: nil) }
        let app = dir.appendingPathComponent("Fusion.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
        let script = dir.appendingPathComponent("verify.sh")
        let download = try await AdmissionLoopbackServer(body: "dmg")
        let manifest = try await AdmissionLoopbackServer(body:
            """
            {"version":"1.2.3","build":999999,"dmg_url":"http://127.0.0.1:\(download.port)/dmg",
             "dmg_sha256":"\(String(repeating: "a", count: 64))","dmg_size":3,"minimum_macos":"14.0",
             "release_notes":"Ready"}
            """)
        let suiteName = "FusionUpdateTest-\(UUID())"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let updates = NativeUpdateController(feed: NativeUpdateFeed(),
            feedURL: URL(string: "http://127.0.0.1:\(manifest.port)/manifest"),
            installedAppURL: app, stagingParent: dir, updaterScript: script, defaults: suite, terminate: {})
        try "exit 1".write(to: script, atomically: true, encoding: .utf8)
        await updates.checkNow()
        XCTAssertEqual(download.requestCount, 1)
        XCTAssertNil(updates.readyPresentation)
        XCTAssertNil(updates.lastCheck)
        XCTAssertEqual(updates.updateProblem?.message, "Fusion couldn't verify the update.")
        XCTAssertEqual(updates.updateProblem?.downloadTitle, "Download the update")

        try "exit 84".write(to: script, atomically: true, encoding: .utf8)
        await updates.checkNow()
        XCTAssertEqual(updates.updateProblem?.message, "Fusion couldn’t verify the update’s signature or notarization.")
        XCTAssertNil(updates.readyPresentation)

        try """
        [[ "$1" == --verify && "$(/bin/cat "$2/update.dmg")" == dmg ]] || exit 1
        : > "${0%/*}/verification-started"
        for attempt in {1..500}; do
          [[ -f "${0%/*}/finish-verification" ]] && exit 0
          /bin/sleep 0.01
        done
        exit 2
        """.write(to: script, atomically: true, encoding: .utf8)
        let verificationStarted = dir.appendingPathComponent("verification-started")
        let finishVerification = dir.appendingPathComponent("finish-verification")
        let before = Date()
        let checking = Task { await updates.checkNow() }
        defer { checking.cancel() }
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: verificationStarted.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: verificationStarted.path))
        XCTAssertEqual(updates.checkProgress?.label, "Verifying…")
        XCTAssertNil(updates.status, "Only starting another check clears the old failure")
        XCTAssertNil(updates.lastCheck)
        XCTAssertNil(updates.readyPresentation)
        try Data().write(to: finishVerification)
        await checking.value
        XCTAssertEqual(download.requestCount, 3)
        XCTAssertNil(updates.checkProgress)
        XCTAssertEqual(updates.readyPresentation?.title, "Fusion 1.2.3 is ready")
        let recorded = try XCTUnwrap(updates.lastCheck)
        XCTAssertGreaterThanOrEqual(recorded, before)
        XCTAssertLessThanOrEqual(recorded, Date())
        XCTAssertEqual(checkController(server: manifest, defaults: suite).lastCheck, recorded)
    }

    func testUpdateQuitRefusesUnsafeExactPreparation() async throws {
        let owner = NSObject()
        let coordinator = NativeQuitCoordinator { _, _ in XCTFail("Refused update must not enter review") }
        coordinator.register(id: UUID(), owner: owner,
            refusalReason: { "Ordinary Quit refusal" },
            prepareForUpdate: { nil },
            prepare: { XCTFail("Unsafe update preparation must not fall back"); return nil })
        XCTAssertEqual(coordinator.requestTermination(forUpdate: true,
            prepareToAccept: { XCTFail("Must not launch updater"); return false },
            reply: { _ in XCTFail("Expected synchronous refusal") }), .terminateCancel)
        XCTAssertEqual(coordinator.errorMessage, "Ordinary Quit refusal")
    }

    func testUpdateQuitWithOnlyUnsentChatDraftDrainsWithoutReview() async {
        let owner = NSObject()
        let coordinator = NativeQuitCoordinator { _, _ in XCTFail("Chat draft alone does not need update review") }
        var cancelled = false, frozen = false, drained = false
        coordinator.register(id: UUID(), owner: owner, prepare: {
            NativeQuitPreparation(hasUnsavedChanges: true, isCurrent: { true },
                freeze: { frozen = true; return true },
                cancel: { cancelled = true }, drain: { drained = true; return true })
        })
        let accepted = expectation(description: "update close accepted")
        XCTAssertEqual(coordinator.requestTermination(forUpdate: true,
            prepareToAccept: { true },
            reply: { value in XCTAssertTrue(value); accepted.fulfill() }), .terminateLater)
        await fulfillment(of: [accepted], timeout: 2)
        XCTAssertTrue(frozen)
        XCTAssertTrue(drained)
        XCTAssertFalse(cancelled)
    }

    func testDuplicateNativeQuitPreservesPendingUpdate() async throws {
        let suiteName = "FusionUpdateTest-\(UUID())"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FusionUpdateTest-\(UUID())")
        let app = root.appendingPathComponent("Fusion.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let manifest = try NativeUpdateFeed.parse(Data(#"{"version":"1.2.3","build":999999,"dmg_url":"https://example.com/update.dmg","dmg_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","dmg_size":1,"minimum_macos":"14.0","release_notes":"Ready"}"#.utf8))
        let updates = NativeUpdateController(feed: NativeUpdateFeed(), feedURL: nil,
            installedAppURL: app, stagingParent: root, updaterScript: nil, defaults: suite, terminate: {})
        let delegate = NativeApplicationDelegate()
        delegate.updateController = updates
        let owner = NSObject()
        let draining = expectation(description: "first attempt is draining")
        var finishDrain: CheckedContinuation<Bool, Never>?
        delegate.quitCoordinator.register(id: UUID(), owner: owner, prepare: {
            NativeQuitPreparation(hasUnsavedChanges: false, isCurrent: { true }, freeze: { true },
                cancel: {}, drain: {
                    await withCheckedContinuation { continuation in
                        finishDrain = continuation
                        draining.fulfill()
                    }
                })
        })
        updates.stageForTesting(manifest, in: root)
        updates.restartToUpdate()
        let rejected = expectation(description: "handoff eventually refuses")
        XCTAssertEqual(delegate.requestNativeTermination(hasBlockingDialog: { false }, reply: { accepted in
            XCTAssertFalse(accepted)
            rejected.fulfill()
        }), .terminateLater)
        await fulfillment(of: [draining], timeout: 2)
        XCTAssertEqual(delegate.requestNativeTermination(hasBlockingDialog: { false }, reply: { _ in
            XCTFail("Duplicate quit must reuse the original reply")
        }), .terminateLater)
        XCTAssertTrue(updates.isRestartPending)
        try XCTUnwrap(finishDrain).resume(returning: true)
        await fulfillment(of: [rejected], timeout: 2)
        XCTAssertFalse(updates.isRestartPending)
        XCTAssertEqual(updates.status, "Update could not start. The installed updater is unavailable.")
    }

    func testUpdaterUsesPhysicalTemporaryPaths() throws {
        let temp = try XCTUnwrap(NativeUpdateController.physicalFileURL("/tmp"))
        XCTAssertEqual(temp.path, "/private/tmp")
        XCTAssertEqual(temp.appendingPathComponent("fusion-update-fixture").path,
                       "/private/tmp/fusion-update-fixture")
    }

    func testRestartRefusesWhenTrustedScriptIsUnavailable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Fusion Update ü \(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let work = root.appendingPathComponent("work")
        let app = root.appendingPathComponent("Fusion.app")
        let installedScript = app.appendingPathComponent("Contents/Resources/Updater/script/update_candidate.sh")
        let stagedScript = work.appendingPathComponent("Updater/script/update_candidate.sh")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stagedScript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/bash\nexit 0\n".write(to: stagedScript, atomically: true, encoding: .utf8)
        let manifest = try NativeUpdateFeed.parse(Data(#"{"version":"1.2.3","build":999999,"dmg_url":"https://example.com/update.dmg","dmg_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","dmg_size":1,"minimum_macos":"14.0","release_notes":"Ready"}"#.utf8))
        let suiteName = "FusionUpdateTest-\(UUID())"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let updates = NativeUpdateController(feed: NativeUpdateFeed(), feedURL: nil,
            installedAppURL: app, stagingParent: root, updaterScript: installedScript,
            defaults: suite, terminate: {})
        updates.stageForTesting(manifest, in: work)
        updates.restartToUpdate()
        XCTAssertFalse(updates.prepareAcceptedRestart())

        let receipt = installedScript.deletingLastPathComponent().appendingPathComponent("arguments.txt")
        try FileManager.default.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
        try """
        #!/bin/bash
        [[ "$PATH" == /usr/bin:/bin:/usr/sbin:/sbin && -z "${BASH_ENV-}${ENV-}${DYLD_INSERT_LIBRARIES-}" ]] || exit 91
        printf '%s\\n' "$@" > "${0%/*}/arguments.pending"
        /bin/mv "${0%/*}/arguments.pending" "${0%/*}/arguments.txt"
        """.write(to: installedScript, atomically: true, encoding: .utf8)
        let hostileValues = [
            "PATH": "/nonexistent/fusion-updater-fixture",
            "HOME": "/nonexistent/fusion-updater-fixture",
            "TMPDIR": "/nonexistent/fusion-updater-fixture",
            "BASH_ENV": "/nonexistent/fusion-updater-fixture",
            "ENV": "/nonexistent/fusion-updater-fixture",
            "IFS": "/",
            "DYLD_INSERT_LIBRARIES": "/nonexistent/fusion-updater-fixture",
        ]
        func prepareWithHostileEnvironment() -> Bool {
            let previous = hostileValues.keys.map { key in (key, getenv(key).map { String(cString: $0) }) }
            defer {
                for (key, value) in previous {
                    if let value { setenv(key, value, 1) } else { unsetenv(key) }
                }
            }
            for (key, value) in hostileValues { setenv(key, value, 1) }
            return updates.prepareAcceptedRestart()
        }
        XCTAssertTrue(prepareWithHostileEnvironment())
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: receipt.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let arguments = try String(contentsOf: receipt, encoding: .utf8).split(separator: "\n").map(String.init)
        let target = try XCTUnwrap(suite.dictionary(forKey: NativeUpdateRestartResult.targetKey))
        let attempt = try XCTUnwrap(target["attempt"] as? String)
        XCTAssertEqual(UUID(uuidString: attempt)?.uuidString.lowercased(), attempt)
        XCTAssertEqual(arguments, ["--apply", work.path, "1.2.3", "999999",
                                   String(ProcessInfo.processInfo.processIdentifier), attempt])
        let relaunched = NativeUpdateController(feed: NativeUpdateFeed(), feedURL: nil,
            installedAppURL: app, stagingParent: root, updaterScript: installedScript, defaults: suite,
            currentBuild: 999999, currentVersion: "1.2.3", terminate: {})
        XCTAssertEqual(relaunched.takeInstalledUpdateNotice(), "Updated to 1.2.3 (999999)")
        XCTAssertNil(relaunched.takeInstalledUpdateNotice())
        XCTAssertNil(relaunched.updateProblem)
        XCTAssertNil(suite.dictionary(forKey: NativeUpdateRestartResult.targetKey))
    }

    func testRejectedRestartKeepsStageAndCannotLaunchHandoff() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FusionUpdateTest-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Fusion.app")
        let handoff = root.appendingPathComponent("work/Updater/script/update_candidate.sh")
        let marker = root.appendingPathComponent("launched")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: handoff.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/bash\ntouch '\(marker.path)'\n".write(to: handoff, atomically: true, encoding: .utf8)
        let manifest = try NativeUpdateFeed.parse(Data(#"{"version":"1.2.3","build":999999,"dmg_url":"https://example.com/update.dmg","dmg_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","dmg_size":1,"minimum_macos":"14.0","release_notes":"Ready"}"#.utf8))
        let suiteName = "FusionUpdateTest-\(UUID())"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        var terminationRequests = 0
        let updates = NativeUpdateController(feed: NativeUpdateFeed(), feedURL: nil,
            installedAppURL: app, stagingParent: root, updaterScript: handoff,
            defaults: suite, terminate: { terminationRequests += 1 })
        updates.stageForTesting(manifest, in: handoff.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())

        let delegate = NativeApplicationDelegate()
        let blocked = NSObject()
        delegate.updateController = updates
        delegate.quitCoordinator.register(id: UUID(), owner: blocked, prepare: { nil })
        updates.restartToUpdate()
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateCancel)
        XCTAssertFalse(updates.isRestartPending)
        XCTAssertEqual(updates.readyVersion, "1.2.3")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        let owner = NSObject()
        var decision: ((NativeQuitDecision) -> Void)?
        let deferred = NativeQuitCoordinator { _, callback in decision = callback }
        deferred.register(id: UUID(), owner: owner, prepare: {
            NativeQuitPreparation(hasUnsavedChanges: true, isCurrent: { true }, freeze: { true },
                cancel: {}, drain: { true })
        })
        updates.restartToUpdate()
        XCTAssertTrue(updates.isRestartPending)
        let cancelled = expectation(description: "cancelled Quit reply")
        XCTAssertEqual(deferred.requestTermination(prepareToAccept: {
            updates.prepareAcceptedRestart()
        }, reply: { accepted in
            XCTAssertFalse(accepted)
            updates.terminationWasRejected()
            cancelled.fulfill()
        }), .terminateLater)
        for _ in 0..<20 where decision == nil { await Task.yield() }
        try XCTUnwrap(decision)(.cancel)
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertFalse(updates.isRestartPending)
        XCTAssertEqual(updates.readyVersion, "1.2.3")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertEqual(terminationRequests, 2)

        try FileManager.default.removeItem(at: handoff)
        updates.restartToUpdate()
        let failed = expectation(description: "failed handoff reply")
        let accepting = NativeQuitCoordinator { _, _ in XCTFail("No review expected") }
        XCTAssertEqual(accepting.requestTermination(prepareToAccept: {
            updates.prepareAcceptedRestart()
        }, reply: { accepted in
            XCTAssertFalse(accepted)
            updates.terminationWasRejected()
            failed.fulfill()
        }), .terminateLater)
        await fulfillment(of: [failed], timeout: 2)
        XCTAssertEqual(accepting.state, .idle)
        XCTAssertEqual(updates.readyVersion, "1.2.3")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
}


private final class TimedOutUpdateFeed: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "updates.example.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.timedOut)) }
    override func stopLoading() {}
}
