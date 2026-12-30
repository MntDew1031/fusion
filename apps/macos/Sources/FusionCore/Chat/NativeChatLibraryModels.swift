import Foundation

public enum NativeChatLibraryLimits {
    public static let maximumDocumentBytes = 4 * 1_024 * 1_024
    public static let maximumThreads = 256
    public static let maximumMessagesPerThread = 100
    public static let maximumMessagesTotal = 1_000
    public static let maximumExecutionsPerThread = 100
    public static let maximumExecutionsTotal = 1_000
    public static let maximumMutationReceipts = 256
    public static let maximumTitleBytes = 256
    public static let maximumHostedTitleBytes = 1_024
    public static let maximumHostedMessageBytes = 256 * 1_024
    /// Legacy single-record envelope allowance, retained for bounded clients.
    public static let maximumAssistantMessageBytes = 1_152 * 1_024
    /// Ordinary folder replies use bounded multipart records, with no total text cap.
    public static let maximumStreamedAssistantMessageBytes = Int.max
    public static let maximumMessageBytes = 16 * 1_024

    /// A user prompt may occupy the authenticated wide-context runtime envelope.
    /// Aggregate request planning and the 4 MiB library document ceiling remain
    /// independent fail-closed limits.
    public static let maximumUserMessageBytes = 512 * 1_024
    public static let maximumExecutionIDBytes = 64
    public static let maximumProviderKindBytes = 80
    public static let maximumProviderIDBytes = 80
    public static let maximumModelIDBytes = 200
    public static let maximumFinishReasonBytes = 80
    public static let maximumTokenCount: UInt64 = 1_000_000_000

    /// Frozen, mechanically verified by storage tests against the largest legal
    /// schema-3 terminal transition and canonical receipt at every receipt count
    /// around compaction. Each running execution reserves this independently.
    public static let terminalExecutionReservationBytes = 1_000
}

public enum NativeChatLibraryError: Error, Equatable, LocalizedError, Sendable {
    case corrupt, unsupportedSchema, wrongOwner, unsafeStorage, unavailable, lockTimedOut
    case documentTooLarge, threadLimit, messageLimit, invalidTitle, invalidMessage, invalidTimestamp
    case executionLimit, invalidExecution, duplicateExecutionID, duplicateThreadID, duplicateMessageID
    case duplicateMutationReceipt
    case threadNotFound, staleThread, expiredIdempotency, revisionOverflow

    public var errorDescription: String? {
        switch self {
        case .corrupt: "The local chat library is corrupt and was left unchanged."
        case .unsupportedSchema: "This local chat library was written by a newer version of Fusion."
        case .wrongOwner: "A different local profile owns this chat library. Its data was left unchanged."
        case .unsafeStorage: "The local chat library has unsafe ownership, permissions, or links."
        case .unavailable: "The local chat library is unavailable."
        case .lockTimedOut: "Another Fusion process is updating the local chat library. Try again."
        case .documentTooLarge: "The local chat library reached its 4 MiB storage limit."
        case .threadLimit: "The local chat library reached its 256-conversation limit."
        case .messageLimit: "The local chat library reached a message limit."
        case .executionLimit: "The local chat library reached an execution-record limit."
        case .invalidTitle: "The chat title is empty or exceeds 256 UTF-8 bytes."
        case .invalidMessage: "The chat message is empty or exceeds its supported size limit."
        case .invalidExecution: "The chat contains invalid execution metadata."
        case .duplicateExecutionID: "The chat library contains a duplicate execution identifier."
        case .invalidTimestamp: "The chat contains an invalid timestamp."
        case .duplicateThreadID: "The chat library contains a duplicate conversation identifier."
        case .duplicateMessageID: "A conversation contains a duplicate message identifier."
        case .duplicateMutationReceipt: "The chat library contains a duplicate mutation receipt."
        case .threadNotFound: "That conversation no longer exists."
        case .staleThread: "That conversation changed after this action opened. Review it and try again."
        case .expiredIdempotency: "That saved action is too old to retry safely. Reload and try again."
        case .revisionOverflow: "The chat library revision cannot be advanced safely."
        }
    }
}

public enum NativeChatMessageRole: String, Codable, Equatable, Sendable { case user, assistant }

public enum NativeChatExecutionStatus: String, Codable, Equatable, Sendable {
    case running, complete, cancelled, error, interrupted
}

public enum NativeChatExecutionFailureCode: String, Codable, Equatable, Sendable {
    case timeout
    case runtimeUnavailable = "runtime-unavailable"
    case launchFailure = "launch-failure"
    case writeFailure = "write-failure"
    case authenticationFailure = "authentication-failure"
    case protocolFailure = "protocol-failure"
    case responseFailure = "response-failure"
    case outputLimit = "output-limit"
    case childExit = "child-exit"
    case providerFailure = "provider-failure"
    case providerFailedWithoutOutput = "provider-failed-without-output"
    case providerFailedWithoutReplayableContext = "provider-failed-without-replayable-context"
    case providerOutputIncomplete = "provider-output-incomplete"
    case providerStreamDisconnected = "provider-stream-disconnected"
    case providerConnectionFailedBeforeRequest = "provider-connection-failed-before-request"
    case toolArgumentsInvalid = "tool-arguments-invalid"
    case toolInvalidStreak = "provider-tool-invalid-streak"
    case userStopped = "user-stopped"
    case storageFailure = "storage-failure"
    case storageLimit = "storage-limit"
    case appRestart = "app-restart"
}

public struct NativeChatTokenUsage: Codable, Equatable, Sendable {
    public let inputTokens: UInt64?
    public let outputTokens: UInt64?
    public let totalTokens: UInt64?

    public init(inputTokens: UInt64? = nil, outputTokens: UInt64? = nil, totalTokens: UInt64? = nil) throws {
        let values = [inputTokens, outputTokens, totalTokens].compactMap { $0 }
        guard !values.isEmpty, values.allSatisfy({ $0 <= NativeChatLibraryLimits.maximumTokenCount }) else {
            throw NativeChatLibraryError.invalidExecution
        }
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.totalTokens = totalTokens
    }

    private enum CodingKeys: String, CodingKey { case inputTokens, outputTokens, totalTokens }

    public init(from decoder: Decoder) throws {
        do {
            let raw = try decoder.container(keyedBy: NativeChatPersistedKey.self)
            let keys = Set(raw.allKeys.map(\.stringValue))
            let allowed: Set<String> = ["inputTokens", "outputTokens", "totalTokens"]
            guard !keys.isEmpty, keys.isSubset(of: allowed) else { throw NativeChatLibraryError.corrupt }
            for key in raw.allKeys where try raw.decodeNil(forKey: key) {
                throw NativeChatLibraryError.corrupt
            }
            let values = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(
                inputTokens: values.contains(.inputTokens) ? values.decode(UInt64.self, forKey: .inputTokens) : nil,
                outputTokens: values.contains(.outputTokens) ? values.decode(UInt64.self, forKey: .outputTokens) : nil,
                totalTokens: values.contains(.totalTokens) ? values.decode(UInt64.self, forKey: .totalTokens) : nil
            )
        } catch let error as NativeChatLibraryError { throw error }
        catch { throw NativeChatLibraryError.corrupt }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        if let inputTokens { try values.encode(inputTokens, forKey: .inputTokens) }
        if let outputTokens { try values.encode(outputTokens, forKey: .outputTokens) }
        if let totalTokens { try values.encode(totalTokens, forKey: .totalTokens) }
    }
}

public struct NativeChatExecutionRecord: Identifiable, Codable, Equatable, Sendable {
    public var id: String { executionID }
    public let executionID: String
    public let userMessageID: UUID
    public let assistantMessageID: UUID?
    public let startedAtMilliseconds: Int64
    public let completedAtMilliseconds: Int64?
    public let providerKind: String
    public let providerID: String
    public let modelID: String
    public let status: NativeChatExecutionStatus
    public let finishReason: String?
    public let failureCode: NativeChatExecutionFailureCode?
    public let failureDiagnostic: NativeChatFailureDiagnostic?
    public let unfinishedReasoning: String?
    public let tokenUsage: NativeChatTokenUsage?

    public init(
        executionID: String,
        userMessageID: UUID,
        assistantMessageID: UUID? = nil,
        startedAtMilliseconds: Int64,
        completedAtMilliseconds: Int64? = nil,
        providerKind: String,
        providerID: String,
        modelID: String,
        status: NativeChatExecutionStatus,
        finishReason: String? = nil,
        failureCode: NativeChatExecutionFailureCode? = nil,
        tokenUsage: NativeChatTokenUsage? = nil, failureDiagnostic: NativeChatFailureDiagnostic? = nil,
        unfinishedReasoning: String? = nil
    ) throws {
        guard Self.isValidExecutionID(executionID), startedAtMilliseconds >= 0,
              Self.isSafe(providerKind, maximumBytes: NativeChatLibraryLimits.maximumProviderKindBytes),
              Self.isSafe(providerID, maximumBytes: NativeChatLibraryLimits.maximumProviderIDBytes),
              Self.isSafe(modelID, maximumBytes: NativeChatLibraryLimits.maximumModelIDBytes) else {
            throw NativeChatLibraryError.invalidExecution
        }
        if let completedAtMilliseconds, completedAtMilliseconds < startedAtMilliseconds {
            throw NativeChatLibraryError.invalidTimestamp
        }
        if let finishReason,
           !Self.isSafe(finishReason, maximumBytes: NativeChatLibraryLimits.maximumFinishReasonBytes) {
            throw NativeChatLibraryError.invalidExecution
        }
        guard failureDiagnostic == nil || status == .error,
              failureDiagnostic?.localNetworkEndpoint != true || failureCode == .providerConnectionFailedBeforeRequest
        else { throw NativeChatLibraryError.invalidExecution }
        if let unfinishedReasoning {
            guard status != .running, status != .complete, !unfinishedReasoning.isEmpty,
                  unfinishedReasoning.utf8.count <= NativeChatLibraryLimits.maximumStreamedAssistantMessageBytes
            else { throw NativeChatLibraryError.invalidExecution }
        }
        switch status {
        case .running:
            guard assistantMessageID == nil, completedAtMilliseconds == nil, finishReason == nil,
                  failureCode == nil, tokenUsage == nil else { throw NativeChatLibraryError.invalidExecution }
        case .complete:
            guard assistantMessageID != nil, completedAtMilliseconds != nil,
                  failureCode == nil else { throw NativeChatLibraryError.invalidExecution }
        case .cancelled:
            guard assistantMessageID == nil, completedAtMilliseconds != nil, finishReason == nil,
                  failureCode == nil || failureCode == .userStopped, tokenUsage == nil else { throw NativeChatLibraryError.invalidExecution }
        case .error:
            guard assistantMessageID == nil, completedAtMilliseconds != nil, finishReason == nil,
                  failureCode != nil, failureCode != .appRestart, failureCode != .userStopped,
                  tokenUsage == nil else { throw NativeChatLibraryError.invalidExecution }
        case .interrupted:
            guard assistantMessageID == nil, completedAtMilliseconds != nil, finishReason == nil,
                  failureCode == .appRestart, tokenUsage == nil else {
                throw NativeChatLibraryError.invalidExecution
            }
        }
        self.executionID = executionID
        self.userMessageID = userMessageID
        self.assistantMessageID = assistantMessageID
        self.startedAtMilliseconds = startedAtMilliseconds
        self.completedAtMilliseconds = completedAtMilliseconds
        self.providerKind = providerKind
        self.providerID = providerID
        self.modelID = modelID
        self.status = status
        self.finishReason = finishReason
        self.failureCode = failureCode
        self.failureDiagnostic = failureDiagnostic
        self.unfinishedReasoning = unfinishedReasoning
        self.tokenUsage = tokenUsage
    }

    public func transitioning(
        status: NativeChatExecutionStatus,
        assistantMessageID: UUID? = nil,
        completedAtMilliseconds: Int64,
        finishReason: String? = nil,
        failureCode: NativeChatExecutionFailureCode? = nil,
        tokenUsage: NativeChatTokenUsage? = nil, failureDiagnostic: NativeChatFailureDiagnostic? = nil,
        unfinishedReasoning: String? = nil
    ) throws -> Self {
        guard self.status == .running, status != .running else { throw NativeChatLibraryError.staleThread }
        return try Self(
            executionID: executionID,
            userMessageID: userMessageID,
            assistantMessageID: assistantMessageID,
            startedAtMilliseconds: startedAtMilliseconds,
            completedAtMilliseconds: completedAtMilliseconds,
            providerKind: providerKind,
            providerID: providerID,
            modelID: modelID,
            status: status,
            finishReason: finishReason,
            failureCode: failureCode,
            tokenUsage: tokenUsage, failureDiagnostic: failureDiagnostic, unfinishedReasoning: unfinishedReasoning
        )
    }

    public func hasSameStart(as other: Self) -> Bool {
        executionID == other.executionID && userMessageID == other.userMessageID &&
            startedAtMilliseconds == other.startedAtMilliseconds && providerKind == other.providerKind &&
            providerID == other.providerID && modelID == other.modelID
    }

    static func isValidExecutionID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= NativeChatLibraryLimits.maximumExecutionIDBytes &&
            value.utf8.allSatisfy { byte in
                (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) ||
                    byte == 45 || byte == 95
            }
    }

    private static func isSafe(_ value: String, maximumBytes: Int) -> Bool {
        !value.isEmpty && value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
            value.utf8.count <= maximumBytes && !value.unicodeScalars.contains {
                CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
            }
    }

    private enum CodingKeys: String, CodingKey {
        case executionID, userMessageID, assistantMessageID, startedAt, completedAt
        case providerKind, providerID, modelID, status, finishReason, failureCode, tokenUsage, failureDiagnostic, unfinishedReasoning
    }

    public init(from decoder: Decoder) throws {
        do {
            let raw = try decoder.container(keyedBy: NativeChatPersistedKey.self)
            let keys = Set(raw.allKeys.map(\.stringValue))
            let required: Set<String> = [
                "executionID", "userMessageID", "startedAt", "providerKind", "providerID", "modelID", "status",
            ]
            let optional: Set<String> = [
                "assistantMessageID", "completedAt", "finishReason", "failureCode", "tokenUsage", "failureDiagnostic", "unfinishedReasoning",
            ]
            guard required.isSubset(of: keys), keys.isSubset(of: required.union(optional)) else {
                throw NativeChatLibraryError.corrupt
            }
            for key in raw.allKeys where try raw.decodeNil(forKey: key) {
                throw NativeChatLibraryError.corrupt
            }
            let values = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(
                executionID: values.decode(String.self, forKey: .executionID),
                userMessageID: values.decode(UUID.self, forKey: .userMessageID),
                assistantMessageID: values.contains(.assistantMessageID)
                    ? values.decode(UUID.self, forKey: .assistantMessageID) : nil,
                startedAtMilliseconds: values.decode(Int64.self, forKey: .startedAt),
                completedAtMilliseconds: values.contains(.completedAt)
                    ? values.decode(Int64.self, forKey: .completedAt) : nil,
                providerKind: values.decode(String.self, forKey: .providerKind),
                providerID: values.decode(String.self, forKey: .providerID),
                modelID: values.decode(String.self, forKey: .modelID),
                status: values.decode(NativeChatExecutionStatus.self, forKey: .status),
                finishReason: values.contains(.finishReason)
                    ? values.decode(String.self, forKey: .finishReason) : nil,
                failureCode: values.contains(.failureCode)
                    ? values.decode(NativeChatExecutionFailureCode.self, forKey: .failureCode) : nil,
                tokenUsage: values.contains(.tokenUsage)
                    ? values.decode(NativeChatTokenUsage.self, forKey: .tokenUsage) : nil,
                failureDiagnostic: values.decodeIfPresent(NativeChatFailureDiagnostic.self, forKey: .failureDiagnostic),
                unfinishedReasoning: values.decodeIfPresent(String.self, forKey: .unfinishedReasoning)
            )
        } catch let error as NativeChatLibraryError { throw error }
        catch { throw NativeChatLibraryError.corrupt }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(executionID, forKey: .executionID)
        try values.encode(userMessageID, forKey: .userMessageID)
        if let assistantMessageID { try values.encode(assistantMessageID, forKey: .assistantMessageID) }
        try values.encode(startedAtMilliseconds, forKey: .startedAt)
        if let completedAtMilliseconds { try values.encode(completedAtMilliseconds, forKey: .completedAt) }
        try values.encode(providerKind, forKey: .providerKind)
        try values.encode(providerID, forKey: .providerID)
        try values.encode(modelID, forKey: .modelID)
        try values.encode(status, forKey: .status)
        if let finishReason { try values.encode(finishReason, forKey: .finishReason) }
        if let failureCode { try values.encode(failureCode, forKey: .failureCode) }
        if let tokenUsage { try values.encode(tokenUsage, forKey: .tokenUsage) }
        try values.encodeIfPresent(failureDiagnostic, forKey: .failureDiagnostic)
        try values.encodeIfPresent(unfinishedReasoning, forKey: .unfinishedReasoning)
    }
}

public struct NativeChatMutationID: Codable, Equatable, Hashable, Sendable {
    public let sequence: UInt64
    public let nonce: UUID
    public init(sequence: UInt64, nonce: UUID = UUID()) throws {
        guard sequence > 0 else { throw NativeChatLibraryError.corrupt }
        self.sequence = sequence; self.nonce = nonce
    }
    private enum CodingKeys: String, CodingKey { case sequence, nonce }
    public init(from decoder: Decoder) throws {
        try rejectNativeChatKeys(decoder, allowed: ["sequence", "nonce"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(sequence: values.decode(UInt64.self, forKey: .sequence),
                      nonce: values.decode(UUID.self, forKey: .nonce))
    }
}

public enum NativeChatMutationKind: String, Codable, Equatable, Sendable {
    case createThread, appendMessage, renameThread, deleteThread, branchThread
    case beginExecution, startExecution, completeExecution, terminalExecution, interruptExecution
    case checkpointResponse, recordToolHistory
    // Archive maintenance remains unavailable to schema1–5 writers.
    case rolloverThread, deleteArchivedThread, clearHistoryDeletion

    public var isArchiveMaintenance: Bool {
        switch self {
        case .rolloverThread, .deleteArchivedThread, .clearHistoryDeletion: true
        default: false
        }
    }
}

public enum NativeChatDigestSchemaVersion: Int, Codable, Equatable, Sendable {
    case legacyV1 = 1
    case currentV2 = 2
    case currentV3 = 3
    case currentV4 = 4
    case archiveV5 = 5
}

public struct NativeChatMutationReceipt: Codable, Equatable, Sendable {
    public let mutationID: NativeChatMutationID
    public let kind: NativeChatMutationKind
    public let threadID: UUID
    public let resultingThreadRevision: UInt64?
    public let messageID: UUID?
    public let executionID: String?
    public let payloadDigest: Data
    public let committedGeneration: UInt64
    public let digestSchemaVersion: NativeChatDigestSchemaVersion

    public init(mutationID: NativeChatMutationID, kind: NativeChatMutationKind, threadID: UUID,
                resultingThreadRevision: UInt64?, messageID: UUID?, executionID: String? = nil, payloadDigest: Data,
                committedGeneration: UInt64,
                digestSchemaVersion: NativeChatDigestSchemaVersion = .currentV3) throws {
        guard committedGeneration > 0,
              resultingThreadRevision.map({ $0 > 0 }) ?? true,
              payloadDigest.count == 32 else {
            throw NativeChatLibraryError.corrupt
        }
        if let executionID, !NativeChatExecutionRecord.isValidExecutionID(executionID) {
            throw NativeChatLibraryError.corrupt
        }
        // Archive digest domains must never be accepted as ordinary mutations,
        // or vice versa. Historical per-kind version rules remain below.
        guard kind.isArchiveMaintenance == (digestSchemaVersion == .archiveV5) else {
            throw NativeChatLibraryError.corrupt
        }
        switch kind {
        case .rolloverThread:
            guard messageID == nil, executionID == nil, resultingThreadRevision != nil else {
                throw NativeChatLibraryError.corrupt
            }
        case .deleteArchivedThread, .clearHistoryDeletion:
            guard messageID == nil, executionID == nil, resultingThreadRevision == nil else {
                throw NativeChatLibraryError.corrupt
            }
        case .createThread, .renameThread:
            guard messageID == nil, executionID == nil, resultingThreadRevision != nil else {
                throw NativeChatLibraryError.corrupt
            }
        case .appendMessage:
            guard messageID != nil, executionID == nil, resultingThreadRevision != nil else {
                throw NativeChatLibraryError.corrupt
            }
        case .deleteThread:
            guard messageID == nil, executionID == nil, resultingThreadRevision == nil else {
                throw NativeChatLibraryError.corrupt
            }
        case .branchThread:
            guard (digestSchemaVersion == .currentV2 || digestSchemaVersion == .currentV3 || digestSchemaVersion == .currentV4),
                  messageID != nil, executionID == nil, resultingThreadRevision != nil else {
                throw NativeChatLibraryError.corrupt
            }
        case .beginExecution:
            guard (digestSchemaVersion == .currentV3 || digestSchemaVersion == .currentV4), messageID != nil, executionID != nil,
                  resultingThreadRevision != nil else { throw NativeChatLibraryError.corrupt }
        case .startExecution, .terminalExecution, .interruptExecution:
            guard (digestSchemaVersion == .currentV3 || digestSchemaVersion == .currentV4), messageID == nil, executionID != nil,
                  resultingThreadRevision != nil else { throw NativeChatLibraryError.corrupt }
        case .completeExecution:
            guard (digestSchemaVersion == .currentV3 || digestSchemaVersion == .currentV4), messageID != nil, executionID != nil,
                  resultingThreadRevision != nil else { throw NativeChatLibraryError.corrupt }
        case .recordToolHistory:
            guard digestSchemaVersion == .currentV4, messageID == nil, executionID != nil,
                  resultingThreadRevision != nil else { throw NativeChatLibraryError.corrupt }
        case .checkpointResponse:
            guard digestSchemaVersion == .currentV4, messageID == nil, executionID != nil,
                  resultingThreadRevision != nil else { throw NativeChatLibraryError.corrupt }
        }
        self.mutationID = mutationID; self.kind = kind; self.threadID = threadID
        self.resultingThreadRevision = resultingThreadRevision; self.messageID = messageID
        self.executionID = executionID
        self.payloadDigest = payloadDigest
        self.committedGeneration = committedGeneration
        self.digestSchemaVersion = digestSchemaVersion
    }
    private enum CodingKeys: String, CodingKey {
        case mutationID, kind, threadID, resultingThreadRevision, messageID, executionID, payloadDigest, committedGeneration
        case digestSchemaVersion
    }
    public init(from decoder: Decoder) throws {
        do {
            let raw = try decoder.container(keyedBy: NativeChatPersistedKey.self)
            let keys = Set(raw.allKeys.map(\.stringValue))
            let base: Set<String> = [
                "mutationID", "kind", "threadID", "resultingThreadRevision", "messageID", "payloadDigest",
                "committedGeneration", "digestSchemaVersion",
            ]
            guard keys == base || keys == base.union(["executionID"]) else {
                throw NativeChatLibraryError.corrupt
            }
            if let key = raw.allKeys.first(where: { $0.stringValue == "executionID" }),
               try raw.decodeNil(forKey: key) { throw NativeChatLibraryError.corrupt }
            let values = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(mutationID: values.decode(NativeChatMutationID.self, forKey: .mutationID),
                          kind: values.decode(NativeChatMutationKind.self, forKey: .kind),
                          threadID: values.decode(UUID.self, forKey: .threadID),
                          resultingThreadRevision: values.decodeIfPresent(UInt64.self, forKey: .resultingThreadRevision),
                          messageID: values.decodeIfPresent(UUID.self, forKey: .messageID),
                          executionID: values.contains(.executionID)
                              ? values.decode(String.self, forKey: .executionID) : nil,
                          payloadDigest: values.decode(Data.self, forKey: .payloadDigest),
                          committedGeneration: values.decode(UInt64.self, forKey: .committedGeneration),
                          digestSchemaVersion: values.decode(
                              NativeChatDigestSchemaVersion.self,
                              forKey: .digestSchemaVersion
                          ))
        } catch let error as NativeChatLibraryError { throw error }
        catch { throw NativeChatLibraryError.corrupt }
    }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(mutationID, forKey: .mutationID)
        try values.encode(kind, forKey: .kind)
        try values.encode(threadID, forKey: .threadID)
        if let resultingThreadRevision {
            try values.encode(resultingThreadRevision, forKey: .resultingThreadRevision)
        } else {
            try values.encodeNil(forKey: .resultingThreadRevision)
        }
        if let messageID { try values.encode(messageID, forKey: .messageID) }
        else { try values.encodeNil(forKey: .messageID) }
        if let executionID { try values.encode(executionID, forKey: .executionID) }
        try values.encode(payloadDigest, forKey: .payloadDigest)
        try values.encode(committedGeneration, forKey: .committedGeneration)
        try values.encode(digestSchemaVersion, forKey: .digestSchemaVersion)
    }
}

public enum NativeChatThreadLineageKind: String, Codable, Equatable, Sendable {
    case retry, edit
}

public struct NativeChatThreadLineage: Codable, Equatable, Sendable {
    public let kind: NativeChatThreadLineageKind
    public let parentThreadID: UUID
    public let parentMessageID: UUID

    public init(kind: NativeChatThreadLineageKind, parentThreadID: UUID, parentMessageID: UUID) {
        self.kind = kind
        self.parentThreadID = parentThreadID
        self.parentMessageID = parentMessageID
    }

    private enum CodingKeys: String, CodingKey { case kind, parentThreadID, parentMessageID }

    public init(from decoder: Decoder) throws {
        do {
            try rejectNativeChatKeys(
                decoder,
                allowed: ["kind", "parentThreadID", "parentMessageID"]
            )
            let values = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                kind: try values.decode(NativeChatThreadLineageKind.self, forKey: .kind),
                parentThreadID: try values.decode(UUID.self, forKey: .parentThreadID),
                parentMessageID: try values.decode(UUID.self, forKey: .parentMessageID)
            )
        } catch let error as NativeChatLibraryError { throw error }
        catch { throw NativeChatLibraryError.corrupt }
    }
}

/// One immutable source-to-branch message mapping captured before the branch
/// transaction. Source fields support fresh lock-held validation; cloned fields
/// define the durable initial-result projection used by compacted replay.
public struct NativeChatBranchMessageClone: Equatable, Sendable {
    public let sourceMessageID: UUID
    public let sourceRole: NativeChatMessageRole
    public let sourceContent: String
    public let sourceCreatedAtMilliseconds: Int64
    public let clonedMessageID: UUID
    public let clonedCreatedAtMilliseconds: Int64

    public init(
        sourceMessageID: UUID,
        sourceRole: NativeChatMessageRole,
        sourceContent: String,
        sourceCreatedAtMilliseconds: Int64,
        clonedMessageID: UUID,
        clonedCreatedAtMilliseconds: Int64
    ) throws {
        _ = try NativeChatMessageRecord(
            id: sourceMessageID,
            role: sourceRole,
            content: sourceContent,
            createdAtMilliseconds: sourceCreatedAtMilliseconds
        )
        guard clonedCreatedAtMilliseconds >= 0 else {
            throw NativeChatLibraryError.invalidTimestamp
        }
        self.sourceMessageID = sourceMessageID
        self.sourceRole = sourceRole
        self.sourceContent = sourceContent
        self.sourceCreatedAtMilliseconds = sourceCreatedAtMilliseconds
        self.clonedMessageID = clonedMessageID
        self.clonedCreatedAtMilliseconds = clonedCreatedAtMilliseconds
    }
}

/// Fully pre-minted input to one atomic retry/edit branch transaction.
/// Storage revalidates this intent against the freshly locked source document;
/// callers must reuse the exact same value after an ambiguous commit.
public struct NativeChatBranchIntent: Equatable, Sendable {
    public let project: NativeChatProjectReference?
    public let mutationID: NativeChatMutationID
    public let expectedGeneration: UInt64
    public let branchID: UUID
    public let kind: NativeChatThreadLineageKind
    public let sourceThreadID: UUID
    public let sourceThreadRevision: UInt64
    public let targetMessageID: UUID
    public let targetMessageContent: String
    public let targetMessageCreatedAtMilliseconds: Int64
    public let clonedMessages: [NativeChatBranchMessageClone]
    public let submittedMessageID: UUID
    public let submittedContent: String
    public let branchCreatedAtMilliseconds: Int64
    public let submittedMessageCreatedAtMilliseconds: Int64

    public init(
        mutationID: NativeChatMutationID,
        expectedGeneration: UInt64,
        branchID: UUID,
        kind: NativeChatThreadLineageKind,
        sourceThreadID: UUID,
        sourceThreadRevision: UInt64,
        targetMessageID: UUID,
        targetMessageContent: String,
        targetMessageCreatedAtMilliseconds: Int64,
        clonedMessages: [NativeChatBranchMessageClone],
        submittedMessageID: UUID,
        submittedContent: String,
        branchCreatedAtMilliseconds: Int64,
        submittedMessageCreatedAtMilliseconds: Int64,
        project: NativeChatProjectReference? = nil
    ) throws {
        guard sourceThreadRevision > 0,
              branchCreatedAtMilliseconds >= 0,
              targetMessageCreatedAtMilliseconds >= 0 else {
            throw NativeChatLibraryError.invalidTimestamp
        }
        guard clonedMessages.count < NativeChatLibraryLimits.maximumMessagesPerThread - 1 else {
            throw NativeChatLibraryError.messageLimit
        }
        // Branch planning still commits before route-specific context admission.
        // Keep it on the historical bound until that flow can preflight the
        // captured route without leaving an un-runnable durable branch.
        guard targetMessageContent.utf8.count <= NativeChatLibraryLimits.maximumMessageBytes,
              submittedContent.utf8.count <= NativeChatLibraryLimits.maximumMessageBytes else {
            throw NativeChatLibraryError.invalidMessage
        }
        _ = try NativeChatMessageRecord(
            id: targetMessageID,
            role: .user,
            content: targetMessageContent,
            createdAtMilliseconds: targetMessageCreatedAtMilliseconds
        )
        _ = try NativeChatMessageRecord(
            id: submittedMessageID,
            role: .user,
            content: submittedContent,
            createdAtMilliseconds: submittedMessageCreatedAtMilliseconds
        )
        if kind == .retry {
            let canonicalTarget = targetMessageContent.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !canonicalTarget.isEmpty else { throw NativeChatLibraryError.invalidMessage }
            guard submittedContent == canonicalTarget else { throw NativeChatLibraryError.staleThread }
        }

        let sourceIDs = clonedMessages.map(\.sourceMessageID)
        let clonedIDs = clonedMessages.map(\.clonedMessageID)
        guard Set(sourceIDs).count == sourceIDs.count,
              Set(clonedIDs).count == clonedIDs.count,
              !sourceIDs.contains(targetMessageID) else {
            throw NativeChatLibraryError.duplicateMessageID
        }
        let mintedIDs = [branchID, submittedMessageID] + clonedIDs
        guard Set(mintedIDs).count == mintedIDs.count,
              branchID != sourceThreadID,
              !mintedIDs.contains(sourceThreadID),
              !mintedIDs.contains(targetMessageID),
              Set(mintedIDs).isDisjoint(with: Set(sourceIDs)) else {
            throw NativeChatLibraryError.duplicateMessageID
        }

        var previousSourceTimestamp: Int64?
        for (index, clone) in clonedMessages.enumerated() {
            let (expectedTimestamp, overflow) = branchCreatedAtMilliseconds.addingReportingOverflow(Int64(index))
            guard !overflow, clone.clonedCreatedAtMilliseconds == expectedTimestamp,
                  previousSourceTimestamp.map({ clone.sourceCreatedAtMilliseconds >= $0 }) ?? true else {
                throw NativeChatLibraryError.invalidTimestamp
            }
            previousSourceTimestamp = clone.sourceCreatedAtMilliseconds
        }
        let (expectedSubmittedTimestamp, overflow) = branchCreatedAtMilliseconds.addingReportingOverflow(
            Int64(clonedMessages.count)
        )
        guard !overflow,
              submittedMessageCreatedAtMilliseconds == expectedSubmittedTimestamp,
              previousSourceTimestamp.map({ targetMessageCreatedAtMilliseconds >= $0 }) ?? true else {
            throw NativeChatLibraryError.invalidTimestamp
        }

        self.project = project
        self.mutationID = mutationID
        self.expectedGeneration = expectedGeneration
        self.branchID = branchID
        self.kind = kind
        self.sourceThreadID = sourceThreadID
        self.sourceThreadRevision = sourceThreadRevision
        self.targetMessageID = targetMessageID
        self.targetMessageContent = targetMessageContent
        self.targetMessageCreatedAtMilliseconds = targetMessageCreatedAtMilliseconds
        self.clonedMessages = clonedMessages
        self.submittedMessageID = submittedMessageID
        self.submittedContent = submittedContent
        self.branchCreatedAtMilliseconds = branchCreatedAtMilliseconds
        self.submittedMessageCreatedAtMilliseconds = submittedMessageCreatedAtMilliseconds
    }
}

public struct NativeChatBranchResult: Equatable, Sendable {
    public let intent: NativeChatBranchIntent
    public let thread: NativeChatThreadRecord
    public let receipt: NativeChatMutationReceipt
    public let replayed: Bool

    public init(
        intent: NativeChatBranchIntent,
        thread: NativeChatThreadRecord,
        receipt: NativeChatMutationReceipt,
        replayed: Bool
    ) {
        self.intent = intent
        self.thread = thread
        self.receipt = receipt
        self.replayed = replayed
    }
}

public enum NativeChatFileAssistanceMarker: String, Codable, Equatable, Sendable {
    case proposalGenerated
}

/// Verified relative note paths for one assistant turn, bound to one saved vault selection.
public struct NativeChatMemoryCitationReceipt: Codable, Equatable, Sendable {
    public let vaultID: UUID
    public let paths: [String]

    public init(vaultID: UUID, paths: [String]) throws {
        // A turn admits at most sixteen memory calls and sixteen pinned notes.
        guard !paths.isEmpty, paths.count <= 32,
              Set(paths.map { Data($0.utf8) }).count == paths.count,
              paths.allSatisfy(Self.validPath) else { throw NativeChatLibraryError.invalidMessage }
        self.vaultID = vaultID
        self.paths = paths
    }

    public static func validPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let suffix = (path as NSString).pathExtension.lowercased()
        guard path.utf8.count <= 240, ["md", "txt", "json", "yaml", "yml"].contains(suffix),
              let scope = parts.first,
              ["shared", "handoffs", "workspaces"].contains(scope),
              parts.count >= (scope == "workspaces" ? 3 : 2),
              parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("\\") }),
              !path.unicodeScalars.contains(where: {
                  $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
              }) else { return false }
        return scope != "workspaces" || (parts[1].utf8.count <= 80 && parts[1].utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45
        })
    }

    private enum CodingKeys: String, CodingKey { case vaultID, paths }
    public init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: NativeChatPersistedKey.self)
        guard Set(raw.allKeys.map(\.stringValue)) == ["vaultID", "paths"] else {
            throw NativeChatLibraryError.corrupt
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(vaultID: values.decode(UUID.self, forKey: .vaultID),
                      paths: values.decode([String].self, forKey: .paths))
    }
}

public struct NativeChatHostedAttachment: Codable, Equatable, Sendable {
    public let fileName: String
    public let size: Int64

    public init(fileName: String, size: Int64) throws {
        guard !fileName.isEmpty, fileName != ".", fileName != "..", fileName.utf8.count <= 255,
              fileName.utf8.allSatisfy({ $0 >= 32 && $0 != 127 && $0 != 47 && $0 != 92 }),
              (0...9_007_199_254_740_991).contains(size) else { throw NativeChatLibraryError.invalidMessage }
        self.fileName = fileName; self.size = size
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(fileName: values.decode(String.self, forKey: .fileName),
            size: values.decode(Int64.self, forKey: .size))
    }
}

public struct NativeChatHostedPresentation: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case failed, partial }
    public let status: Status?
    public let attachments: [NativeChatHostedAttachment]?
    public let attachmentDetailsUnavailable: Bool?

    public init(status: Status? = nil, attachments: [NativeChatHostedAttachment]? = nil,
                attachmentDetailsUnavailable: Bool? = nil) throws {
        guard status != nil || attachments != nil || attachmentDetailsUnavailable != nil,
              attachments.map({ !$0.isEmpty && $0.count <= 32 }) ?? true,
              attachmentDetailsUnavailable != false else {
            throw NativeChatLibraryError.invalidMessage
        }
        self.status = status; self.attachments = attachments
        self.attachmentDetailsUnavailable = attachmentDetailsUnavailable
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(status: values.decodeIfPresent(Status.self, forKey: .status),
            attachments: values.decodeIfPresent([NativeChatHostedAttachment].self, forKey: .attachments),
            attachmentDetailsUnavailable: values.decodeIfPresent(Bool.self, forKey: .attachmentDetailsUnavailable))
    }
}

/// Local run context, attached separately from the public assistant message in
/// native folder transactions. It is eligible only in its original chat.
public struct NativeChatLocalTaskHandoff: Codable, Equatable, Sendable {
    public let threadID: UUID
    public let text: String

    public init?(threadID: UUID, text: String) {
        guard !text.isEmpty, text.utf8.count <= 8_192 else { return nil }
        self.threadID = threadID
        self.text = text
    }

    private enum CodingKeys: String, CodingKey { case threadID, text }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard let value = try Self(threadID: values.decode(UUID.self, forKey: .threadID),
                                   text: values.decode(String.self, forKey: .text)) else {
            throw NativeChatLibraryError.invalidMessage
        }
        self = value
    }
}

public struct NativeChatMessageRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let role: NativeChatMessageRole
    public let content: String
    public let reasoning: String?
    public let fileAssistance: NativeChatFileAssistanceMarker?
    public let memoryCitation: NativeChatMemoryCitationReceipt?
    public let composerAttachmentsIncluded: Bool
    public let retrySourceMessageID: UUID?
    public let previousAttemptMessageID: UUID?
    public var retryPredecessorID: UUID? { previousAttemptMessageID ?? retrySourceMessageID }
    public let localAttachments: [NativeChatLocalAttachment]?
    public let isHostedWide: Bool
    public let hostedPresentation: NativeChatHostedPresentation?
    public let createdAtMilliseconds: Int64
    public var createdAt: Date { Date(timeIntervalSince1970: Double(createdAtMilliseconds) / 1_000) }
    public private(set) var localTaskHandoff: NativeChatLocalTaskHandoff?

    public func attachingLocalTaskHandoff(_ handoff: NativeChatLocalTaskHandoff?) -> Self {
        var message = self
        message.localTaskHandoff = role == .assistant && !isHostedWide ? handoff : nil
        return message
    }

    public func withoutRetryPredecessor() throws -> Self {
        guard retryPredecessorID != nil else { return self }
        return try .init(id: id, role: role, content: content, createdAtMilliseconds: createdAtMilliseconds,
            fileAssistance: fileAssistance, memoryCitation: memoryCitation, reasoning: reasoning,
            composerAttachmentsIncluded: composerAttachmentsIncluded, localAttachments: localAttachments,
            isHostedWide: isHostedWide, hostedPresentation: hostedPresentation)
    }

    public init(id: UUID = UUID(), role: NativeChatMessageRole, content: String, createdAt: Date = Date(),
                fileAssistance: NativeChatFileAssistanceMarker? = nil,
                memoryCitation: NativeChatMemoryCitationReceipt? = nil, reasoning: String? = nil,
                composerAttachmentsIncluded: Bool = false,
                localAttachments: [NativeChatLocalAttachment]? = nil, retrySourceMessageID: UUID? = nil,
                previousAttemptMessageID: UUID? = nil) throws {
        try self.init(id: id, role: role, content: content, createdAtMilliseconds: Self.milliseconds(createdAt), fileAssistance: fileAssistance, memoryCitation: memoryCitation, reasoning: reasoning,
                      composerAttachmentsIncluded: composerAttachmentsIncluded, localAttachments: localAttachments,
                      retrySourceMessageID: retrySourceMessageID, previousAttemptMessageID: previousAttemptMessageID)
    }
    public init(id: UUID, role: NativeChatMessageRole, content: String, createdAtMilliseconds: Int64,
                fileAssistance: NativeChatFileAssistanceMarker? = nil,
                memoryCitation: NativeChatMemoryCitationReceipt? = nil, reasoning: String? = nil,
                composerAttachmentsIncluded: Bool = false,
                localAttachments: [NativeChatLocalAttachment]? = nil, isHostedWide: Bool = false,
                hostedPresentation: NativeChatHostedPresentation? = nil, retrySourceMessageID: UUID? = nil,
                previousAttemptMessageID: UUID? = nil) throws {
        guard (fileAssistance == nil && memoryCitation == nil && reasoning == nil) || role == .assistant else { throw NativeChatLibraryError.invalidMessage }
        guard !composerAttachmentsIncluded || role == .user else { throw NativeChatLibraryError.invalidMessage }
        guard retrySourceMessageID == nil || (role == .user && !composerAttachmentsIncluded && !isHostedWide && retrySourceMessageID != id) else {
            throw NativeChatLibraryError.invalidMessage
        }
        guard previousAttemptMessageID == nil || (role == .user && !composerAttachmentsIncluded && !isHostedWide &&
              retrySourceMessageID == nil && previousAttemptMessageID != id) else { throw NativeChatLibraryError.invalidMessage }
        if let localAttachments {
            guard role == .user, composerAttachmentsIncluded, !isHostedWide,
                  !localAttachments.isEmpty, localAttachments.count <= 12,
                  localAttachments.filter({ $0.previewImage != nil }).count <= 3,
                  localAttachments.reduce(0, { $0 + $1.byteCount }) <= 1_250_000,
                  Set(localAttachments.map { $0.name.lowercased() }).count == localAttachments.count else {
                throw NativeChatLibraryError.invalidMessage
            }
        }
        guard hostedPresentation == nil || isHostedWide else {
            throw NativeChatLibraryError.invalidMessage
        }
        let maximumBytes = isHostedWide ? NativeChatLibraryLimits.maximumHostedMessageBytes
            : role == .user ? NativeChatLibraryLimits.maximumUserMessageBytes
            : NativeChatLibraryLimits.maximumStreamedAssistantMessageBytes
        guard isHostedWide || (!content.isEmpty || reasoning?.isEmpty == false),
              isHostedWide || reasoning?.isEmpty != true,
              content.utf8.count + (reasoning?.utf8.count ?? 0) <= maximumBytes else {
            throw NativeChatLibraryError.invalidMessage
        }
        guard createdAtMilliseconds >= 0 else { throw NativeChatLibraryError.invalidTimestamp }
        self.id = id; self.role = role; self.content = content; self.fileAssistance = fileAssistance
        self.createdAtMilliseconds = createdAtMilliseconds
        self.memoryCitation = memoryCitation
        self.composerAttachmentsIncluded = composerAttachmentsIncluded
        self.retrySourceMessageID = retrySourceMessageID
        self.previousAttemptMessageID = previousAttemptMessageID
        self.localAttachments = localAttachments
        self.reasoning = reasoning
        self.isHostedWide = isHostedWide
        self.hostedPresentation = hostedPresentation

    }
    public var legacyHostedProjection: Self {
        isHostedWide ? Self(legacyHostedMessage: self) : self
    }

    private init(legacyHostedMessage source: Self) {
        id = source.id
        role = source.role
        let maximum = source.role == .user ? NativeChatLibraryLimits.maximumUserMessageBytes
            : NativeChatLibraryLimits.maximumAssistantMessageBytes
        content = source.hostedPresentation?.status != nil || source.content.isEmpty || source.content.utf8.count > maximum
            ? "Open this message in a newer version of Fusion." : source.content
        reasoning = nil
        fileAssistance = nil
        memoryCitation = nil
        composerAttachmentsIncluded = source.composerAttachmentsIncluded
        retrySourceMessageID = nil
        previousAttemptMessageID = nil
        localAttachments = nil
        createdAtMilliseconds = source.createdAtMilliseconds
        isHostedWide = false
        hostedPresentation = nil
    }

    private enum CodingKeys: String, CodingKey {
        case id, role, content, createdAt, fileAssistance, memoryCitation, reasoning
        case composerAttachmentsIncluded, localAttachments, isHostedWide, hostedPresentation, retrySourceMessageID, previousAttemptMessageID
    }
    public init(from decoder: Decoder) throws {
        do {
            let raw = try decoder.container(keyedBy: NativeChatPersistedKey.self)
            let keys = Set(raw.allKeys.map(\.stringValue))
            let base: Set<String> = ["id", "role", "content", "createdAt"]
            guard keys.isSuperset(of: base), keys.isSubset(of: base.union(["fileAssistance", "memoryCitation", "reasoning", "composerAttachmentsIncluded", "localAttachments", "isHostedWide", "hostedPresentation", "retrySourceMessageID", "previousAttemptMessageID"])) else { throw NativeChatLibraryError.corrupt }
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let marker = values.contains(.fileAssistance)
                ? try values.decode(NativeChatFileAssistanceMarker.self, forKey: .fileAssistance) : nil
            try self.init(id: values.decode(UUID.self, forKey: .id),
                          role: values.decode(NativeChatMessageRole.self, forKey: .role),
                          content: values.decode(String.self, forKey: .content),
                          createdAtMilliseconds: values.decode(Int64.self, forKey: .createdAt), fileAssistance: marker,
                          memoryCitation: values.contains(.memoryCitation)
                            ? values.decode(NativeChatMemoryCitationReceipt.self, forKey: .memoryCitation) : nil,
                          reasoning: values.contains(.reasoning) ? values.decode(String.self, forKey: .reasoning) : nil,
                          composerAttachmentsIncluded: values.contains(.composerAttachmentsIncluded)
                            ? values.decode(Bool.self, forKey: .composerAttachmentsIncluded) : false,
                          localAttachments: values.decodeIfPresent([NativeChatLocalAttachment].self, forKey: .localAttachments),
                          isHostedWide: values.contains(.isHostedWide)
                            ? values.decode(Bool.self, forKey: .isHostedWide) : false,
                          hostedPresentation: values.decodeIfPresent(NativeChatHostedPresentation.self, forKey: .hostedPresentation),
                          retrySourceMessageID: values.contains(.retrySourceMessageID)
                            ? values.decode(UUID.self, forKey: .retrySourceMessageID) : nil,
                          previousAttemptMessageID: values.contains(.previousAttemptMessageID)
                            ? values.decode(UUID.self, forKey: .previousAttemptMessageID) : nil)
        } catch let error as NativeChatLibraryError { throw error }
        catch { throw NativeChatLibraryError.corrupt }
    }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id); try values.encode(role, forKey: .role)
        try values.encodeIfPresent(fileAssistance, forKey: .fileAssistance)
        try values.encodeIfPresent(memoryCitation, forKey: .memoryCitation)
        try values.encodeIfPresent(reasoning, forKey: .reasoning)
        if composerAttachmentsIncluded { try values.encode(true, forKey: .composerAttachmentsIncluded) }
        try values.encodeIfPresent(localAttachments, forKey: .localAttachments)
        if isHostedWide { try values.encode(true, forKey: .isHostedWide) }
        try values.encodeIfPresent(hostedPresentation, forKey: .hostedPresentation)
        try values.encodeIfPresent(retrySourceMessageID, forKey: .retrySourceMessageID)
        try values.encodeIfPresent(previousAttemptMessageID, forKey: .previousAttemptMessageID)
        try values.encode(content, forKey: .content); try values.encode(createdAtMilliseconds, forKey: .createdAt)
    }
    public static func milliseconds(_ date: Date) throws -> Int64 {
        let seconds = date.timeIntervalSince1970, value = (seconds * 1_000).rounded()
        guard seconds.isFinite, seconds >= 0, value <= Double(Int64.max) else {
            throw NativeChatLibraryError.invalidTimestamp
        }
        return Int64(value)
    }
}

public struct NativeChatThreadRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let revision: UInt64
    public let title: String
    public let titleIsUserDefined: Bool
    public let createdAtMilliseconds: Int64
    public let updatedAtMilliseconds: Int64
    public let messages: [NativeChatMessageRecord]
    public let executions: [NativeChatExecutionRecord]
    public let lineage: NativeChatThreadLineage?
    public let project: NativeChatProjectReference?
    public let responseStates: [NativeChatResponseState]
    public let inheritedResponseContexts: [NativeChatInheritedResponseContext]
    public let toolHistory: NativeChatToolHistory?
    public var createdAt: Date { Date(timeIntervalSince1970: Double(createdAtMilliseconds) / 1_000) }
    public var updatedAt: Date { Date(timeIntervalSince1970: Double(updatedAtMilliseconds) / 1_000) }

    public init(id: UUID = UUID(), revision: UInt64 = 1, title: String = "New Chat",
                titleIsUserDefined: Bool = false, createdAt: Date = Date(), updatedAt: Date? = nil,
                messages: [NativeChatMessageRecord] = [],
                executions: [NativeChatExecutionRecord] = [],
                lineage: NativeChatThreadLineage? = nil,
                project: NativeChatProjectReference? = nil,
                responseStates: [NativeChatResponseState] = [],
                inheritedResponseContexts: [NativeChatInheritedResponseContext] = [],
                toolHistory: NativeChatToolHistory? = nil) throws {
        let created = try NativeChatMessageRecord.milliseconds(createdAt)
        try self.init(id: id, revision: revision, title: title, titleIsUserDefined: titleIsUserDefined,
                      createdAtMilliseconds: created,
                      updatedAtMilliseconds: try NativeChatMessageRecord.milliseconds(updatedAt ?? createdAt),
                      messages: messages, executions: executions, lineage: lineage, project: project,
                      responseStates: responseStates, inheritedResponseContexts: inheritedResponseContexts, toolHistory: toolHistory)
    }
    public init(id: UUID, revision: UInt64, title: String, titleIsUserDefined: Bool,
                createdAtMilliseconds: Int64, updatedAtMilliseconds: Int64,
                messages: [NativeChatMessageRecord],
                executions: [NativeChatExecutionRecord] = [],
                lineage: NativeChatThreadLineage? = nil,
                project: NativeChatProjectReference? = nil,
                responseStates: [NativeChatResponseState] = [],
                inheritedResponseContexts: [NativeChatInheritedResponseContext] = [],
                toolHistory: NativeChatToolHistory? = nil) throws {
        guard revision > 0 else { throw NativeChatLibraryError.corrupt }
        try Self.validateTitle(title)
        guard createdAtMilliseconds >= 0, updatedAtMilliseconds >= createdAtMilliseconds else {
            throw NativeChatLibraryError.invalidTimestamp
        }
        guard executions.count <= NativeChatLibraryLimits.maximumExecutionsPerThread else {
            throw NativeChatLibraryError.executionLimit
        }
        guard messages.count <= NativeChatLibraryLimits.maximumMessagesPerThread else {
            throw NativeChatLibraryError.messageLimit
        }
        guard Set(messages.map(\.id)).count == messages.count else {
            throw NativeChatLibraryError.duplicateMessageID
        }
        guard Set(executions.map(\.executionID)).count == executions.count else {
            throw NativeChatLibraryError.duplicateExecutionID
        }
        var previous = createdAtMilliseconds
        for message in messages {
            guard message.createdAtMilliseconds >= previous,
                  message.createdAtMilliseconds <= updatedAtMilliseconds else {
                throw NativeChatLibraryError.invalidTimestamp
            }
            previous = message.createdAtMilliseconds
        }
        let messageByID = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
        let messageIndices = Dictionary(uniqueKeysWithValues: messages.enumerated().map { ($0.element.id, $0.offset) })
        var ownedUserIDs = Set<UUID>()
        var ownedAssistantIDs = Set<UUID>()
        for execution in executions {
            guard let user = messageByID[execution.userMessageID], user.role == .user,
                  ownedUserIDs.insert(execution.userMessageID).inserted else {
                throw NativeChatLibraryError.invalidExecution
            }
            if let assistantID = execution.assistantMessageID {
                guard let assistant = messageByID[assistantID], assistant.role == .assistant,
                      let userIndex = messageIndices[execution.userMessageID],
                      let assistantIndex = messageIndices[assistantID], userIndex < assistantIndex,
                      ownedAssistantIDs.insert(assistantID).inserted else {
                    throw NativeChatLibraryError.invalidExecution
                }
            }
            guard execution.startedAtMilliseconds >= user.createdAtMilliseconds,
                  execution.startedAtMilliseconds <= updatedAtMilliseconds,
                  execution.completedAtMilliseconds.map({ $0 <= updatedAtMilliseconds }) ?? true else {
                throw NativeChatLibraryError.invalidTimestamp
            }
        }
        guard Set(responseStates.map(\.executionID)).count == responseStates.count else {
            throw NativeChatLibraryError.duplicateExecutionID
        }
        let executionByID = Dictionary(uniqueKeysWithValues: executions.map { ($0.executionID, $0) })
        for state in responseStates {
            guard let execution = executionByID[state.executionID] else { throw NativeChatLibraryError.invalidExecution }
            try state.validate(execution: execution, threadID: id, threadRevision: revision,
                               documentGeneration: .max, lastMutationSequence: .max, retainedReceipts: [])
        }
        guard inheritedResponseContexts.count <= NativeChatLibraryLimits.maximumMessagesPerThread else {
            throw NativeChatLibraryError.messageLimit
        }
        let inheritedUserIDs = inheritedResponseContexts.map(\.userMessageID)
        guard Set(inheritedUserIDs).count == inheritedUserIDs.count else {
            throw NativeChatLibraryError.invalidExecution
        }
        for context in inheritedResponseContexts {
            guard messageByID[context.userMessageID]?.role == .user,
                  !ownedUserIDs.contains(context.userMessageID) else {
                throw NativeChatLibraryError.invalidExecution
            }
        }
        for record in toolHistory?.records ?? [] {
            guard let execution = executionByID[record.executionID],
                  record.requestedAtMilliseconds >= execution.startedAtMilliseconds,
                  record.requestedAtMilliseconds <= updatedAtMilliseconds,
                  record.outcome.map({ $0.observedAtMilliseconds <= updatedAtMilliseconds }) ?? true,
                  record.review.map({ $0.binding.threadID == id && $0.preparedAtMilliseconds <= updatedAtMilliseconds &&
                      ($0.resolvedAtMilliseconds ?? 0) <= updatedAtMilliseconds &&
                      (execution.status == .running || $0.disposition != .awaitingDecision) }) ?? true else {
                throw NativeChatLibraryError.invalidExecution
            }
        }
        self.toolHistory = toolHistory
        self.responseStates = responseStates
        self.inheritedResponseContexts = inheritedResponseContexts
        self.id = id; self.revision = revision; self.title = title
        self.titleIsUserDefined = titleIsUserDefined
        self.createdAtMilliseconds = createdAtMilliseconds; self.updatedAtMilliseconds = updatedAtMilliseconds
        self.messages = messages; self.executions = executions; self.lineage = lineage; self.project = project
        var retried = Set<UUID>()
        for (index, message) in messages.enumerated() {
            guard let sourceID = message.retryPredecessorID else { continue }
            guard retried.insert(sourceID).inserted else { throw NativeChatLibraryError.invalidExecution }
            if message.previousAttemptMessageID != nil {
                // The validated writer link may point outside a paged tail.
                guard let sourceIndex = messageIndices[sourceID] else { continue }
                guard sourceIndex < index, let source = retryPrompt(id: sourceID),
                      source.content.utf8.elementsEqual(message.content.utf8) else {
                    throw NativeChatLibraryError.invalidExecution
                }
                continue
            }
            // A paged archive tail may start with the replacement. Validate every
            // available source; an absent source never hides a visible message.
            if index == 0, messageByID[sourceID] == nil { continue }
            guard index > 0, messages[index - 1].id == sourceID,
                  messages[index - 1].content.utf8.elementsEqual(message.content.utf8),
                  isRetryableZeroOutputPrompt(sourceID) else { throw NativeChatLibraryError.invalidExecution }
        }
    }
    public func retryPrompt(id: UUID, allowingComposerAttachments: Bool = false) -> NativeChatMessageRecord? {
        guard let index = messages.firstIndex(where: { $0.id == id }), messages[index].role == .user,
              allowingComposerAttachments || !messages[index].composerAttachmentsIncluded else { return nil }
        if let execution = executions.first(where: { $0.userMessageID == id }) {
            guard execution.status != .running, execution.failureCode != .providerFailedWithoutReplayableContext
            else { return nil }
        } else {
            guard (index + 1 < messages.count && messages[index + 1].role == .assistant) ||
                  inheritedResponseContexts.contains(where: { $0.userMessageID == id }) else { return nil }
        }
        return messages[index]
    }
    public func isRetryableZeroOutputPrompt(_ id: UUID) -> Bool {
        messages.first(where: { $0.id == id })?.composerAttachmentsIncluded == false &&
            executions.first(where: { $0.userMessageID == id })?.failureCode != .providerFailedWithoutReplayableContext &&
            isKnownZeroOutputFailure(id)
    }

    public func isKnownZeroOutputFailure(_ id: UUID) -> Bool {
        guard let prompt = messages.first(where: { $0.id == id }), prompt.role == .user,
              let execution = executions.first(where: { $0.userMessageID == id }), execution.status == .error,
              (execution.failureCode == .providerConnectionFailedBeforeRequest || execution.failureCode == .providerFailedWithoutOutput ||
               execution.failureCode == .providerFailedWithoutReplayableContext),
              ["ollama", "llamacpp", "litellm", "custom", "openai", "openrouter"].contains(execution.providerKind),
              !responseStates.contains(where: { $0.executionID == execution.executionID }),
              !inheritedResponseContexts.contains(where: { $0.userMessageID == id }),
              !(toolHistory?.records.contains(where: { $0.executionID == execution.executionID }) ?? false)
        else { return false }
        return true
    }

    public var replacedRetryPromptIDs: Set<UUID> {
        Set(messages.compactMap { message in
            guard let source = message.retrySourceMessageID, isRetryableZeroOutputPrompt(source) else { return nil }
            return source
        })
    }

    public func appending(_ message: NativeChatMessageRecord, updatedAt: Date) throws -> Self {
        guard revision < UInt64.max else { throw NativeChatLibraryError.revisionOverflow }
        guard messages.count < NativeChatLibraryLimits.maximumMessagesPerThread else {
            throw NativeChatLibraryError.messageLimit
        }
        guard !messages.contains(where: { $0.id == message.id }) else {
            throw NativeChatLibraryError.duplicateMessageID
        }
        let update = max(updatedAtMilliseconds,
                         max(try NativeChatMessageRecord.milliseconds(updatedAt), message.createdAtMilliseconds))
        let nextTitle = !titleIsUserDefined && messages.isEmpty && message.role == .user
            ? Self.derivedTitle(from: message.content) : title
        return try Self(id: id, revision: revision + 1, title: nextTitle,
                        titleIsUserDefined: titleIsUserDefined,
                        createdAtMilliseconds: createdAtMilliseconds, updatedAtMilliseconds: update,
                        messages: messages + [message], executions: executions, lineage: lineage, project: project,
                        responseStates: responseStates, inheritedResponseContexts: inheritedResponseContexts, toolHistory: toolHistory)
    }
    public func renamed(to title: String, updatedAt: Date) throws -> Self {
        guard revision < UInt64.max else { throw NativeChatLibraryError.revisionOverflow }
        let normalized = title.trimmingCharacters(in: .whitespacesAndNewlines)
        try Self.validateTitle(normalized)
        return try Self(id: id, revision: revision + 1, title: normalized, titleIsUserDefined: true,
                        createdAtMilliseconds: createdAtMilliseconds,
                        updatedAtMilliseconds: max(updatedAtMilliseconds,
                                                   try NativeChatMessageRecord.milliseconds(updatedAt)),
                        messages: messages, executions: executions, lineage: lineage, project: project,
                        responseStates: responseStates, inheritedResponseContexts: inheritedResponseContexts, toolHistory: toolHistory)
    }

    public func beginningExecution(
        userMessage: NativeChatMessageRecord,
        execution: NativeChatExecutionRecord,
        updatedAt: Date,
        archivedRetryPrompt: NativeChatMessageRecord? = nil
    ) throws -> Self {
        guard userMessage.role == .user, execution.status == .running,
              execution.userMessageID == userMessage.id else { throw NativeChatLibraryError.invalidExecution }
        if let source = userMessage.retrySourceMessageID {
            guard messages.last?.id == source, isRetryableZeroOutputPrompt(source),
                  messages.last?.content.utf8.elementsEqual(userMessage.content.utf8) == true else {
                throw NativeChatLibraryError.invalidExecution
            }
        }
        if let sourceID = userMessage.previousAttemptMessageID {
            let source = messages.contains(where: { $0.id == sourceID }) ? retryPrompt(id: sourceID) : archivedRetryPrompt
            guard let source, source.id == sourceID, source.role == .user, !source.composerAttachmentsIncluded,
                  source.content.utf8.elementsEqual(userMessage.content.utf8),
                  !messages.contains(where: { $0.retryPredecessorID == sourceID }) else {
                throw NativeChatLibraryError.invalidExecution
            }
        }
        let appended = try appending(userMessage, updatedAt: updatedAt)
        return try appended.addingExecution(execution, updatedAtMilliseconds: appended.updatedAtMilliseconds,
                                            advanceRevision: false)
    }

    public func startingExecution(_ execution: NativeChatExecutionRecord, updatedAt: Date) throws -> Self {
        guard execution.status == .running else { throw NativeChatLibraryError.invalidExecution }
        let update = max(updatedAtMilliseconds, try NativeChatMessageRecord.milliseconds(updatedAt),
                         execution.startedAtMilliseconds)
        return try addingExecution(execution, updatedAtMilliseconds: update, advanceRevision: true)
    }

    public func completingExecution(
        expectedRunning: NativeChatExecutionRecord,
        assistantMessage: NativeChatMessageRecord,
        completedExecution: NativeChatExecutionRecord,
        updatedAt: Date
    ) throws -> Self {
        guard assistantMessage.role == .assistant,
              completedExecution.status == .complete,
              completedExecution.assistantMessageID == assistantMessage.id else {
            throw NativeChatLibraryError.invalidExecution
        }
        let transitioned = try transitioningExecution(
            expectedRunning: expectedRunning,
            terminal: completedExecution,
            updatedAtMilliseconds: max(
                updatedAtMilliseconds,
                try NativeChatMessageRecord.milliseconds(updatedAt),
                assistantMessage.createdAtMilliseconds,
                completedExecution.completedAtMilliseconds ?? 0
            ),
            appendedMessage: assistantMessage
        )
        return transitioned
    }

    public func terminalizingExecution(
        expectedRunning: NativeChatExecutionRecord,
        terminalExecution: NativeChatExecutionRecord,
        updatedAt: Date
    ) throws -> Self {
        guard terminalExecution.status == .cancelled || terminalExecution.status == .error ||
                terminalExecution.status == .interrupted else { throw NativeChatLibraryError.invalidExecution }
        return try transitioningExecution(
            expectedRunning: expectedRunning,
            terminal: terminalExecution,
            updatedAtMilliseconds: max(
                updatedAtMilliseconds,
                try NativeChatMessageRecord.milliseconds(updatedAt),
                terminalExecution.completedAtMilliseconds ?? 0
            ),
            appendedMessage: nil
        )
    }

    private func addingExecution(
        _ execution: NativeChatExecutionRecord,
        updatedAtMilliseconds update: Int64,
        advanceRevision: Bool
    ) throws -> Self {
        guard executions.count < NativeChatLibraryLimits.maximumExecutionsPerThread,
              !executions.contains(where: { $0.executionID == execution.executionID }) else {
            throw executions.count >= NativeChatLibraryLimits.maximumExecutionsPerThread
                ? NativeChatLibraryError.executionLimit : NativeChatLibraryError.duplicateExecutionID
        }
        if advanceRevision, revision == UInt64.max { throw NativeChatLibraryError.revisionOverflow }
        return try Self(
            id: id,
            revision: advanceRevision ? revision + 1 : revision,
            title: title,
            titleIsUserDefined: titleIsUserDefined,
            createdAtMilliseconds: createdAtMilliseconds,
            updatedAtMilliseconds: update,
            messages: messages,
            executions: executions + [execution],
            lineage: lineage, project: project, responseStates: responseStates,
            inheritedResponseContexts: inheritedResponseContexts, toolHistory: toolHistory
        )
    }

    private func transitioningExecution(
        expectedRunning: NativeChatExecutionRecord,
        terminal: NativeChatExecutionRecord,
        updatedAtMilliseconds update: Int64,
        appendedMessage: NativeChatMessageRecord?
    ) throws -> Self {
        guard revision < UInt64.max,
              expectedRunning.status == .running,
              terminal.hasSameStart(as: expectedRunning),
              let executionIndex = executions.firstIndex(where: { $0.executionID == expectedRunning.executionID }),
              executions[executionIndex] == expectedRunning else { throw NativeChatLibraryError.staleThread }
        if terminal.status != .complete,
           responseStates.contains(where: { $0.executionID == expectedRunning.executionID }) {
            throw NativeChatLibraryError.invalidExecution
        }
        var nextMessages = messages
        if let appendedMessage {
            guard nextMessages.count < NativeChatLibraryLimits.maximumMessagesPerThread else {
                throw NativeChatLibraryError.messageLimit
            }
            guard !nextMessages.contains(where: { $0.id == appendedMessage.id }) else {
                throw NativeChatLibraryError.duplicateMessageID
            }
            nextMessages.append(appendedMessage)
        }
        var nextExecutions = executions
        nextExecutions[executionIndex] = terminal
        let settledHistory = try toolHistory.map { history in
            try NativeChatToolHistory(records: history.records.map { record in
                guard record.executionID == expectedRunning.executionID,
                      let review = record.review, review.disposition == .awaitingDecision else { return record }
                return try record.resolvingReview(id: review.id,
                    disposition: terminal.status == .cancelled ? .cancelled : .interrupted,
                    atMilliseconds: max(update, review.preparedAtMilliseconds))
            })
        }
        return try Self(
            id: id,
            revision: revision + 1,
            title: title,
            titleIsUserDefined: titleIsUserDefined,
            createdAtMilliseconds: createdAtMilliseconds,
            updatedAtMilliseconds: update,
            messages: nextMessages,
            executions: nextExecutions,
            lineage: lineage, project: project,
            responseStates: responseStates.filter { $0.executionID != expectedRunning.executionID },
            inheritedResponseContexts: inheritedResponseContexts, toolHistory: settledHistory
        )
    }
    /// The execution's identity and owner are checked again under the writer lock.
    public func recordingTool(_ record: NativeChatToolRecord, updatedAt: Date) throws -> Self {
        guard revision < UInt64.max,
              let execution = executions.first(where: { $0.executionID == record.executionID }),
              execution.status == .running else { throw NativeChatLibraryError.staleThread }
        var records = toolHistory?.records ?? []
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            try record.validateSuccessor(of: records[index])
            records[index] = record
        } else {
            guard record.isBrowserRendererTermination ||
                    (record.outcome == nil && record.delivery == .pending && record.review == nil) else {
                throw NativeChatLibraryError.staleThread
            }
            records.append(record)
        }
        let history = try NativeChatToolHistory(records: records)
        return try Self(id: id, revision: revision + 1, title: title, titleIsUserDefined: titleIsUserDefined,
            createdAtMilliseconds: createdAtMilliseconds,
            updatedAtMilliseconds: max(updatedAtMilliseconds, try NativeChatMessageRecord.milliseconds(updatedAt),
                record.requestedAtMilliseconds, record.outcome?.observedAtMilliseconds ?? 0,
                record.review?.preparedAtMilliseconds ?? 0, record.review?.resolvedAtMilliseconds ?? 0),
            messages: messages, executions: executions, lineage: lineage, project: project,
            responseStates: responseStates, inheritedResponseContexts: inheritedResponseContexts, toolHistory: history)
    }

    public static func derivedTitle(from prompt: String) -> String {
        let rawFirstLine = prompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? prompt
        let safeScalars = rawFirstLine.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
        }
        let sanitized = String(String.UnicodeScalarView(safeScalars))
        let candidate = sanitized.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var result = ""
        for character in candidate.isEmpty ? "New Chat" : candidate {
            let next = result + String(character)
            guard next.utf8.count <= NativeChatLibraryLimits.maximumTitleBytes else { break }
            result = next
        }
        return result
    }
    private static func validateTitle(_ title: String) throws {
        guard !title.isEmpty, title.utf8.count <= NativeChatLibraryLimits.maximumHostedTitleBytes,
              !title.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
              }) else { throw NativeChatLibraryError.invalidTitle }
    }
    private enum CodingKeys: String, CodingKey {
        case id, revision, title, titleIsUserDefined, createdAt, updatedAt, messages, executions, lineage, project
        case responseStates, inheritedResponseContexts, toolHistory
    }
    public init(from decoder: Decoder) throws {
        do {
            let rawValues = try decoder.container(keyedBy: NativeChatPersistedKey.self)
            let keys = Set(rawValues.allKeys.map(\.stringValue))
            let requiredKeys: Set<String> = [
                "id", "revision", "title", "titleIsUserDefined", "createdAt", "updatedAt", "messages", "executions",
            ]
            guard requiredKeys.isSubset(of: keys), keys.isSubset(of: requiredKeys.union([
                "lineage", "project", "responseStates", "inheritedResponseContexts", "toolHistory",
            ])) else {
                throw NativeChatLibraryError.corrupt
            }
            let values = try decoder.container(keyedBy: CodingKeys.self)
            if values.contains(.project), try values.decodeNil(forKey: .project) {
                throw NativeChatLibraryError.corrupt
            }
            let project = try values.decodeIfPresent(NativeChatProjectReference.self, forKey: .project)
            let responseStates = values.contains(.responseStates)
                ? try values.decode([NativeChatResponseState].self, forKey: .responseStates) : []
            let inheritedResponseContexts = values.contains(.inheritedResponseContexts)
                ? try values.decode([NativeChatInheritedResponseContext].self, forKey: .inheritedResponseContexts) : []
            let toolHistory = values.contains(.toolHistory)
                ? try values.decode(NativeChatToolHistory.self, forKey: .toolHistory) : nil
            let lineage: NativeChatThreadLineage?
            if values.contains(.lineage) {
                guard try !values.decodeNil(forKey: .lineage) else {
                    throw NativeChatLibraryError.corrupt
                }
                lineage = try values.decode(NativeChatThreadLineage.self, forKey: .lineage)
            } else {
                lineage = nil
            }
            try self.init(id: values.decode(UUID.self, forKey: .id),
                          revision: values.decode(UInt64.self, forKey: .revision),
                          title: values.decode(String.self, forKey: .title),
                          titleIsUserDefined: values.decode(Bool.self, forKey: .titleIsUserDefined),
                          createdAtMilliseconds: values.decode(Int64.self, forKey: .createdAt),
                          updatedAtMilliseconds: values.decode(Int64.self, forKey: .updatedAt),
                          messages: values.decode([NativeChatMessageRecord].self, forKey: .messages),
                          executions: values.decode([NativeChatExecutionRecord].self, forKey: .executions),
                          lineage: lineage, project: project, responseStates: responseStates,
                          inheritedResponseContexts: inheritedResponseContexts, toolHistory: toolHistory)
        } catch let error as NativeChatLibraryError { throw error }
        catch { throw NativeChatLibraryError.corrupt }
    }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id); try values.encode(revision, forKey: .revision)
        try values.encode(title, forKey: .title); try values.encode(titleIsUserDefined, forKey: .titleIsUserDefined)
        try values.encode(createdAtMilliseconds, forKey: .createdAt)
        try values.encode(updatedAtMilliseconds, forKey: .updatedAt); try values.encode(messages, forKey: .messages)
        try values.encode(executions, forKey: .executions)
        if let lineage { try values.encode(lineage, forKey: .lineage) }
        if let project { try values.encode(project, forKey: .project) }
        if !responseStates.isEmpty { try values.encode(responseStates, forKey: .responseStates) }
        if let toolHistory { try values.encode(toolHistory, forKey: .toolHistory) }
        if !inheritedResponseContexts.isEmpty {
            try values.encode(inheritedResponseContexts, forKey: .inheritedResponseContexts)
        }
    }
}

/// In-memory library view. Folder storage publishes schema 0 as a partial
/// presentation; the schema 4 constructor supports the legacy memory test store.
/// This type is never a persisted chat root.
public struct NativeChatLibraryDocument: Equatable, Sendable {
    public static let currentSchemaVersion = 4
    public let schemaVersion: Int
    public let ownerID: LocalProfileID
    public let generation: UInt64
    public let mutationReceiptFloor: UInt64
    public let mutationReceipts: [NativeChatMutationReceipt]
    public let threads: [NativeChatThreadRecord]

    public static func folderPresentation(ownerID: LocalProfileID, generation: UInt64,
                                          threads: [NativeChatThreadRecord]) -> Self {
        Self(folderOwner: ownerID, generation: generation, threads: threads)
    }

    private init(folderOwner: LocalProfileID, generation: UInt64, threads: [NativeChatThreadRecord]) {
        schemaVersion = 0
        ownerID = folderOwner
        self.generation = generation
        self.threads = threads
        mutationReceiptFloor = 0
        mutationReceipts = []
    }

    public init(ownerID: LocalProfileID, generation: UInt64 = 0, mutationReceiptFloor: UInt64 = 0,
                mutationReceipts: [NativeChatMutationReceipt] = [], threads: [NativeChatThreadRecord] = []) throws {
        guard mutationReceipts.allSatisfy({ !$0.kind.isArchiveMaintenance && $0.digestSchemaVersion != .archiveV5 }) else {
            throw NativeChatLibraryError.unsupportedSchema
        }
        guard threads.allSatisfy({ $0.responseStates.isEmpty && $0.inheritedResponseContexts.isEmpty }),
              mutationReceipts.allSatisfy({ $0.digestSchemaVersion != .currentV4 && $0.kind != .checkpointResponse }) else {
            throw NativeChatLibraryError.corrupt
        }
        guard threads.allSatisfy({ $0.toolHistory == nil }),
              mutationReceipts.allSatisfy({ $0.kind != .recordToolHistory }) else {
            throw NativeChatLibraryError.unsupportedSchema
        }
        guard threads.allSatisfy({ thread in
            thread.messages.allSatisfy { $0.content.utf8.count <= NativeChatLibraryLimits.maximumMessageBytes }
        }) else { throw NativeChatLibraryError.invalidMessage }
        try NativeChatActiveLibraryValidation.validate(generation: generation,
            mutationReceiptFloor: mutationReceiptFloor, mutationReceipts: mutationReceipts, threads: threads)
        schemaVersion = Self.currentSchemaVersion
        self.ownerID = ownerID
        self.generation = generation
        self.mutationReceiptFloor = mutationReceiptFloor
        self.mutationReceipts = mutationReceipts
        self.threads = threads
    }

    public func applying(threads: [NativeChatThreadRecord], receipt: NativeChatMutationReceipt) throws -> Self {
        guard schemaVersion == Self.currentSchemaVersion else { throw NativeChatLibraryError.unsupportedSchema }
        guard !receipt.kind.isArchiveMaintenance, receipt.digestSchemaVersion != .archiveV5 else {
            throw NativeChatLibraryError.unsupportedSchema
        }
        guard generation < UInt64.max, receipt.committedGeneration == generation + 1 else {
            throw NativeChatLibraryError.revisionOverflow
        }
        var receipts = mutationReceipts + [receipt]
        var floor = mutationReceiptFloor
        if receipts.count > NativeChatLibraryLimits.maximumMutationReceipts {
            receipts.sort { $0.mutationID.sequence < $1.mutationID.sequence }
            let removedCount = receipts.count - NativeChatLibraryLimits.maximumMutationReceipts
            let removedFloor = receipts[removedCount - 1].mutationID.sequence
            receipts.removeFirst(removedCount)
            floor = max(floor, removedFloor)
        }
        return try Self(ownerID: ownerID, generation: generation + 1, mutationReceiptFloor: floor,
                        mutationReceipts: receipts, threads: threads)
    }
}

private func rejectNativeChatKeys(_ decoder: Decoder, allowed: Set<String>) throws {
    let values = try decoder.container(keyedBy: NativeChatPersistedKey.self)
    guard Set(values.allKeys.map(\.stringValue)) == allowed else { throw NativeChatLibraryError.corrupt }
}
struct NativeChatPersistedKey: CodingKey {
    let stringValue: String; let intValue: Int? = nil
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}
