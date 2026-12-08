import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeAgentRunHistoryTests: XCTestCase {
    func testProjectionContainsOnlyReceiptMetadataAndDoesNotInferConfigurableRoute() throws {
        let thread = try fixtureThread()
        let tool = try NativeChatToolRecord(executionID: thread.executions[0].executionID,
            callID: "fixture-call", sequence: 1, toolName: "readFile", relativePath: "private-sentinel.txt",
            requestedAtMilliseconds: 1_000,
            outcome: NativeChatToolOutcome(status: .completed, observedAtMilliseconds: 2_000,
                output: NativeChatToolOutput(observedUTF8: "tool-secret-sentinel"), detail: "detail-secret-sentinel"),
            delivery: .delivered)
        let row = NativeAgentRunHistoryRow(threadID: thread.id, execution: thread.executions[0], tools: [tool])
        XCTAssertEqual(row.route, .unknown)
        XCTAssertEqual(row.tokenUsage?.inputTokens, 7)
        XCTAssertNil(row.tokenUsage?.totalTokens, "Missing provider totals must stay missing")
        XCTAssertEqual(row.tools.count, 1)
        XCTAssertEqual(row.tools.first?.outcome, .completed)
        let retained = String(reflecting: row)
        for sentinel in ["prompt-secret-sentinel", "answer-secret-sentinel", "title-secret-sentinel", "tool-secret-sentinel",
                         "private-sentinel.txt", "detail-secret-sentinel"] {
            XCTAssertFalse(retained.contains(sentinel))
        }
        XCTAssertTrue(row.matches(query: "FIXTURE-model", threadID: thread.id, modelID: "fixture-model", route: .unknown, status: .complete))
        XCTAssertFalse(row.matches(query: "prompt-secret", threadID: nil, modelID: nil, route: nil, status: nil))
        XCTAssertFalse(row.matches(query: "", threadID: UUID(), modelID: nil, route: nil, status: nil))
        XCTAssertFalse(row.matches(query: "", threadID: nil, modelID: nil, route: .local, status: nil))
        XCTAssertFalse(row.matches(query: "", threadID: nil, modelID: nil, route: nil, status: .cancelled))
    }

    func test73NLegacyCloudHistoryDoesNotInferRoute() throws {
        let source = try fixtureThread()
        let saved = source.executions[0]
        let cloud = try NativeChatExecutionRecord(executionID: saved.executionID, userMessageID: saved.userMessageID,
            assistantMessageID: saved.assistantMessageID, startedAtMilliseconds: saved.startedAtMilliseconds,
            completedAtMilliseconds: saved.completedAtMilliseconds, providerKind: "openrouter", providerID: "openrouter",
            modelID: "fixture-cloud-model", status: .complete, tokenUsage: saved.tokenUsage)
        let row = NativeAgentRunHistoryRow(threadID: source.id, execution: cloud, tools: [])
        XCTAssertEqual(row.route, .unknown, "Historical execution receipts have no endpoint evidence")
    }

    func test73NNewLoopbackExecutionRecordsLocality() async throws {
        let fixture = try await libraryFixture()
        let profile = try ProjectDirectoryFixture(parentPath: "/private/tmp")
        defer { try? profile.remove() }
        let ledger = NativeAgentRunHistoryLedger(rootURL: profile.root, ownerID: fixture.owner)
        try await ledger.load()
        fixture.library.agentRunHistory = ledger
        let thread = try await fixture.library.createThread()
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id, selectionGeneration: 1,
            requestID: "locality-fixture")
        try fixture.library.reserveRun(owner)
        _ = try await fixture.library.beginExecution(prompt: "synthetic prompt", userMessageID: UUID(),
            assistantMessageID: UUID(), provider: .developerDefault, owner: owner)
        let history = try await fixture.library.executionHistory()
        let row = try XCTUnwrap(history.first { $0.executionID == owner.requestID })
        XCTAssertEqual(row.route, .local)
        _ = try await fixture.library.terminalizeExecution(owner: owner, status: .cancelled)
        fixture.library.releaseRun(owner)
    }

    func test73NRouteRequiresAnAdmittedEndpoint() {
        func provider(_ url: String, kind: NativeLocalProviderKind = .ollama,
                      networkRoute: NativeModelNetworkRoute? = nil) -> NativeLocalModelProvider {
            .init(kind: kind, providerId: "route-fixture", modelId: "synthetic-model", baseUrl: url, networkRoute: networkRoute)
        }
        typealias Route = NativeAgentRunHistoryRow.Route
        XCTAssertEqual(Route.recorded(for: .developerDefault), .local)
        XCTAssertEqual(Route.recorded(for: provider("http://10.168.42.3:11434")), .local)
        XCTAssertEqual(Route.recorded(for: provider("http://100.64.5.6:11434")), .remote)
        XCTAssertEqual(Route.recorded(for: provider("http://100.64.5.6:11434",
                                                    networkRoute: .init(path: .tailscale))), .local)
        XCTAssertEqual(Route.recorded(for: provider("http://fixture.local:11434")), .remote)
        XCTAssertEqual(Route.recorded(for: provider("http://fixture.local:11434",
            networkRoute: .init(path: .home, gatewayMAC: "02:00:00:00:00:01"))), .local)
        XCTAssertEqual(Route.recorded(for: provider("https://openrouter.ai/api/v1", kind: .openrouter)), .remote)
    }


    func test73NMainChatStillStartsWhenTheHistorySidecarIsUnsafe() async throws {
        let fixture = try await libraryFixture()
        let root = try ProjectDirectoryFixture(parentPath: "/private/tmp")
        defer { try? root.remove() }
        let unsafe = root.root.appendingPathComponent("agent-run-history")
        try FileManager.default.createDirectory(at: unsafe, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o755])
        let ledger = NativeAgentRunHistoryLedger(rootURL: root.root, ownerID: fixture.owner)
        do {
            try await ledger.load()
            XCTFail("An unsafe history directory must be refused")
        } catch let error as NativeAgentRunLedgerError {
            XCTAssertEqual(error, .unavailable)
        }
        fixture.library.agentRunHistory = ledger
        let chat = try await fixture.library.createThread()
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: chat.id, selectionGeneration: 1,
            requestID: "unavailable-history-fixture")
        try fixture.library.reserveRun(owner)
        _ = try await fixture.library.beginExecution(prompt: "synthetic available chat", userMessageID: UUID(),
            assistantMessageID: UUID(), provider: .developerDefault, owner: owner)
        let history = try await fixture.library.executionHistory()
        XCTAssertEqual(history.first { $0.executionID == owner.requestID }?.route, .unknown)
        XCTAssertNotNil(ledger.errorMessage)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: unsafe.path).isEmpty)
        _ = try await fixture.library.terminalizeExecution(owner: owner, status: .cancelled)
        fixture.library.releaseRun(owner)
    }

    func testConfirmedHistoryRemovalPersistsExclusionWithoutChangingChatOrOtherOwner() async throws {
        let fixture = try await libraryFixture()
        let suite = "FusionRunHistoryTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = NativeAgentRunHistoryStore(library: fixture.library, defaults: defaults)
        await store.reload()
        let row = try XCTUnwrap(store.rows.first)
        let confirmation = try XCTUnwrap(store.confirmRemoval(row))
        store.remove(confirmation)
        XCTAssertTrue(store.rows.isEmpty)
        XCTAssertNil(store.errorMessage)
        let reloaded = NativeAgentRunHistoryStore(library: fixture.library, defaults: defaults)
        await reloaded.reload()
        XCTAssertTrue(reloaded.rows.isEmpty)
        let durable = try await fixture.storage.load(ownerID: fixture.owner)
        XCTAssertEqual(durable.threads, [fixture.thread])
        XCTAssertTrue(try NativeAgentRunHistoryExclusions(ownerID: LocalProfileID(), defaults: defaults).load().isEmpty)
        let raw = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("fusion.agentRunHistory") }
        XCTAssertFalse(String(reflecting: raw).contains("secret-sentinel"))
    }

    func testChangedLibraryRejectsStaleRemovalAndCorruptPreferencesDoNotReset() async throws {
        let fixture = try await libraryFixture()
        let suite = "FusionRunHistoryTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = NativeAgentRunHistoryStore(library: fixture.library, defaults: defaults)
        await store.reload()
        let row = try XCTUnwrap(store.rows.first)
        let confirmation = try XCTUnwrap(store.confirmRemoval(row))
        _ = try await fixture.library.createThread()
        await store.reload()
        store.remove(confirmation)
        XCTAssertNotNil(store.errorMessage)
        XCTAssertEqual(store.rows, [row])
        let preferences = NativeAgentRunHistoryExclusions(ownerID: fixture.owner, defaults: defaults)
        XCTAssertTrue(try preferences.load().isEmpty)
        defaults.set(["malformed"], forKey: preferences.key)
        XCTAssertThrowsError(try preferences.removeFromHistory(row.id))
        XCTAssertEqual(defaults.stringArray(forKey: preferences.key), ["malformed"])
    }

    func testLiveRunCannotBeRemovedFromHistory() async throws {
        let fixture = try await libraryFixture()
        let thread = try await fixture.library.createThread()
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id, selectionGeneration: 1, requestID: "live-history-fixture")
        try fixture.library.reserveRun(owner)
        _ = try await fixture.library.beginExecution(prompt: "live synthetic prompt", userMessageID: UUID(),
            assistantMessageID: UUID(), provider: .developerDefault, owner: owner)
        let suite = "FusionRunHistoryTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = NativeAgentRunHistoryStore(library: fixture.library, defaults: defaults)
        await store.reload()
        let running = try XCTUnwrap(store.rows.first { $0.status == .running })
        XCTAssertNil(store.confirmRemoval(running))
        XCTAssertTrue(store.rows.contains(running))
        _ = try await fixture.library.terminalizeExecution(owner: owner, status: .cancelled)
        fixture.library.releaseRun(owner)
    }

    private func fixtureThread() throws -> NativeChatThreadRecord {
        let user = try NativeChatMessageRecord(role: .user, content: "prompt-secret-sentinel", createdAt: Date(timeIntervalSince1970: 1))
        let assistant = try NativeChatMessageRecord(role: .assistant, content: "answer-secret-sentinel", createdAt: Date(timeIntervalSince1970: 2))
        let execution = try NativeChatExecutionRecord(executionID: "history-fixture", userMessageID: user.id,
            assistantMessageID: assistant.id, startedAtMilliseconds: 1_000, completedAtMilliseconds: 2_000,
            providerKind: "ollama", providerID: "configured-endpoint", modelID: "fixture-model", status: .complete,
            tokenUsage: NativeChatTokenUsage(inputTokens: 7))
        return try NativeChatThreadRecord(revision: 2, title: "title-secret-sentinel",
            createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 2),
            messages: [user, assistant], executions: [execution])
    }
    private func libraryFixture() async throws -> (library: NativeChatLibraryService, storage: NativeChatThreadMemoryStorage,
                                                   owner: LocalProfileID, thread: NativeChatThreadRecord) {
        let owner = LocalProfileID(), thread = try fixtureThread()
        let storage = NativeChatThreadMemoryStorage(document: try NativeChatLibraryDocument(ownerID: owner, threads: [thread]))
        let library = NativeChatLibraryService(ownerID: owner, profile: RunHistoryProfile(owner), storage: storage)
        await library.load()
        return (library, storage, owner, thread)
    }
}

private actor RunHistoryProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1; return try NativeChatMutationID(sequence: sequence)
    }
}
