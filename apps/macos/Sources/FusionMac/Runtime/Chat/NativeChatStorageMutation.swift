import CryptoKit
import Darwin
import Foundation
import FusionCore

enum NativeChatStorageMutation: Sendable {
    case create(thread: NativeChatThreadRecord, expectedGeneration: UInt64)
    case append(threadID: UUID, expectedThreadRevision: UInt64,
                message: NativeChatMessageRecord, updatedAt: Date, expectedGeneration: UInt64)
    case rename(threadID: UUID, expectedThreadRevision: UInt64,
                title: String, updatedAt: Date, expectedGeneration: UInt64)
    case delete(threadID: UUID, expectedThreadRevision: UInt64,
                updatedAt: Date, expectedGeneration: UInt64, requestedByPerson: Bool = false)
    case branch(intent: NativeChatBranchIntent)
    case beginExecution(threadID: UUID, expectedThreadRevision: UInt64,
                        userMessage: NativeChatMessageRecord, execution: NativeChatExecutionRecord,
                        updatedAt: Date, expectedGeneration: UInt64,
                        syncAttachments: [NativeChatSyncAttachment]? = nil)
    case startExecution(threadID: UUID, expectedThreadRevision: UInt64,
                        execution: NativeChatExecutionRecord, updatedAt: Date, expectedGeneration: UInt64)
    case completeExecution(threadID: UUID, expectedThreadRevision: UInt64,
                           expectedRunning: NativeChatExecutionRecord,
                           assistantMessage: NativeChatMessageRecord,
                           completedExecution: NativeChatExecutionRecord,
                           updatedAt: Date, expectedGeneration: UInt64)
    case terminalExecution(threadID: UUID, expectedThreadRevision: UInt64,
                           expectedRunning: NativeChatExecutionRecord,
                           terminalExecution: NativeChatExecutionRecord,
                           updatedAt: Date, expectedGeneration: UInt64)
    case interruptExecution(threadID: UUID, expectedThreadRevision: UInt64,
                            expectedRunning: NativeChatExecutionRecord,
                            interruptedExecution: NativeChatExecutionRecord,
                            updatedAt: Date, expectedGeneration: UInt64)

    var kind: NativeChatMutationKind {
        switch self {
        case .create: .createThread
        case .append: .appendMessage
        case .rename: .renameThread
        case .delete: .deleteThread
        case .branch: .branchThread
        case .beginExecution: .beginExecution
        case .startExecution: .startExecution
        case .completeExecution: .completeExecution
        case .terminalExecution: .terminalExecution
        case .interruptExecution: .interruptExecution
        }
    }
    var threadID: UUID {
        switch self {
        case .create(let thread, _): thread.id
        case .append(let id, _, _, _, _), .rename(let id, _, _, _, _), .delete(let id, _, _, _, _): id
        case .branch(let intent): intent.branchID
        case .beginExecution(let id, _, _, _, _, _, _), .startExecution(let id, _, _, _, _),
             .completeExecution(let id, _, _, _, _, _, _),
             .terminalExecution(let id, _, _, _, _, _),
             .interruptExecution(let id, _, _, _, _, _): id
        }
    }
    var messageID: UUID? {
        switch self {
        case .append(_, _, let message, _, _): message.id
        case .branch(let intent): intent.submittedMessageID
        case .beginExecution(_, _, let message, _, _, _, _): message.id
        case .completeExecution(_, _, _, let message, _, _, _): message.id
        case .startExecution, .terminalExecution, .interruptExecution: nil
        default: nil
        }
    }
    var executionID: String? {
        switch self {
        case .beginExecution(_, _, _, let execution, _, _, _),
             .startExecution(_, _, let execution, _, _): execution.executionID
        case .completeExecution(_, _, let execution, _, _, _, _),
             .terminalExecution(_, _, let execution, _, _, _),
             .interruptExecution(_, _, let execution, _, _, _): execution.executionID
        default: nil
        }
    }
    var syncAttachments: [NativeChatSyncAttachment]? {
        if case .beginExecution(_, _, _, _, _, _, let details) = self { return details }
        return nil
    }
    var expectedGeneration: UInt64 {
        switch self {
        case .create(_, let value), .append(_, _, _, _, let value),
             .rename(_, _, _, _, let value), .delete(_, _, _, let value, _): value
        case .branch(let intent): intent.expectedGeneration
        case .beginExecution(_, _, _, _, _, let value, _), .startExecution(_, _, _, _, let value),
             .completeExecution(_, _, _, _, _, _, let value),
             .terminalExecution(_, _, _, _, _, let value),
             .interruptExecution(_, _, _, _, _, let value): value
        }
    }
    static func admitsNewThread(_ thread: NativeChatThreadRecord) -> Bool {
        guard thread.revision == 1, thread.executions.isEmpty, thread.lineage == nil,
              thread.responseStates.isEmpty, thread.inheritedResponseContexts.isEmpty,
              thread.toolHistory == nil else { return false }
        if thread.messages.isEmpty { return true }
        // Portable imports create a new inert transcript and cannot create authority.
        return thread.project == nil && thread.titleIsUserDefined && thread.messages.allSatisfy {
            $0.fileAssistance == nil && $0.memoryCitation == nil && $0.reasoning == nil &&
                !$0.composerAttachmentsIncluded
        }
    }

    func payloadDigest(
        digestSchemaVersion: NativeChatDigestSchemaVersion = .currentV2
    ) throws -> Data {
        guard digestSchemaVersion != .currentV4 else { throw NativeChatLibraryError.unsupportedSchema }
        if case .create(let thread, _) = self,
           !thread.responseStates.isEmpty || !thread.inheritedResponseContexts.isEmpty {
            throw NativeChatLibraryError.unsupportedSchema
        }
        // Older digest contracts cannot represent project metadata. Never let a
        // retry compare equal after silently dropping an association.
        if digestSchemaVersion != .currentV3 {
            switch self {
            case .create(let thread, _) where thread.project != nil:
                throw NativeChatLibraryError.corrupt
            case .branch(let intent) where intent.project != nil:
                throw NativeChatLibraryError.corrupt
            default: break
            }
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data: Data
        switch digestSchemaVersion {
        case .legacyV1:
            data = try legacyPayloadData(encoder: encoder)
        case .currentV2:
            data = try currentPayloadData(encoder: encoder)
        case .currentV3:
            data = try schemaThreePayloadData(encoder: encoder)
        case .currentV4:
            // No schema-5 writer is active yet. Never substitute a historical
            // digest that omits response-state or document-owned sequence data.
            throw NativeChatLibraryError.unsupportedSchema
        case .archiveV5:
            // Archive maintenance has its own typed digest domain. Ordinary
            // thread storage must never mint or compare those receipts.
            throw NativeChatLibraryError.unsupportedSchema
        }
        return Data(SHA256.hash(data: data))
    }

    private func legacyPayloadData(encoder: JSONEncoder) throws -> Data {
        switch self {
        case .create(let thread, _) where thread.messages.contains(where: { $0.fileAssistance != nil }):
            throw NativeChatLibraryError.corrupt
        case .append(_, _, let message, _, _) where message.fileAssistance != nil:
            throw NativeChatLibraryError.corrupt
        default: break
        }
        switch self {
        case .create(let thread, let expectedGeneration):
            return try encoder.encode(LegacyCreatePayload(
                kind: kind.rawValue,
                thread: try LegacyThreadPayload(thread),
                expectedGeneration: expectedGeneration
            ))
        case .append(let threadID, let expectedRevision, let message, let updatedAt, let expectedGeneration):
            return try encoder.encode(LegacyAppendPayload(
                kind: kind.rawValue,
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                message: LegacyMessagePayload(message),
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: expectedGeneration
            ))
        case .rename(let threadID, let expectedRevision, let title, let updatedAt, let expectedGeneration):
            return try encoder.encode(LegacyRenamePayload(
                kind: kind.rawValue,
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: expectedGeneration
            ))
        case .delete(let threadID, let expectedRevision, let updatedAt, let expectedGeneration, let requestedByPerson):
            return try encoder.encode(LegacyDeletePayload(
                kind: kind.rawValue,
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: expectedGeneration, requestedByPerson: requestedByPerson ? true : nil
            ))
        case .branch, .beginExecution, .startExecution, .completeExecution,
             .terminalExecution, .interruptExecution:
            throw NativeChatLibraryError.corrupt
        }
    }

    private func currentPayloadData(encoder: JSONEncoder) throws -> Data {
        switch self {
        case .create(let thread, let expectedGeneration):
            return try encoder.encode(CurrentCreatePayload(
                digestSchemaVersion: NativeChatDigestSchemaVersion.currentV2.rawValue,
                kind: kind.rawValue,
                thread: CurrentThreadPayload(thread),
                expectedGeneration: expectedGeneration
            ))
        case .append(let threadID, let expectedRevision, let message, let updatedAt, let expectedGeneration):
            return try encoder.encode(CurrentAppendPayload(
                digestSchemaVersion: NativeChatDigestSchemaVersion.currentV2.rawValue,
                kind: kind.rawValue,
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                message: CurrentMessagePayload(message),
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: expectedGeneration
            ))
        case .rename(let threadID, let expectedRevision, let title, let updatedAt, let expectedGeneration):
            return try encoder.encode(CurrentRenamePayload(
                digestSchemaVersion: NativeChatDigestSchemaVersion.currentV2.rawValue,
                kind: kind.rawValue,
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: expectedGeneration
            ))
        case .delete(let threadID, let expectedRevision, let updatedAt, let expectedGeneration, let requestedByPerson):
            return try encoder.encode(CurrentDeletePayload(
                digestSchemaVersion: NativeChatDigestSchemaVersion.currentV2.rawValue,
                kind: kind.rawValue,
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: expectedGeneration, requestedByPerson: requestedByPerson ? true : nil
            ))
        case .branch(let intent):
            return try encoder.encode(CurrentBranchPayload(intent: intent))
        case .beginExecution, .startExecution, .completeExecution,
             .terminalExecution, .interruptExecution:
            throw NativeChatLibraryError.corrupt
        }
    }

    private func schemaThreePayloadData(encoder: JSONEncoder) throws -> Data {
        switch self {
        case .create(let thread, let expectedGeneration):
            return try encoder.encode(SchemaThreeCreatePayload(
                digestSchemaVersion: NativeChatDigestSchemaVersion.currentV3.rawValue,
                kind: kind.rawValue,
                thread: SchemaThreeThreadPayload(thread),
                expectedGeneration: expectedGeneration
            ))
        case .append(let threadID, let expectedRevision, let message, let updatedAt, let expectedGeneration):
            return try encoder.encode(SchemaThreeAppendPayload(
                digestSchemaVersion: NativeChatDigestSchemaVersion.currentV3.rawValue,
                kind: kind.rawValue,
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                message: CurrentMessagePayload(message),
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: expectedGeneration
            ))
        case .rename(let threadID, let expectedRevision, let title, let updatedAt, let expectedGeneration):
            return try encoder.encode(SchemaThreeRenamePayload(
                digestSchemaVersion: NativeChatDigestSchemaVersion.currentV3.rawValue,
                kind: kind.rawValue,
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: expectedGeneration
            ))
        case .delete(let threadID, let expectedRevision, let updatedAt, let expectedGeneration, let requestedByPerson):
            return try encoder.encode(SchemaThreeDeletePayload(
                digestSchemaVersion: NativeChatDigestSchemaVersion.currentV3.rawValue,
                kind: kind.rawValue,
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: expectedGeneration, requestedByPerson: requestedByPerson ? true : nil
            ))
        case .branch(let intent):
            return try encoder.encode(CurrentBranchPayload(
                intent: intent,
                digestSchemaVersion: NativeChatDigestSchemaVersion.currentV3.rawValue
            ))
        case .beginExecution(let threadID, let expectedRevision, let message, let execution,
                             let updatedAt, let expectedGeneration, let syncAttachments):
            return try encoder.encode(SchemaThreeBeginExecutionPayload(
                digestSchemaVersion: NativeChatDigestSchemaVersion.currentV3.rawValue,
                kind: kind.rawValue,
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                userMessage: CurrentMessagePayload(message),
                execution: execution,
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: expectedGeneration, syncAttachments: syncAttachments
            ))
        case .startExecution(let threadID, let expectedRevision, let execution,
                             let updatedAt, let expectedGeneration):
            return try encoder.encode(SchemaThreeStartExecutionPayload(
                digestSchemaVersion: NativeChatDigestSchemaVersion.currentV3.rawValue,
                kind: kind.rawValue,
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                execution: execution,
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: expectedGeneration
            ))
        case .completeExecution(let threadID, let expectedRevision, let running, let message,
                                let completed, let updatedAt, let expectedGeneration):
            return try encoder.encode(SchemaThreeCompleteExecutionPayload(
                digestSchemaVersion: NativeChatDigestSchemaVersion.currentV3.rawValue,
                kind: kind.rawValue,
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                expectedRunning: running,
                assistantMessage: CurrentMessagePayload(message),
                completedExecution: completed,
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: expectedGeneration
            ))
        case .terminalExecution(let threadID, let expectedRevision, let running, let terminal,
                                let updatedAt, let expectedGeneration):
            return try encoder.encode(SchemaThreeTerminalExecutionPayload(
                digestSchemaVersion: NativeChatDigestSchemaVersion.currentV3.rawValue,
                kind: kind.rawValue,
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                expectedRunning: running,
                terminalExecution: terminal,
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: expectedGeneration
            ))
        case .interruptExecution(let threadID, let expectedRevision, let running, let interrupted,
                                 let updatedAt, let expectedGeneration):
            return try encoder.encode(SchemaThreeInterruptExecutionPayload(
                digestSchemaVersion: NativeChatDigestSchemaVersion.currentV3.rawValue,
                kind: kind.rawValue,
                threadID: threadID,
                expectedThreadRevision: expectedRevision,
                expectedRunning: running,
                interruptedExecution: interrupted,
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: expectedGeneration
            ))
        }
    }

    private struct LegacyMessagePayload: Encodable {
        let id: UUID
        let role: String
        let content: String
        let createdAt: Int64

        init(_ message: NativeChatMessageRecord) {
            id = message.id; role = message.role.rawValue; content = message.content
            createdAt = message.createdAtMilliseconds
        }
    }

    private struct LegacyThreadPayload: Encodable {
        let id: UUID
        let revision: UInt64
        let title: String
        let titleIsUserDefined: Bool
        let createdAt: Int64
        let updatedAt: Int64
        let messages: [LegacyMessagePayload]

        init(_ thread: NativeChatThreadRecord) throws {
            guard thread.lineage == nil else { throw NativeChatLibraryError.corrupt }
            id = thread.id; revision = thread.revision; title = thread.title
            titleIsUserDefined = thread.titleIsUserDefined
            createdAt = thread.createdAtMilliseconds; updatedAt = thread.updatedAtMilliseconds
            messages = thread.messages.map(LegacyMessagePayload.init)
        }
    }

    private struct LegacyCreatePayload: Encodable {
        let kind: String; let thread: LegacyThreadPayload; let expectedGeneration: UInt64
    }
    private struct LegacyAppendPayload: Encodable {
        let kind: String; let threadID: UUID; let expectedThreadRevision: UInt64
        let message: LegacyMessagePayload; let updatedAtMilliseconds: Int64; let expectedGeneration: UInt64
    }
    private struct LegacyRenamePayload: Encodable {
        let kind: String; let threadID: UUID; let expectedThreadRevision: UInt64
        let title: String; let updatedAtMilliseconds: Int64; let expectedGeneration: UInt64
    }
    private struct LegacyDeletePayload: Encodable {
        let kind: String; let threadID: UUID; let expectedThreadRevision: UInt64
        let updatedAtMilliseconds: Int64; let expectedGeneration: UInt64
        let requestedByPerson: Bool?
    }

    private struct CurrentMessagePayload: Encodable {
        let id: UUID
        let role: String
        let content: String
        let createdAt: Int64
        let fileAssistance: NativeChatFileAssistanceMarker?
        let previousAttemptMessageID: UUID?
        let localTaskHandoff: NativeChatLocalTaskHandoff?
        init(_ message: NativeChatMessageRecord) {
            id = message.id; role = message.role.rawValue; content = message.content
            createdAt = message.createdAtMilliseconds; fileAssistance = message.fileAssistance
            previousAttemptMessageID = message.previousAttemptMessageID
            localTaskHandoff = message.localTaskHandoff
        }
    }

    private struct CurrentThreadPayload: Encodable {
        let id: UUID
        let revision: UInt64
        let title: String
        let titleIsUserDefined: Bool
        let createdAt: Int64
        let updatedAt: Int64
        let messages: [CurrentMessagePayload]
        let lineage: NativeChatThreadLineage?

        init(_ thread: NativeChatThreadRecord) {
            id = thread.id; revision = thread.revision; title = thread.title
            titleIsUserDefined = thread.titleIsUserDefined
            createdAt = thread.createdAtMilliseconds; updatedAt = thread.updatedAtMilliseconds
            messages = thread.messages.map(CurrentMessagePayload.init); lineage = thread.lineage
        }
    }
    private struct CurrentCreatePayload: Encodable {
        let digestSchemaVersion: Int; let kind: String
        let thread: CurrentThreadPayload; let expectedGeneration: UInt64
    }
    private struct CurrentAppendPayload: Encodable {
        let digestSchemaVersion: Int; let kind: String; let threadID: UUID; let expectedThreadRevision: UInt64
        let message: CurrentMessagePayload; let updatedAtMilliseconds: Int64; let expectedGeneration: UInt64
    }
    private struct CurrentRenamePayload: Encodable {
        let digestSchemaVersion: Int; let kind: String; let threadID: UUID; let expectedThreadRevision: UInt64
        let title: String; let updatedAtMilliseconds: Int64; let expectedGeneration: UInt64
    }
    private struct CurrentDeletePayload: Encodable {
        let digestSchemaVersion: Int; let kind: String; let threadID: UUID; let expectedThreadRevision: UInt64
        let updatedAtMilliseconds: Int64; let expectedGeneration: UInt64
        let requestedByPerson: Bool?
    }

    private struct CurrentBranchClonePayload: Encodable {
        let sourceMessageID: UUID
        let sourceRole: String
        let sourceContent: String
        let sourceCreatedAtMilliseconds: Int64
        let clonedMessageID: UUID
        let clonedCreatedAtMilliseconds: Int64

        init(_ clone: NativeChatBranchMessageClone) {
            sourceMessageID = clone.sourceMessageID
            sourceRole = clone.sourceRole.rawValue
            sourceContent = clone.sourceContent
            sourceCreatedAtMilliseconds = clone.sourceCreatedAtMilliseconds
            clonedMessageID = clone.clonedMessageID
            clonedCreatedAtMilliseconds = clone.clonedCreatedAtMilliseconds
        }
    }

    private struct CurrentBranchPayload: Encodable {
        let digestSchemaVersion: Int
        let kind = NativeChatMutationKind.branchThread.rawValue
        let project: NativeChatProjectReference?
        let mutationID: NativeChatMutationID
        let expectedGeneration: UInt64
        let branchID: UUID
        let branchKind: String
        let sourceThreadID: UUID
        let sourceThreadRevision: UInt64
        let targetMessageID: UUID
        let targetMessageContent: String
        let targetMessageCreatedAtMilliseconds: Int64
        let clonedMessages: [CurrentBranchClonePayload]
        let submittedMessageID: UUID
        let submittedContent: String
        let branchCreatedAtMilliseconds: Int64
        let submittedMessageCreatedAtMilliseconds: Int64

        init(
            intent: NativeChatBranchIntent,
            digestSchemaVersion: Int = NativeChatDigestSchemaVersion.currentV2.rawValue
        ) {
            self.digestSchemaVersion = digestSchemaVersion
            project = intent.project
            mutationID = intent.mutationID
            expectedGeneration = intent.expectedGeneration
            branchID = intent.branchID
            branchKind = intent.kind.rawValue
            sourceThreadID = intent.sourceThreadID
            sourceThreadRevision = intent.sourceThreadRevision
            targetMessageID = intent.targetMessageID
            targetMessageContent = intent.targetMessageContent
            targetMessageCreatedAtMilliseconds = intent.targetMessageCreatedAtMilliseconds
            clonedMessages = intent.clonedMessages.map(CurrentBranchClonePayload.init)
            submittedMessageID = intent.submittedMessageID
            submittedContent = intent.submittedContent
            branchCreatedAtMilliseconds = intent.branchCreatedAtMilliseconds
            submittedMessageCreatedAtMilliseconds = intent.submittedMessageCreatedAtMilliseconds
        }
    }

    private struct SchemaThreeThreadPayload: Encodable {
        let id: UUID
        let revision: UInt64
        let title: String
        let titleIsUserDefined: Bool
        let createdAt: Int64
        let updatedAt: Int64
        let messages: [CurrentMessagePayload]
        let executions: [NativeChatExecutionRecord]
        let project: NativeChatProjectReference?
        let lineage: NativeChatThreadLineage?

        init(_ thread: NativeChatThreadRecord) {
            id = thread.id
            revision = thread.revision
            title = thread.title
            titleIsUserDefined = thread.titleIsUserDefined
            createdAt = thread.createdAtMilliseconds
            updatedAt = thread.updatedAtMilliseconds
            messages = thread.messages.map(CurrentMessagePayload.init)
            executions = thread.executions
            lineage = thread.lineage
            project = thread.project
        }
    }
    private struct SchemaThreeCreatePayload: Encodable {
        let digestSchemaVersion: Int; let kind: String
        let thread: SchemaThreeThreadPayload; let expectedGeneration: UInt64
    }
    private typealias SchemaThreeAppendPayload = CurrentAppendPayload
    private typealias SchemaThreeRenamePayload = CurrentRenamePayload
    private typealias SchemaThreeDeletePayload = CurrentDeletePayload
    private struct SchemaThreeBeginExecutionPayload: Encodable {
        let digestSchemaVersion: Int; let kind: String; let threadID: UUID; let expectedThreadRevision: UInt64
        let userMessage: CurrentMessagePayload; let execution: NativeChatExecutionRecord
        let updatedAtMilliseconds: Int64; let expectedGeneration: UInt64
        let syncAttachments: [NativeChatSyncAttachment]?
    }
    private struct SchemaThreeStartExecutionPayload: Encodable {
        let digestSchemaVersion: Int; let kind: String; let threadID: UUID; let expectedThreadRevision: UInt64
        let execution: NativeChatExecutionRecord; let updatedAtMilliseconds: Int64; let expectedGeneration: UInt64
    }
    private struct SchemaThreeCompleteExecutionPayload: Encodable {
        let digestSchemaVersion: Int; let kind: String; let threadID: UUID; let expectedThreadRevision: UInt64
        let expectedRunning: NativeChatExecutionRecord; let assistantMessage: CurrentMessagePayload
        let completedExecution: NativeChatExecutionRecord; let updatedAtMilliseconds: Int64
        let expectedGeneration: UInt64
    }
    private struct SchemaThreeTerminalExecutionPayload: Encodable {
        let digestSchemaVersion: Int; let kind: String; let threadID: UUID; let expectedThreadRevision: UInt64
        let expectedRunning: NativeChatExecutionRecord; let terminalExecution: NativeChatExecutionRecord
        let updatedAtMilliseconds: Int64; let expectedGeneration: UInt64
    }
    private struct SchemaThreeInterruptExecutionPayload: Encodable {
        let digestSchemaVersion: Int; let kind: String; let threadID: UUID; let expectedThreadRevision: UInt64
        let expectedRunning: NativeChatExecutionRecord; let interruptedExecution: NativeChatExecutionRecord
        let updatedAtMilliseconds: Int64; let expectedGeneration: UInt64
    }
}

struct NativeChatStorageMutationResult: Equatable, Sendable {
    let document: NativeChatLibraryDocument
    let receipt: NativeChatMutationReceipt
    let replayed: Bool
}

protocol NativeChatThreadStoring: Sendable {
    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument
    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation) async throws -> NativeChatStorageMutationResult
    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation,
                authorization: NativeChatCompletionAuthorization?) async throws -> NativeChatStorageMutationResult
}

extension NativeChatThreadStoring {
    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation,
                authorization: NativeChatCompletionAuthorization?) async throws -> NativeChatStorageMutationResult {
        // A backend must implement commit-time authorization explicitly. It
        // cannot silently downgrade a protected completion to the legacy path.
        guard authorization == nil else { throw NativeRuntimeError.unsafeCapabilities }
        return try await mutate(ownerID: ownerID, mutationID: mutationID, mutation: mutation)
    }
}

actor NativeChatThreadMemoryStorage: NativeChatThreadStoring {
    private var document: NativeChatLibraryDocument?
    init(document: NativeChatLibraryDocument? = nil) { self.document = document }
    func load(ownerID: LocalProfileID) throws -> NativeChatLibraryDocument {
        if let document {
            guard document.ownerID == ownerID else { throw NativeChatLibraryError.wrongOwner }
            guard document.schemaVersion == NativeChatLibraryDocument.currentSchemaVersion else {
                throw NativeChatLibraryError.unsupportedSchema
            }
            return document
        }
        return try NativeChatLibraryDocument(ownerID: ownerID)
    }
    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation) throws -> NativeChatStorageMutationResult {
        try commitMutation(ownerID: ownerID, mutationID: mutationID, mutation: mutation, authorization: nil)
    }
    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation,
                authorization: NativeChatCompletionAuthorization?) async throws -> NativeChatStorageMutationResult {
        try commitMutation(ownerID: ownerID, mutationID: mutationID, mutation: mutation, authorization: authorization)
    }
    private func commitMutation(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                                mutation: NativeChatStorageMutation,
                                authorization: NativeChatCompletionAuthorization?) throws -> NativeChatStorageMutationResult {
        try authorization?.validate(profileID: ownerID, mutationID: mutationID, mutation: mutation)
        let current = try document ?? NativeChatLibraryDocument(ownerID: ownerID)
        guard current.ownerID == ownerID else { throw NativeChatLibraryError.wrongOwner }
        let result = try NativeChatMutationReducer.apply(
            document: current, mutationID: mutationID, mutation: mutation
        )
        if !result.replayed {
            if let authorization { try authorization.performCommit { document = result.document } }
            else { document = result.document }
        }
        return result
    }
}

enum NativeChatMutationReducer {
    static func apply(document: NativeChatLibraryDocument, mutationID: NativeChatMutationID,
                      mutation: NativeChatStorageMutation) throws -> NativeChatStorageMutationResult {
        if document.schemaVersion != NativeChatLibraryDocument.currentSchemaVersion {
            // A legacy caller may resolve only an exact retained historical
            // receipt. It cannot allocate, compact, or rewrite a recovery file.
            guard let receipt = document.mutationReceipts.first(where: { $0.mutationID == mutationID }),
                  receipt.digestSchemaVersion != .currentV4,
                  receipt.kind == mutation.kind, receipt.threadID == mutation.threadID,
                  receipt.messageID == mutation.messageID, receipt.executionID == mutation.executionID,
                  receipt.payloadDigest == (try mutation.payloadDigest(digestSchemaVersion: receipt.digestSchemaVersion)) else {
                throw NativeChatLibraryError.unsupportedSchema
            }
            return .init(document: document, receipt: receipt, replayed: true)
        }
        if case .branch(let intent) = mutation, intent.mutationID != mutationID {
            throw NativeChatLibraryError.staleThread
        }
        if let receipt = document.mutationReceipts.first(where: { $0.mutationID == mutationID }) {
            let digest = try mutation.payloadDigest(digestSchemaVersion: receipt.digestSchemaVersion)
            guard receipt.kind == mutation.kind, receipt.threadID == mutation.threadID,
                  receipt.messageID == mutation.messageID, receipt.executionID == mutation.executionID,
                  receipt.payloadDigest == digest else {
                throw NativeChatLibraryError.staleThread
            }
            return .init(document: document, receipt: receipt, replayed: true)
        }
        let digest = try mutation.payloadDigest(digestSchemaVersion: .currentV3)
        if mutationID.sequence <= document.mutationReceiptFloor {
            guard let receipt = try proveExpired(document: document, mutationID: mutationID,
                                                 mutation: mutation, digest: digest) else {
                throw NativeChatLibraryError.expiredIdempotency
            }
            return .init(document: document, receipt: receipt, replayed: true)
        }
        guard !document.mutationReceipts.contains(where: { $0.mutationID.sequence == mutationID.sequence }) else {
            throw NativeChatLibraryError.staleThread
        }
        guard mutation.expectedGeneration <= document.generation else {
            throw NativeChatLibraryError.staleThread
        }
        guard document.generation < UInt64.max else { throw NativeChatLibraryError.revisionOverflow }

        var threads = document.threads
        let revision: UInt64?
        switch mutation {
        case .create(let thread, _):
            guard NativeChatStorageMutation.admitsNewThread(thread),
                  !threads.contains(where: { $0.id == thread.id }) else {
                throw NativeChatLibraryError.staleThread
            }
            threads.append(thread); revision = thread.revision
        case .append(let threadID, let expectedRevision, let message, let updatedAt, _):
            guard let index = threads.firstIndex(where: { $0.id == threadID }) else {
                throw NativeChatLibraryError.threadNotFound
            }
            guard threads[index].revision == expectedRevision else { throw NativeChatLibraryError.staleThread }
            threads[index] = try threads[index].appending(message, updatedAt: updatedAt)
            revision = threads[index].revision
        case .rename(let threadID, let expectedRevision, let title, let updatedAt, _):
            guard let index = threads.firstIndex(where: { $0.id == threadID }) else {
                throw NativeChatLibraryError.threadNotFound
            }
            guard threads[index].revision == expectedRevision else { throw NativeChatLibraryError.staleThread }
            threads[index] = try threads[index].renamed(to: title, updatedAt: updatedAt)
            revision = threads[index].revision
        case .delete(let threadID, let expectedRevision, _, _, _):
            guard let index = threads.firstIndex(where: { $0.id == threadID }) else {
                throw NativeChatLibraryError.threadNotFound
            }
            guard threads[index].revision == expectedRevision else { throw NativeChatLibraryError.staleThread }
            threads.remove(at: index); revision = nil
        case .branch(let intent):
            let branch = try makeBranch(document: document, intent: intent)
            threads.append(branch)
            revision = branch.revision
        case .beginExecution(let threadID, let expectedRevision, let message, let execution,
                             let updatedAt, _, _):
            guard let index = threads.firstIndex(where: { $0.id == threadID }) else {
                throw NativeChatLibraryError.threadNotFound
            }
            guard threads[index].revision == expectedRevision else { throw NativeChatLibraryError.staleThread }
            threads[index] = try threads[index].beginningExecution(
                userMessage: message,
                execution: execution,
                updatedAt: updatedAt
            )
            revision = threads[index].revision
        case .startExecution(let threadID, let expectedRevision, let execution, let updatedAt, _):
            guard let index = threads.firstIndex(where: { $0.id == threadID }) else {
                throw NativeChatLibraryError.threadNotFound
            }
            guard threads[index].revision == expectedRevision else { throw NativeChatLibraryError.staleThread }
            threads[index] = try threads[index].startingExecution(execution, updatedAt: updatedAt)
            revision = threads[index].revision
        case .completeExecution(let threadID, let expectedRevision, let running, let message,
                                let completed, let updatedAt, _):
            guard let index = threads.firstIndex(where: { $0.id == threadID }) else {
                throw NativeChatLibraryError.threadNotFound
            }
            guard threads[index].revision == expectedRevision else { throw NativeChatLibraryError.staleThread }
            threads[index] = try threads[index].completingExecution(
                expectedRunning: running,
                assistantMessage: message,
                completedExecution: completed,
                updatedAt: updatedAt
            )
            revision = threads[index].revision
        case .terminalExecution(let threadID, let expectedRevision, let running, let terminal,
                                let updatedAt, _):
            guard terminal.status == .cancelled || terminal.status == .error else {
                throw NativeChatLibraryError.invalidExecution
            }
            guard let index = threads.firstIndex(where: { $0.id == threadID }) else {
                throw NativeChatLibraryError.threadNotFound
            }
            guard threads[index].revision == expectedRevision else { throw NativeChatLibraryError.staleThread }
            threads[index] = try threads[index].terminalizingExecution(
                expectedRunning: running,
                terminalExecution: terminal,
                updatedAt: updatedAt
            )
            revision = threads[index].revision
        case .interruptExecution(let threadID, let expectedRevision, let running, let interrupted,
                                 let updatedAt, _):
            guard interrupted.status == .interrupted else { throw NativeChatLibraryError.invalidExecution }
            guard let index = threads.firstIndex(where: { $0.id == threadID }) else {
                throw NativeChatLibraryError.threadNotFound
            }
            guard threads[index].revision == expectedRevision else { throw NativeChatLibraryError.staleThread }
            threads[index] = try threads[index].terminalizingExecution(
                expectedRunning: running,
                terminalExecution: interrupted,
                updatedAt: updatedAt
            )
            revision = threads[index].revision
        }
        let receipt = try NativeChatMutationReceipt(
            mutationID: mutationID, kind: mutation.kind, threadID: mutation.threadID,
            resultingThreadRevision: revision, messageID: mutation.messageID, executionID: mutation.executionID,
            payloadDigest: digest, committedGeneration: document.generation + 1,
            digestSchemaVersion: .currentV3
        )
        let committed = try document.applying(threads: threads, receipt: receipt)
        return .init(document: committed, receipt: receipt, replayed: false)
    }

    private static func proveExpired(document: NativeChatLibraryDocument, mutationID: NativeChatMutationID,
                                     mutation: NativeChatStorageMutation, digest: Data) throws
    -> NativeChatMutationReceipt? {
        let resultingRevision: UInt64?
        switch mutation {
        case .create(let expected, _):
            guard let current = document.threads.first(where: { $0.id == expected.id }),
                  current == expected else { return nil }
            resultingRevision = expected.revision
        case .append(let threadID, let expectedRevision, let message, _, _):
            guard expectedRevision < UInt64.max else { return nil }
            guard let thread = document.threads.first(where: { $0.id == threadID }),
                  thread.revision >= expectedRevision + 1,
                  thread.messages.contains(message) else { return nil }
            resultingRevision = expectedRevision + 1
        case .rename, .delete:
            return nil
        case .branch(let intent):
            guard let current = document.threads.first(where: { $0.id == intent.branchID }),
                  try provesCompactedBranch(current, intent: intent) else { return nil }
            resultingRevision = 1
        case .beginExecution(let threadID, let expectedRevision, let message, let execution, _, _, _):
            guard message.role == .user, execution.status == .running,
                  execution.userMessageID == message.id,
                  expectedRevision < UInt64.max,
                  let thread = document.threads.first(where: { $0.id == threadID }),
                  thread.revision >= expectedRevision + 1,
                  thread.messages.contains(message),
                  let current = thread.executions.first(where: { $0.executionID == execution.executionID }),
                  provesExecutionStart(current, expected: execution) else { return nil }
            resultingRevision = expectedRevision + 1
        case .startExecution(let threadID, let expectedRevision, let execution, _, _):
            guard execution.status == .running,
                  expectedRevision < UInt64.max,
                  let thread = document.threads.first(where: { $0.id == threadID }),
                  thread.revision >= expectedRevision + 1,
                  let current = thread.executions.first(where: { $0.executionID == execution.executionID }),
                  provesExecutionStart(current, expected: execution) else { return nil }
            resultingRevision = expectedRevision + 1
        case .completeExecution(let threadID, let expectedRevision, let running, let message, let completed, _, _):
            guard running.status == .running,
                  message.role == .assistant,
                  completed.status == .complete,
                  completed.assistantMessageID == message.id,
                  completed.hasSameStart(as: running),
                  expectedRevision < UInt64.max,
                  let thread = document.threads.first(where: { $0.id == threadID }),
                  thread.revision >= expectedRevision + 1,
                  thread.messages.contains(message),
                  thread.executions.contains(completed) else { return nil }
            resultingRevision = expectedRevision + 1
        case .terminalExecution(let threadID, let expectedRevision, let running, let terminal, _, _):
            guard running.status == .running,
                  terminal.status == .cancelled || terminal.status == .error,
                  terminal.hasSameStart(as: running),
                  expectedRevision < UInt64.max,
                  let thread = document.threads.first(where: { $0.id == threadID }),
                  thread.revision >= expectedRevision + 1,
                  thread.executions.contains(terminal) else { return nil }
            resultingRevision = expectedRevision + 1
        case .interruptExecution(let threadID, let expectedRevision, let running, let terminal, _, _):
            guard running.status == .running,
                  terminal.status == .interrupted,
                  terminal.hasSameStart(as: running),
                  expectedRevision < UInt64.max,
                  let thread = document.threads.first(where: { $0.id == threadID }),
                  thread.revision >= expectedRevision + 1,
                  thread.executions.contains(terminal) else { return nil }
            resultingRevision = expectedRevision + 1
        }
        return try NativeChatMutationReceipt(
            mutationID: mutationID, kind: mutation.kind, threadID: mutation.threadID,
            resultingThreadRevision: resultingRevision, messageID: mutation.messageID,
            executionID: mutation.executionID,
            payloadDigest: digest, committedGeneration: max(1, document.generation),
            digestSchemaVersion: .currentV3
        )
    }

    private static func provesExecutionStart(
        _ current: NativeChatExecutionRecord,
        expected: NativeChatExecutionRecord
    ) -> Bool {
        guard expected.status == .running, current.hasSameStart(as: expected) else { return false }
        switch current.status {
        case .running, .complete, .cancelled, .error, .interrupted:
            return true
        }
    }

    private static func makeBranch(
        document: NativeChatLibraryDocument,
        intent: NativeChatBranchIntent
    ) throws -> NativeChatThreadRecord {
        guard let source = document.threads.first(where: { $0.id == intent.sourceThreadID }) else {
            throw NativeChatLibraryError.threadNotFound
        }
        guard source.revision == intent.sourceThreadRevision,
              source.project == intent.project,
              let targetIndex = source.messages.firstIndex(where: { $0.id == intent.targetMessageID }) else {
            throw NativeChatLibraryError.staleThread
        }
        let target = source.messages[targetIndex]
        guard target.role == .user,
              target.content == intent.targetMessageContent,
              target.createdAtMilliseconds == intent.targetMessageCreatedAtMilliseconds else {
            throw NativeChatLibraryError.staleThread
        }

        let prefix = Array(source.messages[..<targetIndex])
        guard prefix.count == intent.clonedMessages.count else {
            throw NativeChatLibraryError.staleThread
        }
        let branchMessageCount = intent.clonedMessages.count + 1
        guard branchMessageCount <= NativeChatLibraryLimits.maximumMessagesPerThread - 1 else {
            throw NativeChatLibraryError.messageLimit
        }
        let totalMessageCount = document.threads.reduce(0) { $0 + $1.messages.count }
        guard totalMessageCount <= NativeChatLibraryLimits.maximumMessagesTotal - branchMessageCount - 1 else {
            throw NativeChatLibraryError.messageLimit
        }
        guard document.threads.count < NativeChatLibraryLimits.maximumThreads else {
            throw NativeChatLibraryError.threadLimit
        }

        let existingThreadIDs = Set(document.threads.map(\.id))
        let existingMessageIDs = Set(document.threads.flatMap { $0.messages.map(\.id) })
        let newMessageIDs = Set(intent.clonedMessages.map(\.clonedMessageID) + [intent.submittedMessageID])
        guard !existingThreadIDs.contains(intent.branchID) else {
            throw NativeChatLibraryError.duplicateThreadID
        }
        guard !existingMessageIDs.contains(intent.branchID),
              newMessageIDs.isDisjoint(with: existingMessageIDs),
              newMessageIDs.isDisjoint(with: existingThreadIDs) else {
            throw NativeChatLibraryError.duplicateMessageID
        }

        let cloned = try zip(prefix, intent.clonedMessages).map { sourceMessage, clone in
            guard sourceMessage.id == clone.sourceMessageID,
                  sourceMessage.role == clone.sourceRole,
                  sourceMessage.content == clone.sourceContent,
                  sourceMessage.createdAtMilliseconds == clone.sourceCreatedAtMilliseconds else {
                throw NativeChatLibraryError.staleThread
            }
            return try NativeChatMessageRecord(
                id: clone.clonedMessageID,
                role: clone.sourceRole,
                content: clone.sourceContent,
                createdAtMilliseconds: clone.clonedCreatedAtMilliseconds
            )
        }
        let submitted = try NativeChatMessageRecord(
            id: intent.submittedMessageID,
            role: .user,
            content: intent.submittedContent,
            createdAtMilliseconds: intent.submittedMessageCreatedAtMilliseconds
        )
        return try NativeChatThreadRecord(
            id: intent.branchID,
            revision: 1,
            title: NativeChatThreadRecord.derivedTitle(from: intent.submittedContent),
            titleIsUserDefined: false,
            createdAtMilliseconds: intent.branchCreatedAtMilliseconds,
            updatedAtMilliseconds: intent.submittedMessageCreatedAtMilliseconds,
            messages: cloned + [submitted],
            lineage: NativeChatThreadLineage(
                kind: intent.kind,
                parentThreadID: intent.sourceThreadID,
                parentMessageID: intent.targetMessageID
            ),
            project: intent.project
        )
    }

    private static func provesCompactedBranch(
        _ current: NativeChatThreadRecord,
        intent: NativeChatBranchIntent
    ) throws -> Bool {
        let initial = try projectedBranch(intent)
        guard current.id == initial.id,
              current.lineage == initial.lineage,
              current.project == initial.project,
              current.createdAtMilliseconds == initial.createdAtMilliseconds,
              current.messages.count >= initial.messages.count,
              Array(current.messages.prefix(initial.messages.count)) == initial.messages else {
            return false
        }
        let appendedMessageCount = current.messages.count - initial.messages.count
        let minimumRevision = UInt64(1 + appendedMessageCount + (current.titleIsUserDefined ? 1 : 0))
        guard current.revision >= minimumRevision else { return false }
        if current.titleIsUserDefined { return true }
        guard current.title == initial.title,
              current.revision == UInt64(1 + appendedMessageCount) else { return false }
        return appendedMessageCount > 0 || current.updatedAtMilliseconds == initial.updatedAtMilliseconds
    }

    private static func projectedBranch(_ intent: NativeChatBranchIntent) throws -> NativeChatThreadRecord {
        let cloned = try intent.clonedMessages.map {
            try NativeChatMessageRecord(
                id: $0.clonedMessageID,
                role: $0.sourceRole,
                content: $0.sourceContent,
                createdAtMilliseconds: $0.clonedCreatedAtMilliseconds
            )
        }
        let submitted = try NativeChatMessageRecord(
            id: intent.submittedMessageID,
            role: .user,
            content: intent.submittedContent,
            createdAtMilliseconds: intent.submittedMessageCreatedAtMilliseconds
        )
        return try NativeChatThreadRecord(
            id: intent.branchID,
            revision: 1,
            title: NativeChatThreadRecord.derivedTitle(from: intent.submittedContent),
            titleIsUserDefined: false,
            createdAtMilliseconds: intent.branchCreatedAtMilliseconds,
            updatedAtMilliseconds: intent.submittedMessageCreatedAtMilliseconds,
            messages: cloned + [submitted],
            lineage: NativeChatThreadLineage(
                kind: intent.kind,
                parentThreadID: intent.sourceThreadID,
                parentMessageID: intent.targetMessageID
            ),
            project: intent.project
        )
    }
}
