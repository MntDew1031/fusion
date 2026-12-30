import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatBranchPublicationRecoveryTests: XCTestCase {
    func testInvalidChildLeavesNoChatEvenWhenDamageIsBeforeTheTail() async throws {
        let fixture = try RepairFixture()
        defer { fixture.remove() }
        let parent = NativeChatFolderMetadata(ownerID: fixture.owner, createdAtMilliseconds: 1)
        let question = try fixture.message(.user, "Original question", 10)
        let answer = try fixture.message(.assistant, "Original answer", 20)
        let source = try await fixture.disk.create(metadata: parent, initialRecords: [
            .init(messages: [question, answer], updatedAtMilliseconds: 20)
        ])
        let library = await fixture.library()
        let invalid = try fixture.message(.user, "Invalid earlier timestamp", 15)
        let tail = try (1...40).map { i in
            try fixture.message(i.isMultiple(of: 2) ? .assistant : .user, "Fixture turn \(i)", Int64(20 + i))
        }

        for additions in [[invalid], [invalid] + tail] {
            let id = UUID()
            let owner = NativeChatBranchOperationOwner(operationID: id, paneID: UUID(),
                sourceThreadID: parent.id, selectionGeneration: 1, confirmationID: UUID())
            let task = try library.startBranchOperation(owner: owner) {
                do {
                    _ = try await library.commitMessageBranch(owner: owner, revision: source.metadata.revision,
                        messageID: answer.id, appending: additions, preservingSourceHistory: true,
                        initializeSelection: { _ in })
                    XCTFail("An invalid child was published")
                } catch let error as NativeChatLibraryError {
                    XCTAssertEqual(error, .invalidTimestamp)
                } catch {
                    XCTFail("Validation surfaced only after publication: \(error)")
                }
            }
            await task.value
            XCTAssertNil(library.thread(id: id))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.folder(id).path))
            XCTAssertTrue(try fixture.stagingNames().isEmpty)
        }
        let after = try await fixture.disk.snapshot(threadID: parent.id)
        XCTAssertEqual(after, source)
    }

    func testRecoverTheWholeOldChildWithAnExactBackupAndKeepSyncUsable() async throws {
        let fixture = try RepairFixture()
        defer { fixture.remove() }
        let old = try await fixture.legacyChild()
        let library = await fixture.library()
        XCTAssertTrue(library.isReady)
        XCTAssertNotNil(library.thread(id: old.child))
        try await library.hydrateFolderThread(old.parent)
        let beforeSync = try await fixture.disk.syncSnapshot(threadID: old.child)
        let parentSync = try await fixture.disk.syncSnapshot(threadID: old.parent)
        try await library.hydrateFolderThread(old.child)

        let imported = try await fixture.disk.transaction(threadID: old.child, id: old.finishedRecord)
        let opening = try await fixture.disk.transaction(threadID: old.child, id: old.openedRecord)
        let prompt = try await fixture.disk.transaction(threadID: old.child, id: old.promptRecord)
        XCTAssertNil(imported?.toolRecords.first?.review)
        XCTAssertNil(opening?.toolRecords.first?.review)
        XCTAssertEqual(imported?.toolRecords.first?.outcome?.status, .denied)
        XCTAssertEqual(imported?.toolRecords.first?.delivery, .delivered)
        XCTAssertEqual(prompt?.messages.first?.localAttachments?.first?.name, "trail.py")
        XCTAssertEqual(prompt?.syncAttachmentsByMessageID?.values.first?.first?.fileName, "trail.py")
        XCTAssertEqual(library.thread(id: old.child)?.title, "Legacy kept conversation")
        XCTAssertEqual(library.thread(id: old.parent)?.toolHistory?.records.first?.review?.disposition, .declined)
        let childAfter = try await fixture.disk.syncSnapshot(threadID: old.child)
        let parentAfter = try await fixture.disk.syncSnapshot(threadID: old.parent)
        XCTAssertEqual(childAfter.messages, beforeSync.messages)
        XCTAssertEqual(parentAfter, parentSync)
        XCTAssertEqual(try Data(contentsOf: fixture.journal(old.parent)), old.parentBytes)
        let backups = try fixture.backupJournals()
        XCTAssertEqual(try backups.map { try Data(contentsOf: $0) }, [old.childBytes])
        if let backup = backups.first {
            XCTAssertEqual(try Data(contentsOf: backup.deletingLastPathComponent().appendingPathComponent("meta.json")), old.childMeta)
        }
        try await library.hydrateFolderThread(old.child)
        XCTAssertEqual(try fixture.backupJournals(), backups)

        let export = fixture.root.appendingPathComponent("sync-export")
        try await fixture.disk.createPreOptInSyncBackup(destination: export)
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            export.appendingPathComponent("chats-v2/\(old.child.uuidString)/messages.jsonl").path))
    }

    func testRepairCanRestartAfterBackupAndAfterTheAtomicSwap() async throws {
        for interruption: NativeChatFolderStore.Phase in [.stagingSynced, .branchRepairSwapped, .chatPublished] {
            let fixture = try RepairFixture()
            defer { fixture.remove() }
            let old = try await fixture.legacyChild()
            let faulting = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner, checkpoint: { phase in
                if phase == interruption { throw SimulatedRepairInterruption.stopped }
            })
            let head = try await faulting.metadata(threadID: old.child)
            do {
                _ = try await faulting.presentationSnapshot(threadID: old.child, expected: head)
                XCTFail("Expected interruption at the durable repair boundary")
            } catch SimulatedRepairInterruption.stopped {}
            let original = try fixture.backupJournals()
            XCTAssertEqual(try original.map { try Data(contentsOf: $0) }, [old.childBytes])
            if interruption == .stagingSynced {
                XCTAssertEqual(try Data(contentsOf: fixture.journal(old.child)), old.childBytes)
            } else {
                var otherStagingName: String?
                if interruption == .branchRepairSwapped {
                    let staged = try fixture.stagingNames()
                    XCTAssertEqual(staged.count, 1)
                    let originalStagingName = try XCTUnwrap(staged.first)
                    let originalStaging = fixture.root.appendingPathComponent("chats-v2/.staging/\(originalStagingName)")
                    XCTAssertEqual(try Data(contentsOf: originalStaging.appendingPathComponent("messages.jsonl")), old.childBytes)
                    // A same-store acknowledgement must retire only this swap's
                    // original. A different staged directory remains untouched.
                    let other = UUID().uuidString
                    let unrelated = fixture.root.appendingPathComponent("chats-v2/.staging/\(other)")
                    try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false,
                                                            attributes: [.posixPermissions: 0o700])
                    let unrelatedMetadata = unrelated.appendingPathComponent("meta.json")
                    try Data("unrelated stage".utf8).write(to: unrelatedMetadata)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unrelatedMetadata.path)
                    otherStagingName = other
                }
                let acknowledged = try await faulting.presentationSnapshot(threadID: old.child, expected: head)
                XCTAssertEqual(acknowledged.metadata.revision, head.revision)
                XCTAssertLessThan(acknowledged.metadata.committedBytes, head.committedBytes)
                if let otherStagingName {
                    XCTAssertEqual(try fixture.stagingNames(), [otherStagingName],
                        "The same store must retire its exact swapped-out original before any new prepare")
                    let unrelated = fixture.root.appendingPathComponent("chats-v2/.staging/\(otherStagingName)/meta.json")
                    XCTAssertEqual(try Data(contentsOf: unrelated), Data("unrelated stage".utf8))
                    XCTAssertEqual(try fixture.backupJournals().map { try Data(contentsOf: $0) }, [old.childBytes])
                }
            }
            let reopened = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
            let current = try await reopened.metadata(threadID: old.child)
            _ = try await reopened.presentationSnapshot(threadID: old.child, expected: current)
            let repaired = try await reopened.transaction(threadID: old.child, id: old.finishedRecord)
            XCTAssertNil(repaired?.toolRecords.first?.review)
            XCTAssertEqual(repaired?.toolRecords.first?.outcome?.status, .denied)
            XCTAssertEqual(try fixture.backupJournals(), original)
            XCTAssertTrue(try fixture.stagingNames().isEmpty)
        }
    }

    func testKeepProjectsStoppedPartialAsInertPublicHistoryInOrder() async throws {
        let fixture = try RepairFixture()
        defer { fixture.remove() }
        let library = await fixture.library()
        let source = try await library.createThread()
        let run = NativeChatRunOwner(paneID: UUID(), threadID: source.id,
            selectionGeneration: 1, requestID: UUID().uuidString.lowercased())
        try library.reserveRun(run)
        _ = try await library.beginExecution(prompt: "Original prompt", userMessageID: UUID(),
            assistantMessageID: UUID(), provider: .developerDefault, owner: run)
        let sourceDelta = "<think>Source-only tagged thought.</think>Exact stopped partial.\nSecond line."
        _ = try library.admitResponseDelta(sourceDelta, owner: run)
        let stopped = try await library.terminalizeExecution(owner: run, status: .cancelled,
            unfinishedReasoning: "Source-only private reasoning")
        library.releaseRun(run)
        let original = try XCTUnwrap(stopped.messages.last)
        let originalReceipt = try XCTUnwrap(stopped.responseStates.last?.lastMutationReceipt)
        XCTAssertEqual(original.content, "Original prompt")
        XCTAssertEqual(stopped.responseStates.last?.content, sourceDelta)
        XCTAssertEqual(stopped.executions.last?.unfinishedReasoning, "Source-only private reasoning")

        let sidePrompt = try NativeChatMessageRecord(role: .user, content: "Side question")
        let sideAnswer = try NativeChatMessageRecord(role: .assistant, content: "Side answer")
        let branchID = UUID()
        let branchOwner = NativeChatBranchOperationOwner(operationID: branchID, paneID: UUID(),
            sourceThreadID: source.id, selectionGeneration: 1, confirmationID: UUID())
        let task = try library.startBranchOperation(owner: branchOwner) {
            do {
                _ = try await library.commitMessageBranch(owner: branchOwner, revision: stopped.revision,
                    messageID: original.id, appending: [sidePrompt, sideAnswer],
                    preservingSourceHistory: true, initializeSelection: { _ in })
            } catch {
                XCTFail("A valid stopped partial must keep as public history: \(error)")
            }
        }
        await task.value

        let kept = try XCTUnwrap(library.thread(id: branchID))
        XCTAssertEqual(kept.messages.map(\.content), ["Original prompt", "Exact stopped partial.\nSecond line.",
            "Side question", "Side answer"])
        XCTAssertEqual(Array(kept.messages.map(\.id).suffix(2)), [sidePrompt.id, sideAnswer.id])
        XCTAssertTrue(kept.messages.allSatisfy { $0.reasoning == nil })
        XCTAssertTrue(kept.responseStates.isEmpty)
        XCTAssertNil(kept.executions.last?.unfinishedReasoning)
        XCTAssertNil(kept.toolHistory)
        let reopened = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let onDisk = try await reopened.snapshot(threadID: branchID)
        XCTAssertEqual(onDisk.page.records.reversed().flatMap(\.messages).map(\.content),
            kept.messages.map(\.content))
        XCTAssertTrue(onDisk.page.records.allSatisfy {
            $0.runReceipt == nil && $0.runRequestDigest == nil && $0.responseStates.isEmpty
        })
        let sourceAfter = try await fixture.disk.snapshot(threadID: source.id)
        let terminal = sourceAfter.page.records.flatMap(\.responseStates).first(where: {
            $0.lastMutationReceipt?.kind == .terminalExecution
        })
        XCTAssertEqual(terminal?.lastMutationReceipt, originalReceipt)
        XCTAssertEqual(terminal?.content, sourceDelta)
    }

    func testRepairKeepsRenamedHistoryWithARevisionGapAndAParentReviewAwaitingDecision() async throws {
        let fixture = try RepairFixture()
        defer { fixture.remove() }
        let old = try await fixture.legacyChild(pendingReview: true, renameAndAppend: true)
        let library = await fixture.library()
        try await library.hydrateFolderThread(old.child)
        let opened = try await fixture.disk.transaction(threadID: old.child, id: old.openedRecord)
        XCTAssertNil(opened?.toolRecords.first?.review)
        XCTAssertEqual(library.thread(id: old.child)?.title, "Renamed kept conversation")
        XCTAssertEqual(library.thread(id: old.child)?.messages.last?.content, "Text after rename")
        XCTAssertEqual(try fixture.backupJournals().map { try Data(contentsOf: $0) }, [old.childBytes])
    }

    func testAnUnrelatedReviewIsNeverChangedOrAllowedToBlockAnotherChat() async throws {
        let fixture = try RepairFixture()
        defer { fixture.remove() }
        let old = try await fixture.legacyChild(matchingLineage: false, extraTurns: 0)
        let library = await fixture.library()
        do {
            try await library.hydrateFolderThread(old.child)
            XCTFail("An unrelated review has no proven Side Chat recovery")
        } catch NativeChatLibraryError.invalidExecution {}
        try await library.hydrateFolderThread(old.parent)
        XCTAssertNotNil(library.thread(id: old.parent)?.toolHistory?.records.first?.review)
        XCTAssertTrue(try fixture.backupJournals().isEmpty)
        XCTAssertEqual(try Data(contentsOf: fixture.journal(old.child)), old.childBytes)
        XCTAssertEqual(try Data(contentsOf: fixture.journal(old.parent)), old.parentBytes)
    }

    func testRepairBacksUpAnEntireTornJournalBeforeAnyReadSettlesIt() async throws {
        let fixture = try RepairFixture()
        defer { fixture.remove() }
        let old = try await fixture.legacyChild()
        let original = old.childBytes + Data("{\"incomplete\":".utf8)
        try original.write(to: fixture.journal(old.child))

        let library = await fixture.library()
        XCTAssertTrue(library.isReady)
        _ = try await fixture.disk.syncSnapshot(threadID: old.child)
        let export = fixture.root.appendingPathComponent("before-opening")
        try await fixture.disk.createPreOptInSyncBackup(destination: export)
        let exported = export.appendingPathComponent("chats-v2/\(old.child.uuidString)/messages.jsonl")
        XCTAssertEqual(try Data(contentsOf: exported), original)
        XCTAssertEqual(try Data(contentsOf: fixture.journal(old.child)), original)
        try await library.hydrateFolderThread(old.child)
        XCTAssertEqual(try fixture.backupJournals().map { try Data(contentsOf: $0) }, [original])
        let repaired = try await fixture.disk.transaction(threadID: old.child, id: old.finishedRecord)
        XCTAssertNil(repaired?.toolRecords.first?.review)
    }

    func testRepairRefusesAnUnrelatedDuplicateTransactionBeforeChangingFiles() async throws {
        let fixture = try RepairFixture()
        defer { fixture.remove() }
        let old = try await fixture.legacyChild()
        let journal = try XCTUnwrap(String(data: old.childBytes, encoding: .utf8))
        let changed = journal.replacingOccurrences(of: "\"id\":\"\(old.openedRecord.uuidString)\"",
            with: "\"id\":\"\(old.promptRecord.uuidString)\"")
        XCTAssertNotEqual(changed, journal)
        let original = Data(changed.utf8)
        try original.write(to: fixture.journal(old.child))

        let library = await fixture.library()
        do {
            try await library.hydrateFolderThread(old.child)
            XCTFail("Unrelated journal damage must be refused")
        } catch NativeChatLibraryError.corrupt {}
        try await library.hydrateFolderThread(old.parent)
        XCTAssertEqual(try Data(contentsOf: fixture.journal(old.child)), original)
        XCTAssertTrue(try fixture.backupJournals().isEmpty)
    }
}

@MainActor
private struct RepairFixture {
    let owner = LocalProfileID()
    let root: URL
    let disk: NativeChatFolderStore
    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/fusion-legacy-side-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        disk = NativeChatFolderStore(rootURL: root, ownerID: owner)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
    func message(_ role: NativeChatMessageRole, _ text: String, _ at: Int64) throws -> NativeChatMessageRecord {
        try NativeChatMessageRecord(id: UUID(), role: role, content: text, createdAtMilliseconds: at)
    }
    func folder(_ id: UUID) -> URL { root.appendingPathComponent("chats-v2/\(id.uuidString)", isDirectory: true) }
    func journal(_ id: UUID) -> URL { folder(id).appendingPathComponent("messages.jsonl") }
    func stagingNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("chats-v2/.staging").path)
    }
    func backupJournals() throws -> [URL] {
        let backup = root.appendingPathComponent("chat-branch-recovery", isDirectory: true)
        guard FileManager.default.fileExists(atPath: backup.path) else { return [] }
        let files = try XCTUnwrap(FileManager.default.enumerator(at: backup, includingPropertiesForKeys: nil))
        return files.compactMap { $0 as? URL }.filter { $0.lastPathComponent == "messages.jsonl" }
    }
    func library() async -> NativeChatLibraryService {
        let service = NativeChatLibraryService(ownerID: owner, profile: RepairProfile(owner),
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner))
        await service.load()
        return service
    }

    struct OldChild {
        let parent: UUID
        let child: UUID
        let promptRecord: UUID
        let openedRecord: UUID
        let finishedRecord: UUID
        let parentBytes: Data
        let childBytes: Data
        let childMeta: Data
    }

    func legacyChild(matchingLineage: Bool = true, extraTurns: Int = 40,
                     pendingReview: Bool = false, renameAndAppend: Bool = false) async throws -> OldChild {
        let parent = NativeChatFolderMetadata(ownerID: owner, title: "Original conversation", createdAtMilliseconds: 1)
        let childID = UUID()
        let attachment = try NativeChatLocalAttachment(name: "trail.py", mediaType: "text/plain",
            byteCount: 8, previewImage: nil)
        let prompt = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Read the attached file.",
            createdAtMilliseconds: 2, composerAttachmentsIncluded: true, localAttachments: [attachment])
        let answer = try message(.assistant, "Read the file. The proposed edit was declined.", 6)
        let binding = try NativeChatToolReviewBinding(profileID: owner, libraryIncarnation: UUID(),
            threadID: parent.id, paneID: UUID(), selectionGeneration: 1, windowID: UUID(),
            projectGrantID: ProjectGrantID(), projectGrantRevision: 1,
            rootIdentitySHA256: Data(repeating: 1, count: 32), hostGrantID: "fixture", sessionEpoch: UUID())
        let review = try NativeChatToolReview(id: UUID(), executionID: "fixture-run", callID: "fixture-edit",
            binding: binding, action: .init(toolName: "createFile", relativePath: "fixture.txt",
                proposedContent: .init(observedUTF8: "synthetic")),
            approvalMode: "askForApproval", reason: .approvalMode, preparedAtMilliseconds: 3, expiresAtMilliseconds: 100)
        let execution = try NativeChatExecutionRecord(executionID: review.executionID, userMessageID: prompt.id,
            assistantMessageID: answer.id, startedAtMilliseconds: 2, completedAtMilliseconds: 6,
            providerKind: "ollama", providerID: "ollama", modelID: "fixture", status: .complete)
        let opened = try NativeChatToolRecord(executionID: review.executionID, callID: review.callID,
            sequence: 1, toolName: "createFile", relativePath: "fixture.txt", requestedAtMilliseconds: 3, review: review)
        let settled = try NativeChatToolRecord(executionID: review.executionID, callID: review.callID,
            sequence: 1, toolName: "createFile", relativePath: "fixture.txt", requestedAtMilliseconds: 3,
            outcome: .init(status: .denied, observedAtMilliseconds: 5), delivery: .delivered,
            review: review.resolving(disposition: .declined, atMilliseconds: 4))
        let promptRecord = NativeChatFolderTransaction(messages: [prompt], updatedAtMilliseconds: 2,
            syncAttachmentsByMessageID: [prompt.id: [.init(fileName: "trail.py", size: 8)]])
        let openedRecord = NativeChatFolderTransaction(toolRecords: [opened], updatedAtMilliseconds: 3, toolHistoryVersion: 2)
        let finishedRecord = NativeChatFolderTransaction(messages: [answer], executions: [execution], toolRecords: [settled],
            updatedAtMilliseconds: 6, toolHistoryVersion: 2)
        let completed = pendingReview
            ? NativeChatFolderTransaction(messages: [answer], executions: [execution], updatedAtMilliseconds: 6)
            : finishedRecord
        let prefix = [promptRecord, openedRecord, completed]
        _ = try await disk.create(metadata: parent, initialRecords: prefix)
        let lineage = NativeChatThreadLineage(kind: .edit, parentThreadID: matchingLineage ? parent.id : UUID(),
            parentMessageID: answer.id)
        let child = NativeChatFolderMetadata(ownerID: owner, id: childID, title: "Legacy kept conversation",
            titleIsUserDefined: true, createdAtMilliseconds: 1, lineage: lineage)
        let tail = try (0..<extraTurns).map { index in
            let row = try message(index.isMultiple(of: 2) ? .user : .assistant, "Kept side turn \(index)", 7 + Int64(index))
            return NativeChatFolderTransaction(id: row.id, messages: [row], updatedAtMilliseconds: row.createdAtMilliseconds)
        }
        // The version-linked rehearsal separately uses the original 526 and 528 clone implementations.
        let saved = try await disk.create(metadata: child, initialRecords: prefix + tail, operationID: childID)
        if renameAndAppend {
            var renamed = saved.metadata
            renamed.title = "Renamed kept conversation"
            let updated = try await disk.updateMetadata(renamed, expectedRevision: saved.metadata.revision)
            let message = try message(.user, "Text after rename", updated.updatedAtMilliseconds + 1)
            _ = try await disk.append(threadID: childID,
                transaction: .init(messages: [message], updatedAtMilliseconds: message.createdAtMilliseconds),
                expectedRevision: updated.revision)
        }
        return try OldChild(parent: parent.id, child: childID, promptRecord: promptRecord.id,
            openedRecord: openedRecord.id, finishedRecord: completed.id, parentBytes: Data(contentsOf: journal(parent.id)),
            childBytes: Data(contentsOf: journal(childID)),
            childMeta: Data(contentsOf: folder(childID).appendingPathComponent("meta.json")))
    }
}

private actor RepairProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private enum SimulatedRepairInterruption: Error { case stopped }
