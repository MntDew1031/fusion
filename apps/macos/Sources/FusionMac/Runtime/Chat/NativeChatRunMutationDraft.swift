import CryptoKit
import Foundation
import FusionCore

/// Sequence-free response bytes captured before the folder writer assigns a
/// mutation ID. Equality is deliberately based on UTF-8 bytes:
/// canonically equivalent spellings are different replay inputs.
struct NativeChatResponseSnapshot: Sendable, Equatable, Encodable {
    let sequence: UInt64
    let content: String
    let isTruncated: Bool

    init(sequence: UInt64, content: String, isTruncated: Bool) throws {
        guard content.utf8.count <= NativeChatLibraryLimits.maximumStreamedAssistantMessageBytes else {
            throw NativeChatLibraryError.corrupt
        }
        if sequence == 0 {
            guard content.isEmpty, !isTruncated else { throw NativeChatLibraryError.corrupt }
        } else {
            guard !content.isEmpty else { throw NativeChatLibraryError.corrupt }
        }
        self.sequence = sequence
        self.content = content
        self.isTruncated = isTruncated
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sequence == rhs.sequence && lhs.isTruncated == rhs.isTruncated &&
            lhs.content.utf8.elementsEqual(rhs.content.utf8)
    }
}

/// An immutable run update before the folder writer assigns its mutation ID.
enum NativeChatRunMutationDraft: Sendable {
    case tool(threadID: UUID, expectedThreadRevision: UInt64,
              record: NativeChatToolRecord, updatedAt: Date, expectedGeneration: UInt64)
    case ordinary(NativeChatStorageMutation, linkedPhoneOrigin: NativeLinkedPhoneOrigin? = nil)
    case checkpoint(
        threadID: UUID,
        expectedThreadRevision: UInt64,
        expectedRunning: NativeChatExecutionRecord,
        snapshot: NativeChatResponseSnapshot,
        updatedAt: Date,
        expectedGeneration: UInt64
    )
    case terminal(mutation: NativeChatStorageMutation, snapshot: NativeChatResponseSnapshot?)

    var linkedPhoneOrigin: NativeLinkedPhoneOrigin? {
        if case .ordinary(_, let origin) = self { return origin }
        return nil
    }

    var requiresPublicationGrant: Bool { kind == .completeExecution || kind == .recordToolHistory }

    var kind: NativeChatMutationKind {
        switch self {
        case .ordinary(let mutation, _): mutation.kind
        case .checkpoint: .checkpointResponse
        case .tool: .recordToolHistory
        case .terminal(let mutation, _): mutation.kind
        }
    }

    var threadID: UUID {
        switch self {
        case .ordinary(let mutation, _), .terminal(let mutation, _): mutation.threadID
        case .checkpoint(let threadID, _, _, _, _, _): threadID
        case .tool(let threadID, _, _, _, _): threadID
        }
    }

    var messageID: UUID? {
        switch self {
        case .ordinary(let mutation, _), .terminal(let mutation, _): mutation.messageID
        case .checkpoint, .tool: nil
        }
    }

    var executionID: String? {
        switch self {
        case .ordinary(let mutation, _), .terminal(let mutation, _): mutation.executionID
        case .checkpoint(_, _, let running, _, _, _): running.executionID
        case .tool(_, _, let record, _, _): record.executionID
        }
    }

    var syncAttachments: [NativeChatSyncAttachment]? {
        if case .ordinary(let mutation, _) = self { return mutation.syncAttachments }
        return nil
    }

    var expectedGeneration: UInt64 {
        switch self {
        case .ordinary(let mutation, _), .terminal(let mutation, _): mutation.expectedGeneration
        case .checkpoint(_, _, _, _, _, let generation): generation
        case .tool(_, _, _, _, let generation): generation
        }
    }

    func validate() throws {
        switch self {
        case .tool(_, let revision, _, let date, _):
            guard revision > 0 else { throw NativeChatLibraryError.corrupt }
            _ = try NativeChatMessageRecord.milliseconds(date)
        case .ordinary(let mutation, let origin):
            if let origin {
                guard origin.threadID == mutation.threadID, mutation.messageID != nil,
                      mutation.kind == .beginExecution || mutation.kind == .completeExecution else {
                    throw NativeChatLibraryError.invalidMessage
                }
            }
            switch mutation {
            case .create(let thread, _):
                guard NativeChatStorageMutation.admitsNewThread(thread) else {
                    throw NativeChatLibraryError.corrupt
                }
            case .append, .rename, .delete, .beginExecution, .startExecution, .completeExecution:
                break
            case .branch, .terminalExecution, .interruptExecution:
                throw NativeChatLibraryError.corrupt
            }
        case .checkpoint(_, let revision, let running, _, let updatedAt, _):
            guard revision > 0, running.status == .running else { throw NativeChatLibraryError.corrupt }
            _ = try NativeChatMessageRecord.milliseconds(updatedAt)
        case .terminal(let mutation, _):
            switch mutation {
            case .terminalExecution, .interruptExecution: break
            case .create, .append, .rename, .delete, .branch,
                 .beginExecution, .startExecution, .completeExecution:
                throw NativeChatLibraryError.corrupt
            }
        }
        _ = try canonicalDataWithoutValidation()
    }

    /// Stable, sorted-key bytes for the exact sequence-free request. This does
    /// not include the later assigned mutation ID or its derived receipt.
    func canonicalData() throws -> Data {
        try validate()
        return try canonicalDataWithoutValidation()
    }

    /// Schema-4 digest input binds the exact draft to both its assigned ID and
    /// the lock-held base document. This is separate from any authorization
    /// digest and deliberately excludes the receipt produced by this write.
    func payloadDigest(
        mutationID: NativeChatMutationID,
        baseDocumentSHA256: Data
    ) throws -> Data {
        guard baseDocumentSHA256.count == 32 else { throw NativeChatLibraryError.corrupt }
        let draft = try canonicalData()
        let encoder = Self.canonicalEncoder()
        let identity = try encoder.encode(DigestIdentity(
            digestSchemaVersion: NativeChatDigestSchemaVersion.currentV4.rawValue,
            mutationID: mutationID,
            baseDocumentSHA256: baseDocumentSHA256
        ))
        var input = Data("Fusion.NativeChatRecoveryMutationDraft.payloadDigest.v4\u{0}".utf8)
        input.append(identity)
        input.append(0)
        input.append(draft)
        return Data(SHA256.hash(data: input))
    }

    private func canonicalDataWithoutValidation() throws -> Data {
        let encoder = Self.canonicalEncoder()
        switch self {
        case .tool(let id, let revision, let record, let date, let generation):
            return try encoder.encode(ToolPayload(draftSchemaVersion: 4, family: "toolHistoryV1",
                kind: NativeChatMutationKind.recordToolHistory.rawValue, threadID: id,
                expectedThreadRevision: revision, record: record,
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(date), expectedGeneration: generation))
        case .ordinary(let mutation, let origin):
            let bytes = try Self.canonicalMutationData(mutation, family: "ordinary", encoder: encoder)
            guard let origin else { return bytes }
            return try encoder.encode(LinkedPhonePayload(ordinaryMutation: bytes, origin: origin))
        case .checkpoint(let threadID, let revision, let running, let snapshot, let updatedAt, let generation):
            return try encoder.encode(CheckpointPayload(
                draftSchemaVersion: 4,
                family: "checkpoint",
                kind: NativeChatMutationKind.checkpointResponse.rawValue,
                threadID: threadID,
                expectedThreadRevision: revision,
                expectedRunning: running,
                snapshot: snapshot,
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: generation
            ))
        case .terminal(let mutation, let snapshot):
            return try Self.canonicalMutationData(
                mutation,
                family: "terminal",
                snapshot: snapshot,
                encoder: encoder
            )
        }
    }

    private struct LinkedPhonePayload: Encodable {
        let ordinaryMutation: Data
        let origin: NativeLinkedPhoneOrigin
    }

    private struct ToolPayload: Encodable {
        let draftSchemaVersion: Int
        let family: String
        let kind: String
        let threadID: UUID
        let expectedThreadRevision: UInt64
        let record: NativeChatToolRecord
        let updatedAtMilliseconds: Int64
        let expectedGeneration: UInt64
    }

    private static func canonicalMutationData(
        _ mutation: NativeChatStorageMutation,
        family: String,
        snapshot: NativeChatResponseSnapshot? = nil,
        encoder: JSONEncoder
    ) throws -> Data {
        switch mutation {
        case .create(let thread, let generation):
            return try encoder.encode(CreatePayload(
                draftSchemaVersion: 4, family: family, kind: mutation.kind.rawValue,
                thread: thread, expectedGeneration: generation
            ))
        case .append(let threadID, let revision, let message, let updatedAt, let generation):
            return try encoder.encode(AppendPayload(
                draftSchemaVersion: 4, family: family, kind: mutation.kind.rawValue,
                threadID: threadID, expectedThreadRevision: revision, message: message,
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: generation
            ))
        case .rename(let threadID, let revision, let title, let updatedAt, let generation):
            return try encoder.encode(RenamePayload(
                draftSchemaVersion: 4, family: family, kind: mutation.kind.rawValue,
                threadID: threadID, expectedThreadRevision: revision, title: title,
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: generation
            ))
        case .delete(let threadID, let revision, let updatedAt, let generation, let requestedByPerson):
            return try encoder.encode(DeletePayload(
                draftSchemaVersion: 4, family: family, kind: mutation.kind.rawValue,
                threadID: threadID, expectedThreadRevision: revision,
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: generation, requestedByPerson: requestedByPerson ? true : nil
            ))
        case .branch:
            throw NativeChatLibraryError.corrupt
        case .beginExecution(let threadID, let revision, let message, let execution, let updatedAt, let generation,
                             let syncAttachments):
            return try encoder.encode(BeginPayload(
                draftSchemaVersion: 4, family: family, kind: mutation.kind.rawValue,
                threadID: threadID, expectedThreadRevision: revision, userMessage: message,
                execution: execution, updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: generation, syncAttachments: syncAttachments
            ))
        case .startExecution(let threadID, let revision, let execution, let updatedAt, let generation):
            return try encoder.encode(StartPayload(
                draftSchemaVersion: 4, family: family, kind: mutation.kind.rawValue,
                threadID: threadID, expectedThreadRevision: revision, execution: execution,
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: generation
            ))
        case .completeExecution(
            let threadID, let revision, let running, let message, let completed, let updatedAt, let generation
        ):
            return try encoder.encode(CompletePayload(
                draftSchemaVersion: 4, family: family, kind: mutation.kind.rawValue,
                threadID: threadID, expectedThreadRevision: revision, expectedRunning: running,
                assistantMessage: message, completedExecution: completed,
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: generation
            ))
        case .terminalExecution(
            let threadID, let revision, let running, let terminal, let updatedAt, let generation
        ):
            return try encoder.encode(TerminalPayload(
                draftSchemaVersion: 4, family: family, kind: mutation.kind.rawValue,
                threadID: threadID, expectedThreadRevision: revision, expectedRunning: running,
                terminalExecution: terminal, snapshot: snapshot,
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: generation
            ))
        case .interruptExecution(
            let threadID, let revision, let running, let interrupted, let updatedAt, let generation
        ):
            return try encoder.encode(InterruptPayload(
                draftSchemaVersion: 4, family: family, kind: mutation.kind.rawValue,
                threadID: threadID, expectedThreadRevision: revision, expectedRunning: running,
                interruptedExecution: interrupted, snapshot: snapshot,
                updatedAtMilliseconds: NativeChatMessageRecord.milliseconds(updatedAt),
                expectedGeneration: generation
            ))
        }
    }

    private static func canonicalEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private struct DigestIdentity: Encodable {
        let digestSchemaVersion: Int
        let mutationID: NativeChatMutationID
        let baseDocumentSHA256: Data
    }
    private struct CreatePayload: Encodable {
        let draftSchemaVersion: Int; let family: String; let kind: String
        let thread: NativeChatThreadRecord; let expectedGeneration: UInt64
    }
    private struct AppendPayload: Encodable {
        let draftSchemaVersion: Int; let family: String; let kind: String; let threadID: UUID
        let expectedThreadRevision: UInt64; let message: NativeChatMessageRecord
        let updatedAtMilliseconds: Int64; let expectedGeneration: UInt64
    }
    private struct RenamePayload: Encodable {
        let draftSchemaVersion: Int; let family: String; let kind: String; let threadID: UUID
        let expectedThreadRevision: UInt64; let title: String
        let updatedAtMilliseconds: Int64; let expectedGeneration: UInt64
    }
    private struct DeletePayload: Encodable {
        let draftSchemaVersion: Int; let family: String; let kind: String; let threadID: UUID
        let expectedThreadRevision: UInt64; let updatedAtMilliseconds: Int64; let expectedGeneration: UInt64
        let requestedByPerson: Bool?
    }
    private struct BeginPayload: Encodable {
        let draftSchemaVersion: Int; let family: String; let kind: String; let threadID: UUID
        let expectedThreadRevision: UInt64; let userMessage: NativeChatMessageRecord
        let execution: NativeChatExecutionRecord; let updatedAtMilliseconds: Int64; let expectedGeneration: UInt64
        let syncAttachments: [NativeChatSyncAttachment]?
    }
    private struct StartPayload: Encodable {
        let draftSchemaVersion: Int; let family: String; let kind: String; let threadID: UUID
        let expectedThreadRevision: UInt64; let execution: NativeChatExecutionRecord
        let updatedAtMilliseconds: Int64; let expectedGeneration: UInt64
    }
    private struct CompletePayload: Encodable {
        let draftSchemaVersion: Int; let family: String; let kind: String; let threadID: UUID
        let expectedThreadRevision: UInt64; let expectedRunning: NativeChatExecutionRecord
        let assistantMessage: NativeChatMessageRecord; let completedExecution: NativeChatExecutionRecord
        let updatedAtMilliseconds: Int64; let expectedGeneration: UInt64
    }
    private struct TerminalPayload: Encodable {
        let draftSchemaVersion: Int; let family: String; let kind: String; let threadID: UUID
        let expectedThreadRevision: UInt64; let expectedRunning: NativeChatExecutionRecord
        let terminalExecution: NativeChatExecutionRecord; let snapshot: NativeChatResponseSnapshot?
        let updatedAtMilliseconds: Int64; let expectedGeneration: UInt64
    }
    private struct InterruptPayload: Encodable {
        let draftSchemaVersion: Int; let family: String; let kind: String; let threadID: UUID
        let expectedThreadRevision: UInt64; let expectedRunning: NativeChatExecutionRecord
        let interruptedExecution: NativeChatExecutionRecord; let snapshot: NativeChatResponseSnapshot?
        let updatedAtMilliseconds: Int64; let expectedGeneration: UInt64
    }
    private struct CheckpointPayload: Encodable {
        let draftSchemaVersion: Int; let family: String; let kind: String; let threadID: UUID
        let expectedThreadRevision: UInt64; let expectedRunning: NativeChatExecutionRecord
        let snapshot: NativeChatResponseSnapshot; let updatedAtMilliseconds: Int64
        let expectedGeneration: UInt64
    }
}
