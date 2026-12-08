import Foundation

/// An equality stamp for one supplied submission, not a write capability or
/// target. Public construction authenticates neither a caller nor a report.
public struct EditorWriteAttemptKey: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let attemptID: UUID
    public let preconditionID: UUID
    public let documentID: UUID
    public let revision: UInt64
    public let source: EditorSourceBinding?
    public let ownerGeneration: UUID
    public var description: String { "EditorWriteAttemptKey([redacted])" }
    public var debugDescription: String { description }

    public init(attemptID: UUID, preconditionID: UUID, documentID: UUID, revision: UInt64,
                source: EditorSourceBinding?, ownerGeneration: UUID) {
        self.attemptID = attemptID; self.preconditionID = preconditionID
        self.documentID = documentID; self.revision = revision; self.source = source
        self.ownerGeneration = ownerGeneration
    }
}

public enum EditorWriteConflict: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case missing, changed
    public var description: String { "EditorWriteConflict([redacted])" }
    public var debugDescription: String { description }
}

public enum EditorWriteFailure: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case cancelled, conflict(EditorWriteConflict), failed
    public var description: String { "EditorWriteFailure([redacted])" }
    public var debugDescription: String { description }
}

public enum EditorWriteUncertainty: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case reportedUncertain, cancellationAfterCommitRisk, conflictAfterCommitRisk, failureAfterCommitRisk
    public var description: String { "EditorWriteUncertainty([redacted])" }
    public var debugDescription: String { description }
}

/// Resolution of supplied reports only. Even committed is not a verified
/// receipt, durability, live permission, cleanup completion or filesystem CAS.
public enum EditorWriteOutcome: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case notCommitted(EditorWriteFailure), committed, uncertain(EditorWriteUncertainty)
    public var description: String { "EditorWriteOutcome([redacted])" }
    public var debugDescription: String { description }
}

/// A producer reports only these three forms. Model-derived uncertainty reasons
/// cannot be supplied as if this attempt had observed their event ordering.
public struct EditorWriteReport: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Disposition: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case notCommitted(EditorWriteFailure), committed, uncertain
        public var description: String { "EditorWriteReport.Disposition([redacted])" }
        public var debugDescription: String { description }
    }

    public let key: EditorWriteAttemptKey
    public let disposition: Disposition
    public var description: String { "EditorWriteReport([redacted])" }
    public var debugDescription: String { description }

    public init(key: EditorWriteAttemptKey, disposition: Disposition) {
        self.key = key; self.disposition = disposition
    }
}
