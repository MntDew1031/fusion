import Foundation

/// An immutable unfinished response inherited with a cloned user message.
/// Provenance is descriptive only: it is not a local execution, receipt,
/// permission grant, or live reference to the originating thread.
public struct NativeChatInheritedResponseContext: Codable, Equatable, Sendable {
    public let userMessageID: UUID
    public let sourceThreadID: UUID
    public let sourceUserMessageID: UUID
    public let sourceExecutionID: String
    public let sourceSequence: UInt64
    public let status: NativeChatExecutionStatus
    public let content: String
    public let isTruncated: Bool
    public let providerKind: String
    public let providerID: String
    public let modelID: String

    public init(
        userMessageID: UUID,
        sourceThreadID: UUID,
        sourceUserMessageID: UUID,
        sourceExecutionID: String,
        sourceSequence: UInt64,
        status: NativeChatExecutionStatus,
        content: String,
        isTruncated: Bool,
        providerKind: String,
        providerID: String,
        modelID: String
    ) throws {
        guard NativeChatExecutionRecord.isValidExecutionID(sourceExecutionID),
              sourceSequence > 0,
              status == .cancelled || status == .error || status == .interrupted,
              !content.isEmpty,
              content.utf8.count <= NativeChatLibraryLimits.maximumStreamedAssistantMessageBytes,
              Self.isSafe(providerKind, maximumBytes: NativeChatLibraryLimits.maximumProviderKindBytes),
              Self.isSafe(providerID, maximumBytes: NativeChatLibraryLimits.maximumProviderIDBytes),
              Self.isSafe(modelID, maximumBytes: NativeChatLibraryLimits.maximumModelIDBytes) else {
            throw NativeChatLibraryError.corrupt
        }
        self.userMessageID = userMessageID
        self.sourceThreadID = sourceThreadID
        self.sourceUserMessageID = sourceUserMessageID
        self.sourceExecutionID = sourceExecutionID
        self.sourceSequence = sourceSequence
        self.status = status
        self.content = content
        self.isTruncated = isTruncated
        self.providerKind = providerKind
        self.providerID = providerID
        self.modelID = modelID
    }

    public func remapped(to userMessageID: UUID) -> Self {
        Self(remapping: self, to: userMessageID)
    }

    private init(remapping source: Self, to userMessageID: UUID) {
        self.userMessageID = userMessageID
        sourceThreadID = source.sourceThreadID
        sourceUserMessageID = source.sourceUserMessageID
        sourceExecutionID = source.sourceExecutionID
        sourceSequence = source.sourceSequence
        status = source.status
        content = source.content
        isTruncated = source.isTruncated
        providerKind = source.providerKind
        providerID = source.providerID
        modelID = source.modelID
    }

    /// Captures contexts only for user messages represented by exact branch
    /// clones. Existing inherited contexts keep their original provenance;
    /// local terminal response states become detached source provenance.
    public static func capture(
        thread: NativeChatThreadRecord,
        clonedMessages: [NativeChatBranchMessageClone]
    ) throws -> [Self] {
        let messages = Dictionary(uniqueKeysWithValues: thread.messages.map { ($0.id, $0) })
        let inherited = Dictionary(uniqueKeysWithValues: thread.inheritedResponseContexts.map {
            ($0.userMessageID, $0)
        })
        let executions = Dictionary(uniqueKeysWithValues: thread.executions.map { ($0.executionID, $0) })
        let responseStates = Dictionary(uniqueKeysWithValues: thread.responseStates.map { ($0.executionID, $0) })
        var result: [Self] = []

        for clone in clonedMessages {
            guard let sourceMessage = messages[clone.sourceMessageID],
                  sourceMessage.role == clone.sourceRole,
                  sourceMessage.content.utf8.elementsEqual(clone.sourceContent.utf8),
                  sourceMessage.createdAtMilliseconds == clone.sourceCreatedAtMilliseconds else {
                throw NativeChatLibraryError.staleThread
            }
            guard clone.sourceRole == .user else { continue }
            if let existing = inherited[clone.sourceMessageID] {
                result.append(existing.remapped(to: clone.clonedMessageID))
                continue
            }
            guard let execution = thread.executions.first(where: {
                $0.userMessageID == clone.sourceMessageID &&
                    ($0.status == .cancelled || $0.status == .error || $0.status == .interrupted)
            }), let state = responseStates[execution.executionID],
                  executions[state.executionID] == execution else { continue }
            result.append(try Self(
                userMessageID: clone.clonedMessageID,
                sourceThreadID: thread.id,
                sourceUserMessageID: clone.sourceMessageID,
                sourceExecutionID: execution.executionID,
                sourceSequence: state.sequence,
                status: execution.status,
                content: state.content,
                isTruncated: state.isTruncated,
                providerKind: execution.providerKind,
                providerID: execution.providerID,
                modelID: execution.modelID
            ))
        }
        return result
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.userMessageID == rhs.userMessageID &&
            lhs.sourceThreadID == rhs.sourceThreadID &&
            lhs.sourceUserMessageID == rhs.sourceUserMessageID &&
            lhs.sourceExecutionID.utf8.elementsEqual(rhs.sourceExecutionID.utf8) &&
            lhs.sourceSequence == rhs.sourceSequence &&
            lhs.status == rhs.status &&
            lhs.content.utf8.elementsEqual(rhs.content.utf8) &&
            lhs.isTruncated == rhs.isTruncated &&
            lhs.providerKind.utf8.elementsEqual(rhs.providerKind.utf8) &&
            lhs.providerID.utf8.elementsEqual(rhs.providerID.utf8) &&
            lhs.modelID.utf8.elementsEqual(rhs.modelID.utf8)
    }

    private static func isSafe(_ value: String, maximumBytes: Int) -> Bool {
        !value.isEmpty && value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
            value.utf8.count <= maximumBytes && !value.unicodeScalars.contains {
                CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
            }
    }

    private enum CodingKeys: String, CodingKey {
        case userMessageID, sourceThreadID, sourceUserMessageID, sourceExecutionID, sourceSequence
        case status, content, isTruncated, providerKind, providerID, modelID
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
            let required: Set<String> = [
                "userMessageID", "sourceThreadID", "sourceUserMessageID", "sourceExecutionID",
                "sourceSequence", "status", "content", "isTruncated", "providerKind", "providerID", "modelID",
            ]
            guard Set(raw.allKeys.map(\.stringValue)) == required else {
                throw NativeChatLibraryError.corrupt
            }
            let values = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(
                userMessageID: values.decode(UUID.self, forKey: .userMessageID),
                sourceThreadID: values.decode(UUID.self, forKey: .sourceThreadID),
                sourceUserMessageID: values.decode(UUID.self, forKey: .sourceUserMessageID),
                sourceExecutionID: values.decode(String.self, forKey: .sourceExecutionID),
                sourceSequence: values.decode(UInt64.self, forKey: .sourceSequence),
                status: values.decode(NativeChatExecutionStatus.self, forKey: .status),
                content: values.decode(String.self, forKey: .content),
                isTruncated: values.decode(Bool.self, forKey: .isTruncated),
                providerKind: values.decode(String.self, forKey: .providerKind),
                providerID: values.decode(String.self, forKey: .providerID),
                modelID: values.decode(String.self, forKey: .modelID)
            )
        } catch let error as NativeChatLibraryError { throw error }
        catch { throw NativeChatLibraryError.corrupt }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(userMessageID, forKey: .userMessageID)
        try values.encode(sourceThreadID, forKey: .sourceThreadID)
        try values.encode(sourceUserMessageID, forKey: .sourceUserMessageID)
        try values.encode(sourceExecutionID, forKey: .sourceExecutionID)
        try values.encode(sourceSequence, forKey: .sourceSequence)
        try values.encode(status, forKey: .status)
        try values.encode(content, forKey: .content)
        try values.encode(isTruncated, forKey: .isTruncated)
        try values.encode(providerKind, forKey: .providerKind)
        try values.encode(providerID, forKey: .providerID)
        try values.encode(modelID, forKey: .modelID)
    }
}
