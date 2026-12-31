import CryptoKit
import Foundation
import FusionCore
import OSLog

enum NativeChatListFlag { case pinned, archived }

enum NativeChatSyncLocalChat: Sendable {
    case absent
    case active(NativeChatSyncSnapshot)
    case removed(NativeChatSyncTombstone, NativeChatSyncSnapshot)
    case unreadable(String)

    var snapshot: NativeChatSyncSnapshot? {
        if case .active(let value) = self { return value }
        return nil
    }
}

/// Adapts the bounded UI tail to the folder writer. Only the folder store
/// persists history. The in-memory library view has no on-disk encoding.
actor NativeChatFolderThreadStorage: NativeChatThreadStoring {
    private static let readLog = Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "ChatFolderRead")
    nonisolated let syncRootURL: URL
    nonisolated let owner: LocalProfileID
    private let store: NativeChatFolderStore
    private let sessionID = UUID()
    private var generation: UInt64 = 0
    private var threads: [UUID: NativeChatThreadRecord] = [:]
    private var metadata: [UUID: NativeChatFolderMetadata] = [:]
    private var hydration: [UUID: Int64?] = [:]
    private var hydrationTasks: [UUID: Task<Void, Error>] = [:]
    private var lastResults: [UUID: NativeChatMutationReceipt] = [:]

    init(rootURL: URL, owner: LocalProfileID,
         appendCheckpoint: @escaping @Sendable (NativeChatFolderStore.Phase, NativeChatFolderTransaction) throws -> Void = { _, _ in }) {
        self.syncRootURL = rootURL
        self.owner = owner
        self.store = NativeChatFolderStore(rootURL: rootURL, ownerID: owner, appendCheckpoint: appendCheckpoint)
    }

    func syncSnapshot(threadID: UUID) async throws -> NativeChatSyncSnapshot {
        try await store.syncSnapshot(threadID: threadID)
    }

    func syncThreadIDs() async throws -> [UUID] { try await store.syncThreadIDs() }

    func acquireSyncSession() async throws { try await store.acquireSession() }

    func inspectChatForSync(threadID: UUID) async throws -> NativeChatSyncLocalChat {
        try await store.inspectChatForSync(threadID: threadID)
    }

    func mergeSyncSnapshot(_ snapshot: NativeChatSyncSnapshot, expectedLocalRevision: UInt64?,
                           preferRemoteMetadata: Bool = false, replaceSummary: Bool = false,
                           refreshPresentation: Bool = true, authorize: @escaping @Sendable () throws -> Void = {},
                           publication: NativeMemoryVault.ImportPublication? = nil) async throws -> NativeChatSyncMergeResult {
        let result = try await store.mergeSyncSnapshot(snapshot,
            expectedLocalRevision: expectedLocalRevision, preferRemoteMetadata: preferRemoteMetadata,
            replaceSummary: replaceSummary, authorize: authorize, publication: publication)
        if refreshPresentation { _ = try await load(ownerID: owner) }
        return result
    }

    func syncTrash(threadID: UUID, expectedRevision: UInt64, deletedAt: Int64, refreshPresentation: Bool = true,
                   authorize: @Sendable () throws -> Void = {},
                   publication: NativeMemoryVault.ImportPublication? = nil) async throws -> NativeChatSyncTombstone {
        let value = try await store.syncTrash(threadID: threadID, expectedRevision: expectedRevision,
            deletedAt: deletedAt, verifyTranscript: true, authorize: authorize, publication: publication)
        if refreshPresentation { _ = try await load(ownerID: owner) }
        return value
    }

    func syncRestore(threadID: UUID, expectedTombstoneRevision: UInt64, refreshPresentation: Bool = true,
                     authorize: @Sendable () throws -> Void = {},
                     publication: NativeMemoryVault.ImportPublication? = nil) async throws {
        try await store.syncRestore(threadID: threadID,
            expectedTombstoneRevision: expectedTombstoneRevision, verifyTranscript: true,
            authorize: authorize, publication: publication)
        if refreshPresentation { _ = try await load(ownerID: owner) }
    }

    func syncTombstones() async throws -> [NativeChatSyncTombstone] {
        try await store.syncTombstones()
    }

    func syncTombstones(excluding excluded: Set<UUID>) async throws -> [NativeChatSyncTombstone] {
        try await store.syncTombstones(excluding: excluded)
    }

    func localTrash() async throws -> [NativeLocalChatTrashEntry] {
        try await store.localTrash()
    }

    func restoreLocalTrash(_ entry: NativeLocalChatTrashEntry, now: Date) async throws {
        try await store.restoreLocalTrash(entry, now: now)
    }

    func emptyLocalTrash(_ entries: [NativeLocalChatTrashEntry]) async throws {
        try await store.emptyLocalTrash(entries)
    }

    func usesRecoverableSyncTrash() async throws -> Bool { try await store.usesRecoverableSyncTrash() }

    func setSyncEnrollmentMarker() async throws { try await store.setSyncEnrollmentMarker() }

    func createPreOptInSyncBackup(destination: URL, allowEnrolled: Bool = false) async throws {
        try await store.createPreOptInSyncBackup(destination: destination, allowEnrolled: allowEnrolled)
    }

    func purgeExpiredSyncTrash(now: Int64) async throws -> [UUID] {
        try await store.purgeExpiredSyncTrash(now: now)
    }

    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument {
        try await load(ownerID: ownerID, excludingUnreadable: [])
    }

    func load(ownerID: LocalProfileID, excludingUnreadable: Set<UUID>) async throws -> NativeChatLibraryDocument {
        guard owner == ownerID else { throw NativeChatLibraryError.wrongOwner }
        let start = generation
        let hydratedRevisions = Dictionary(uniqueKeysWithValues: hydration.keys.compactMap { id in
            metadata[id].map { (id, $0.revision) }
        })
        let listing: (heads: [NativeChatFolderMetadata], unreadable: Set<UUID>, tails: [UUID: NativeChatFolderPage])
        do {
            try await store.acquireSession()
            try await store.prepare()
            listing = try await store.presentationHeads(excluding: excludingUnreadable, hydratedRevisions: hydratedRevisions)
        } catch NativeChatLibraryError.unavailable {
            Self.readLog.error("Chat storage unavailable while refreshing folder heads and hydrated tails")
            throw NativeChatLibraryError.unavailable
        }
        guard start == generation else { return presentation }
        let unreadable = listing.unreadable
        var metadata = self.metadata.filter { unreadable.contains($0.key) }
        var updated = threads.filter { unreadable.contains($0.key) }
        var hydrated = hydration
        for head in listing.heads {
            metadata[head.id] = head
            if let existing = threads[head.id], existing.revision == head.revision {
                updated[head.id] = existing
            } else if let tail = listing.tails[head.id] {
                updated[head.id] = try Self.project(head, tail.records)
                hydrated.updateValue(tail.nextBefore, forKey: head.id)
            } else {
                updated[head.id] = try Self.project(head, [])
                hydrated.removeValue(forKey: head.id)
            }
        }
        if self.metadata != metadata { try advanceGeneration() }
        self.metadata = metadata
        threads = updated
        hydration = hydrated.filter { updated[$0.key] != nil }
        return presentation
    }

    private var presentation: NativeChatLibraryDocument {
        .folderPresentation(ownerID: owner, generation: generation,
            threads: threads.values.sorted { $0.id.uuidString < $1.id.uuidString })
    }

    func hydrate(_ threadID: UUID) async throws -> NativeChatLibraryDocument {
        if hydration.keys.contains(threadID) { return presentation }
        if let current = hydrationTasks[threadID] {
            try await current.value
            return presentation
        }
        let task = Task { try await hydrateOne(threadID) }
        hydrationTasks[threadID] = task
        defer { hydrationTasks.removeValue(forKey: threadID) }
        try await task.value
        return presentation
    }

    private func hydrateOne(_ threadID: UUID) async throws {
        guard let head = metadata[threadID] else { throw NativeChatLibraryError.threadNotFound }
        let saved: NativeChatFolderSnapshot
        do {
            // Sync can commit a new head while the selected row is still cold.
            saved = try await store.presentationSnapshot(threadID: threadID, expected: head, acceptingNewerHead: true)
        } catch NativeChatLibraryError.unavailable {
            Self.readLog.error("Chat storage unavailable while opening a transcript tail")
            throw NativeChatLibraryError.unavailable
        }
        guard let current = metadata[threadID] else { throw NativeChatLibraryError.threadNotFound }
        guard current == head || current == saved.metadata else { throw NativeChatLibraryError.staleThread }
        if current == saved.metadata, hydration.keys.contains(threadID) { return }
        let projected = try Self.project(saved.metadata, saved.page.records)
        // Startup leaves unopened threads cold. Reconcile an interrupted run
        // when the user next opens its owning thread, before accepting a Send.
        try advanceGeneration()
        threads[threadID] = projected
        metadata[threadID] = saved.metadata
        hydration.updateValue(saved.page.nextBefore, forKey: threadID)
        if let abandoned = projected.executions.last(where: { $0.status == .running }) {
            do {
                let end = max(saved.metadata.updatedAtMilliseconds, abandoned.startedAtMilliseconds,
                              try NativeChatMessageRecord.milliseconds(Date()))
                let interrupted = try abandoned.transitioning(status: .interrupted,
                    completedAtMilliseconds: end, failureCode: .appRestart)
                let mutation = NativeChatStorageMutation.interruptExecution(threadID: threadID,
                    expectedThreadRevision: saved.metadata.revision, expectedRunning: abandoned,
                    interruptedExecution: interrupted, updatedAt: Date(timeIntervalSince1970: Double(end) / 1_000),
                    expectedGeneration: generation)
                let state = projected.responseStates.first { $0.executionID == abandoned.executionID }
                let snapshot = try state.map { try NativeChatResponseSnapshot(sequence: $0.sequence,
                    content: $0.content, isTruncated: $0.isTruncated) }
                _ = try await mutateRun(owner: owner,
                    mutationID: NativeChatMutationID(sequence: saved.metadata.revision, nonce: UUID()),
                    draft: .terminal(mutation: mutation, snapshot: snapshot), fence: nil)
            } catch {
                hydration.removeValue(forKey: threadID)
                throw error
            }
        }
    }

    func logicalPage(threadID: UUID, before: Int64?) async throws
        -> (NativeChatThreadRecord, Int64?) {
        guard let head = metadata[threadID] else { throw NativeChatLibraryError.threadNotFound }
        if before == nil, let cached = hydration[threadID],
           let thread = threads[threadID] {
            return (thread, cached)
        }
        let page: NativeChatFolderPage
        let after: NativeChatFolderMetadata
        do {
            page = try await store.page(threadID: threadID, before: before)
            after = try await store.metadata(threadID: threadID)
        } catch NativeChatLibraryError.unavailable {
            Self.readLog.error("Chat storage unavailable while reading a transcript page")
            throw NativeChatLibraryError.unavailable
        }
        guard metadata[threadID]?.revision == head.revision, after.revision == head.revision else {
            throw NativeChatLibraryError.staleThread
        }
        return (try Self.project(head, page.records), page.nextBefore)
    }

    func linkedHistoryPage(threadID: UUID, revision: UInt64, before: Int64?) async throws
        -> (NativeChatThreadRecord, Int64?, [UUID: NativeLinkedPhoneOrigin]) {
        guard let head = metadata[threadID], head.revision == revision else { throw NativeChatLibraryError.staleThread }
        let result = try await store.linkedHistoryPage(threadID: threadID, revision: revision, before: before)
        guard metadata[threadID]?.revision == revision else { throw NativeChatLibraryError.staleThread }
        var origins: [UUID: NativeLinkedPhoneOrigin] = [:]
        for transaction in result.records {
            if let origin = transaction.linkedPhoneOrigin, let id = transaction.runReceipt?.messageID {
                guard origins.updateValue(origin, forKey: id) == nil else { throw NativeChatLibraryError.corrupt }
            }
        }
        return (try Self.project(head, result.records), result.nextBefore, origins)
    }

    /// The saved heads as last read. They hold no message text.
    func heads() -> [NativeChatFolderMetadata] { Array(metadata.values) }

    func messageCounts() -> [UUID: Int] { metadata.mapValues(\.messageCount) }

    func listFlags() -> (pinned: Set<UUID>, archived: Set<UUID>) {
        (Set(metadata.values.filter(\.pinned).map(\.id)), Set(metadata.values.filter(\.archived).map(\.id)))
    }

    func setListFlag(threadID: UUID, revision: UInt64, flag: NativeChatListFlag, value: Bool)
        async throws -> NativeChatLibraryDocument {
        let thread = try current(threadID, revision: revision, requiresTail: false)
        guard var head = metadata[threadID], revision < UInt64.max, generation < UInt64.max else {
            throw NativeChatLibraryError.staleThread
        }
        switch flag {
        case .pinned: head.pinned = value
        case .archived: head.archived = value
        }
        let revised = try NativeChatThreadRecord(id: thread.id, revision: revision + 1,
            title: thread.title, titleIsUserDefined: thread.titleIsUserDefined,
            createdAtMilliseconds: thread.createdAtMilliseconds, updatedAtMilliseconds: thread.updatedAtMilliseconds,
            messages: thread.messages, executions: thread.executions, lineage: thread.lineage, project: thread.project,
            responseStates: thread.responseStates, inheritedResponseContexts: thread.inheritedResponseContexts,
            toolHistory: thread.toolHistory)
        let saved = try await store.updateMetadata(head, expectedRevision: revision)
        try advanceGeneration()
        metadata[threadID] = saved
        threads[threadID] = revised
        return presentation
    }

    func message(threadID: UUID, id: UUID) async throws -> NativeChatMessageRecord {
        if let message = threads[threadID]?.messages.first(where: { $0.id == id }) { return message }
        let revision = metadata[threadID]?.revision
        var before: Int64?
        repeat {
            try Task.checkCancellation()
            let (chunk, next) = try await logicalPage(threadID: threadID, before: before)
            guard metadata[threadID]?.revision == revision else { throw NativeChatLibraryError.staleThread }
            if let message = chunk.messages.first(where: { $0.id == id }) { return message }
            before = next
        } while before != nil
        throw NativeChatLibraryServiceError.staleBranchConfirmation
    }

    func historicalRetryPrompt(threadID: UUID, revision: UInt64, replyID: UUID) async throws -> NativeChatMessageRecord {
        var before: Int64?
        var laterReply = false
        var foundReply = false
        repeat {
            try Task.checkCancellation()
            let (chunk, next) = try await logicalPage(threadID: threadID, before: before)
            guard chunk.revision == revision, metadata[threadID]?.revision == revision else {
                throw NativeChatLibraryError.staleThread
            }
            for message in chunk.messages.reversed() {
                if foundReply {
                    guard message.role == .user else {
                        throw NativeChatLibraryServiceError.staleBranchConfirmation
                    }
                    guard !message.composerAttachmentsIncluded else {
                        throw NativeRuntimeError.invalidRequest(
                            "The original prompt used attachments that Fusion cannot recover. Start a branch and attach the files again.")
                    }
                    return message
                }
                if message.id == replyID {
                    guard message.role == .assistant, laterReply else {
                        throw NativeChatLibraryServiceError.staleBranchConfirmation
                    }
                    foundReply = true
                }
                if message.role == .assistant { laterReply = true }
            }
            before = next
        } while before != nil
        throw NativeChatLibraryServiceError.staleBranchConfirmation
    }

    func archivedRetryPrompt(threadID: UUID, revision: UInt64, promptID: UUID) async throws -> NativeChatMessageRecord {
        _ = try current(threadID, revision: revision, requiresTail: false)
        let prompt = try await store.archivedRetryPrompt(threadID: threadID, revision: revision, promptID: promptID)
        _ = try current(threadID, revision: revision, requiresTail: false)
        return prompt
    }

    func branchThroughMessage(sourceThreadID: UUID, sourceRevision: UInt64, messageID: UUID,
                              branchID: UUID, createdAtMilliseconds: Int64,
                              kind: NativeChatThreadLineageKind = .edit,
                              appending messages: [NativeChatMessageRecord] = [],
                              preservingSourceHistory: Bool = false) async throws
        -> (document: NativeChatLibraryDocument, thread: NativeChatThreadRecord) {
        guard createdAtMilliseconds >= 0, sourceThreadID != branchID,
              generation < UInt64.max else {
            throw NativeChatLibraryError.staleThread
        }
        let source = try current(sourceThreadID, revision: sourceRevision, requiresTail: false)
        let target = try await message(threadID: sourceThreadID, id: messageID)
        _ = try current(sourceThreadID, revision: sourceRevision, requiresTail: false)
        guard let sourceMetadata = metadata[sourceThreadID] else { throw NativeChatLibraryError.staleThread }
        let suffix = " (branch)"
        let limit = NativeChatLibraryLimits.maximumHostedTitleBytes - suffix.utf8.count
        var title = ""
        var bytes = 0
        for character in source.title {
            let count = String(character).utf8.count
            guard bytes + count <= limit else { break }
            title.append(character)
            bytes += count
        }
        if title.isEmpty { title = "Chat" }
        let branch = NativeChatFolderMetadata(ownerID: owner, id: branchID, title: title + suffix,
            titleIsUserDefined: source.titleIsUserDefined,
            createdAtMilliseconds: source.createdAtMilliseconds,
            updatedAtMilliseconds: max(createdAtMilliseconds, target.createdAtMilliseconds),
            project: source.project,
            lineage: NativeChatThreadLineage(kind: kind, parentThreadID: sourceThreadID,
                parentMessageID: messageID),
            inheritedResponseContexts: preservingSourceHistory ? sourceMetadata.inheritedResponseContexts : [])
        let saved: NativeChatFolderSnapshot
        do {
            saved = try await store.clonePrefixThroughMessage(sourceThreadID: sourceThreadID,
                target: target, expectedSourceRevision: sourceRevision, metadata: branch,
                operationID: branchID, appending: messages, preservingSourceHistory: preservingSourceHistory)
        } catch {
            // The first call may have published before reporting an error.
            saved = try await store.clonePrefixThroughMessage(sourceThreadID: sourceThreadID,
                target: target, expectedSourceRevision: sourceRevision, metadata: branch,
                operationID: branchID, appending: messages, preservingSourceHistory: preservingSourceHistory)
        }
        do { if metadata[branchID] != saved.metadata { try accept(saved) } }
        catch { throw NativeChatFolderPublicationUncertain(underlying: error) }
        guard let thread = threads[branchID] else { throw NativeChatLibraryError.threadNotFound }
        return (presentation, thread)
    }


    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation) async throws -> NativeChatStorageMutationResult {
        try await mutate(ownerID: ownerID, mutationID: mutationID, mutation: mutation, authorization: nil)
    }

    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation,
                authorization: NativeChatCompletionAuthorization?) async throws -> NativeChatStorageMutationResult {
        guard owner == ownerID else { throw NativeChatLibraryError.wrongOwner }
        try authorization?.validate(profileID: ownerID, mutationID: mutationID, mutation: mutation)
        let digest = try mutation.payloadDigest(digestSchemaVersion: .currentV3)
        if let receipt = lastResults[mutation.threadID], receipt.mutationID == mutationID {
            guard receipt.payloadDigest == digest, receipt.kind == mutation.kind else {
                throw NativeChatLibraryError.staleThread
            }
            return .init(document: presentation, receipt: receipt, replayed: true)
        }
        guard mutation.expectedGeneration <= generation, generation < UInt64.max else {
            throw NativeChatLibraryError.staleThread
        }
        let threadID = mutation.threadID
        switch mutation {
        case .create(let thread, _):
            guard NativeChatStorageMutation.admitsNewThread(thread), threads[threadID] == nil else {
                throw NativeChatLibraryError.staleThread
            }
            try await create(thread, id: mutationID.nonce)
        case .branch(let intent):
            guard intent.mutationID == mutationID, threads[threadID] == nil else {
                throw NativeChatLibraryError.staleThread
            }
            let source = try current(intent.sourceThreadID, revision: intent.sourceThreadRevision, requiresTail: false)
            let target = try await message(threadID: source.id, id: intent.targetMessageID)
            guard target.role == .user, !target.composerAttachmentsIncluded,
                  target.createdAtMilliseconds == intent.targetMessageCreatedAtMilliseconds,
                  target.content.utf8.elementsEqual(intent.targetMessageContent.utf8) else {
                throw NativeChatLibraryError.staleThread
            }
            let submitted = try NativeChatMessageRecord(id: intent.submittedMessageID, role: .user,
                content: intent.submittedContent, createdAtMilliseconds: intent.submittedMessageCreatedAtMilliseconds)
            let branch = NativeChatFolderMetadata(ownerID: owner, id: threadID,
                title: NativeChatThreadRecord.derivedTitle(from: submitted.content),
                createdAtMilliseconds: intent.branchCreatedAtMilliseconds, project: intent.project,
                lineage: NativeChatThreadLineage(kind: intent.kind, parentThreadID: source.id,
                    parentMessageID: target.id))
            let saved = try await store.clonePrefix(sourceThreadID: source.id, target: target,
                expectedSourceRevision: source.revision, metadata: branch, submitted: submitted,
                operationID: mutationID.nonce)
            try accept(saved)
        case .rename(_, let revision, let title, let date, _):
            let old = try current(threadID, revision: revision, requiresTail: false)
            let renamed = try old.renamed(to: title, updatedAt: date)
            guard var next = metadata[threadID] else { throw NativeChatLibraryError.threadNotFound }
            next.title = renamed.title
            next.titleIsUserDefined = renamed.titleIsUserDefined
            next.updatedAtMilliseconds = renamed.updatedAtMilliseconds
            let head = try await store.updateMetadata(next, expectedRevision: revision)
            try advanceGeneration()
            metadata[threadID] = head
            threads[threadID] = renamed
        case .delete(_, let revision, _, _, let requestedByPerson):
            _ = try current(threadID, revision: revision, requiresTail: false)
            try await store.delete(threadID: threadID, expectedRevision: revision, operationID: mutationID.nonce,
                                   requestedByPerson: requestedByPerson)
            try advanceGeneration()
            metadata.removeValue(forKey: threadID)
            threads.removeValue(forKey: threadID)
            hydration.removeValue(forKey: threadID)
        case .append(_, let revision, let message, let date, _):
            let next = try current(threadID, revision: revision).appending(message, updatedAt: date)
            try await append(next, revision: revision, id: mutationID.nonce, messages: [message])
        case .beginExecution(_, let revision, let message, let execution, let date, _, let syncAttachments):
            guard (metadata[threadID]?.messageCount ?? 0) <= NativeChatFolderStore.maximumMessagesPerChat - 2 else {
                throw NativeChatLibraryError.messageLimit
            }
            let original = try current(threadID, revision: revision)
            if message.previousAttemptMessageID != nil,
               try await store.transaction(threadID: threadID, id: mutationID.nonce) != nil {
                // A lost response may leave the presentation at its old revision.
                // Let append verify the complete transaction digest before replay;
                // a committed successor must not be mistaken for a new retry.
                let appended = try original.appending(message, updatedAt: date)
                try await append(appended, revision: revision, id: mutationID.nonce,
                    messages: [message], executions: [execution],
                    syncAttachmentsByMessageID: syncAttachments.map { [message.id: $0] })
                break
            }
            let archivedPrompt: NativeChatMessageRecord?
            if let sourceID = message.previousAttemptMessageID,
               !original.messages.contains(where: { $0.id == sourceID }) {
                archivedPrompt = try await archivedRetryPrompt(threadID: threadID, revision: revision, promptID: sourceID)
            } else { archivedPrompt = nil }
            let next = try current(threadID, revision: revision).beginningExecution(
                userMessage: message, execution: execution, updatedAt: date, archivedRetryPrompt: archivedPrompt)
            try await append(next, revision: revision, id: mutationID.nonce,
                messages: [message], executions: [execution],
                syncAttachmentsByMessageID: syncAttachments.map { [message.id: $0] })
        case .startExecution(_, let revision, let execution, let date, _):
            guard (metadata[threadID]?.messageCount ?? 0) < NativeChatFolderStore.maximumMessagesPerChat else {
                throw NativeChatLibraryError.messageLimit
            }
            let next = try current(threadID, revision: revision).startingExecution(execution, updatedAt: date)
            try await append(next, revision: revision, id: mutationID.nonce, executions: [execution])
        case .completeExecution(_, let revision, let running, let message, let execution, let date, _):
            let next = try current(threadID, revision: revision).completingExecution(
                expectedRunning: running, assistantMessage: message, completedExecution: execution, updatedAt: date)
            try await append(next, revision: revision, id: mutationID.nonce,
                messages: [message], executions: [execution], authorization: authorization)
        case .terminalExecution(_, let revision, let running, let execution, let date, _),
             .interruptExecution(_, let revision, let running, let execution, let date, _):
            let next = try current(threadID, revision: revision).terminalizingExecution(
                expectedRunning: running, terminalExecution: execution, updatedAt: date)
            try await append(next, revision: revision, id: mutationID.nonce, executions: [execution])
        }
        let receipt = try NativeChatMutationReceipt(mutationID: mutationID, kind: mutation.kind,
            threadID: threadID, resultingThreadRevision: threads[threadID]?.revision, messageID: mutation.messageID,
            executionID: mutation.executionID, payloadDigest: digest, committedGeneration: generation,
            digestSchemaVersion: .currentV3)
        if threads[threadID] != nil { lastResults[threadID] = receipt }
        else { lastResults.removeValue(forKey: threadID) }
        return .init(document: presentation, receipt: receipt, replayed: false)
    }

    func toolReviewLibraryIdentity(threadID: UUID) async throws -> NativeChatToolReviewLibraryIdentity {
        .ordinaryRecovery(storageIdentitySHA256: try await store.reviewStorageIdentity(threadID: threadID),
                          writerSessionID: sessionID)
    }

    func mutateRun(owner: LocalProfileID, mutationID: NativeChatMutationID,
                   draft: NativeChatRunMutationDraft, fence: NativeWorkspacePublicationFence?) async throws
        -> NativeChatStorageMutationResult {
        guard owner == self.owner else { throw NativeChatLibraryError.wrongOwner }
        try draft.linkedPhoneOrigin?.validate(ownerID: owner, threadID: draft.threadID)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var request = try draft.canonicalData()
        request.append(try encoder.encode(mutationID))
        let requestDigest = Data(SHA256.hash(data: request))
        let prior: NativeChatFolderTransaction?
        do { prior = try await store.transaction(threadID: draft.threadID, id: mutationID.nonce) }
        catch { throw NativeChatFolderPublicationUncertain(underlying: error) }
        if let prior {
            guard prior.runRequestDigest == requestDigest, let receipt = prior.runReceipt,
                  receipt.mutationID == mutationID else { throw NativeChatLibraryError.staleThread }
            do {
                let saved = try await store.snapshot(threadID: draft.threadID)
                guard metadata[draft.threadID] != nil else { throw NativeChatLibraryError.threadNotFound }
                try accept(saved)
            } catch { throw NativeChatFolderPublicationUncertain(underlying: error) }
            return .init(document: presentation, receipt: receipt, replayed: true)
        }
        if case .tool(_, _, let record, _, _) = draft, let review = record.review {
            guard review.binding.profileID == owner,
                  review.binding.libraryIdentity == (try await toolReviewLibraryIdentity(threadID: draft.threadID)) else {
                throw NativeChatLibraryError.staleThread
            }
        }
        guard let revision = NativeChatStoredRunTransition.runRevision(draft),
              draft.expectedGeneration <= generation, generation < UInt64.max,
              revision < UInt64.max else { throw NativeChatLibraryError.staleThread }
        if draft.requiresPublicationGrant, fence == nil { throw NativeRuntimeError.unsafeCapabilities }
        let original = try current(draft.threadID, revision: revision)
        if draft.kind == .beginExecution {
            guard (metadata[draft.threadID]?.messageCount ?? 0) <= NativeChatFolderStore.maximumMessagesPerChat - 2 else {
                throw NativeChatLibraryError.messageLimit
            }
        } else if draft.kind == .startExecution {
            guard (metadata[draft.threadID]?.messageCount ?? 0) < NativeChatFolderStore.maximumMessagesPerChat else {
                throw NativeChatLibraryError.messageLimit
            }
        }
        let archivedPrompt: NativeChatMessageRecord?
        if case .ordinary(.beginExecution(_, _, let message, _, _, _, _), _) = draft,
           let sourceID = message.previousAttemptMessageID,
           !original.messages.contains(where: { $0.id == sourceID }) {
            archivedPrompt = try await archivedRetryPrompt(threadID: draft.threadID, revision: revision, promptID: sourceID)
        } else { archivedPrompt = nil }
        let digest = try draft.payloadDigest(mutationID: mutationID,
            baseDocumentSHA256: Data(SHA256.hash(data: encoder.encode(original))))
        let receipt = try NativeChatMutationReceipt(mutationID: mutationID, kind: draft.kind,
            threadID: draft.threadID, resultingThreadRevision: revision + 1, messageID: draft.messageID,
            executionID: draft.executionID, payloadDigest: digest, committedGeneration: generation + 1,
            digestSchemaVersion: .currentV4)
        var next = try NativeChatStoredRunTransition.applyingRun(draft, to: original, receipt: receipt,
            archivedRetryPrompt: archivedPrompt)
        if draft.kind == .interruptExecution {
            // Restart cannot know whether a pending effect or delivery happened.
            let records = try (next.toolHistory?.records ?? []).map { record in
                guard record.executionID == draft.executionID, record.delivery == .pending else { return record }
                let observed = try record.outcome == nil ? record.recording(outcome: .init(status: .unknown,
                    observedAtMilliseconds: max(next.updatedAtMilliseconds, record.requestedAtMilliseconds))) : record
                return try observed.resolving(delivery: .uncertain)
            }
            if next.toolHistory != nil {
                next = try NativeChatThreadRecord(id: next.id, revision: next.revision, title: next.title,
                    titleIsUserDefined: next.titleIsUserDefined, createdAtMilliseconds: next.createdAtMilliseconds,
                    updatedAtMilliseconds: next.updatedAtMilliseconds, messages: next.messages, executions: next.executions,
                    lineage: next.lineage, project: next.project, responseStates: next.responseStates,
                    inheritedResponseContexts: next.inheritedResponseContexts, toolHistory: NativeChatToolHistory(records: records))
            }
        }
        let transaction = NativeChatFolderTransaction(id: mutationID.nonce,
            messages: next.messages.filter { message in !original.messages.contains(where: { $0.id == message.id }) },
            executions: next.executions.filter { !original.executions.contains($0) },
            responseStates: next.responseStates.filter { $0.executionID == draft.executionID },
            toolRecords: (next.toolHistory?.records ?? []).filter { !(original.toolHistory?.records.contains($0) ?? false) },
            updatedAtMilliseconds: next.updatedAtMilliseconds,
            automaticTitle: original.title == next.title ? nil : next.title,
            runReceipt: receipt, runRequestDigest: requestDigest, toolHistoryVersion: next.toolHistory?.formatVersion,
            syncAttachmentsByMessageID: draft.messageID.flatMap { id in
                (draft.kind == .beginExecution ? draft.syncAttachments : nil).map { [id: $0] }
            }, linkedPhoneOrigin: draft.linkedPhoneOrigin)
        let saved = try await store.append(threadID: draft.threadID, transaction: transaction,
            expectedRevision: revision, publicationFence: fence)
        do {
            guard metadata[draft.threadID] != nil else { throw NativeChatLibraryError.threadNotFound }
            try accept(saved)
        } catch { throw NativeChatFolderPublicationUncertain(underlying: error) }
        return .init(document: presentation, receipt: receipt, replayed: false)
    }

    private func advanceGeneration() throws {
        guard generation < UInt64.max else { throw NativeChatLibraryError.revisionOverflow }
        generation += 1
    }

    private func current(_ id: UUID, revision: UInt64, requiresTail: Bool = true) throws -> NativeChatThreadRecord {
        guard let thread = threads[id] else { throw NativeChatLibraryError.threadNotFound }
        guard thread.revision == revision else { throw NativeChatLibraryError.staleThread }
        guard !requiresTail || hydration.keys.contains(id) else {
            Self.readLog.error("Chat storage unavailable at mutation admission: hydrated tail missing")
            throw NativeChatLibraryError.unavailable
        }
        return thread
    }

    private func create(_ thread: NativeChatThreadRecord, id: UUID) async throws {
        let records = thread.messages.map { message in
            NativeChatFolderTransaction(id: message.id, messages: [message],
                updatedAtMilliseconds: thread.updatedAtMilliseconds)
        }
        var head = NativeChatFolderMetadata(ownerID: owner, thread: thread)
        head.madeElsewhere = false
        let saved = try await store.create(metadata: head,
            initialRecords: records, operationID: id)
        try accept(saved)
    }

    func rollingCheckpoint(threadID: UUID) async throws -> NativeChatFolderRollingCheckpoint? {
        try await store.rollingCheckpoint(threadID: threadID)
    }

    func captureContext(threadID: UUID, expectedRevision: UInt64,
                        maximumMessages: Int, maximumUTF8Bytes: Int, readOnly: Bool = false) async throws
        -> NativeChatFolderContextCapture {
        _ = try current(threadID, revision: expectedRevision, requiresTail: false)
        let captured = try await store.captureContext(threadID: threadID, expectedRevision: expectedRevision,
            maximumMessages: maximumMessages, maximumUTF8Bytes: maximumUTF8Bytes, readOnly: readOnly)
        _ = try current(threadID, revision: expectedRevision, requiresTail: false)
        return captured
    }

    func commitContext(capture: NativeChatFolderContextCapture, summary: String,
                       createdAtMilliseconds: Int64) async throws -> NativeChatFolderRollingCheckpoint {
        guard capture.ownerID == owner else { throw NativeChatLibraryError.wrongOwner }
        _ = try current(capture.threadID, revision: capture.sourceThreadRevision, requiresTail: false)
        return try await store.commitContext(capture: capture, summary: summary,
            createdAtMilliseconds: createdAtMilliseconds)
    }

    func checkpoints(threadID: UUID) async throws -> [NativeChatContextCheckpoint] {
        try await store.readContextCheckpoints(threadID: threadID)
    }

    func record(_ checkpoint: NativeChatContextCheckpoint) async throws -> [NativeChatContextCheckpoint] {
        try Task.checkCancellation()
        let threadID = checkpoint.threadID
        let saved = try await store.readContextCheckpoints(threadID: threadID)
        let proposed = NativeChatFolderCheckpointCodec.Document(threads: [threadID: saved])
            .recording(checkpoint).checkpoints(for: threadID)
        try Task.checkCancellation()
        try await store.writeContextCheckpoints(threadID: threadID, checkpoints: proposed,
            expectedRevision: checkpoint.sourceThreadRevision)
        return proposed
    }

    private func append(_ thread: NativeChatThreadRecord, revision: UInt64, id: UUID,
                        messages: [NativeChatMessageRecord] = [],
                        executions: [NativeChatExecutionRecord] = [],
                        authorization: NativeChatCompletionAuthorization? = nil,
                        syncAttachmentsByMessageID: [UUID: [NativeChatSyncAttachment]]? = nil) async throws {
        let automaticTitle = metadata[thread.id]?.displayTitle == thread.title ? nil : thread.title
        let transaction = NativeChatFolderTransaction(id: id, messages: messages,
            executions: executions, updatedAtMilliseconds: thread.updatedAtMilliseconds, automaticTitle: automaticTitle,
            syncAttachmentsByMessageID: syncAttachmentsByMessageID)
        let saved = try await store.append(threadID: thread.id, transaction: transaction,
            expectedRevision: revision, authorization: authorization)
        try accept(saved)
    }

    private func accept(_ saved: NativeChatFolderSnapshot) throws {
        let head = saved.metadata
        if let existing = metadata[head.id], existing.revision > head.revision { return }
        let thread = try Self.project(head, saved.page.records)
        try advanceGeneration()
        threads[head.id] = thread
        metadata[head.id] = head
        hydration.updateValue(saved.page.nextBefore, forKey: head.id)
    }

    static func project(_ head: NativeChatFolderMetadata,
                                _ newestFirst: [NativeChatFolderTransaction]) throws -> NativeChatThreadRecord {
        var seen: Set<UUID> = []
        let chronological = newestFirst.reversed().filter { seen.insert($0.id).inserted }
        let messages = chronological.flatMap(\.messages)
        let ids = Set(messages.map(\.id))
        var executionOrder: [String] = []
        var executions: [String: NativeChatExecutionRecord] = [:]
        var states: [String: NativeChatResponseState] = [:]
        var tools: [String: NativeChatToolRecord] = [:]
        for record in chronological {
            for execution in record.executions {
                if executions.updateValue(execution, forKey: execution.executionID) == nil {
                    executionOrder.append(execution.executionID)
                }
            }
            for state in record.responseStates { states[state.executionID] = state }
            for tool in record.toolRecords { tools[tool.id] = tool }
        }
        let visibleExecutions = executionOrder.compactMap { executions[$0] }.filter {
            ids.contains($0.userMessageID) && ($0.assistantMessageID.map(ids.contains) ?? true)
        }
        let visibleIDs = Set(visibleExecutions.map(\.executionID))
        let toolRecords = tools.values.filter { visibleIDs.contains($0.executionID) }.sorted {
            if $0.executionID == $1.executionID { return $0.sequence < $1.sequence }
            return $0.executionID < $1.executionID
        }
        return try NativeChatThreadRecord(id: head.id, revision: head.revision, title: head.displayTitle,
            titleIsUserDefined: head.titleIsUserDefined, createdAtMilliseconds: head.createdAtMilliseconds,
            updatedAtMilliseconds: head.updatedAtMilliseconds, messages: messages, executions: visibleExecutions,
            lineage: head.lineage, project: head.project,
            responseStates: visibleExecutions.compactMap { execution in
                guard execution.status != .complete, let state = states[execution.executionID],
                      execution.status == .running || state.sequence > 0 else { return nil }
                return state
            },
            inheritedResponseContexts: head.inheritedResponseContexts.filter { ids.contains($0.userMessageID) },
            toolHistory: toolRecords.isEmpty ? nil : NativeChatToolHistory(records: toolRecords))
    }
}
