import Foundation
import XCTest
@testable import FusionMac

@MainActor final class NativeCodexModelFallbackTests: XCTestCase {
    func testUnknownSavedModelUsesRealDefaultInOnlyTheAffectedChat() async throws {
        let fixture = try await FallbackFixture.make()
        let before = try XCTUnwrap(fixture.selection.choices(for: fixture.chat))
        let sibling = fixture.selection.choices(for: fixture.sibling)
        let defaults = fixture.selection.choices(for: nil)
        let message = try fixture.replace()
        XCTAssertEqual(message, "Using GPT-6.2 Sol because the saved model is no longer available.")
        XCTAssertEqual(fixture.selection.choice(for: fixture.chat)?.modelID, "gpt-6.2-sol")
        XCTAssertEqual(fixture.selection.effectiveCodexConnection(for: fixture.chat), fixture.reference)
        XCTAssertNil(fixture.selection.reasoningEffort(for: fixture.chat))
        XCTAssertNotEqual(fixture.selection.choices(for: fixture.chat)?.revision, before.revision)
        XCTAssertEqual(fixture.selection.choices(for: fixture.sibling), sibling)
        XCTAssertEqual(fixture.selection.choices(for: nil), defaults)
        XCTAssertNil(try fixture.replace(), "Repeated catalog observation must not repeat the notice or change the choice")
        await fixture.store.disconnect()
    }

    func testListedSavedModelDoesNotFallBack() async throws {
        let fixture = try await FallbackFixture.make(saved: "gpt-6-luna")
        let before = fixture.selection.choices(for: fixture.chat)
        XCTAssertNil(try fixture.replace())
        XCTAssertEqual(fixture.selection.choices(for: fixture.chat), before)
        await fixture.store.disconnect()
    }

    func testMissingFailedOrStaleCatalogCannotChooseDefault() async throws {
        for blocked in ["project-missing", "account-failed", "stale-generation", "empty-project", "no-default", "different-wire"] {
            let fixture = try await FallbackFixture.make(blocked: blocked)
            let before = fixture.selection.choices(for: fixture.chat)
            XCTAssertNil(try fixture.replace(), blocked)
            XCTAssertEqual(fixture.selection.choices(for: fixture.chat), before, blocked)
            await fixture.store.disconnect()
        }
    }
}

@MainActor private final class FallbackFixture {
    let base: PerChatSelectionFixture
    var selection: NativeChatModelSelectionStore { base.selection }
    var chat: NativeChatModelSelectionKey { base.key(base.a) }
    var sibling: NativeChatModelSelectionKey { base.key(base.b) }
    let store: NativeCodexSubscriptionStore
    let registration: UUID
    var reference: NativeCodexConnectionReference { .chatGPTRegistration(registration) }
    init(base: PerChatSelectionFixture, store: NativeCodexSubscriptionStore, registration: UUID) {
        self.base = base; self.store = store; self.registration = registration
    }
    static func make(saved: String = "unknown-saved-model", blocked: String? = nil) async throws -> FallbackFixture {
        let base = try await PerChatSelectionFixture.make()
        try base.selection.initializeLibrary(base.library)
        let registration = UUID()
        let project = try NativeCodexModel.parse(NativeCodex174CatalogFixture.data).filter { !$0.isHidden }
        let account = project.map { NativeCodexModel(id: $0.id, displayName: $0.displayName,
            model: blocked == "different-wire" && $0.isDefault ? "different-wire" : $0.model,
            reasoningEfforts: $0.reasoningEfforts, defaultReasoningEffort: $0.defaultReasoningEffort) }
        let fake = FakeAccountClient(existing: true)
        await fake.setModels(account)
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false },
            usesChatGPTAccount: true, projectCatalogLoader: {
                if blocked == "project-missing" { throw NativeCodexTransportError.timedOut }
                if blocked == "empty-project" { return [] }
                if blocked == "no-default" { return project.filter { !$0.isDefault } }
                return project
            })
        store.reconnectSavedAccount()
        try await settle { store.hasLoadedModels && !store.loadingModels }
        base.selection.bindChatGPTConnections(registered: { $0 == registration }, generation: { id in
            guard id == registration, let raw = store.chatAdmissionID else { return nil }
            return UUID(uuidString: raw)
        })
        let fixture = FallbackFixture(base: base, store: store, registration: registration)
        let generation = try XCTUnwrap(store.chatAdmissionID.flatMap(UUID.init(uuidString:)))
        try base.selection.updateCatalog([.init(id: saved, displayName: saved,
            reasoningEfforts: [.init(effort: "high", description: "fixture")])],
            for: .codex, routeID: generation, codexConnection: fixture.reference)
        try base.selection.selectCodexConnection(fixture.reference, for: fixture.chat)
        try base.selection.selectModel(saved, local: base.local, chat: fixture.chat)
        try base.selection.setReasoningEffort("high", for: fixture.chat)
        try base.selection.updateCatalog(store.models.map { .init(id: $0.id, displayName: $0.displayName,
            supportsVision: $0.supportsImageInput, reasoningEfforts: $0.reasoningEfforts,
            defaultReasoningEffort: $0.defaultReasoningEffort, isHidden: $0.isHidden) },
            for: .codex, routeID: generation, codexConnection: fixture.reference)
        if blocked == "account-failed" {
            await fake.setModelFailure(true); store.loadModels()
            try await settle { !store.loadingModels }
        }
        if blocked == "stale-generation" {
            base.selection.bindChatGPTConnections(registered: { $0 == registration }, generation: { _ in UUID() })
        }
        return fixture
    }
    func replace() throws -> String? {
        try selection.replaceUnavailableCodexModel(local: base.local, chat: chat, connection: reference,
            subscription: store, hasProjectReadAccess: true)
    }
    static func settle(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NativeCodexTransportError.timedOut }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}
