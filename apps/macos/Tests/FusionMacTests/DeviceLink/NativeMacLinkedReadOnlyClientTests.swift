#if DEBUG && !FUSION_RELEASE_BUILD
import Foundation
import XCTest
@testable import FusionMac

@MainActor final class NativeMacLinkedReadOnlyClientTests: XCTestCase {
    func testReadOnlyClientOpensSharedCatalogAndPagesHistoryUntilWithdrawal() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        let client = fixture.client
        XCTAssertEqual(client.connection, .online)
        XCTAssertEqual(client.computerName, "Workshop Mac")
        XCTAssertEqual(client.projects, [fixture.project])
        XCTAssertEqual(client.chats, [fixture.chat])
        XCTAssertEqual(fixture.sent.count, 3, "Catalog and history probes suffice for a read-only link")

        try await client.open(fixture.chat.threadID)
        let (query, before) = try fixture.lastHistoryRead()
        XCTAssertEqual(query.projectID, fixture.project.projectID)
        XCTAssertEqual(query.threadID, fixture.chat.threadID)
        XCTAssertNil(before)
        let answer = NativeLinkedHistoryMessage.Entry(id: UUID(), role: .assistant, time: 2,
            text: "The shared measurements are ready.", moreBefore: false)
        let cursor = answer.id.uuidString.lowercased()
        try await client.receive(.history(.page(query, entries: [answer], next: cursor)))
        try await client.readOlder()
        let (older, requestedCursor) = try fixture.lastHistoryRead()
        XCTAssertEqual(requestedCursor, cursor)
        let question = NativeLinkedHistoryMessage.Entry(id: UUID(), role: .user, time: 1,
            text: "Where are the shared measurements?", moreBefore: false)
        try await client.receive(.history(.page(older, entries: [question], next: nil)))
        XCTAssertEqual(client.historyForDisplay, [question, answer])

        try await client.open(fixture.chat.threadID)
        let (late, _) = try fixture.lastHistoryRead()
        try await client.receive(.catalog(.changed(.init(epoch: fixture.version.epoch,
            from: 1, revision: 2, removedProjects: [fixture.project.projectID]))))
        try await client.receive(.history(.page(late, entries: [answer], next: nil)))
        XCTAssertTrue(client.projects.isEmpty)
        XCTAssertTrue(client.chats.isEmpty)
        XCTAssertTrue(client.historyForDisplay.isEmpty)
        XCTAssertNil(client.selectedThread)
        XCTAssertEqual(fixture.savedCheckpoints, 0)
        XCTAssertTrue(fixture.staged.isEmpty)
    }

    func testReadOnlyProjectlessHistoryDisappearsWhenTheLinkStops() async throws {
        let fixture = Fixture()
        let unfiled = NativeLinkedCatalogMessage.Chat(threadID: UUID().uuidString.lowercased(),
            projectID: nil, title: "Unfiled sample chat", updatedAt: 2, activity: .idle, linkedChatID: nil)
        try await fixture.connect(chats: [fixture.chat, unfiled])
        try await fixture.client.open(unfiled.threadID)
        let (query, _) = try fixture.lastHistoryRead()
        XCTAssertNil(query.projectID)
        let answer = NativeLinkedHistoryMessage.Entry(id: UUID(), role: .assistant, time: 2,
            text: "Sample projectless answer", moreBefore: false)
        try await fixture.client.receive(.history(.page(query, entries: [answer], next: nil)))
        XCTAssertEqual(fixture.client.historyForDisplay, [answer])
        fixture.client.disconnected()
        XCTAssertEqual(fixture.client.connection, .offline)
        XCTAssertEqual(fixture.client.chats, [fixture.chat])
        XCTAssertNil(fixture.client.selectedThread)
        XCTAssertTrue(fixture.client.historyForDisplay.isEmpty)
        try await fixture.client.receive(.history(.page(query, entries: [answer], next: nil)))
        XCTAssertTrue(fixture.client.historyForDisplay.isEmpty)
    }

    func testReadOnlyClientRefusesCreateSendStopApprovalAndStagedRetry() async throws {
        let fixture = Fixture()
        let id = UUID().uuidString.lowercased()
        let approvalID = UUID().uuidString.lowercased()
        let savedRun = NativeMacLinkedChatClient.Run(id: id, threadID: fixture.chat.threadID,
            projectID: fixture.project.projectID, linkedChatID: fixture.chat.threadID, prompt: "Prior run",
            modelID: nil, startBody: try NativeDeviceLinkBody.startInChat(runId: id, chatId: fixture.chat.threadID,
                projectId: fixture.project.legacyProjectID, threadId: fixture.chat.threadID,
                mode: .askForApproval, prompt: "Prior run", modelId: nil).json(),
            approval: .init(id: approvalID, summary: "Prior approval", deadline: 2_000))
        fixture.client.restore(.init(activeRun: savedRun, completedRuns: [savedRun],
            withdrawnDraft: .init(threadID: fixture.chat.threadID, projectID: fixture.project.projectID, text: "Prior draft")))
        try await fixture.connect()
        let client = fixture.client
        try await client.open(fixture.chat.threadID)
        let prior = fixture.sent
        let destination = NativeMacLinkedChatClient.DraftDestination.thread(fixture.chat.threadID)
        client.setDraft("This must stay local", for: destination)
        XCTAssertTrue(client.draft(for: destination).isEmpty)
        XCTAssertFalse(client.canRetryStart)
        XCTAssertFalse(client.canStop)
        XCTAssertFalse(client.canDecide(approvalID: approvalID))

        let actions: [(String, @MainActor () async throws -> Void)] = [
            ("create", { try await client.startNewChat(projectID: fixture.project.projectID, prompt: "New chat") }),
            ("send", { try await client.send("Direct send", to: fixture.chat.threadID) }),
            ("send draft", { try await client.sendDraft(to: destination) }),
            ("retry", { try await client.retryStart() }),
            ("stop", { try await client.stop() }),
            ("approve", { try await client.decide(allow: true, approvalID: approvalID) }),
            ("deny", { try await client.decide(allow: false, approvalID: approvalID) }),
            ("models", { try await client.refreshModels() }),
        ]
        for (name, action) in actions {
            do {
                try await action()
                XCTFail("Read-only link accepted \(name)")
            } catch NativeMacLinkedChatClient.Failure.unavailable { }
        }
        try await client.receive(.started(runId: id))
        try await client.receive(.approval(runId: id, approvalId: approvalID, summary: "Late approval", deadline: 2_000))
        XCTAssertEqual(fixture.sent, prior)
        XCTAssertTrue(fixture.staged.isEmpty)
        XCTAssertEqual(fixture.savedCheckpoints, 0)
        XCTAssertNil(client.activeRun)
        XCTAssertTrue(client.completedRuns.isEmpty)
        XCTAssertNil(client.withdrawnDraft)
    }

    @MainActor private final class Fixture {
        let project = NativeLinkedCatalogMessage.Project(projectID: String(repeating: "p", count: 43),
            legacyProjectID: UUID().uuidString.lowercased(), name: "Workshop")
        lazy var chat = NativeLinkedCatalogMessage.Chat(threadID: UUID().uuidString.lowercased(),
            projectID: project.projectID, title: "Saved desk plan", updatedAt: 1, activity: .idle, linkedChatID: nil)
        let version = NativeLinkedCatalogMessage.Version(epoch: UUID().uuidString.lowercased(), revision: 1)
        var sent: [NativeDeviceLinkBody] = []
        var staged: [NativeDeviceLinkBody] = []
        var savedCheckpoints = 0
        lazy var client = NativeMacLinkedChatClient(now: { 1_000 }, isAuthorized: { true }, actions: [],
            save: { [unowned self] _ in savedCheckpoints += 1 }, startIsStaged: { _ in true }, stopIsStaged: { _ in true },
            sendStaged: { [unowned self] body in staged.append(body) }, send: { [unowned self] body in sent.append(body) })

        func connect(chats: [NativeLinkedCatalogMessage.Chat]? = nil) async throws {
            try await client.reconnected()
            try await client.receive(.computerName(name: "Workshop Mac"))
            guard case .listProjects(let probe) = try XCTUnwrap(sent.last) else {
                return XCTFail("Expected a catalog capability request")
            }
            try await client.receive(.catalogOffer(requestId: probe, projects: [], features: ["models", NativeDeviceLinkWire.catalogFeature]))
            guard case .catalog(.list(let request, _, 0)) = try XCTUnwrap(sent.last) else {
                return XCTFail("Expected a catalog page request")
            }
            try await client.receive(.catalog(.page(.init(requestID: request, hostID: String(repeating: "m", count: 43),
                version: version, page: 0, last: true, projects: [project], chats: chats ?? [chat]))))
            guard case .listProjects(let historyProbe) = try XCTUnwrap(sent.last),
                  NativeDeviceLinkWire.isHistoryOriginRequest(historyProbe) else {
                return XCTFail("Expected a history capability request")
            }
            try await client.receive(.catalogOffer(requestId: historyProbe, projects: [], features: ["models", "history-v1", "history-origin-v1"]))
        }

        func lastHistoryRead() throws -> (NativeLinkedHistoryMessage.Query, String?) {
            let reads = sent.reversed().compactMap { body -> (NativeLinkedHistoryMessage.Query, String?)? in
                guard case .history(.read(let query, let before)) = body else { return nil }
                return (query, before)
            }
            return try XCTUnwrap(reads.first, "Expected a history request")
        }
    }
}
#endif
