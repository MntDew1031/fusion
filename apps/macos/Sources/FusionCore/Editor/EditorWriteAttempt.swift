import Foundation

/// Constant validation failures never attach supplied text or diagnostics.
public enum EditorWriteAttemptError: String, Error, Equatable, Sendable {
    case invalidPrecondition, byteLimit, invalidText
}

/// One fixed, bounded submission. Its original precondition identity is copied
/// verbatim; this is not another editable document, target or source of authority.
public struct EditorWriteCapturedSnapshot: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let preconditionID: UUID
    public let documentID: UUID
    public let revision: UInt64
    public let source: EditorSourceBinding?
    public let baselineBytes: Data
    public let proposedBytes: Data
    public var description: String { "EditorWriteCapturedSnapshot([redacted])" }
    public var debugDescription: String { description }

    fileprivate init(precondition: EditorSaveBytePrecondition, baselineBytes: Data, proposedBytes: Data) {
        preconditionID = precondition.id; documentID = precondition.documentID
        revision = precondition.revision; source = precondition.source
        self.baselineBytes = baselineBytes; self.proposedBytes = proposedBytes
    }
}

/// A single-owner, runtime-only value model; no work, permission or resource is
/// started by an event. Copies have independent states, not global single-use
/// authority. A later broker must serialize its one authoritative instance.
public struct EditorWriteAttempt: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Phase: Equatable, Sendable { case prepared, running, finished }

    public let snapshot: EditorWriteCapturedSnapshot
    private let attemptID: UUID
    private let ownerGeneration: UUID
    public private(set) var phase: Phase = .prepared
    public private(set) var cancellationRequested = false
    public private(set) var commitMayHaveHappened = false
    public private(set) var outcome: EditorWriteOutcome?
    public var description: String { "EditorWriteAttempt([redacted])" }
    public var debugDescription: String { description }

    /// Derive identity from the only retained snapshot, not a second stored
    /// source observation. The generation is merely a caller's equality stamp.
    public var key: EditorWriteAttemptKey {
        EditorWriteAttemptKey(attemptID: attemptID, preconditionID: snapshot.preconditionID,
            documentID: snapshot.documentID, revision: snapshot.revision,
            source: snapshot.source, ownerGeneration: ownerGeneration)
    }

    public init(precondition: EditorSaveBytePrecondition, ownerGeneration: UUID) throws {
        // Check both ceilings before copying or decoding either payload. The
        // attempt retains just these two owned byte buffers, never decoded text.
        guard precondition.baselineBytes.count <= EditorTextLimits.maximumFileBytes,
              precondition.proposedBytes.count <= EditorTextLimits.maximumFileBytes else {
            throw EditorWriteAttemptError.byteLimit
        }
        guard precondition.revision > 0 else { throw EditorWriteAttemptError.invalidPrecondition }
        let baseline = precondition.baselineBytes.withUnsafeBytes { Data($0) }
        let proposed = precondition.proposedBytes.withUnsafeBytes { Data($0) }
        guard baseline != proposed else { throw EditorWriteAttemptError.invalidPrecondition }
        do {
            _ = try EditorTextCodec.decode(baseline)
            _ = try EditorTextCodec.decode(proposed)
        } catch { throw EditorWriteAttemptError.invalidText }
        snapshot = EditorWriteCapturedSnapshot(precondition: precondition, baselineBytes: baseline, proposedBytes: proposed)
        attemptID = UUID(); self.ownerGeneration = ownerGeneration
    }

    /// Reproduces the existing document's field/byte match while ignoring the
    /// temporary comparison precondition's fresh ID. No live authority is checked.
    public func matches(document: EditorDocument, ownerGeneration: UUID) -> Bool {
        guard ownerGeneration == self.ownerGeneration,
              let current = document.makeSavePrecondition() else { return false }
        return current.documentID == snapshot.documentID && current.revision == snapshot.revision &&
            current.source == snapshot.source && current.baselineBytes == snapshot.baselineBytes &&
            current.proposedBytes == snapshot.proposedBytes
    }

    /// Supplied byte comparison only; never retains, decodes or normalizes the
    /// input, even if oversized. A match is not target identity or write admission.
    public func evaluateSuppliedBytes(_ bytes: Data?) -> EditorByteComparison {
        guard let bytes else { return .missing }
        return bytes == snapshot.baselineBytes ? .matchesBaseline : .changed
    }

    @discardableResult
    public mutating func begin(expecting expected: EditorWriteAttemptKey) -> Bool {
        guard expected == key, phase == .prepared else { return false }
        phase = .running
        return true
    }

    @discardableResult
    public mutating func requestCancellation(expecting expected: EditorWriteAttemptKey) -> Bool {
        guard expected == key, phase != .finished, !cancellationRequested else { return false }
        cancellationRequested = true
        if phase == .prepared {
            outcome = .notCommitted(.cancelled)
            phase = .finished
        }
        // Running cancellation cannot manufacture worker completion or cleanup.
        return true
    }

    /// Records a conservative supplied observation, not permission to commit.
    /// An exact late notice still matters after a running cancellation request.
    @discardableResult
    public mutating func recordCommitMayHaveHappened(expecting expected: EditorWriteAttemptKey) -> Bool {
        guard expected == key, phase == .running, !commitMayHaveHappened else { return false }
        commitMayHaveHappened = true
        return true
    }

    /// A matching report is not proof. Rejection also proves nothing about disk;
    /// no terminal result modifies the document, clears dirty state or grants access.
    @discardableResult
    public mutating func receive(_ report: EditorWriteReport) -> Bool {
        guard report.key == key, phase == .running else { return false }
        switch report.disposition {
        case .notCommitted(let failure):
            if commitMayHaveHappened {
                switch failure {
                case .cancelled: outcome = .uncertain(.cancellationAfterCommitRisk)
                case .conflict: outcome = .uncertain(.conflictAfterCommitRisk)
                case .failed: outcome = .uncertain(.failureAfterCommitRisk)
                }
            } else { outcome = .notCommitted(failure) }
        case .committed:
            commitMayHaveHappened = true
            outcome = .committed
        case .uncertain:
            commitMayHaveHappened = true
            outcome = .uncertain(.reportedUncertain)
        }
        phase = .finished
        return true
    }
}
