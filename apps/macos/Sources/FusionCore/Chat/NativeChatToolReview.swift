import CryptoKit
import Foundation

/// Inert observations of reviewed bytes. They neither retain the bytes nor grant access.
public struct NativeChatToolContentFingerprint: Codable, Equatable, Sendable {
    public let sha256: Data
    public let byteCount: Int

    public init(observedUTF8 text: String) throws {
        try self.init(sha256: Data(SHA256.hash(data: Data(text.utf8))), byteCount: text.utf8.count)
    }

    public init(sha256: Data, byteCount: Int) throws {
        guard sha256.count == 32, (0...262_144).contains(byteCount) else {
            throw NativeChatLibraryError.invalidExecution
        }
        guard byteCount != 0 || sha256 == Data(SHA256.hash(data: Data())) else {
            throw NativeChatLibraryError.invalidExecution
        }
        self.sha256 = sha256; self.byteCount = byteCount
    }

    private enum CodingKeys: String, CodingKey { case sha256, byteCount }
    public init(from decoder: Decoder) throws {
        try rejectToolHistoryKeys(decoder, allowed: ["sha256", "byteCount"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(sha256: values.decode(Data.self, forKey: .sha256), byteCount: values.decode(Int.self, forKey: .byteCount))
    }
}

/// Historical library provenance. Neither variant is an executable capability.
public enum NativeChatToolReviewLibraryIdentity: Codable, Equatable, Sendable {
    case archive(incarnation: UUID)
    case ordinaryRecovery(storageIdentitySHA256: Data, writerSessionID: UUID)

    fileprivate func validate() throws {
        if case .ordinaryRecovery(let digest, _) = self, digest.count != 32 {
            throw NativeChatLibraryError.invalidExecution
        }
    }

    fileprivate var reviewFormatVersion: Int {
        switch self { case .archive: 1; case .ordinaryRecovery: 2 }
    }

    private enum CodingKeys: String, CodingKey { case kind, incarnation, storageIdentitySHA256, writerSessionID }
    public init(from decoder: Decoder) throws {
        try rejectToolHistoryKeys(decoder, allowed: ["kind", "incarnation", "storageIdentitySHA256", "writerSessionID"])
        let v = try decoder.container(keyedBy: CodingKeys.self)
        switch try v.decode(String.self, forKey: .kind) {
        case "archive":
            guard !v.contains(.storageIdentitySHA256), !v.contains(.writerSessionID) else { throw NativeChatLibraryError.invalidExecution }
            self = .archive(incarnation: try v.decode(UUID.self, forKey: .incarnation))
        case "ordinaryRecovery":
            guard !v.contains(.incarnation) else { throw NativeChatLibraryError.invalidExecution }
            self = .ordinaryRecovery(storageIdentitySHA256: try v.decode(Data.self, forKey: .storageIdentitySHA256),
                                     writerSessionID: try v.decode(UUID.self, forKey: .writerSessionID))
        default: throw NativeChatLibraryError.unsupportedSchema
        }
        try validate()
    }
    public func encode(to encoder: Encoder) throws {
        try validate()
        var v = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .archive(let incarnation):
            try v.encode("archive", forKey: .kind); try v.encode(incarnation, forKey: .incarnation)
        case .ordinaryRecovery(let digest, let session):
            try v.encode("ordinaryRecovery", forKey: .kind)
            try v.encode(digest, forKey: .storageIdentitySHA256); try v.encode(session, forKey: .writerSessionID)
        }
    }
}

/// Historical identity only: no bookmark, descriptor, lease or persisted capability.
public struct NativeChatToolReviewBinding: Codable, Equatable, Sendable {
    public let profileID: LocalProfileID
    public let libraryIdentity: NativeChatToolReviewLibraryIdentity
    public var libraryIncarnation: UUID? {
        guard case .archive(let incarnation) = libraryIdentity else { return nil }
        return incarnation
    }
    public let threadID: UUID
    public let paneID: UUID
    public let selectionGeneration: UInt64
    public let windowID: UUID
    public let projectGrantID: ProjectGrantID
    public let projectGrantRevision: UInt64
    public let rootIdentitySHA256: Data
    public let hostGrantID: String
    public let sessionEpoch: UUID

    public init(profileID: LocalProfileID, libraryIncarnation: UUID, threadID: UUID, paneID: UUID,
                selectionGeneration: UInt64, windowID: UUID, projectGrantID: ProjectGrantID,
                projectGrantRevision: UInt64, rootIdentitySHA256: Data, hostGrantID: String, sessionEpoch: UUID) throws {
        try self.init(profileID: profileID, libraryIdentity: .archive(incarnation: libraryIncarnation),
            threadID: threadID, paneID: paneID, selectionGeneration: selectionGeneration, windowID: windowID,
            projectGrantID: projectGrantID, projectGrantRevision: projectGrantRevision,
            rootIdentitySHA256: rootIdentitySHA256, hostGrantID: hostGrantID, sessionEpoch: sessionEpoch)
    }

    public init(profileID: LocalProfileID, libraryIdentity: NativeChatToolReviewLibraryIdentity,
                threadID: UUID, paneID: UUID, selectionGeneration: UInt64, windowID: UUID,
                projectGrantID: ProjectGrantID, projectGrantRevision: UInt64,
                rootIdentitySHA256: Data, hostGrantID: String, sessionEpoch: UUID) throws {
        try libraryIdentity.validate()
        guard projectGrantRevision > 0, rootIdentitySHA256.count == 32,
              !hostGrantID.isEmpty, hostGrantID.utf8.count <= 128,
              hostGrantID.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || [45, 46, 58, 95].contains($0) }) else {
            throw NativeChatLibraryError.invalidExecution
        }
        self.profileID = profileID; self.libraryIdentity = libraryIdentity
        self.threadID = threadID; self.paneID = paneID; self.selectionGeneration = selectionGeneration
        self.windowID = windowID; self.projectGrantID = projectGrantID; self.projectGrantRevision = projectGrantRevision
        self.rootIdentitySHA256 = rootIdentitySHA256; self.hostGrantID = hostGrantID; self.sessionEpoch = sessionEpoch
    }

    private enum CodingKeys: String, CodingKey {
        case profileID, libraryIncarnation, libraryIdentity, threadID, paneID, selectionGeneration, windowID
        case projectGrantID, projectGrantRevision, rootIdentitySHA256, hostGrantID, sessionEpoch
    }
    public init(from decoder: Decoder) throws {
        try rejectToolHistoryKeys(decoder, allowed: ["profileID", "libraryIncarnation", "libraryIdentity", "threadID", "paneID",
            "selectionGeneration", "windowID", "projectGrantID", "projectGrantRevision", "rootIdentitySHA256", "hostGrantID", "sessionEpoch"])
        let v = try decoder.container(keyedBy: CodingKeys.self)
        guard v.contains(.libraryIncarnation) != v.contains(.libraryIdentity) else { throw NativeChatLibraryError.invalidExecution }
        let identity: NativeChatToolReviewLibraryIdentity
        if v.contains(.libraryIncarnation) {
            identity = .archive(incarnation: try v.decode(UUID.self, forKey: .libraryIncarnation))
        } else {
            identity = try v.decode(NativeChatToolReviewLibraryIdentity.self, forKey: .libraryIdentity)
            guard case .ordinaryRecovery = identity else { throw NativeChatLibraryError.invalidExecution }
        }
        try self.init(profileID: v.decode(LocalProfileID.self, forKey: .profileID), libraryIdentity: identity,
            threadID: v.decode(UUID.self, forKey: .threadID),
            paneID: v.decode(UUID.self, forKey: .paneID), selectionGeneration: v.decode(UInt64.self, forKey: .selectionGeneration),
            windowID: v.decode(UUID.self, forKey: .windowID), projectGrantID: v.decode(ProjectGrantID.self, forKey: .projectGrantID),
            projectGrantRevision: v.decode(UInt64.self, forKey: .projectGrantRevision),
            rootIdentitySHA256: v.decode(Data.self, forKey: .rootIdentitySHA256), hostGrantID: v.decode(String.self, forKey: .hostGrantID),
            sessionEpoch: v.decode(UUID.self, forKey: .sessionEpoch))
    }
    public func encode(to encoder: Encoder) throws {
        var v = encoder.container(keyedBy: CodingKeys.self)
        try v.encode(profileID, forKey: .profileID)
        switch libraryIdentity {
        case .archive(let incarnation): try v.encode(incarnation, forKey: .libraryIncarnation)
        case .ordinaryRecovery: try v.encode(libraryIdentity, forKey: .libraryIdentity)
        }
        try v.encode(threadID, forKey: .threadID); try v.encode(paneID, forKey: .paneID)
        try v.encode(selectionGeneration, forKey: .selectionGeneration); try v.encode(windowID, forKey: .windowID)
        try v.encode(projectGrantID, forKey: .projectGrantID); try v.encode(projectGrantRevision, forKey: .projectGrantRevision)
        try v.encode(rootIdentitySHA256, forKey: .rootIdentitySHA256); try v.encode(hostGrantID, forKey: .hostGrantID)
        try v.encode(sessionEpoch, forKey: .sessionEpoch)
    }
}

public struct NativeChatToolNodeReview: Codable, Equatable, Sendable {
    public let policyVersion: Int
    public let manifestSHA256: Data
    public let entrySHA256: Data
    public let effectiveArguments: NativeChatToolContentFingerprint

    public init(policyVersion: Int = 1, manifestSHA256: Data, entrySHA256: Data,
                effectiveArguments: NativeChatToolContentFingerprint) throws {
        guard policyVersion == 1, manifestSHA256.count == 32, entrySHA256.count == 32,
              effectiveArguments.byteCount > 0, effectiveArguments.byteCount <= 16_384 else {
            throw NativeChatLibraryError.invalidExecution
        }
        self.policyVersion = policyVersion; self.manifestSHA256 = manifestSHA256
        self.entrySHA256 = entrySHA256; self.effectiveArguments = effectiveArguments
    }

    private enum CodingKeys: String, CodingKey { case policyVersion, manifestSHA256, entrySHA256, effectiveArguments }
    public init(from decoder: Decoder) throws {
        try rejectToolHistoryKeys(decoder, allowed: ["policyVersion", "manifestSHA256", "entrySHA256", "effectiveArguments"])
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(policyVersion: v.decode(Int.self, forKey: .policyVersion),
            manifestSHA256: v.decode(Data.self, forKey: .manifestSHA256), entrySHA256: v.decode(Data.self, forKey: .entrySHA256),
            effectiveArguments: v.decode(NativeChatToolContentFingerprint.self, forKey: .effectiveArguments))
    }
}

public struct NativeChatToolReviewAction: Codable, Equatable, Sendable {
    public let toolName: String
    public let relativePath: String
    public let destination: String?
    public let sourceIdentitySHA256: Data?
    public let command: NativeChatToolContentFingerprint?
    public let oldContent: NativeChatToolContentFingerprint?
    public let proposedContent: NativeChatToolContentFingerprint?
    public let timeoutSeconds: Int?
    public let nodeRuntime: NativeChatToolNodeReview?

    public init(toolName: String, relativePath: String, destination: String? = nil, sourceIdentitySHA256: Data? = nil,
                command: NativeChatToolContentFingerprint? = nil, oldContent: NativeChatToolContentFingerprint? = nil,
                proposedContent: NativeChatToolContentFingerprint? = nil, timeoutSeconds: Int? = nil,
                nodeRuntime: NativeChatToolNodeReview? = nil) throws {
        guard Self.validPath(relativePath, allowRoot: toolName == "runCommand"),
              sourceIdentitySHA256.map({ $0.count == 32 }) ?? true else { throw NativeChatLibraryError.invalidExecution }
        if toolName == "runCommand" {
            guard let command, (1...8_192).contains(command.byteCount), let timeoutSeconds,
                  (1...(nodeRuntime == nil ? 120 : 115)).contains(timeoutSeconds), destination == nil,
                  sourceIdentitySHA256 == nil, oldContent == nil, proposedContent == nil else {
                throw NativeChatLibraryError.invalidExecution
            }
        } else {
            guard command == nil, timeoutSeconds == nil, nodeRuntime == nil else { throw NativeChatLibraryError.invalidExecution }
            switch toolName {
            case "createFile":
                guard destination == nil, sourceIdentitySHA256 == nil, oldContent == nil, proposedContent != nil else {
                    throw NativeChatLibraryError.invalidExecution
                }
            case "replaceFile", "editFile":
                guard destination == nil, sourceIdentitySHA256 != nil, oldContent != nil, proposedContent != nil else {
                    throw NativeChatLibraryError.invalidExecution
                }
            case "createDirectory":
                guard destination == nil, sourceIdentitySHA256 == nil, oldContent == nil, proposedContent == nil else {
                    throw NativeChatLibraryError.invalidExecution
                }
            case "movePath":
                guard let destination, Self.validPath(destination, allowRoot: false),
                      !relativePath.utf8.elementsEqual(destination.utf8), sourceIdentitySHA256 != nil,
                      oldContent != nil, proposedContent == nil else { throw NativeChatLibraryError.invalidExecution }
            default: throw NativeChatLibraryError.invalidExecution
            }
        }
        self.toolName = toolName; self.relativePath = relativePath; self.destination = destination
        self.sourceIdentitySHA256 = sourceIdentitySHA256; self.command = command; self.oldContent = oldContent
        self.proposedContent = proposedContent; self.timeoutSeconds = timeoutSeconds; self.nodeRuntime = nodeRuntime
    }

    private static func validPath(_ value: String, allowRoot: Bool) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 1_024, !value.hasPrefix("/"), !value.contains("\\"),
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }) else { return false }
        return (allowRoot && value == ".") || value.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.toolName == rhs.toolName && lhs.relativePath.utf8.elementsEqual(rhs.relativePath.utf8) &&
            lhs.destination.map({ Array($0.utf8) }) == rhs.destination.map({ Array($0.utf8) }) &&
            lhs.sourceIdentitySHA256 == rhs.sourceIdentitySHA256 && lhs.command == rhs.command &&
            lhs.oldContent == rhs.oldContent && lhs.proposedContent == rhs.proposedContent &&
            lhs.timeoutSeconds == rhs.timeoutSeconds && lhs.nodeRuntime == rhs.nodeRuntime
    }

    private enum CodingKeys: String, CodingKey {
        case toolName, relativePath, destination, sourceIdentitySHA256, command, oldContent, proposedContent, timeoutSeconds, nodeRuntime
    }
    public init(from decoder: Decoder) throws {
        try rejectToolHistoryKeys(decoder, allowed: ["toolName", "relativePath", "destination", "sourceIdentitySHA256",
            "command", "oldContent", "proposedContent", "timeoutSeconds", "nodeRuntime"])
        let v = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(toolName: v.decode(String.self, forKey: .toolName), relativePath: v.decode(String.self, forKey: .relativePath),
            destination: v.decodeIfPresent(String.self, forKey: .destination), sourceIdentitySHA256: v.decodeIfPresent(Data.self, forKey: .sourceIdentitySHA256),
            command: v.decodeIfPresent(NativeChatToolContentFingerprint.self, forKey: .command),
            oldContent: v.decodeIfPresent(NativeChatToolContentFingerprint.self, forKey: .oldContent),
            proposedContent: v.decodeIfPresent(NativeChatToolContentFingerprint.self, forKey: .proposedContent),
            timeoutSeconds: v.decodeIfPresent(Int.self, forKey: .timeoutSeconds), nodeRuntime: v.decodeIfPresent(NativeChatToolNodeReview.self, forKey: .nodeRuntime))
    }
}

public enum NativeChatToolReviewReason: String, Codable, Sendable {
    case approvalMode, directNodeRuntime, reviewedFileChanges
}
public enum NativeChatToolReviewDisposition: String, Codable, Sendable {
    case awaitingDecision, acceptedForThisAttempt, declined, interrupted, cancelled
}

/// Durable review audit only. Decoding or accepting this value cannot execute a tool.
public struct NativeChatToolReview: Codable, Equatable, Sendable {
    public static let maximumWaitMilliseconds: Int64 = 600_000
    public let formatVersion: Int
    public let id: UUID
    public let executionID: String
    public let callID: String
    public let binding: NativeChatToolReviewBinding
    public let action: NativeChatToolReviewAction
    public let approvalMode: String
    public let reason: NativeChatToolReviewReason
    public let preparedAtMilliseconds: Int64
    public let expiresAtMilliseconds: Int64
    public let disposition: NativeChatToolReviewDisposition
    public let resolvedAtMilliseconds: Int64?

    public init(id: UUID, executionID: String, callID: String, binding: NativeChatToolReviewBinding,
                action: NativeChatToolReviewAction, approvalMode: String, reason: NativeChatToolReviewReason,
                preparedAtMilliseconds: Int64, expiresAtMilliseconds: Int64) throws {
        try self.init(id: id, executionID: executionID, callID: callID, binding: binding, action: action,
            approvalMode: approvalMode, reason: reason, preparedAtMilliseconds: preparedAtMilliseconds,
            expiresAtMilliseconds: expiresAtMilliseconds, disposition: .awaitingDecision, resolvedAtMilliseconds: nil)
    }

    private init(id: UUID, executionID: String, callID: String, binding: NativeChatToolReviewBinding,
                 action: NativeChatToolReviewAction, approvalMode: String, reason: NativeChatToolReviewReason,
                 preparedAtMilliseconds: Int64, expiresAtMilliseconds: Int64,
                 disposition: NativeChatToolReviewDisposition, resolvedAtMilliseconds: Int64?) throws {
        guard NativeChatExecutionRecord.isValidExecutionID(executionID), !callID.isEmpty, callID.utf8.count <= 128,
              callID == callID.trimmingCharacters(in: .whitespacesAndNewlines),
              !callID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }),
              ["askForApproval", "approveForMe", "fullAccessV2"].contains(approvalMode),
              preparedAtMilliseconds >= 0, expiresAtMilliseconds > preparedAtMilliseconds,
              expiresAtMilliseconds - preparedAtMilliseconds <= Self.maximumWaitMilliseconds,
              (disposition == .awaitingDecision) == (resolvedAtMilliseconds == nil),
              resolvedAtMilliseconds.map({ $0 >= preparedAtMilliseconds }) ?? true,
              disposition != .acceptedForThisAttempt || (resolvedAtMilliseconds ?? .max) <= expiresAtMilliseconds else {
            throw NativeChatLibraryError.invalidExecution
        }
        if action.nodeRuntime != nil {
            guard reason == .directNodeRuntime else { throw NativeChatLibraryError.invalidExecution }
        } else if reason == .reviewedFileChanges {
            guard ["createFile", "replaceFile", "editFile"].contains(action.toolName),
                  action.proposedContent != nil else { throw NativeChatLibraryError.invalidExecution }
        } else {
            guard reason == .approvalMode, approvalMode == "askForApproval" ||
                  (approvalMode == "approveForMe" && action.toolName == "runCommand") else {
                throw NativeChatLibraryError.invalidExecution
            }
        }
        formatVersion = binding.libraryIdentity.reviewFormatVersion; self.id = id; self.executionID = executionID; self.callID = callID; self.binding = binding
        self.action = action; self.approvalMode = approvalMode; self.reason = reason
        self.preparedAtMilliseconds = preparedAtMilliseconds; self.expiresAtMilliseconds = expiresAtMilliseconds
        self.disposition = disposition; self.resolvedAtMilliseconds = resolvedAtMilliseconds
    }

    public func resolving(disposition: NativeChatToolReviewDisposition, atMilliseconds: Int64) throws -> Self {
        guard disposition != .awaitingDecision else { throw NativeChatLibraryError.staleThread }
        let next = try Self(id: id, executionID: executionID, callID: callID, binding: binding, action: action,
            approvalMode: approvalMode, reason: reason, preparedAtMilliseconds: preparedAtMilliseconds,
            expiresAtMilliseconds: expiresAtMilliseconds, disposition: disposition, resolvedAtMilliseconds: atMilliseconds)
        try next.validateSuccessor(of: self)
        return next
    }

    public func validateSuccessor(of previous: Self) throws {
        guard try descriptorSHA256() == previous.descriptorSHA256(),
              previous.disposition == .awaitingDecision || self == previous else {
            throw NativeChatLibraryError.staleThread
        }
    }

    /// Stable across decisions; the recovery writer independently authenticates the complete record.
    public func descriptorSHA256() throws -> Data {
        let pending = try Self(id: id, executionID: executionID, callID: callID, binding: binding, action: action,
            approvalMode: approvalMode, reason: reason, preparedAtMilliseconds: preparedAtMilliseconds,
            expiresAtMilliseconds: expiresAtMilliseconds)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var bytes = Data("Fusion.NativeChatToolReview.descriptor.v\(formatVersion)\u{0}".utf8)
        bytes.append(try encoder.encode(pending))
        return Data(SHA256.hash(data: bytes))
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.executionID.utf8.elementsEqual(rhs.executionID.utf8) &&
            lhs.callID.utf8.elementsEqual(rhs.callID.utf8) && lhs.binding == rhs.binding && lhs.action == rhs.action &&
            lhs.approvalMode == rhs.approvalMode && lhs.reason == rhs.reason &&
            lhs.preparedAtMilliseconds == rhs.preparedAtMilliseconds && lhs.expiresAtMilliseconds == rhs.expiresAtMilliseconds &&
            lhs.disposition == rhs.disposition && lhs.resolvedAtMilliseconds == rhs.resolvedAtMilliseconds
    }

    private enum CodingKeys: String, CodingKey {
        case formatVersion, id, executionID, callID, binding, action, approvalMode, reason
        case preparedAtMilliseconds, expiresAtMilliseconds, disposition, resolvedAtMilliseconds
    }
    public init(from decoder: Decoder) throws {
        try rejectToolHistoryKeys(decoder, allowed: ["formatVersion", "id", "executionID", "callID", "binding", "action",
            "approvalMode", "reason", "preparedAtMilliseconds", "expiresAtMilliseconds", "disposition", "resolvedAtMilliseconds"])
        let v = try decoder.container(keyedBy: CodingKeys.self)
        let version = try v.decode(Int.self, forKey: .formatVersion)
        let binding = try v.decode(NativeChatToolReviewBinding.self, forKey: .binding)
        guard version == binding.libraryIdentity.reviewFormatVersion else { throw NativeChatLibraryError.unsupportedSchema }
        try self.init(id: v.decode(UUID.self, forKey: .id), executionID: v.decode(String.self, forKey: .executionID),
            callID: v.decode(String.self, forKey: .callID), binding: binding,
            action: v.decode(NativeChatToolReviewAction.self, forKey: .action), approvalMode: v.decode(String.self, forKey: .approvalMode),
            reason: v.decode(NativeChatToolReviewReason.self, forKey: .reason), preparedAtMilliseconds: v.decode(Int64.self, forKey: .preparedAtMilliseconds),
            expiresAtMilliseconds: v.decode(Int64.self, forKey: .expiresAtMilliseconds), disposition: v.decode(NativeChatToolReviewDisposition.self, forKey: .disposition),
            resolvedAtMilliseconds: v.decodeIfPresent(Int64.self, forKey: .resolvedAtMilliseconds))
    }
}
