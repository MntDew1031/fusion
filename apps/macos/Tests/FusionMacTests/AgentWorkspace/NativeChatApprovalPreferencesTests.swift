import Foundation
import FusionCore
import Observation
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatApprovalPreferencesTests: XCTestCase {
    func testNewChatsHaveNoOverrideEvenWhenGlobalFullAccessIsStored() throws {
        try withDefaults { defaults in
            defaults.set("projectFullAccess", forKey: NativeAgentApprovalSettings.storageKey)
            let store = NativeChatApprovalPreferences(defaults: defaults)
            let key = chat(ownerID: LocalProfileID(), threadID: UUID())

            XCTAssertNil(store.selection(for: key))
        }
    }

    func testUnavailableFullAccessCannotBeSelectedOrLoaded() throws {
        try withDefaults { defaults in
            let key = chat(ownerID: LocalProfileID(), threadID: UUID())
            let store = NativeChatApprovalPreferences(defaults: defaults)
            store.select(.fullAccess, for: key)
            XCTAssertNil(store.selection(for: key))

            defaults.set("fullAccessV2", forKey: "fusion.native.chatApprovalMode.v1.\(key.owner).\(key.thread)")
            XCTAssertNil(NativeChatApprovalPreferences(defaults: defaults).selection(for: key))
        }
    }

    func testSelectionsRoundTripByOwnerAndThread() throws {
        try withDefaults { defaults in
            let ownerID = LocalProfileID()
            let threadID = UUID()
            let first = chat(ownerID: ownerID, threadID: threadID)
            let sibling = chat(ownerID: ownerID, threadID: UUID())
            let otherOwner = chat(ownerID: LocalProfileID(), threadID: threadID)
            let store = NativeChatApprovalPreferences(defaults: defaults)

            store.select(.approveForMe, for: first)
            store.select(.askForApproval, for: sibling)

            let restored = NativeChatApprovalPreferences(defaults: defaults)
            XCTAssertEqual(restored.selection(for: chat(ownerID: ownerID, threadID: threadID)), .approveForMe)
            XCTAssertEqual(restored.selection(for: sibling), .askForApproval)
            XCTAssertNil(restored.selection(for: otherOwner))
        }
    }

    func testVolatileSelectionDoesNotPersistAsDurableChat() throws {
        try withDefaults { defaults in
            let ownerID = LocalProfileID()
            let threadID = UUID()
            let volatile = chat(ownerID: ownerID, threadID: threadID, isVolatile: true)
            let durable = chat(ownerID: ownerID, threadID: threadID)
            let store = NativeChatApprovalPreferences(defaults: defaults)

            store.select(.approveForMe, for: volatile)
            XCTAssertEqual(store.selection(for: volatile), .approveForMe)
            XCTAssertNil(store.selection(for: durable))

            let restored = NativeChatApprovalPreferences(defaults: defaults)
            XCTAssertNil(restored.selection(for: volatile))
            XCTAssertNil(restored.selection(for: durable))
        }
    }

    func testSelectionIsObservable() {
        let store = NativeChatApprovalPreferences()
        let key = chat(ownerID: LocalProfileID(), threadID: UUID())
        var changed = false
        withObservationTracking {
            _ = store.selection(for: key)
        } onChange: {
            changed = true
        }

        store.select(.approveForMe, for: key)
        XCTAssertTrue(changed)
        XCTAssertEqual(store.selection(for: key), .approveForMe)
    }

    func testConfirmedFullAccessSurvivesFreshStoreForOnlyTheSameDurableChat() throws {
        try withDefaults { defaults in
            let key = chat(ownerID: LocalProfileID(), threadID: UUID())
            NativeChatApprovalPreferences(defaults: defaults).confirmFullAccess(for: key)

            let restored = NativeChatApprovalPreferences(defaults: defaults)
            let sameChat = chat(ownerID: key.ownerID, threadID: key.threadID)
            XCTAssertEqual(restored.selection(for: sameChat), .fullAccess)
            XCTAssertTrue(restored.hasConfirmedFullAccess(for: sameChat))
            for other in [chat(ownerID: key.ownerID, threadID: UUID()),
                          chat(ownerID: LocalProfileID(), threadID: key.threadID)] {
                XCTAssertNil(restored.selection(for: other))
                XCTAssertFalse(restored.hasConfirmedFullAccess(for: other))
            }
            restored.select(.askForApproval, for: sameChat)
            let reopened = NativeChatApprovalPreferences(defaults: defaults)
            XCTAssertEqual(reopened.selection(for: sameChat), .askForApproval)
            XCTAssertTrue(reopened.hasConfirmedFullAccess(for: sameChat))
            reopened.select(.fullAccess, for: sameChat)
            XCTAssertEqual(NativeChatApprovalPreferences(defaults: defaults).selection(for: sameChat), .fullAccess)
        }
    }

    func testLegacyChatFullAccessMigratesToApproveEvenWithAStoredConfirmation() throws {
        try withDefaults { defaults in
            let key = chat(ownerID: LocalProfileID(), threadID: UUID())
            let selectionKey = "fusion.native.chatApprovalMode.v1.\(key.owner).\(key.thread)"
            defaults.set("fullAccess", forKey: selectionKey)
            XCTAssertEqual(NativeChatApprovalPreferences(defaults: defaults).selection(for: key), .approveForMe)
            defaults.set(true, forKey: "fusion.native.chatFullAccessConfirmed.v1.\(key.owner).\(key.thread)")
            XCTAssertEqual(NativeChatApprovalPreferences(defaults: defaults).selection(for: key), .approveForMe)
            XCTAssertEqual(defaults.string(forKey: selectionKey), "fullAccess")
        }
    }

    func testVolatileFullAccessConfirmationNeverBecomesDurable() throws {
        try withDefaults { defaults in
            let key = chat(ownerID: LocalProfileID(), threadID: UUID(), isVolatile: true)
            let durable = chat(ownerID: key.ownerID, threadID: key.threadID)
            let store = NativeChatApprovalPreferences(defaults: defaults)
            store.confirmFullAccess(for: key)
            XCTAssertEqual(store.selection(for: key), .fullAccess)
            XCTAssertFalse(store.hasConfirmedFullAccess(for: durable))
            let restored = NativeChatApprovalPreferences(defaults: defaults)
            XCTAssertNil(restored.selection(for: key))
            XCTAssertNil(restored.selection(for: durable))
            XCTAssertFalse(restored.hasConfirmedFullAccess(for: key))
            XCTAssertFalse(restored.hasConfirmedFullAccess(for: durable))
        }
    }

    private func chat(ownerID: LocalProfileID, threadID: UUID, isVolatile: Bool = false) -> NativeChatModelSelectionKey {
        NativeChatModelSelectionKey(ownerID: ownerID, threadID: threadID, isVolatile: isVolatile)
    }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suiteName = "FusionMacTests.NativeChatApprovalPreferences." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        try body(defaults)
    }
}
