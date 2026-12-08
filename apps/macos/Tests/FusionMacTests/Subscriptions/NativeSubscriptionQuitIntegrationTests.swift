import AppKit
import XCTest
@testable import FusionMac

@MainActor
final class NativeSubscriptionQuitIntegrationTests: XCTestCase {
    func testClaudeAccountParticipantCanRefuseQuitAlongsideCodex() throws {
        let delegate = NativeApplicationDelegate()
        let codex = NativeCodexSubscriptionStore()
        let claude = NativeClaudeSubscriptionStore()
        delegate.bindSubscriptions(codex)
        delegate.bindClaudeSubscription(claude)
        let held = try XCTUnwrap(claude.prepareForNativeQuit())
        XCTAssertTrue(held.freeze())
        defer { held.cancel() }

        // A store already participating in another quit cannot admit a second
        // preparation. If Claude were missing from app registration this would
        // incorrectly accept the clean Codex-only participant set.
        XCTAssertEqual(delegate.quitCoordinator.requestTermination { _ in XCTFail("Quit must refuse synchronously") }, .terminateCancel)
        XCTAssertEqual(delegate.quitCoordinator.errorMessage,
            "The Claude connection is already preparing to close. Wait for that Quit attempt to finish or cancel it, then try again.")
        XCTAssertFalse(codex.isConnected)
        XCTAssertFalse(claude.isConnected)
    }

    func testBindingClaudeDoesNotReplaceCodexQuitParticipant() throws {
        let delegate = NativeApplicationDelegate()
        let codex = NativeCodexSubscriptionStore()
        let claude = NativeClaudeSubscriptionStore()
        delegate.bindSubscriptions(codex)
        delegate.bindClaudeSubscription(claude)
        delegate.bindClaudeSubscription(claude) // Repeated scene binding is inert.
        let held = try XCTUnwrap(codex.prepareForNativeQuit())
        XCTAssertTrue(held.freeze())
        defer { held.cancel() }

        XCTAssertEqual(delegate.quitCoordinator.requestTermination { _ in XCTFail("Quit must refuse synchronously") }, .terminateCancel)
        XCTAssertEqual(delegate.quitCoordinator.errorMessage,
            "The Codex connection is already preparing to close. Wait for that Quit attempt to finish or cancel it, then try again.")
        XCTAssertFalse(codex.isConnected)
        XCTAssertFalse(claude.isConnected)
    }
}
