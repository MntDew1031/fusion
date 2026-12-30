import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeNamedModelUsageTests: XCTestCase {
    func testSuccessfulReplyReceiptRequiresTheExactNamedRoute() async throws {
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let completedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID(),
            now: { completedAt }, namedConnections: true)
        await store.load()
        let id = UUID()
        let endpoint = "https://example.invalid/v1"
        let record = NativeNamedModelConnection(id: id, name: "Synthetic", type: .openAICompatible,
            baseURL: endpoint, models: [.init(id: "synthetic-model", name: "Synthetic model")])
        let provider = NativeLocalModelProvider(kind: .custom, providerId: id.uuidString.lowercased(),
            modelId: "synthetic-model", baseUrl: endpoint, namedAdapter: .openAICompatible,
            namedReplyRoute: .init(record))
        let reservation = try store.reserve(modelID: provider.modelId, route: provider.providerId,
            estimatedInputTokens: 12)
        XCTAssertNil(store.lastSuccessfulReply(for: record), "A reserved or settled request is not a completed reply")
        await store.settle(reservation, reportedInputTokens: 4)
        XCTAssertNil(store.lastSuccessfulReply(for: record))
        store.noteSuccessfulReply(provider: provider)
        XCTAssertEqual(store.lastSuccessfulReply(for: record), completedAt)
        var changed = record
        changed.baseURL = "https://other.invalid/v1"
        XCTAssertNil(store.lastSuccessfulReply(for: changed))
        changed = record
        changed.credentialRevision = UUID()
        XCTAssertNil(store.lastSuccessfulReply(for: changed))
        changed = record
        changed.isEnabled = false
        XCTAssertNil(store.lastSuccessfulReply(for: changed))
        let awayProvider = NativeLocalModelProvider(kind: .custom, providerId: id.uuidString.lowercased(),
            modelId: "synthetic-model", baseUrl: endpoint,
            networkRoute: .init(path: .tailscale), namedAdapter: .openAICompatible)
        store.noteSuccessfulReply(provider: awayProvider)
        XCTAssertEqual(store.lastSuccessfulReply(for: record), completedAt,
            "A request without native route evidence cannot overwrite a verified reply")
        let reopened = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID(),
            now: { completedAt }, namedConnections: true)
        XCTAssertNil(reopened.lastSuccessfulReply(for: record), "Session evidence must not look durable")
    }

    func testImportsHistoryAndLimitsOnceWithoutChangingTheOldLedger() async throws {
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let owner = LocalProfileID()
        let legacy = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner)
        await legacy.load()
        try await legacy.setPolicy(.init(requestLimit: 10, dailyRequestLimit: 4))
        let previous = try legacy.reserve(modelID: "legacy-model", route: "ollama", estimatedInputTokens: 10)
        await legacy.settle(previous, reportedInputTokens: 8)
        let url = fixture.root.appendingPathComponent("model-usage/usage.json")
        let original = try Data(contentsOf: url)

        let named = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner, namedConnections: true)
        await named.load()
        XCTAssertTrue(named.isLoaded)
        XCTAssertEqual(named.policy, legacy.policy)
        XCTAssertEqual(named.currentMonth, legacy.currentMonth)
        let id = UUID().uuidString.lowercased()
        let next = try named.reserve(modelID: "named-model", route: id, estimatedInputTokens: 18, providerKind: .custom)
        await named.settle(next, reportedInputTokens: 15)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(legacy.currentDay.requests, 1)
        XCTAssertEqual(named.currentDay.requests, 2)

        try await legacy.setPolicy(.init(requestLimit: 20, dailyRequestLimit: 5))
        let reopened = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner, namedConnections: true)
        await reopened.load()
        XCTAssertEqual(reopened.policy.requestLimit, 10)
        XCTAssertEqual(reopened.currentMonth.rows.first(where: { $0.route == id })?.inputTokens, 15)
    }

    func testNamedRowsUseExactModelAndRouteAndOnlyTrustedOpenRouterCost() async throws {
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let owner = LocalProfileID()
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner, namedConnections: true)
        await store.load()
        let first = UUID().uuidString.lowercased(), second = UUID().uuidString.lowercased()
        let model = "fixture-model"
        let openrouter = NativeLocalModelProvider(kind: .openrouter, providerId: first, modelId: model,
                                                  baseUrl: "https://openrouter.ai/api/v1")
        let prepared = try NativeRuntimeGenerateRequest(prompt: "Synthetic accounting fixture", provider: openrouter)
        XCTAssertEqual(prepared.usageRoute, first)
        let a = try store.reserve(modelID: model, route: prepared.usageRoute, estimatedInputTokens: 10,
                                  providerKind: prepared.provider.kind)
        await store.settle(a, reportedInputTokens: 2, reportedCostMicros: 21)
        let b = try store.reserve(modelID: model, route: second, estimatedInputTokens: 15, providerKind: .custom)
        await store.settle(b, reportedInputTokens: 3, reportedCostMicros: 29)

        let reopened = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner, namedConnections: true)
        await reopened.load()
        XCTAssertTrue(reopened.isLoaded)
        let rows = reopened.currentMonth.rows
        XCTAssertEqual(Set(rows.map(\.route)), [first, second])
        XCTAssertEqual(rows.first(where: { $0.route == first })?.reportedCostMicros, 21)
        XCTAssertEqual(rows.first(where: { $0.route == first })?.reportedCostProvider, .openrouter)
        XCTAssertNil(rows.first(where: { $0.route == second })?.reportedCostMicros)
    }

    func testNamedLedgerDoesNotRejectThe129thConnection() async throws {
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let owner = LocalProfileID(), now = Date()
        let persistence = NativeModelUsagePersistence(rootURL: fixture.root, ownerID: owner, namedConnections: true)
        var record = try await persistence.load()
        let month = NativeModelUsageMonth.key(for: now)
        var usage = NativeModelUsageMonth(month: month)
        usage.rows = (0..<128).map { _ in
            .init(modelID: "same-model", route: UUID().uuidString.lowercased(),
                  requests: 1, estimatedInputTokens: 1, estimatedRequests: 1)
        }
        record.months = [usage]
        record.revision = 1
        try await persistence.write(record, expecting: 0)

        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner, now: { now }, namedConnections: true)
        await store.load()
        let ticket = try store.reserve(modelID: "same-model", route: UUID().uuidString.lowercased(),
                                       estimatedInputTokens: 1, providerKind: .custom)
        await store.settle(ticket, reportedInputTokens: 1)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.currentMonth.rows.count, 129)
    }
}
