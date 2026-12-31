#if DEBUG && !FUSION_RELEASE_BUILD
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeMacApplicationHostTests: XCTestCase {
    func testNewMacChatWithoutAProjectDoesNotNameAnExistingThread() throws {
        let body = try NativeDeviceLinkWire.parseObject(Data(
            #"{"type":"start","runId":"sample-run","chatId":"sample-chat","mode":"askForApproval","prompt":"New chat"}"#.utf8))
        XCTAssertNoThrow(try NativeDeviceLinkBody.parse(body),
            "The Mac needs a new-chat request without an existing project or thread.")
    }

    func testUnsharingFencesAReplyWaitingAtThePeerWriter() async throws {
        try await checkUnsharingFencesAHostWrite(approval: false)
    }

    func testUnsharingFencesAnApprovalWaitingAtThePeerWriter() async throws {
        try await checkUnsharingFencesAHostWrite(approval: true)
    }

    private func checkUnsharingFencesAHostWrite(approval: Bool) async throws {
        let link = try Harness()
        defer { link.host.closeMacApplication(revoked: false) }
        try link.attach()
        try await link.client.reconnected()
        try await link.waitUntil { link.client.connection == .online && !link.client.chats.isEmpty }
        try await link.client.open(link.fixture.seededThreadID.uuidString.lowercased())
        try await link.client.send("A synthetic project question")
        try await link.waitUntil { link.client.activeRun?.started == true }
        let run = try XCTUnwrap(link.client.activeRun?.id)
        let privateText = "An unsent private project detail"
        let isPrivateDelivery: (NativeDeviceLinkBody) -> Bool = { body in
            switch body {
            case .reply(let id, let text): return id == run && text == privateText
            case .approval(let id, _, let text, _): return id == run && text == privateText
            default: return false
            }
        }
        let late = NativeDeviceLinkBody.approval(runId: run,
            approvalId: UUID().uuidString.lowercased(), summary: "Review a private project file", deadline: link.now + 90_000)
        var atWriter = false
        var unblock = false
        link.beforeWrite = { body, _ in
            guard isPrivateDelivery(body) else { return }
            atWriter = true
            while !unblock { try await Task.sleep(for: .milliseconds(5)) }
        }
        if approval { _ = try link.fixture.requestApproval(runID: run, summary: privateText) }
        else { try link.fixture.emit(privateText, runID: run) }
        try await link.waitUntil { atWriter }
        try link.host.updateMacShares([])
        try link.host.updateMacShares([link.fixture.projectID])
        unblock = true
        try await link.waitUntil { link.outgoing.contains(.finished(runId: run, reason: .stopped)) }
        XCTAssertFalse(link.outgoing.contains(where: isPrivateDelivery), "A withdrawn host write cannot leave even after resharing")
    }

    func testRepeatedSendAfterMissingAnswerStartsTheExistingChatOnlyOnce() async throws {
        let link = try Harness()
        defer { link.host.closeMacApplication(revoked: false) }
        try link.attach()
        try await link.client.reconnected()
        try await link.waitUntil { link.client.connection == .online && !link.client.chats.isEmpty }
        let thread = link.fixture.seededThreadID.uuidString.lowercased()
        let run = UUID().uuidString.lowercased()
        let send = NativeDeviceLinkBody.startInChat(runId: run, chatId: thread, projectId: link.fixture.projectID,
            threadId: thread, mode: .askForApproval, prompt: "Send once")
        let started = NativeDeviceLinkBody.started(runId: run)
        let finished = NativeDeviceLinkBody.finished(runId: run, reason: .complete)
        var waitingForAnswer = false
        var letAnswerThrough = false
        link.beforeWrite = { body, _ in
            guard body == started else { return }
            waitingForAnswer = true
            while !letAnswerThrough { try await Task.sleep(for: .milliseconds(5)) }
        }

        let digest = try link.incoming(send)
        try await link.waitUntil { waitingForAnswer }
        XCTAssertTrue(link.outgoing.allSatisfy { $0 != started })
        try link.host.receiveMacApplication(.message(send), digest: digest)
        try link.incoming(send)

        letAnswerThrough = true
        try link.fixture.finish(runID: run)
        try await link.waitUntil { link.outgoing.contains(finished) }
        XCTAssertEqual(link.fixture.starts.count, 1)
        XCTAssertEqual(link.outgoing.filter { $0 == started }.count, 1)
        XCTAssertEqual(link.outgoing.filter { $0 == finished }.count, 1)
    }

    func testStopRetriedAfterTerminalReceiptAndHostRestartDoesNotEndTheRunAgain() async throws {
        let link = try Harness()
        defer { link.host.closeMacApplication(revoked: false) }
        try link.attach()
        try await link.client.reconnected()
        try await link.waitUntil { link.client.connection == .online && !link.client.chats.isEmpty }
        let thread = link.fixture.seededThreadID.uuidString.lowercased()
        try await link.client.open(thread)
        try await link.client.send("Stop this reply once")
        try await link.waitUntil { link.client.activeRun?.started == true }
        let run = try XCTUnwrap(link.client.activeRun?.id)
        let stop = NativeDeviceLinkBody.stop(runId: run)
        let terminal = NativeDeviceLinkBody.finished(runId: run, reason: .stopped)
        try link.incoming(stop)
        try await link.waitUntil { link.outgoing.contains(terminal) }

        // A subsequent project answer proves the writer has retired the terminal.
        func waitForProjectAnswer() async throws {
            let probe = UUID().uuidString.lowercased()
            try link.incoming(.listProjects(requestId: probe))
            try await link.waitUntil {
                link.outgoing.contains { body in
                    if case .projects(let id, _, _) = body { return id == probe }
                    return false
                }
            }
        }
        try await waitForProjectAnswer()
        link.host.closeMacApplication(revoked: false)
        link.reopenHost()
        try link.attach()

        try link.incoming(stop)
        try await waitForProjectAnswer()
        XCTAssertEqual(link.fixture.stops, [run])
        XCTAssertEqual(link.outgoing.filter { $0 == terminal }.count, 1,
            "A late retry can settle only a run that has no terminal yet.")
    }

    func testLinkedMacFirstAnswerToAnExactCommandReviewWins() async throws {
        let link = try Harness()
        defer { link.host.closeMacApplication(revoked: false) }
        try link.attach()
        try await link.client.reconnected()
        try await link.waitUntil { link.client.connection == .online && !link.client.chats.isEmpty }
        let thread = link.fixture.seededThreadID
        try await link.client.open(thread.uuidString.lowercased())
        try await link.client.send("Review a command")
        try await link.waitUntil { link.client.activeRun?.started == true }
        let run = try XCTUnwrap(link.client.activeRun?.id)
        let summary = "Run in this project. rm -- old-notes.md"
        let nativeID = try link.fixture.requestApproval(runID: run, summary: summary)
        try await link.waitUntil { link.client.activeRun?.approval != nil }
        let remote = try XCTUnwrap(link.client.activeRun?.approval)
        XCTAssertEqual(remote.summary, summary)
        try await link.client.decide(allow: false, approvalID: remote.id)
        try await link.waitUntil { link.client.activeRun?.approval?.result == false }
        XCTAssertFalse(link.host.authorizeLocalApproval(threadID: thread, approvalID: nativeID, allow: true))
        XCTAssertEqual(link.fixture.decisions.count, 1)
        XCTAssertEqual(link.fixture.decisions.first?.allow, false)
    }

    func testDisablingRetiresAnAcknowledgedStartThatHasNotRun() async throws {
        let link = try Harness()
        defer { link.host.closeMacApplication(revoked: false) }
        try link.attach()
        let id = UUID().uuidString.lowercased()
        let start = NativeDeviceLinkBody.start(runId: id, chatId: UUID().uuidString.lowercased(),
            projectId: link.fixture.projectID, mode: .askForApproval, prompt: "Do not start after turning off")
        let digest = try link.incoming(start)

        // No actor turn between receiving the request and switching the owner off.
        link.host.closeMacApplication(revoked: false)
        try link.attach()
        try link.host.receiveMacApplication(.message(start), digest: digest)
        try await link.client.reconnected()
        try await link.waitUntil { link.client.connection == .online }
        XCTAssertTrue(link.fixture.starts.isEmpty)
        XCTAssertTrue(link.outgoing.contains(.finished(runId: id, reason: .stopped)))
    }

    func testRetiringTheOnlyRecoveryNoticeKeepsTheOldReplyMarkedUnconfirmed() async throws {
        let link = try Harness()
        defer { link.host.closeMacApplication(revoked: false) }
        try link.attach()
        try await link.client.reconnected()
        try await link.waitUntil { link.client.connection == .online && !link.client.chats.isEmpty }
        let thread = link.fixture.seededThreadID.uuidString.lowercased()
        try await link.client.open(thread)
        try await link.client.send("Keep the old request", to: thread)
        try await link.waitUntil { link.client.activeRun?.started == true }
        let id = try XCTUnwrap(link.client.activeRun?.id)
        let oldReply = NativeDeviceLinkBody.reply(runId: id, text: "Old reply without a receipt")
        let notice = NativeDeviceLinkBody.error(runId: id, code: .deliveryUnconfirmed)
        var oldAttempts = 0
        var noticeAttempts = 0
        link.retireWrite = { body in
            if body == oldReply {
                oldAttempts += 1
                return true
            }
            if body == notice {
                noticeAttempts += 1
                return noticeAttempts == 1
            }
            return false
        }

        try link.fixture.emit("Old reply without a receipt", runID: id)
        try await link.waitUntil { link.outgoing.contains(.finished(runId: id, reason: .stopped)) }
        do {
            try await link.waitUntil { link.outgoing.contains(notice) }
        } catch {
            XCTFail("Retiring the notice must leave an explicit delivery status for this run")
        }
        XCTAssertEqual(oldAttempts, 1)
        XCTAssertEqual(noticeAttempts, 2)
        XCTAssertEqual(link.client.activeRun?.id, id)
        XCTAssertEqual(link.client.activeRun?.error, .deliveryUnconfirmed)
        XCTAssertFalse(link.outgoing.contains(oldReply))
    }

    func testVerifiedMacCanReadSharedHistoryAfterThePhoneProbeWindow() async throws {
        let link = try Harness()
        defer { link.host.closeMacApplication(revoked: false) }
        try link.attach()
        try await link.client.reconnected()
        try await link.waitUntil { link.client.connection == .online && !link.client.chats.isEmpty }
        let thread = link.fixture.seededThreadID.uuidString.lowercased()
        try await link.client.open(thread)
        try await link.waitUntil { link.client.history.count == 2 }

        link.now += 65_000
        try await link.client.open(thread)
        try await link.waitUntil { link.client.history.count == 2 && !link.client.isLoadingHistory }
        XCTAssertEqual(link.client.history.compactMap(\.text), ["Saved question on Cedar Mac", "Saved answer on Cedar Mac"])
    }

    func testPairedReadOnlyMacListsAndOpensKnownProjectlessHistoryWithNoSharedProjects() async throws {
        let link = try Harness(allowsClientWrites: false)
        defer { link.host.closeMacApplication(revoked: false) }
        let fixture = try NativeMacWorkspaceCatalogTests.Fixture(owner: link.fixture.profileID)
        let known = fixture.head(project: nil)
        let archived = fixture.head(project: nil, archived: true)
        var unknown = fixture.head(project: nil); unknown.madeElsewhere = nil
        var incoming = fixture.head(project: nil); incoming.madeElsewhere = true
        fixture.shared = []
        fixture.choices = []
        fixture.sources = .init(profile: fixture.owner, projects: [], chatHeads: [known, archived, unknown, incoming],
            activityByThreadID: [:])
        let question = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Sample projectless question",
            createdAtMilliseconds: 1)
        let answer = try NativeChatMessageRecord(id: UUID(), role: .assistant, content: "Sample projectless answer",
            createdAtMilliseconds: 2)
        fixture.page = .init(chunk: try .init(id: known.id, title: "Unfiled sample",
                createdAt: Date(timeIntervalSince1970: 0.001), updatedAt: Date(timeIntervalSince1970: 0.002),
                messages: [question, answer]),
                             earlier: nil, hasNewerMessages: false)
        let adapter = fixture.adapter()
        try link.attach(sharedProjects: [], allowsRemoteWrites: false, library: adapter.library)
        try await link.client.reconnected()
        try await link.waitUntil { link.client.connection == .online }
        XCTAssertTrue(link.client.projects.isEmpty)
        let id = known.id.uuidString.lowercased()
        XCTAssertEqual(link.client.chats.map(\.threadID), [id])
        XCTAssertNil(link.client.chats.first?.projectID)
        try await link.client.open(id)
        try await link.waitUntil { link.client.history.count == 2 }
        XCTAssertEqual(link.client.history.compactMap(\.text), [question.content, answer.content])
        XCTAssertTrue(link.fixture.starts.isEmpty)
    }

    func testReadOnlyMacHostRefusesOldPeersWriteRequest() async throws {
        let link = try Harness()
        defer { link.host.closeMacApplication(revoked: false) }
        try link.attach(sharedProjects: [link.fixture.projectID], allowsRemoteWrites: false)
        try await link.client.reconnected()
        try await link.waitUntil { link.client.connection == .online }
        let id = UUID().uuidString.lowercased()
        try link.incoming(.start(runId: id, chatId: UUID().uuidString.lowercased(),
            projectId: link.fixture.projectID, mode: .askForApproval, prompt: "Do not start"))
        try await link.waitUntil { link.outgoing.contains(.error(runId: id, code: .deviceOff)) }
        XCTAssertTrue(link.fixture.starts.isEmpty)
    }

    func testReadOnlyCatalogDoesNotReplayAnUnsharedPageWaitingToLeave() async throws {
        let link = try Harness()
        defer { link.host.closeMacApplication(revoked: false) }
        try link.attach(sharedProjects: [link.fixture.projectID], allowsRemoteWrites: false)
        var waiting = false
        var resume = false
        link.beforeWrite = { body, delivery in
            guard case .catalog(.page(let page)) = body, !page.chats.isEmpty else { return }
            XCTAssertNil(delivery, "Shared names and chat titles must use the nonpersistent peer send")
            waiting = true
            while !resume {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        try await link.client.reconnected()
        try await link.waitUntil { waiting }
        try link.host.updateMacShares([])
        resume = true
        try await link.waitUntil {
            link.outgoing.contains { body in
                if case .catalog(.refused(_, .notReady)) = body { return true }
                return false
            }
        }
        XCTAssertFalse(link.outgoing.contains { body in
            if case .catalog(.page(let page)) = body { return !page.chats.isEmpty }
            return false
        })
        XCTAssertTrue(link.client.chats.isEmpty)
    }

    func testTwoNewLinkedChatsPublishTheirOwnTitles() async throws {
        let link = try Harness()
        defer { link.host.closeMacApplication(revoked: false) }
        let prompts = ["Draft the field guide", "Review the notebook"]
        for prompt in prompts {
            let runID = UUID().uuidString.lowercased()
            let handle = try await link.fixture.start(.init(id: runID, chatID: UUID().uuidString.lowercased(),
                projectID: link.fixture.projectID, mode: .askForApproval, prompt: prompt,
                threadID: nil, linkID: link.scope.linkID), isCurrent: { true })
            try handle.begin()
            try link.fixture.finish(runID: runID)
        }
        let loaded = await link.fixture.library.load([link.fixture.projectID])
        let catalog = try XCTUnwrap(loaded)
        let newHeaders = catalog.chatHeads.filter { $0.id != link.fixture.seededThreadID }
        XCTAssertEqual(newHeaders.count, prompts.count)
        XCTAssertEqual(Set(newHeaders.map(\.displayTitle)), Set(prompts))
    }

    func testLocalPreviewCannotActivateWithoutItsExplicitFixture() {
        let links = NativeMacLinkedDevices()
        links.bind(.init(profile: LocalProfileID(), credential: nil))
        XCTAssertFalse(links.isAvailable)
        XCTAssertFalse(links.isEnabled)
        links.setEnabled(true)
        XCTAssertFalse(links.isEnabled)
        XCTAssertNil(links.client)
        XCTAssertTrue(links.projects.isEmpty)
    }

    func testMacProjectSharingDefaultsOffAndRestoresOnlySavedChoices() throws {
        let link = try Harness()
        defer { link.host.closeMacApplication(revoked: false) }
        try link.attach(sharedProjects: nil)
        XCTAssertTrue(link.host.macSharedProjectIDs.isEmpty)
        try link.host.updateMacShares([link.fixture.projectID])
        XCTAssertEqual(link.host.macSharedProjectIDs, [link.fixture.projectID])

        link.host.closeMacApplication(revoked: false)
        XCTAssertTrue(link.host.macSharedProjectIDs.isEmpty)
        try link.attach(sharedProjects: nil)
        XCTAssertEqual(link.host.macSharedProjectIDs, [link.fixture.projectID])
        try link.host.updateMacShares([])
        link.host.closeMacApplication(revoked: false)
        try link.attach(sharedProjects: nil)
        XCTAssertTrue(link.host.macSharedProjectIDs.isEmpty)
    }

    @MainActor private final class Harness {
        private let storage = MemoryStorage()
        private(set) var host: NativeDeviceLinkHost
        let fixture: NativeMacLinkedChatProofFixture
        let scope: NativeDeviceLinkHost.MacApplicationScope
        var now: Int64 = 1_790_000_000_000
        private var digestIndex: UInt8 = 0
        var outgoing: [NativeDeviceLinkBody] = []
        var retireWrite: ((NativeDeviceLinkBody) -> Bool)?
        var beforeWrite: ((NativeDeviceLinkBody, UInt64?) async throws -> Void)?
        private let allowsClientWrites: Bool
        lazy var client = NativeMacLinkedChatClient(now: { [weak self] in self?.now ?? 1_790_000_000_000 },
            isAuthorized: { [weak self] in self != nil }, actions: allowsClientWrites ? .all : []) { [weak self] body in
                guard let self else { throw CancellationError() }
                _ = try self.incoming(body)
            }

        init(allowsClientWrites: Bool = true) throws {
            self.allowsClientWrites = allowsClientWrites
            let owner = LocalProfileID()
            let issuer = try NativeIssuer("https://linked-host.example.test")
            scope = .init(linkID: NativeDeviceLinkCrypto.base64url(Data(repeating: 1, count: 24)),
                binding: .init(issuer: issuer, sessionID: UUID(),
                    accountBinding: NativeDeviceLinkCrypto.accountBinding(issuer: issuer.rawValue, ownerID: "synthetic-owner")),
                localKey: NativeDeviceLinkCrypto.base64url(Data(repeating: 2, count: 32)),
                peerKey: NativeDeviceLinkCrypto.base64url(Data(repeating: 3, count: 32)))
            fixture = .init(name: "Cedar Mac", profileID: owner)
            let time = Clock()
            host = .init(storage: storage, now: { time.value })
            time.read = { [weak self] in self?.now ?? 1_790_000_000_000 }
        }

        func reopenHost() {
            host = .init(storage: storage, now: { [weak self] in self?.now ?? 1_790_000_000_000 })
        }

        func attach() throws { try attach(sharedProjects: [fixture.projectID]) }

        func attach(sharedProjects: Set<String>?, allowsRemoteWrites: Bool = true,
                    library: NativeDeviceLinkHost.Library? = nil) throws {
            try host.bindMacApplication(scope: scope, owner: fixture.profileID, peerName: "Juniper Mac",
                sharedProjects: sharedProjects, actions: allowsRemoteWrites ? .all : [], isCurrent: { [weak self] in self != nil }, write: { [weak self] body, delivery, isAuthorized in
                    guard let self else { throw CancellationError() }
                    guard isAuthorized() else { throw NativeDeviceLinkRelayError.streamInterrupted }
                    try await self.beforeWrite?(body, delivery)
                    guard isAuthorized() else {
                        if delivery != nil { throw NativeMacPeerRecoveryFailure.hostDeliveryUnconfirmed }
                        throw NativeDeviceLinkRelayError.streamInterrupted
                    }
                    if self.retireWrite?(body) == true { throw NativeMacPeerRecoveryFailure.hostDeliveryUnconfirmed }
                    self.outgoing.append(body)
                    try await self.client.receive(body)
                }, projects: fixture.projects, models: fixture.models, library: library ?? fixture.library, start: fixture.start)
        }

        @discardableResult
        func incoming(_ body: NativeDeviceLinkBody) throws -> Data {
            digestIndex += 1
            let digest = Data(repeating: digestIndex, count: 32)
            try host.receiveMacApplication(.message(body), digest: digest)
            return digest
        }

        func waitUntil(_ condition: @MainActor () -> Bool) async throws {
            let until = ContinuousClock.now + .seconds(4)
            while !condition() {
                guard ContinuousClock.now < until else { throw TestFailure.timedOut }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        enum TestFailure: Error { case timedOut }
    }

    @MainActor private final class Clock {
        var read: () -> Int64 = { 1_790_000_000_000 }
        var value: Int64 { read() }
    }

    private final class MemoryStorage: NativeDeviceLinkSecretStorage, @unchecked Sendable {
        private let lock = NSLock()
        private var bytes: Data?
        func load() throws -> Data? { lock.withLock { bytes } }
        func save(_ data: Data) throws { lock.withLock { bytes = data } }
        func delete() throws { lock.withLock { bytes = nil } }
        func replace(_ data: Data, expected: Data?) throws {
            try lock.withLock {
                guard bytes == expected else { throw NativeDeviceLinkStorageError.recordChanged }
                bytes = data
            }
        }
    }
}
#endif
