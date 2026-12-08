import Foundation

/// Runtime observations used to reject stale results. Public construction gives
/// no file-content permission and cannot recreate an access lease.
public struct EditorSourceBinding: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let profileID: LocalProfileID
    public let windowID: UUID
    public let paneID: UUID
    public let grantID: ProjectGrantID
    public let grantRevision: UInt64
    public let authorityEpoch: UUID
    public let rootIdentity: ProjectFileIdentity
    public let relativePath: ProjectRelativePath
    public let fileIdentity: ProjectFileIdentity
    public var description: String { "EditorSourceBinding([redacted])" }
    public var debugDescription: String { description }

    public init(profileID: LocalProfileID, windowID: UUID, paneID: UUID, grantID: ProjectGrantID,
                grantRevision: UInt64, authorityEpoch: UUID, rootIdentity: ProjectFileIdentity,
                relativePath: ProjectRelativePath, fileIdentity: ProjectFileIdentity) throws {
        guard grantRevision > 0 else { throw ProjectError.invalidRevision }
        guard !relativePath.components.isEmpty else { throw ProjectError.invalidPath }
        self.profileID = profileID; self.windowID = windowID; self.paneID = paneID
        self.grantID = grantID; self.grantRevision = grantRevision; self.authorityEpoch = authorityEpoch
        self.rootIdentity = rootIdentity; self.relativePath = relativePath; self.fileIdentity = fileIdentity
    }
}

/// The owner must also store and consume this exact outstanding ID. Matching a
/// document alone is not confirmation, and making a newer intent does not consume it.
public struct EditorCloseIntent: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let documentID: UUID
    public let revision: UInt64
    public let source: EditorSourceBinding?
    public var description: String { "EditorCloseIntent([redacted])" }
    public var debugDescription: String { description }

    init(documentID: UUID, revision: UInt64, source: EditorSourceBinding?) {
        id = UUID(); self.documentID = documentID; self.revision = revision; self.source = source
    }
}

public enum EditorByteComparison: Equatable, Sendable { case matchesBaseline, changed, missing }

/// A byte-only precondition, never authorization, a filesystem CAS, a commit
/// receipt or evidence that content is saved. Only modified documents produce it.
public struct EditorSaveBytePrecondition: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let documentID: UUID
    public let revision: UInt64
    public let source: EditorSourceBinding?
    public let baselineBytes: Data
    public let proposedBytes: Data
    public var description: String { "EditorSaveBytePrecondition([redacted])" }
    public var debugDescription: String { description }

    init(documentID: UUID, revision: UInt64, source: EditorSourceBinding?, baselineBytes: Data, proposedBytes: Data) {
        id = UUID(); self.documentID = documentID; self.revision = revision; self.source = source
        self.baselineBytes = baselineBytes; self.proposedBytes = proposedBytes
    }

    /// Does not compare file identity, metadata, live grants or durable state.
    public func evaluate(currentBytes: Data?) -> EditorByteComparison {
        guard let currentBytes else { return .missing }
        return currentBytes == baselineBytes ? .matchesBaseline : .changed
    }
}
