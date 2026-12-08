import XCTest
@testable import FusionMac

@MainActor final class NativeSubscriptionStartupRestorerTests: XCTestCase {
    func testMissingNamespacesSkipBothVendorFactories() async throws {
        let unused = URL(fileURLWithPath: "/private/tmp/fusion-startup-\(UUID().uuidString)")
        let codex = NativeCodexSubscriptionStore(factory: {
            XCTFail("Automatic restore prepared Codex without an account namespace")
            throw CocoaError(.fileNoSuchFile)
        }, openBrowser: { _ in XCTFail("Unexpected browser"); return false }, savedAccountDirectory: unused)
        let claude = NativeClaudeSubscriptionStore(factory: {
            XCTFail("Automatic restore prepared Claude without an account namespace")
            throw CocoaError(.fileNoSuchFile)
        }, openBrowser: { _ in XCTFail("Unexpected browser"); return false }, savedAccountDirectory: unused)
        let restoredLegacy = try await codex.restoreAccountForMigration()
        XCTAssertFalse(restoredLegacy)
        codex.reconnectSavedAccount()
        claude.reconnectSavedAccount()
        XCTAssertEqual(codex.state, .disconnected)
        XCTAssertEqual(claude.state, .disconnected)
    }

    func testExistingNamespaceStillRequiresVerification() throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-startup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(NativeSubscriptionStartupRestorer.mayHaveSavedAccount(in: root))
    }

    func testNewWindowDoesNotUndoDisconnectButFreshAppCanRestore() {
        let startup = NativeSubscriptionStartupRestorer()
        var codexConnected = false
        var claudeConnected = false
        var attempts = 0
        let restore = {
            startup.restoreOnce(
                codex: { codexConnected = true; attempts += 1 },
                claude: { claudeConnected = true; attempts += 1 }
            )
        }
        restore()
        XCTAssertTrue(codexConnected)
        XCTAssertTrue(claudeConnected)
        XCTAssertEqual(attempts, 2)

        // The user disconnects, then opens or restores another workspace window.
        codexConnected = false
        claudeConnected = false
        restore()
        XCTAssertFalse(codexConnected)
        XCTAssertFalse(claudeConnected)
        XCTAssertEqual(attempts, 2)

        NativeSubscriptionStartupRestorer().restoreOnce(
            codex: { codexConnected = true },
            claude: { claudeConnected = true }
        )
        XCTAssertTrue(codexConnected)
        XCTAssertTrue(claudeConnected)
    }

    func testRestorationIsClaimedBeforeCallbacksRun() {
        let startup = NativeSubscriptionStartupRestorer()
        var callbacks = 0
        startup.restoreOnce(codex: {
            callbacks += 1
            startup.restoreOnce(codex: { XCTFail("Reentrant restoration") }, claude: { XCTFail("Reentrant restoration") })
        }, claude: { callbacks += 1 })
        XCTAssertEqual(callbacks, 2)
    }
}
