import Darwin
import XCTest
@testable import FusionMac

@MainActor
final class NativeUpdateRestartResultTests: XCTestCase {
    func testReadOnlyInstallOrParentOffersDownloadBeforeStaging() async throws {
        let download = try await AdmissionLoopbackServer(body: "fixture")
        let manifest = try await AdmissionLoopbackServer(body: manifestJSON(dmg: "http://127.0.0.1:\(download.port)/dmg"))
        let fixture = try Fixture()
        defer { fixture.trash() }
        for locked in [fixture.app, fixture.app.deletingLastPathComponent()] {
            XCTAssertEqual(chmod(locked.path, 0o555), 0)
            let update = fixture.controller(feedURL: URL(string: "http://127.0.0.1:\(manifest.port)/manifest"),
                                            terminate: { XCTFail("Should stay open") })
            await update.checkNow()
            XCTAssertNil(update.readyPresentation)
            XCTAssertFalse(update.canRestartToUpdate)
            XCTAssertEqual(update.updateProblem?.message,
                           "Fusion can't update itself on this Mac (no permission to replace the app).")
            XCTAssertEqual(update.updateProblem?.downloadTitle, "Download the update")
            XCTAssertEqual(update.updateProblem?.downloadURL?.absoluteString, releaseDMG)
            update.restartToUpdate()
            XCTAssertEqual(chmod(locked.path, 0o700), 0)
        }
        XCTAssertEqual(download.requestCount, 0)
    }

    func testDeletePermissionIsRecheckedAfterQuitDrains() throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        var quitRequests = 0
        let update = fixture.controller(terminate: { quitRequests += 1 })
        update.stageForTesting(try NativeUpdateFeed.parse(Data(manifestJSON().utf8)), in: fixture.work)
        update.restartToUpdate()
        XCTAssertEqual(quitRequests, 1)
        XCTAssertTrue(update.isRestartPending)
        try changeACL("+a", on: fixture.app)
        defer { try? changeACL("-a", on: fixture.app) }
        XCTAssertTrue(FileManager.default.isWritableFile(atPath: fixture.app.path))
        XCTAssertFalse(update.prepareAcceptedRestart())
        update.terminationWasRejected()
        XCTAssertFalse(update.isRestartPending)
        XCTAssertNil(update.readyPresentation)
        XCTAssertNil(fixture.defaults.dictionary(forKey: NativeUpdateRestartResult.targetKey))
        XCTAssertEqual(update.updateProblem?.downloadURL?.absoluteString, releaseDMG)
    }

    func testInstallParentMayBeProtectedFromDeletion() {
        XCTAssertFalse(NativeUpdateController.hasBlockingReplacementFlags(app: 0, parent: UInt32(SF_NOUNLINK)))
        XCTAssertTrue(NativeUpdateController.hasBlockingReplacementFlags(app: UInt32(SF_NOUNLINK), parent: 0))
        XCTAssertTrue(NativeUpdateController.hasBlockingReplacementFlags(app: 0, parent: UInt32(UF_IMMUTABLE)))
    }

    func testParentDeleteChildACLBlocksReplacement() throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let parent = fixture.app.deletingLastPathComponent()
        try changeACL("+a", on: parent, acl: "everyone deny delete_child")
        defer { try? changeACL("-a", on: parent, acl: "everyone deny delete_child") }
        XCTAssertTrue(FileManager.default.isWritableFile(atPath: parent.path))
        XCTAssertEqual(NativeUpdateController.replacementIssue(at: fixture.app), .permission)
    }

    func testTranslocatedOrUnexpectedInstallPathDoesNotOfferRestart() throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        XCTAssertNil(NativeUpdateController.replacementIssue(at: fixture.app, requiredPath: fixture.app.path))
        XCTAssertEqual(NativeUpdateController.replacementIssue(at: fixture.app,
            requiredPath: fixture.root.appendingPathComponent("Different/Fusion.app").path), .location)
        let translocated = fixture.root.appendingPathComponent("AppTranslocation/fixture/d/Fusion.app")
        XCTAssertEqual(NativeUpdateController.replacementIssue(at: translocated), .quarantine)
        let update = fixture.controller(installedApp: translocated, terminate: { XCTFail("Should stay open") })
        update.stageForTesting(try NativeUpdateFeed.parse(Data(manifestJSON().utf8)), in: fixture.work)
        update.restartToUpdate()
        XCTAssertNil(update.readyPresentation)
        XCTAssertEqual(update.updateProblem?.message,
                       "macOS opened Fusion from a temporary location. Open it from Applications to update.")
    }

    func testReadOnlyProfileLogsPreventRestart() throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let logs = fixture.profile.appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: false)
        XCTAssertTrue(NativeUpdateRestartResult.canPrepare(in: fixture.profile))
        XCTAssertEqual(chmod(logs.path, 0o555), 0)
        defer { XCTAssertEqual(chmod(logs.path, 0o700), 0) }
        let update = fixture.controller(terminate: { XCTFail("Should stay open") })
        update.stageForTesting(try NativeUpdateFeed.parse(Data(manifestJSON().utf8)), in: fixture.work)
        update.restartToUpdate()
        XCTAssertNil(update.readyPresentation)
        XCTAssertEqual(update.updateProblem?.message, "Fusion couldn't prepare its local update files.")
        XCTAssertEqual(update.updateProblem?.downloadURL?.absoluteString, releaseDMG)
    }

    func testOldBuildRelaunchShowsTypedReasonAndDownload() async throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let messages = [
            ("permission", "Fusion no longer has permission to replace the app"),
            ("location", "Fusion was opened from a different install location"),
            ("quarantine", "macOS opened Fusion from a temporary location"),
            ("signature", "the app's signature or notarization could not be verified"),
            ("staged", "the verified update files were missing or changed"),
            ("running", "Fusion did not finish quitting"),
            ("profile", "Fusion could not prepare its local update files"),
            ("replacement", "macOS could not replace the app"),
            ("relaunch", "macOS could not reopen the updated app"),
            ("unknown", "the updater did not finish")
        ]
        for (code, explanation) in messages {
            let result = fixture.recordTarget()
            try fixture.writeResult("\(code)\n", at: result)
            let update = fixture.controller()
            await update.checkNow()
            XCTAssertNil(update.takeInstalledUpdateNotice())
            XCTAssertEqual(update.updateProblem?.message, "Update to 1.0.0 didn't install: \(explanation).")
            XCTAssertEqual(update.updateProblem?.downloadTitle, "Download it instead")
            XCTAssertEqual(update.updateProblem?.downloadURL?.absoluteString, releaseDMG)
            XCTAssertNil(fixture.controller().updateProblem)
        }
    }

    func testPreferencesTimeoutOffersRetryWhenRestartTargetWasNeverSaved() throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let marker = fixture.profile.appendingPathComponent("update-preferences-retry.txt")
        try fixture.writeResult(UUID().uuidString.lowercased() + "\n", at: marker)

        let problem = fixture.controller().updateProblem
        XCTAssertEqual(problem?.message, "Fusion couldn't finish preparing the update. Try again.")
        XCTAssertNil(problem?.downloadURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertNil(fixture.controller().updateProblem)
    }

    func testPreferencesTimeoutForPersistedRestartTargetOffersRetry() throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        try fixture.writeResult("preferencesPending\n", at: fixture.recordTarget())

        let problem = fixture.controller().updateProblem
        XCTAssertEqual(problem?.message, "Fusion couldn't finish preparing the update. Try again.")
        XCTAssertNil(problem?.downloadURL)
        XCTAssertNil(fixture.controller().updateProblem)
    }

    func testRestartProblemLinksToTheBoundBetaAssetAndOmitsDeveloperLink() throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        for (track, expected) in [
            ("beta", "https://github.com/MntDew1031/fusion/releases/download/fusion-beta-1.0.0-482/Fusion-1.0.0.dmg"),
            ("stable", releaseDMG), ("developer", nil), ("damaged", nil)
        ] {
            var target: [String: Any] = ["version": "1.0.0", "build": 482]
            target["downloadTrack"] = track
            fixture.defaults.set(target, forKey: NativeUpdateRestartResult.targetKey)
            let update = fixture.controller()
            XCTAssertNotNil(update.updateProblem)
            XCTAssertEqual(update.updateProblem?.downloadURL?.absoluteString, expected)
        }
    }

    func testUnsafeMissingAndLegacyResultsUsePlainFallback() throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let fallback = "Update to 1.0.0 didn't install: the updater did not finish."
        let wrongAttempt = fixture.recordTarget()
        try fixture.writeResult("permission\n", at: wrongAttempt)
        _ = fixture.recordTarget()
        XCTAssertEqual(fixture.controller().updateProblem?.message, fallback)

        try FileManager.default.createSymbolicLink(at: fixture.recordTarget(), withDestinationURL: wrongAttempt)
        XCTAssertEqual(fixture.controller().updateProblem?.message, fallback)

        let wrongMode = fixture.recordTarget()
        try fixture.writeResult("relaunch\n", at: wrongMode)
        XCTAssertEqual(chmod(wrongMode.path, 0o644), 0)
        XCTAssertEqual(fixture.controller().updateProblem?.message, fallback)

        try fixture.writeResult(String(repeating: "running", count: 30), at: fixture.recordTarget())
        XCTAssertEqual(fixture.controller().updateProblem?.message, fallback)
        try fixture.writeResult("/tmp/private-fixture\n", at: fixture.recordTarget())
        XCTAssertEqual(fixture.controller().updateProblem?.message, fallback)

        fixture.defaults.set(["version": "1.0.0", "build": 482], forKey: NativeUpdateRestartResult.targetKey)
        XCTAssertEqual(fixture.controller().updateProblem?.message, fallback)
    }

    private let releaseDMG = "https://github.com/MntDew1031/fusion/releases/download/fusion-1.0.0-482/Fusion-1.0.0.dmg"

    private func manifestJSON(dmg: String = "https://example.invalid/Fusion-1.0.0.dmg") -> String {
        """
        {"version":"1.0.0","build":482,"dmg_url":"\(dmg)",
         "dmg_sha256":"\(String(repeating: "a", count: 64))","dmg_size":7,
         "minimum_macos":"14.0","release_notes":"Fixture"}
        """
    }

    private func changeACL(_ option: String, on target: URL, acl: String = "everyone deny delete") throws {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/chmod")
        process.arguments = [option, acl, target.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    @MainActor
    private struct Fixture {
        let root: URL
        let app: URL
        let profile: URL
        let work: URL
        let suite = "FusionUpdateRestartTest-\(UUID())"
        let defaults: UserDefaults

        init() throws {
            let fixtureRoot = ProcessInfo.processInfo.environment["FUSION_UPDATE_RESTART_TEST_TMP"]
                ?? NSTemporaryDirectory()
            let temp = try XCTUnwrap(NativeUpdateController.physicalFileURL(fixtureRoot))
            root = temp.appendingPathComponent("FusionUpdateRestart-\(UUID())")
            app = root.appendingPathComponent("Applications/Fusion.app")
            profile = root.appendingPathComponent("Profile")
            work = root.appendingPathComponent("Work")
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            for dir in [root, app.deletingLastPathComponent(), app, profile, work] {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                         attributes: [.posixPermissions: 0o700])
            }
        }

        func recordTarget() -> URL {
            let attempt = UUID().uuidString.lowercased()
            defaults.set(["version": "1.0.0", "build": 482, "attempt": attempt],
                         forKey: NativeUpdateRestartResult.targetKey)
            return profile.appendingPathComponent("update-result-\(attempt).txt")
        }

        func writeResult(_ contents: String, at url: URL) throws {
            try Data(contents.utf8).write(to: url, options: .withoutOverwriting)
            XCTAssertEqual(chmod(url.path, 0o600), 0)
        }

        func controller(feedURL: URL? = nil, installedApp: URL? = nil,
                        terminate: @escaping @MainActor () -> Void = {}) -> NativeUpdateController {
            NativeUpdateController(feed: NativeUpdateFeed(), feedURL: feedURL,
                installedAppURL: installedApp ?? app, stagingParent: root,
                updaterScript: nil, defaults: defaults, currentBuild: 481,
                resultProfile: profile, currentVersion: "1.0.0", terminate: terminate)
        }

        func trash() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.trashItem(at: root, resultingItemURL: nil)
        }
    }
}
