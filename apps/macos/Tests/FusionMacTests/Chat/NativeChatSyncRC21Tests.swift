import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Opt-in integration against a fresh synthetic database using the pinned rc.21 store.
@MainActor
final class NativeChatSyncRC21Tests: XCTestCase {
    func testFirstMessageTitleDoesNotConflictWithTheServersOwnTitle() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let chat = try await fixture.makeChat()
        let empty = try await fixture.sync("empty-chat")
        XCTAssertEqual(empty.conflicts, 0)
        try await finishTurn(in: fixture, chat: chat, prompt: "Keep  the two spaces in the project title",
                             answer: "The first reply is finished.")
        let uploaded = try await fixture.sync("automatic-title")
        XCTAssertEqual(uploaded.conflicts, 0)
        let uploadedMessages = try await fixture.remoteMessages(chat.id)
        XCTAssertEqual(uploadedMessages.count, 2)
    }

    func testTwoTurnsWithDeclinedReviewsKeepSyncing() async throws {
        try await reviewedTurns(secondDecision: .declined)
    }

    func testTwoTurnsWithApprovedSecondReviewKeepSyncing() async throws {
        try await reviewedTurns(secondDecision: .acceptedForThisAttempt)
    }

    func testSecondReplyWithLineBreakKeepsSyncing() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let chat = try await fixture.makeChat()
        try await finishTurn(in: fixture, chat: chat, prompt: "First turn", answer: "First reply.")
        let first = try await fixture.sync("first-finished")
        XCTAssertEqual(first.conflicts, 0)
        try await finishTurn(in: fixture, chat: chat, prompt: "Second turn", answer: "Second reply.\n")
        let second = try await fixture.sync("second-line-break")
        XCTAssertEqual(second.conflicts, 0)
        let messages = try await fixture.remoteMessages(chat.id)
        XCTAssertEqual(messages.count, 4)
        XCTAssertTrue(messages.contains { $0.text == "Second reply." })
        let echoed = try await fixture.sync("second-line-break-echo")
        XCTAssertEqual(echoed.conflicts, 0)
        let (local, _) = try await fixture.storage.logicalPage(threadID: chat.id, before: nil)
        XCTAssertTrue(local.messages.contains { $0.content == "Second reply.\n" })
    }

    func testStoppedPartialWithALineBreakKeepsSyncing() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let chat = try await fixture.makeChat()
        try await finishTurn(in: fixture, chat: chat, prompt: "First turn", answer: "First reply.")
        let first = try await fixture.sync("first-finished")
        XCTAssertEqual(first.conflicts, 0)
        let owner = try await beginTurn(in: fixture, chat: chat, prompt: "Turn stopped by the person")
        defer { fixture.library.releaseRun(owner) }
        _ = try fixture.library.admitResponseDelta("Partial text.\n", owner: owner)
        fixture.library.recordUserStop(owner: owner)
        _ = try await fixture.library.prepareTerminalExecution(owner: owner, status: .cancelled).value
        let stopped = try await fixture.sync("stop-with-line-break")
        XCTAssertEqual(stopped.conflicts, 0)
        let messages = try await fixture.remoteMessages(chat.id)
        XCTAssertEqual(messages.count, 4)
        XCTAssertTrue(messages.contains { $0.status == .partial && $0.text == "Partial text." })
        let echoed = try await fixture.sync("stopped-line-break-echo")
        XCTAssertEqual(echoed.conflicts, 0)
    }

    func testTwoNativeProfilesKeepTheirDifferentTextAndPublishLaterMessages() async throws {
        let first = try Fixture()
        defer { first.remove() }
        let second = try Fixture()
        defer { second.remove() }
        let chat = try await first.makeChat()
        try await finishTurn(in: first, chat: chat, prompt: "Shared question", answer: "Shared answer.")
        _ = try await first.sync("first-profile-shared-turn")
        try await second.enable()
        _ = try await second.sync("second-profile-import")
        let firstBase = try await first.storage.syncSnapshot(threadID: chat.id)
        let secondBase = try await second.storage.syncSnapshot(threadID: chat.id)
        let disputed = UUID()
        let time = max(firstBase.chat.updatedAt, secondBase.chat.updatedAt) + 1
        try await first.append(to: chat.id, messageID: disputed, text: "First profile version.", time: time)
        try await second.append(to: chat.id, messageID: disputed, text: "Second profile version.", time: time)
        _ = try await first.sync("first-profile-publishes-version")
        let difference = try await second.sync("second-profile-keeps-both-versions")
        XCTAssertEqual(difference.conflicts, 1)
        let later = UUID()
        try await second.append(to: chat.id, messageID: later, text: "Later message from the second profile.", time: time + 1)
        _ = try await second.sync("second-profile-publishes-later-message")
        _ = try await first.sync("first-profile-imports-later-message")

        let canonical = try await first.storage.syncSnapshot(threadID: chat.id)
        let local = try await second.storage.syncSnapshot(threadID: chat.id)
        XCTAssertEqual(canonical.messages.first { $0.messageId == disputed }?.text, "First profile version.")
        XCTAssertEqual(local.messages.first { $0.messageId == disputed }?.text, "Second profile version.")
        XCTAssertEqual(canonical.messages.filter { $0.messageId == later }.map(\.text),
                       ["Later message from the second profile."])
        let library = try await second.storage.load(ownerID: second.owner)
        let copy = try XCTUnwrap(library.threads.first { $0.id != chat.id })
        let otherVersion = try await second.storage.syncSnapshot(threadID: copy.id)
        XCTAssertTrue(otherVersion.messages.contains { $0.messageId == disputed && $0.text == "First profile version." })
    }

    private func reviewedTurns(secondDecision: NativeChatToolReviewDisposition) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let chat = try await fixture.makeChat()
        let clock = ContinuousClock()
        let firstSent = clock.now
        try await reviewTurn(in: fixture, chat: chat, turn: "first", prompt: "Rename the sample file",
                             tool: "movePath", decision: .declined, syncDuringReview: false)
        let first = try await fixture.sync("first-finished")
        XCTAssertEqual(first.conflicts, 0)
        let firstMessages = try await fixture.remoteMessages(chat.id)
        XCTAssertEqual(firstMessages.count, 2)
        try await clock.sleep(until: firstSent + .seconds(30))
        try await reviewTurn(in: fixture, chat: chat, turn: "second", prompt: "Delete the second sample file",
                             tool: "trashPath", decision: secondDecision, syncDuringReview: true)
        let second = try await fixture.sync("second-finished")
        XCTAssertEqual(second.conflicts, 0)
        let secondMessages = try await fixture.remoteMessages(chat.id)
        XCTAssertEqual(secondMessages.count, 4)
        let (local, _) = try await fixture.storage.logicalPage(threadID: chat.id, before: nil)
        XCTAssertEqual(Set(secondMessages.map(\.text)), Set(local.messages.map(\.content)))
    }

    private func reviewTurn(in fixture: Fixture, chat: NativeChatThreadRecord, turn: String,
                            prompt: String, tool: String, decision: NativeChatToolReviewDisposition,
                            syncDuringReview: Bool) async throws {
        let library = fixture.library
        let owner = try await beginTurn(in: fixture, chat: chat, prompt: prompt)
        defer { library.releaseRun(owner) }
        let project = fixture.root.appendingPathComponent("project", isDirectory: true)
        if !FileManager.default.fileExists(atPath: project.path) {
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
        let path = turn + ".txt"
        let file = project.appendingPathComponent(path)
        try Data("Synthetic project content.".utf8).write(to: file)
        let recycled = fixture.root.appendingPathComponent("synthetic-trash-" + turn)
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true,
            recoveryLocation: .custom(fixture.root.appendingPathComponent("recovery", isDirectory: true)),
            deleteRecycler: { staged in
                do { try FileManager.default.moveItem(at: staged, to: recycled); return recycled }
                catch { return nil }
            })
        let destination = tool == "movePath" ? "renamed.txt" : nil
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(),
            grantID: host.grantID, toolName: tool, arguments: .init(path: path, destination: destination))
        _ = try await library.beginToolCall(owner: owner, callID: call.callID, toolName: tool, relativePath: path)
        let review = try await host.prepareMutation(call)
        if syncDuringReview {
            let waiting = try await fixture.sync(turn + "-waiting-for-review")
            XCTAssertEqual(waiting.conflicts, 0)
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        }
        let approved = decision == .acceptedForThisAttempt
        if approved {
            let result = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
            XCTAssertTrue(result.success, result.output)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        } else {
            await host.cancelPendingMutation(reviewID: review.id)
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        }
        _ = try await library.recordToolOutcome(owner: owner, callID: call.callID,
            outcome: .init(status: approved ? .completed : .denied,
                           observedAtMilliseconds: NativeChatMessageRecord.milliseconds(.now)))
        _ = try await library.resolveToolDelivery(owner: owner, callID: call.callID, delivery: .delivered)
        let saved = try await library.completeExecution(text: approved ? "I applied the edit." : "I left the file alone.",
            finishReason: "stop", usage: nil, owner: owner)
        XCTAssertEqual(saved.toolHistory?.records.first { $0.callID == call.callID }?.outcome?.status,
            approved ? .completed : .denied)
    }

    private func finishTurn(in fixture: Fixture, chat: NativeChatThreadRecord, prompt: String, answer: String) async throws {
        let owner = try await beginTurn(in: fixture, chat: chat, prompt: prompt)
        defer { fixture.library.releaseRun(owner) }
        _ = try await fixture.library.completeExecution(text: answer, finishReason: "stop", usage: nil, owner: owner)
    }

    private func beginTurn(in fixture: Fixture, chat: NativeChatThreadRecord,
                           prompt: String) async throws -> NativeChatRunOwner {
        let owner = NativeChatRunOwner(paneID: fixture.paneID, threadID: chat.id, selectionGeneration: 1,
            requestID: UUID().uuidString.lowercased())
        try fixture.library.reserveRun(owner)
        do {
            _ = try await fixture.library.beginExecution(prompt: prompt, userMessageID: UUID(),
                assistantMessageID: UUID(), provider: .developerDefault, owner: owner)
            return owner
        } catch {
            fixture.library.releaseRun(owner)
            throw error
        }
    }

    private struct Fixture {
        let owner: LocalProfileID
        let paneID = UUID()
        let root: URL
        let storage: NativeChatFolderThreadStorage
        let library: NativeChatLibraryService
        let coordinator: NativeChatSyncCoordinator
        let binding: NativeChatSyncCoordinator.Binding
        let client: NativeChatSyncClient
        let transport: LoopbackTransport

        @MainActor init() throws {
            guard let portValue = ProcessInfo.processInfo.environment["FUSION_RC21_FIXTURE_PORT"] else {
                throw XCTSkip("Requires the private rc.21 loopback fixture")
            }
            let port = try XCTUnwrap(UInt16(portValue))
            let issuer = try NativeIssuer("https://chat-sync.fixture.invalid")
            let session = try NativeSession(issuer: issuer, sessionId: UUID(),
                account: NativeAccount(ownerId: "synthetic-mac-step-a", displayName: "Synthetic fixture",
                    email: "fixture@example.invalid"), expiresAt: .now + 600,
                capabilities: NativeCapability.allCases, consentScope: .chatSync)
            let grant = try NativeSessionGrant(session: session,
                accessToken: NativeAccessToken("fna1_" + String(repeating: "s", count: 43)))
            let profile = LocalProfileID()
            owner = profile
            binding = .init(key: session.key, profile: profile)
            transport = LoopbackTransport(port: port)
            client = .init(grant: grant, transport: transport, authorize: {}, now: { .now })
            let scratch = try XCTUnwrap(ProcessInfo.processInfo.environment["FUSION_RC21_FIXTURE_SCRATCH"])
            root = URL(fileURLWithPath: scratch, isDirectory: true)
                .appendingPathComponent("rc21-mac-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            storage = NativeChatFolderThreadStorage(rootURL: root, owner: profile)
            library = .init(ownerID: profile, profile: Profile(owner: profile), storage: storage)
            coordinator = .init(storage: storage)
        }

        @MainActor func makeChat() async throws -> NativeChatThreadRecord {
            _ = try await storage.load(ownerID: owner)
            await library.load()
            XCTAssertEqual(library.state, .ready)
            let project = try NativeChatProjectReference(key: String(repeating: "c", count: 64),
                displayName: "Synthetic project")
            let chat = try await library.createThread(project: project)
            _ = try await coordinator.setEnabled(true, binding: binding, authorize: {})
            return chat
        }

        func enable() async throws {
            _ = try await storage.load(ownerID: owner)
            _ = try await coordinator.setEnabled(true, binding: binding, authorize: {})
        }

        func append(to threadID: UUID, messageID: UUID, text: String, time: Int64) async throws {
            let before = try await storage.syncSnapshot(threadID: threadID)
            let old = before.chat
            let header = NativeChatSyncChat(chatId: threadID, revision: old.revision, title: old.title,
                createdAt: old.createdAt, updatedAt: time, pinned: old.pinned, archived: old.archived, summary: old.summary)
            let message = NativeChatSyncMessage(chatId: threadID, messageId: messageID, createdAt: time,
                role: .assistant, text: text)
            _ = try await storage.mergeSyncSnapshot(.init(chat: header, messages: before.messages + [message]),
                expectedLocalRevision: old.revision)
        }

        func sync(_ phase: String) async throws -> NativeChatSyncCoordinator.Status {
            await transport.setPhase(phase)
            return try await coordinator.synchronize(binding: binding, client: client)
        }

        func remoteMessages(_ threadID: UUID) async throws -> [NativeHostedChatSyncMessage] {
            await transport.setPhase("inspect-remote")
            let page = try await client.snapshot(pageToken: nil)
            XCTAssertFalse(page.hasMore)
            return page.entries.compactMap { entry in
                if case .message(let message) = entry, message.chatId == threadID.uuidString.lowercased() {
                    return message
                }
                return nil
            }.sorted { $0.createdAt < $1.createdAt }
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private actor Profile: NativeDeviceProfileProviding {
        let owner: LocalProfileID
        var sequence: UInt64 = 0

        init(owner: LocalProfileID) { self.owner = owner }

        func bootstrap() -> LocalProfileID { owner }

        func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
            guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
            sequence += 1
            return try NativeChatMutationID(sequence: sequence)
        }
    }

    private actor LoopbackTransport: NativeHTTPTransport {
        let port: UInt16
        let wire = CookieFreeNativeHTTPTransport(requestTimeout: 3, resourceTimeout: 5)
        var phase = "start"

        init(port: UInt16) { self.port = port }

        func setPhase(_ phase: String) { self.phase = phase }

        func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
            guard let original = request.url, var address = URLComponents(url: original, resolvingAgainstBaseURL: false),
                  address.scheme == "https", address.host == "chat-sync.fixture.invalid", address.port == nil,
                  address.path == "/api/native/v1/chat-sync" else {
                throw NativeIdentityError.invalidProtocol
            }
            address.scheme = "http"
            address.host = "127.0.0.1"
            address.port = Int(port)
            var local = request
            local.url = address.url
            local.setValue(phase, forHTTPHeaderField: "X-Synthetic-Phase")
            let result = try await wire.send(local, maximumResponseBytes: maximumResponseBytes)
            guard result.url == address.url else { throw NativeIdentityError.invalidProtocol }
            return .init(statusCode: result.statusCode, url: original, mimeType: result.mimeType,
                data: result.data, retryAfter: result.retryAfter)
        }
    }
}
