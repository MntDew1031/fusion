import Foundation
import FusionCore
import Observation
import os
import XCTest
@testable import FusionMac

@MainActor final class NativeChatGPTCatalogObservationTests: XCTestCase {
    func testIdenticalCurrentCatalogReadDoesNotInvalidateItsOwnObserver() async throws {
        let generation = UUID()
        let (selection, local, registration) = try await fixture(generation: { generation })
        let reference = NativeCodexConnectionReference.chatGPTRegistration(registration)
        let models = [NativeChatModelOption(id: "fixture", displayName: "Fixture")]
        try selection.updateCatalog(models, for: .codex, routeID: generation, codexConnection: reference)
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            XCTAssertEqual(selection.currentCatalog(for: .codex, local: local, codexConnection: reference), models)
        } onChange: { changed.withLock { $0 = true } }
        // Workspace configuration validation refreshes the same observed catalog.
        try selection.updateCatalog(models, for: .codex, routeID: generation, codexConnection: reference)
        XCTAssertFalse(changed.withLock { $0 }, "An unchanged configuration read must not cancel archive preparation")
    }

    func testByteDistinctModelAndGenerationChangesStillInvalidateObservation() async throws {
        var generation = UUID()
        let (selection, local, registration) = try await fixture(generation: { generation })
        let reference = NativeCodexConnectionReference.chatGPTRegistration(registration)
        let decomposed = [NativeChatModelOption(id: "Cafe\u{301}", displayName: "Fixture")]
        let composed = [NativeChatModelOption(id: "Café", displayName: "Fixture")]
        try selection.updateCatalog(decomposed, for: .codex, routeID: generation, codexConnection: reference)
        let modelChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = selection.currentCatalog(for: .codex, local: local, codexConnection: reference)
        } onChange: { modelChanged.withLock { $0 = true } }
        try selection.updateCatalog(composed, for: .codex, routeID: generation, codexConnection: reference)
        XCTAssertTrue(modelChanged.withLock { $0 })
        XCTAssertEqual(selection.currentCatalog(for: .codex, local: local, codexConnection: reference)?.first?.wireID,
                       Data("Café".utf8))
        let routeChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = selection.currentCatalog(for: .codex, local: local, codexConnection: reference)
        } onChange: { routeChanged.withLock { $0 = true } }
        let oldGeneration = generation
        generation = UUID()
        XCTAssertThrowsError(try selection.updateCatalog(composed, for: .codex,
            routeID: oldGeneration, codexConnection: reference))
        XCTAssertFalse(routeChanged.withLock { $0 }, "A stale response cannot publish a catalog")
        try selection.updateCatalog(composed, for: .codex, routeID: generation, codexConnection: reference)
        XCTAssertTrue(routeChanged.withLock { $0 })
    }

    func testClearingARealCatalogErrorStillInvalidatesObservation() async throws {
        let generation = UUID()
        let (selection, local, registration) = try await fixture(generation: { generation })
        let reference = NativeCodexConnectionReference.chatGPTRegistration(registration)
        let models = [NativeChatModelOption(id: "fixture", displayName: "Fixture")]
        try selection.updateCatalog(models, for: .codex, routeID: generation, codexConnection: reference)
        selection.catalogFailed(.codex, message: "Synthetic catalog failure", codexConnection: reference, routeID: generation)
        XCTAssertNotNil(selection.currentCatalogError(for: .codex, local: local, codexConnection: reference))
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = selection.currentCatalog(for: .codex, local: local, codexConnection: reference)
            _ = selection.currentCatalogError(for: .codex, local: local, codexConnection: reference)
        } onChange: { changed.withLock { $0 = true } }
        try selection.updateCatalog(models, for: .codex, routeID: generation, codexConnection: reference)
        XCTAssertTrue(changed.withLock { $0 })
        XCTAssertNil(selection.currentCatalogError(for: .codex, local: local, codexConnection: reference))
        XCTAssertEqual(selection.currentCatalog(for: .codex, local: local, codexConnection: reference), models)
    }

    private func fixture(generation: @escaping @MainActor () -> UUID) async throws
        -> (NativeChatModelSelectionStore, NativeModelConnectionStore, UUID) {
        let suite = "FusionCatalogObservation-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let local = NativeModelConnectionStore(preferences: PerChatMemoryPreferences(), vault: PerChatEmptyVault())
        await local.load()
        let registration = UUID(), selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.bindChatGPTConnections(registered: { $0 == registration },
            generation: { $0 == registration ? generation() : nil })
        selection.load(local: local)
        return (selection, local, registration)
    }
}
