import Foundation

/// Unfinished visible output, not a completed message or permission grant.
/// This codec is not yet admitted by the active library format. A future writer
/// must enforce collection uniqueness, prefix transitions and exact replay in
/// addition to this value's local and enclosing-execution checks.
public struct NativeChatResponseState: Codable, Equatable, Sendable {
    public let executionID: String
    public let sequence: UInt64
    public let content: String
    public let isTruncated: Bool
    public let lastMutationReceipt: NativeChatMutationReceipt?

    public init(executionID: String, sequence: UInt64, content: String, isTruncated: Bool,
                lastMutationReceipt: NativeChatMutationReceipt? = nil) throws {
        guard NativeChatExecutionRecord.isValidExecutionID(executionID),
              content.utf8.count <= NativeChatLibraryLimits.maximumStreamedAssistantMessageBytes else {
            throw NativeChatLibraryError.corrupt
        }
        if sequence == 0 {
            guard content.isEmpty, !isTruncated, lastMutationReceipt == nil else {
                throw NativeChatLibraryError.corrupt
            }
        } else {
            guard !content.isEmpty, let receipt = lastMutationReceipt,
                  receipt.digestSchemaVersion == .currentV4,
                  [.checkpointResponse, .terminalExecution, .interruptExecution].contains(receipt.kind),
                  receipt.executionID == executionID, receipt.messageID == nil else {
                throw NativeChatLibraryError.corrupt
            }
        }
        self.executionID = executionID
        self.sequence = sequence
        self.content = content
        self.isTruncated = isTruncated
        self.lastMutationReceipt = lastMutationReceipt
    }

    /// A receipt below the shared receipt floor can still prove retained state.
    /// Delta sequence is independent of the document's mutation sequence.
    public func validate(execution: NativeChatExecutionRecord, threadID: UUID,
                         threadRevision: UInt64, documentGeneration: UInt64,
                         lastMutationSequence: UInt64,
                         retainedReceipts: [NativeChatMutationReceipt]) throws {
        guard execution.executionID == executionID, execution.status != .complete else {
            throw NativeChatLibraryError.corrupt
        }
        guard let receipt = lastMutationReceipt else {
            guard sequence == 0, execution.status == .running else { throw NativeChatLibraryError.corrupt }
            return
        }
        let expectedKind: NativeChatMutationKind
        switch execution.status {
        case .running: expectedKind = .checkpointResponse
        case .cancelled, .error: expectedKind = .terminalExecution
        case .interrupted: expectedKind = .interruptExecution
        case .complete: throw NativeChatLibraryError.corrupt
        }
        guard receipt.kind == expectedKind, receipt.threadID == threadID,
              let revision = receipt.resultingThreadRevision, revision <= threadRevision,
              receipt.committedGeneration <= documentGeneration,
              receipt.mutationID.sequence <= lastMutationSequence else {
            throw NativeChatLibraryError.corrupt
        }
        for retained in retainedReceipts where retained.mutationID == receipt.mutationID ||
            retained.mutationID.sequence == receipt.mutationID.sequence {
            guard retained == receipt else { throw NativeChatLibraryError.corrupt }
        }
    }

    /// Validates only a transition between two already-admitted states.
    /// Funding the first marker and binding either state to its enclosing thread
    /// and execution remain the storage reducer's responsibility.
    public func validateSuccessor(of previous: NativeChatResponseState) throws {
        if let kind = previous.lastMutationReceipt?.kind,
           kind == .terminalExecution || kind == .interruptExecution {
            guard self == previous else { throw NativeChatLibraryError.corrupt }
            return
        }
        guard executionID == previous.executionID, sequence >= previous.sequence,
              !(previous.isTruncated && !isTruncated) else {
            throw NativeChatLibraryError.corrupt
        }
        let sameContent = content.utf8.elementsEqual(previous.content.utf8)
        if sequence == previous.sequence {
            guard sameContent, isTruncated == previous.isTruncated else {
                throw NativeChatLibraryError.corrupt
            }
            if lastMutationReceipt != previous.lastMutationReceipt {
                guard let kind = lastMutationReceipt?.kind,
                      kind == .terminalExecution || kind == .interruptExecution else {
                    throw NativeChatLibraryError.corrupt
                }
            }
            return
        }
        guard !previous.isTruncated, content.utf8.starts(with: previous.content.utf8) else {
            throw NativeChatLibraryError.corrupt
        }
        if sameContent, !isTruncated {
            throw NativeChatLibraryError.corrupt
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.executionID == rhs.executionID && lhs.sequence == rhs.sequence &&
            lhs.content.utf8.elementsEqual(rhs.content.utf8) && lhs.isTruncated == rhs.isTruncated &&
            lhs.lastMutationReceipt == rhs.lastMutationReceipt
    }

    private enum CodingKeys: String, CodingKey {
        case executionID, sequence, content, isTruncated, lastMutationReceipt
    }
    private struct RawKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }
    public init(from decoder: Decoder) throws {
        do {
            let raw = try decoder.container(keyedBy: RawKey.self)
            let keys = Set(raw.allKeys.map(\.stringValue))
            let required: Set<String> = ["executionID", "sequence", "content", "isTruncated"]
            guard keys == required || keys == required.union(["lastMutationReceipt"]) else {
                throw NativeChatLibraryError.corrupt
            }
            let values = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(
                executionID: values.decode(String.self, forKey: .executionID),
                sequence: values.decode(UInt64.self, forKey: .sequence),
                content: values.decode(String.self, forKey: .content),
                isTruncated: values.decode(Bool.self, forKey: .isTruncated),
                lastMutationReceipt: values.contains(.lastMutationReceipt)
                    ? values.decode(NativeChatMutationReceipt.self, forKey: .lastMutationReceipt) : nil
            )
        } catch let error as NativeChatLibraryError { throw error }
        catch { throw NativeChatLibraryError.corrupt }
    }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(executionID, forKey: .executionID)
        try values.encode(sequence, forKey: .sequence)
        try values.encode(content, forKey: .content)
        try values.encode(isTruncated, forKey: .isTruncated)
        try values.encodeIfPresent(lastMutationReceipt, forKey: .lastMutationReceipt)
    }
}
