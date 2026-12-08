import CryptoKit
import Foundation

/// In-memory editing of supplied bytes. Package reconciliation can advance the
/// baseline/target after native verification; no public API grants save authority.
public struct EditorDocument: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    /// Latest verified target observation used for the next save precondition.
    public private(set) var source: EditorSourceBinding?
    /// Original read provenance is metadata only, never another retained payload.
    package private(set) var originalReadSource: EditorSourceBinding?
    public private(set) var baseline: EditorTextSnapshot
    public private(set) var revision: UInt64
    private var currentBytes: Data
    private var currentText: String
    private var isKeptDraft = false
    public var text: String { currentText }
    public var isModified: Bool { isKeptDraft || currentBytes != baseline.bytes }
    public var description: String { "EditorDocument([redacted])" }
    public var debugDescription: String { description }

    public init(id: UUID = UUID(), source: EditorSourceBinding? = nil, baseline: EditorTextSnapshot) {
        self.id = id; self.source = source; originalReadSource = source
        self.baseline = baseline; revision = 1
        currentBytes = baseline.bytes; currentText = baseline.text
    }

    package init(keptDraftID: UUID, snapshot: EditorTextSnapshot) {
        self.init(id: keptDraftID, baseline: snapshot)
        isKeptDraft = true
    }

    /// Internal boundary injection for exhaustion tests; never restored from disk.
    init(id: UUID = UUID(), source: EditorSourceBinding? = nil, baseline: EditorTextSnapshot, revision: UInt64) throws {
        guard revision > 0 else { throw ProjectError.invalidRevision }
        self.init(id: id, source: source, baseline: baseline)
        self.revision = revision
    }

    @discardableResult
    public mutating func replaceText(_ text: String) throws -> Bool {
        let proposed = try EditorTextCodec.encode(text, format: baseline.format)
        guard proposed != currentBytes else { return false }
        guard revision < UInt64.max else { throw EditorTextError.revisionExhausted }
        // Validation and comparison precede every mutation; String equality is
        // intentionally not used because canonical-equivalent text can differ.
        currentBytes = proposed; currentText = text; revision += 1
        return true
    }

    /// Pure-data preparation for the package's authenticated native consumer.
    /// These supplied values grant no persistence or filesystem authority: the
    /// caller must independently consume the exact T6 receipt before publication.
    /// Submitted bytes must already be validated with the unchanged explicit
    /// format. Later text revisions are intentionally neither compared nor reset.
    @discardableResult
    package mutating func reconcileSubmittedBaseline(
        documentID: UUID,
        expectedBaselineByteCount: Int,
        expectedBaselineSHA256: String,
        expectedSource: EditorSourceBinding,
        submitted: EditorTextSnapshot,
        committedFileIdentity: ProjectFileIdentity
    ) -> Bool {
        guard id == documentID, source == expectedSource,
              baseline.bytes.count == expectedBaselineByteCount,
              baseline.format == submitted.format,
              committedFileIdentity != expectedSource.fileIdentity,
              SHA256.hash(data: baseline.bytes).map({ String(format: "%02x", $0) }).joined() == expectedBaselineSHA256,
              let nextSource = try? EditorSourceBinding(
                profileID: expectedSource.profileID, windowID: expectedSource.windowID,
                paneID: expectedSource.paneID, grantID: expectedSource.grantID,
                grantRevision: expectedSource.grantRevision, authorityEpoch: expectedSource.authorityEpoch,
                rootIdentity: expectedSource.rootIdentity, relativePath: expectedSource.relativePath,
                fileIdentity: committedFileIdentity) else { return false }
        // A source and its prepared stage coexist before the descriptor swap,
        // so this exchange-only seam requires a different committed identity.
        baseline = submitted
        source = nextSource
        return true
    }

    /// Native creation receipt reconciliation. This remains a pure data seam;
    /// the native owner must consume the verified create result before calling.
    @discardableResult
    package mutating func adoptCreatedSource(documentID: UUID, submitted: EditorTextSnapshot,
                                            source createdSource: EditorSourceBinding) -> Bool {
        guard id == documentID, source == nil, originalReadSource == nil,
              baseline.format == submitted.format else { return false }
        baseline = submitted
        source = createdSource
        isKeptDraft = false
        originalReadSource = createdSource
        return true
    }

    /// A verified create outside project authority may establish a saved copy
    /// baseline without granting this document a source capability.
    @discardableResult
    package mutating func adoptCreatedCopy(documentID: UUID, submitted: EditorTextSnapshot,
                                          expectedSource: EditorSourceBinding?) -> Bool {
        guard id == documentID, source == expectedSource,
              baseline.format == submitted.format, currentBytes == submitted.bytes else { return false }
        baseline = submitted
        isKeptDraft = false
        return true
    }

    public func makeSavePrecondition() -> EditorSaveBytePrecondition? {
        guard isModified else { return nil }
        return EditorSaveBytePrecondition(documentID: id, revision: revision, source: source,
            baselineBytes: baseline.bytes, proposedBytes: currentBytes)
    }

    /// Exact bytes for a user-directed exported copy. This value carries no
    /// filesystem authority and is not evidence that a destination was written.
    public func bytesForExportedCopy() -> Data {
        currentBytes.withUnsafeBytes { Data($0) }
    }

    public func makeCloseIntent() -> EditorCloseIntent {
        EditorCloseIntent(documentID: id, revision: revision, source: source)
    }

    public func matches(_ intent: EditorCloseIntent) -> Bool {
        intent.documentID == id && intent.revision == revision && intent.source == source
    }

    public func matches(_ precondition: EditorSaveBytePrecondition) -> Bool {
        precondition.documentID == id && precondition.revision == revision && precondition.source == source &&
            precondition.baselineBytes == baseline.bytes && precondition.proposedBytes == currentBytes
    }
}
