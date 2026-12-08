import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatSyncParityTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let owner = LocalProfileID()

        init() throws {
            root = URL(fileURLWithPath: "/private/tmp/fusion-sync-parity-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }

        var store: NativeChatFolderStore { .init(rootURL: root, ownerID: owner) }
        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private actor Profile: NativeDeviceProfileProviding {
        let owner: LocalProfileID
        private var sequence: UInt64 = 0
        init(_ owner: LocalProfileID) { self.owner = owner }
        func bootstrap() -> LocalProfileID { owner }
        func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
            guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
            sequence += 1
            return try NativeChatMutationID(sequence: sequence)
        }
    }

    func testNewSendPersistsAttachmentNamesWhileLegacySendReportsMissingDetails() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let service = NativeChatLibraryService(ownerID: fixture.owner, profile: Profile(fixture.owner),
            storage: NativeChatFolderThreadStorage(rootURL: fixture.root, owner: fixture.owner))
        await service.load()
        let thread = try await service.createThread()
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id, selectionGeneration: 1,
            requestID: UUID().uuidString.lowercased())
        let attachment = NativeChatSyncAttachment(fileName: "fixture.txt", size: 42)
        let pending = try service.makePendingBeginExecution(prompt: "Read the file", userMessageID: UUID(),
            assistantMessageID: UUID(), provider: .developerDefault, owner: owner,
            composerAttachmentsIncluded: true, syncAttachments: [attachment])
        try service.reserveRun(owner)
        _ = try await service.beginExecution(pending)
        _ = try await service.terminalizeExecution(owner: owner, status: .cancelled)
        service.releaseRun(owner)
        let outgoing = try await fixture.store.syncSnapshot(threadID: thread.id)
        XCTAssertEqual(outgoing.messages.first?.attachments, [attachment])
        XCTAssertNil(outgoing.messages.first?.attachmentDetailsUnavailable)

        let legacy = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Older attached prompt",
            createdAtMilliseconds: 1_000, composerAttachmentsIncluded: true)
        let head = try await fixture.store.create(metadata: .init(ownerID: fixture.owner,
            createdAtMilliseconds: 1_000), initialRecords: [
                .init(messages: [legacy], updatedAtMilliseconds: 1_000)
            ]).metadata
        let historical = try await fixture.store.syncSnapshot(threadID: head.id)
        XCTAssertNil(historical.messages.first?.attachments)
        XCTAssertEqual(historical.messages.first?.attachmentDetailsUnavailable, true)
    }

    func testLocalCitationsAndToolOutcomesRoundTripWithoutRawPayloads() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let user = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Find the note",
            createdAtMilliseconds: 1_000)
        let assistant = try NativeChatMessageRecord(id: UUID(), role: .assistant, content: "Found it",
            createdAtMilliseconds: 2_000,
            memoryCitation: .init(vaultID: UUID(), paths: ["shared/fixture.md"]))
        let execution = try NativeChatExecutionRecord(executionID: UUID().uuidString.lowercased(),
            userMessageID: user.id, assistantMessageID: assistant.id, startedAtMilliseconds: 1_000,
            completedAtMilliseconds: 2_000, providerKind: "fixture", providerID: "fixture",
            modelID: "fixture", status: .complete)
        let tool = try NativeChatToolRecord(executionID: execution.executionID, callID: "call",
            sequence: 1, toolName: "browser_snapshot", requestedAtMilliseconds: 1_000,
            outcome: .init(status: .completed, observedAtMilliseconds: 2_000,
                output: .init(browserObservedUTF8: "private raw fixture")), delivery: .delivered)
        let head = try await fixture.store.create(metadata: .init(ownerID: fixture.owner,
            createdAtMilliseconds: 1_000), initialRecords: [
                .init(messages: [user, assistant], executions: [execution], toolRecords: [tool],
                    updatedAtMilliseconds: 2_000)
            ]).metadata
        let outgoing = try await fixture.store.syncSnapshot(threadID: head.id)
        XCTAssertEqual(outgoing.messages.last?.citations, [.init(label: "fixture.md", url: nil)])
        XCTAssertEqual(outgoing.messages.last?.toolSummaries, ["browser_snapshot: completed"])
        XCTAssertNil(try JSONEncoder().encode(outgoing).range(of: Data("private raw fixture".utf8)))

        let importedFixture = try Fixture(); defer { importedFixture.remove() }
        _ = try await importedFixture.store.mergeSyncSnapshot(outgoing, expectedLocalRevision: nil)
        let imported = try await importedFixture.store.syncSnapshot(threadID: head.id)
        XCTAssertEqual(imported.messages.last?.messageId, assistant.id)
        XCTAssertEqual(imported.messages.last?.citations, outgoing.messages.last?.citations)
        XCTAssertEqual(imported.messages.last?.toolSummaries, outgoing.messages.last?.toolSummaries)
    }

    func testFailedPartialHasStableStatusAndImportedSummaryFeedsNextContext() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let metadata = NativeChatFolderMetadata(ownerID: fixture.owner, createdAtMilliseconds: 1_000)
        let user = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Question",
            createdAtMilliseconds: 1_000)
        let executionID = UUID().uuidString.lowercased()
        let running = try NativeChatExecutionRecord(executionID: executionID, userMessageID: user.id,
            startedAtMilliseconds: 1_000, providerKind: "fixture", providerID: "fixture",
            modelID: "fixture", status: .running)
        let failed = try NativeChatExecutionRecord(executionID: executionID, userMessageID: user.id,
            startedAtMilliseconds: 1_000, completedAtMilliseconds: 2_000, providerKind: "fixture",
            providerID: "fixture", modelID: "fixture", status: .error, failureCode: .providerFailure)
        let receipt = try NativeChatMutationReceipt(mutationID: NativeChatMutationID(sequence: 3),
            kind: .terminalExecution, threadID: metadata.id, resultingThreadRevision: 3,
            messageID: nil, executionID: executionID, payloadDigest: Data(repeating: 7, count: 32),
            committedGeneration: 3, digestSchemaVersion: .currentV4)
        let partial = try NativeChatResponseState(executionID: executionID, sequence: 1,
            content: "Saved partial", isTruncated: false, lastMutationReceipt: receipt)
        _ = try await fixture.store.create(metadata: metadata, initialRecords: [
            .init(messages: [user], executions: [running], updatedAtMilliseconds: 1_000),
            .init(executions: [failed], responseStates: [partial], updatedAtMilliseconds: 2_000)
        ])
        let first = try await fixture.store.syncSnapshot(threadID: metadata.id)
        let second = try await fixture.store.syncSnapshot(threadID: metadata.id)
        XCTAssertEqual(first.messages.last?.status, .failed)
        XCTAssertEqual(first.messages.last?.text, "Saved partial")
        XCTAssertEqual(first.messages.last?.messageId, second.messages.last?.messageId)
        let echoed = NativeChatSyncSnapshot(chat: .init(chatId: metadata.id, revision: first.chat.revision,
            title: first.chat.title, createdAt: first.chat.createdAt, updatedAt: first.chat.updatedAt,
            pinned: false, archived: false,
            summary: .init(text: "Remote orientation through partial",
                throughMessageId: try XCTUnwrap(first.messages.last?.messageId), createdAt: 2_000)),
            messages: first.messages)
        _ = try await fixture.store.mergeSyncSnapshot(echoed,
            expectedLocalRevision: first.chat.revision, preferRemoteMetadata: true)
        let afterEcho = try await fixture.store.syncSnapshot(threadID: metadata.id)
        XCTAssertEqual(afterEcho.chat.summary?.text, "Remote orientation through partial")
        XCTAssertEqual(afterEcho.messages.last?.messageId, first.messages.last?.messageId)

        let importedID = UUID(), importedUserID = UUID(), importedAnswerID = UUID()
        let imported = NativeChatSyncSnapshot(chat: .init(chatId: importedID, revision: 1,
            title: "Imported", createdAt: 1_000, updatedAt: 3_000, pinned: false, archived: false,
            summary: .init(text: "Imported orientation", throughMessageId: importedAnswerID,
                createdAt: 3_000)), messages: [
                .init(chatId: importedID, messageId: importedUserID, createdAt: 1_000,
                    role: .user, text: "Old question"),
                .init(chatId: importedID, messageId: importedAnswerID, createdAt: 2_000,
                    role: .assistant, text: "Old answer")
            ])
        _ = try await fixture.store.mergeSyncSnapshot(imported, expectedLocalRevision: nil)
        let head = try await fixture.store.metadata(threadID: importedID)
        let context = try await fixture.store.captureContext(threadID: importedID,
            expectedRevision: head.revision, maximumMessages: 10, maximumUTF8Bytes: 16_384)
        XCTAssertEqual(context.priorCheckpoint?.summary, "Imported orientation")
        XCTAssertTrue(context.messages.isEmpty)
    }

    func testImportedPresentationKeepsExactTextAndLegacyProjectionReadable() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let chatID = UUID(), userID = UUID(), assistantID = UUID()
        let incoming = NativeChatSyncSnapshot(chat: .init(chatId: chatID, revision: 1,
            title: "Imported presentation", createdAt: 1_000, updatedAt: 2_000,
            pinned: false, archived: false), messages: [
                .init(chatId: chatID, messageId: userID, createdAt: 1_000, role: .user,
                    text: "Exact attached question", attachments: [.init(fileName: "note.txt", size: 42)]),
                .init(chatId: chatID, messageId: assistantID, createdAt: 2_000, role: .assistant,
                    text: "Exact partial answer", status: .failed)
            ])
        _ = try await fixture.store.mergeSyncSnapshot(incoming, expectedLocalRevision: nil)
        let head = try await fixture.store.metadata(threadID: chatID)
        let page = try await fixture.store.page(threadID: chatID)
        let thread = try NativeChatFolderThreadStorage.project(head, page.records)
        XCTAssertEqual(thread.messages.map(\.content), ["Exact attached question", "Exact partial answer"])
        XCTAssertEqual(thread.messages.map(\.isHostedWide), [true, true])
        XCTAssertEqual(thread.messages.map { $0.legacyHostedProjection.content },
            ["Exact attached question", "Open this message in a newer version of Fusion."])
        let legacyJSON = try JSONEncoder().encode(thread.messages[0].legacyHostedProjection)
        XCTAssertNil(legacyJSON.range(of: Data("hostedPresentation".utf8)))
        let presented = NativeChatTranscriptPresenter.items(for: thread).compactMap { item
            -> NativeChatPaneMessage? in
            if case .message(let message, _) = item { return message }
            return nil
        }
        XCTAssertEqual(presented.first?.hostedPresentation?.attachments?.first?.fileName, "note.txt")
        XCTAssertEqual(presented.first?.hostedPresentation?.attachments?.first?.size, 42)
        XCTAssertEqual(presented.last?.hostedPresentation?.status, .failed)
        XCTAssertEqual(presented.last?.content, "Exact partial answer")
    }
}
