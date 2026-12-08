import Foundation
import CryptoKit
import FusionCore
import Observation

/// Ephemeral post-reservation capture handed directly to the broker. It is not
/// stored by the identity-only ticket and carries no filesystem authority.
struct ProjectFileWriteConsentCapture: Sendable {
    let context: ProjectFileWriteConsentContext
    let precondition: EditorSaveBytePrecondition
    let format: EditorTextFormat
}

/// Sealed, one-use admission ticket issued only by the live buffer store. The
/// ticket retains no store and conveys no filesystem target or OS authority.
@MainActor
final class ProjectFileWriteConsentOwnerTicket: CustomStringConvertible, CustomDebugStringConvertible {
    struct Identity: Equatable, Sendable {
        let selection: ProjectSelectionContext
        let paneID: UUID
        let bufferID: UUID
        let documentID: UUID
        let documentRevision: UInt64
        let sourceGeneration: UUID
        let attemptOwnerGeneration: UUID
    }
    let identity: Identity
    private weak var owner: EditorBufferStore?
    let sourceLiveness: ProjectFileWriteLivenessLeaf
    private var consumed = false
    private var capturedContext: ProjectFileWriteConsentContext?

    fileprivate init(owner: EditorBufferStore, identity: Identity,
                     sourceLiveness: ProjectFileWriteLivenessLeaf) {
        self.owner = owner
        self.identity = identity
        self.sourceLiveness = sourceLiveness
    }

    /// The checkpoint is an internal deterministic race seam, never an owner or
    /// authority substitute. Live ownership is revalidated after it runs.
    func consumeIfCurrent(checkpoint: () -> Void = {}) -> Bool {
        guard !consumed else { return false }
        consumed = true
        checkpoint()
        return owner?.matchesFileWriteConsentTicket(identity) == true
    }

    func matchesCurrent(_ expected: ProjectFileWriteConsentContext,
                        checkpoint: () -> Void = {}) -> Bool {
        checkpoint()
        return capturedContext == expected &&
            owner?.matchesFileWriteConsentContext(expected, identity: identity) == true
    }

    /// After the immutable attempt has been minted, later editor revisions do
    /// not retarget it. Only loss of the exact live source/session generation
    /// invalidates access; the frozen attempt key and bytes remain unchanged.
    func matchesPostMintSourceOwner(_ expected: ProjectFileWriteConsentContext) -> Bool {
        capturedContext == expected &&
            owner?.matchesPostMintFileWriteSource(expected, identity: identity) == true
    }

    /// Called only after the broker holds the complete frozen S0 envelope.
    /// The identity-only ticket never retains the resulting byte precondition.
    func materializeCurrentPrecondition(using permit: ProjectFileWriteCapturePermit)
        -> ProjectFileWriteConsentCapture? {
        _ = permit
        guard consumed, capturedContext == nil,
              let capture = owner?.captureFileWritePrecondition(identity: identity) else { return nil }
        capturedContext = capture.context
        return capture
    }

    nonisolated var description: String { "ProjectFileWriteConsentOwnerTicket([redacted])" }
    nonisolated var debugDescription: String { description }
}

/// Identity-only creator stamp, issued by the actual draft owner. It binds a
/// returned native receipt to the exact document and submitted bytes while
/// permitting later edits to remain dirty against those submitted bytes.
@MainActor
final class CreatedFileDraftOrigin {
    private weak var owner: EditorBufferStore?
    private let sourceGeneration: UUID
    private let source: EditorSourceBinding?
    private let sourceStatus: EditorBufferStore.SourceStatus
    let byteCount: Int
    let sha256: String
    fileprivate init(owner: EditorBufferStore, bytes: Data) {
        self.owner = owner; sourceGeneration = owner.sourceGeneration
        source = owner.document.source; sourceStatus = owner.sourceStatus
        byteCount = bytes.count
        sha256 = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    func matches(_ candidate: EditorBufferStore) -> Bool {
        owner === candidate && candidate.sourceGeneration == sourceGeneration &&
            candidate.document.source == source && !candidate.session.isClosed &&
            candidate.sourceStatus == sourceStatus
    }
}

/// A tab's owner, retained outside the disposable split/representable hierarchy.
/// Supplied source observations never become a live filesystem capability here.
@MainActor
@Observable
final class EditorBufferStore: Identifiable {
    enum SourceStatus: Equatable { case suppliedBytes, detachedSnapshot }

    let id: UUID
    private(set) var displayName: String
    /// Sanitized location at admission, retained even after detachment. This is
    /// display metadata only; it never participates in source/save equality.
    private(set) var capturedSourceDisplayPath: String?

    func retainSourceDisplayPath(_ path: String?) {
        guard capturedSourceDisplayPath == nil, document.originalReadSource != nil else { return }
        capturedSourceDisplayPath = path
    }
    let session: NativeEditorSession
    /// Destination-operation presentation belongs to this buffer, not its view.
    let copyExport: EditedCopyExportStore
    @ObservationIgnored private let fileWriteSourceLiveness: ProjectFileWriteLivenessLeaf
    private(set) var sourceStatus: SourceStatus = .suppliedBytes
    private(set) var sourceGeneration = UUID()

    private let isBrowserSnapshot: Bool
    var fileOrigin: ProjectFileOrigin? {
        if document.source != nil { return .thisMac }
        return isBrowserSnapshot ? .browserImport : nil
    }

    var document: EditorDocument { session.document }
    var isModified: Bool { document.isModified }

    init(document: EditorDocument, displayName: String,
         reservation: ProjectResourceBudget.Reservation? = nil,
         fileWriteSourceLiveness suppliedFileWriteSourceLiveness:
            ProjectFileWriteLivenessLeaf? = nil,
         copyExport: EditedCopyExportStore? = nil, isBrowserSnapshot: Bool = false) {
        id = document.id
        self.isBrowserSnapshot = isBrowserSnapshot
        self.displayName = displayName
        self.copyExport = copyExport ?? EditedCopyExportStore()
        let sourceLiveness = suppliedFileWriteSourceLiveness ?? ProjectFileWriteLivenessLeaf()
        fileWriteSourceLiveness = sourceLiveness
        session = NativeEditorSession(document: document, payloadReservation: reservation,
                                      fileWriteSourceLiveness: sourceLiveness)
    }

    /// Only a verified native creation receipt can adopt the resulting source.
    /// Plain exported-copy success never changes this document's baseline.
    func createFile(isCurrent: () -> Bool = { true },
                    onCreated: @escaping (VerifiedCreatedFile) -> Void = { _ in }) {
        guard document.source == nil, !session.isClosed,
              !session.isEditingSuspended, !session.isComposing, isCurrent() else { return }
        guard let origin = makeCreatedFileOrigin() else { return }
        copyExport.createFile(bytes: document.bytesForExportedCopy(), suggestedName: displayName, isCurrent: {
            !session.isClosed && !session.isEditingSuspended && !session.isComposing && isCurrent()
        }, onCreated: { receipt in
            guard receipt.bindOrigin(origin) else { return }
            onCreated(receipt)
        })
    }

    /// Detached copies may create a new file, but cannot adopt it as a source.
    /// Keep the historical source tuple and detached status in the origin stamp.
    func createDetachedFile(isCurrent: () -> Bool,
                            onCreated: @escaping (VerifiedCreatedFile) -> Void) {
        guard sourceStatus == .detachedSnapshot, !session.isClosed,
              !session.isEditingSuspended, !session.isComposing, isCurrent() else { return }
        let origin = CreatedFileDraftOrigin(owner: self, bytes: document.bytesForExportedCopy())
        copyExport.createFile(bytes: document.bytesForExportedCopy(), suggestedName: displayName, isCurrent: {
            !session.isClosed && !session.isEditingSuspended && !session.isComposing && isCurrent()
        }, onCreated: { receipt in
            guard receipt.bindOrigin(origin) else { return }
            onCreated(receipt)
        })
    }

    func makeCreatedFileOrigin() -> CreatedFileDraftOrigin? {
        guard document.source == nil, sourceStatus == .suppliedBytes, !session.isClosed,
              !session.isEditingSuspended, !session.isComposing else { return nil }
        return CreatedFileDraftOrigin(owner: self, bytes: document.bytesForExportedCopy())
    }

    func adoptCreatedSource(submitted: EditorTextSnapshot, source: EditorSourceBinding, name: String) -> Bool {
        guard sourceStatus == .suppliedBytes, document.source == nil,
              !session.isClosed, !session.isEditingSuspended,
              session.adoptCreatedSource(documentID: id, submitted: submitted, source: source) else { return false }
        guard !session.isClosed, sourceStatus == .suppliedBytes else { return false }
        displayName = name
        return !session.isClosed && sourceStatus == .suppliedBytes && document.source == source
    }

    /// The native create receipt is the sole authority for this detached saved
    /// baseline. It never grants permission to overwrite the chosen destination.
    func adoptCreatedCopy(_ receipt: VerifiedCreatedFile, isCurrent: () -> Bool) -> Bool {
        guard sourceStatus == .detachedSnapshot || document.source == nil,
              receipt.belongs(to: self), document.bytesForExportedCopy() == receipt.bytes,
              let submitted = try? EditorTextCodec.decodeOwnedSubmittedBytes(receipt.bytes, format: document.baseline.format) else { return false }
        return receipt.consume {
            guard isCurrent(), receipt.belongs(to: self), !session.isEditingSuspended,
                  session.adoptCreatedCopy(documentID: id, submitted: submitted, expectedSource: document.source),
                  !session.isClosed, isCurrent() else { return false }
            if sourceStatus == .suppliedBytes { displayName = receipt.displayName }
            return !session.isClosed && isCurrent()
        }
    }

    func detachSource() {
        sourceSaveReconciliation = nil
        fileWriteSourceLiveness.invalidateAndWait()
        sourceGeneration = UUID()
        // Retain text, revision, selection, undo and the original observation for
        // a future explicit recovery comparison. It cannot authorize reopening.
        sourceStatus = .detachedSnapshot
    }

    /// The shared project hold retains the exact owner until native settlement.
    func reconcileAgentReplacement(_ receipt: NativeAgentVerifiedMutation, expected: EditorDocument,
                                   sourceGeneration generation: UUID) -> Bool {
        guard sourceStatus == .suppliedBytes, sourceGeneration == generation,
              sourceSaveReconciliation == nil, !isReconcilingSourceSave, !isEnrollingSourceSave,
              !expected.isModified, let source = expected.source,
              source.rootIdentity == receipt.rootIdentity, source.fileIdentity == receipt.originalIdentity,
              expected.baseline.bytes == receipt.originalBytes,
              document.id == expected.id, document.revision == expected.revision,
              document.source == source, document.baseline == expected.baseline,
              !document.isModified,
              let submitted = try? EditorTextCodec.decodeOwnedSubmittedBytes(receipt.committedBytes,
                                                                            format: expected.baseline.format) else { return false }
        return session.reconcileAgentReplacement(expected: expected, submitted: submitted,
                                                 committedIdentity: receipt.committedIdentity)
    }

    func detachSourceAfterAgentMutation() {
        detachSource()
        session.reportAgentMutationConflict()
    }

    /// Enrollment retains identities and digests only. The controller owns the
    /// operation lifetime; dropping it must still trigger runtime cancellation
    /// and drain even when this editor survives. No submitted bytes are retained.
    private struct SourceSaveReconciliation {
        weak var operation: ProjectFileWriteOperation?
        let operationKey: ProjectFileWriteOperationKey
        let sourceGeneration: UUID
        let source: EditorSourceBinding
        let baselineCount: Int
        let baselineSHA256: String
        let format: EditorTextFormat
        let admission: ProjectSourceEditorAdmission
        let ownerIsCurrent: () -> Bool
    }
    @ObservationIgnored private var sourceSaveReconciliation: SourceSaveReconciliation?
    @ObservationIgnored private var isReconcilingSourceSave = false
    @ObservationIgnored private var isEnrollingSourceSave = false

    var isSourceSaveQuiescent: Bool {
        sourceSaveReconciliation == nil && !isReconcilingSourceSave && !isEnrollingSourceSave
    }

    /// Only the retained pane registry supplies this preview-minted stamp.
    /// Enrollment grants no filesystem authority and must precede execution.
    func enrollSourceSaveReconciliation(operation: ProjectFileWriteOperation,
                                        admission: ProjectSourceEditorAdmission,
                                        ownerIsCurrent: @escaping () -> Bool) -> Bool {
        guard !isReconcilingSourceSave, !isEnrollingSourceSave else { return false }
        if sourceSaveReconciliation?.operation == nil { sourceSaveReconciliation = nil }
        guard sourceSaveReconciliation == nil else { return false }
        isEnrollingSourceSave = true
        defer { isEnrollingSourceSave = false }
        guard !session.isEditingSuspended, !session.isComposing,
              admission.matches(self), ownerIsCurrent() else { return false }
        let key = operation.key, context = key.accessKey.context, attempt = key.accessKey.attemptKey
        guard sourceStatus == .suppliedBytes, !session.isClosed,
              id == context.bufferID, document.id == context.documentID,
              sourceGeneration == context.sourceGeneration,
              document.revision == context.revision, document.isModified,
              let source = document.source, source == context.source,
              key.accessKey.oldSourceIdentity == source.fileIdentity,
              attempt.documentID == context.documentID, attempt.revision == context.revision,
              attempt.preconditionID == context.preconditionID,
              attempt.ownerGeneration == context.attemptOwnerGeneration,
              attempt.source == source else { return false }
        let baseline = document.baseline
        let generation = sourceGeneration
        let digest = ProjectFileWriteRecoveryStore.sha256(baseline.bytes)
        var accepted = false
        do {
            try operation.withPreparedSnapshot(expecting: key) { oldBytes, _ in
                guard oldBytes.count == baseline.bytes.count,
                      baseline.bytes.withUnsafeBytes({ oldBytes.elementsEqual($0) }),
                      admission.matches(self), ownerIsCurrent(),
                      sourceGeneration == generation, document.source == source,
                      document.revision == context.revision,
                      document.baseline.bytes == baseline.bytes else { return }
                sourceSaveReconciliation = SourceSaveReconciliation(operation: operation, operationKey: key,
                    sourceGeneration: generation, source: source,
                    baselineCount: baseline.bytes.count, baselineSHA256: digest,
                    format: baseline.format, admission: admission, ownerIsCurrent: ownerIsCurrent)
                accepted = true
            }
        } catch {
            if sourceSaveReconciliation?.operation === operation { sourceSaveReconciliation = nil }
            return false
        }
        return accepted
    }

    /// A terminal failure/cancellation has no verified bytes to reconcile. The
    /// exact controller may drop its enrollment without changing editor state.
    func discardSourceSaveReconciliation(for operation: ProjectFileWriteOperation) {
        guard !isReconcilingSourceSave, !isEnrollingSourceSave, sourceSaveReconciliation?.operation === operation else { return }
        sourceSaveReconciliation = nil
    }

    /// Takes only the authoritative operation's one-shot, post-drain result.
    /// Claim before publication rejects reentrant consumption; later edits and
    /// active marked text are deliberately not compared to the submitted revision.
    @discardableResult
    func consumeSourceSaveResult(from operation: ProjectFileWriteOperation) -> Bool {
        guard !isReconcilingSourceSave, !isEnrollingSourceSave,
              let result = operation.takeVerifiedResult(expecting: operation.key) else { return false }
        let enrolled = sourceSaveReconciliation
        if enrolled?.operation === operation { sourceSaveReconciliation = nil }
        isReconcilingSourceSave = true
        defer { isReconcilingSourceSave = false }
        return result.consume(expecting: operation.key) { payload in
            guard let enrolled, enrolled.operation === operation,
                  payload.operationKey == enrolled.operationKey,
                  enrolled.admission.matches(self), enrolled.ownerIsCurrent(),
                  !session.isClosed, sourceStatus == .suppliedBytes,
                  sourceGeneration == enrolled.sourceGeneration,
                  document.id == payload.operationKey.accessKey.context.documentID,
                  id == payload.operationKey.accessKey.context.bufferID,
                  document.source == enrolled.source, payload.oldSource == enrolled.source,
                  payload.oldIdentity == enrolled.source.fileIdentity,
                  payload.oldBaseline.byteCount == enrolled.baselineCount,
                  payload.oldBaseline.sha256 == enrolled.baselineSHA256,
                  payload.format == enrolled.format,
                  document.baseline.format == enrolled.format,
                  document.baseline.bytes.count == enrolled.baselineCount,
                  ProjectFileWriteRecoveryStore.sha256(document.baseline.bytes) == enrolled.baselineSHA256,
                  payload.committedIdentity != payload.oldIdentity,
                  let submitted = try? EditorTextCodec.decodeOwnedSubmittedBytes(
                    payload.proposedBytes, format: payload.format) else { return false }
            // The private runtime result authenticates its source-contract digest;
            // the editor has no independent filesystem-metadata contract to derive.
            return session.reconcileSubmittedBaseline(documentID: document.id,
                expectedBaselineByteCount: enrolled.baselineCount,
                expectedBaselineSHA256: enrolled.baselineSHA256,
                expectedSource: enrolled.source, submitted: submitted,
                committedFileIdentity: payload.committedIdentity)
        }
    }

    /// Capture the exact live supplied-byte owner tuple. The attempt generation
    /// is minted here, rather than accepted from an untrusted caller.
    func makeFileWriteConsentOwnerTicket(selection: ProjectSelectionContext, paneID: UUID,
                                         bufferID: UUID, documentID: UUID, sourceGeneration: UUID)
        -> ProjectFileWriteConsentOwnerTicket? {
        guard sourceStatus == .suppliedBytes, !session.isClosed,
              id == bufferID, document.id == documentID,
              self.sourceGeneration == sourceGeneration,
              document.isModified, let source = document.source,
              source.profileID == selection.profileID,
              source.windowID == selection.windowID,
              source.paneID == paneID,
              source.grantID == selection.grantID,
              source.grantRevision == selection.grantRevision,
              source.rootIdentity == selection.rootIdentity else { return nil }
        let identity = ProjectFileWriteConsentOwnerTicket.Identity(selection: selection, paneID: paneID,
            bufferID: bufferID, documentID: documentID, documentRevision: document.revision,
            sourceGeneration: sourceGeneration,
            attemptOwnerGeneration: UUID())
        return ProjectFileWriteConsentOwnerTicket(
            owner: self, identity: identity, sourceLiveness: fileWriteSourceLiveness)
    }

    fileprivate func matchesFileWriteConsentTicket(_ identity: ProjectFileWriteConsentOwnerTicket.Identity) -> Bool {
        guard sourceStatus == .suppliedBytes, !session.isClosed,
              id == identity.bufferID, document.id == identity.documentID,
              document.revision == identity.documentRevision,
              sourceGeneration == identity.sourceGeneration,
              document.isModified, let source = document.source else { return false }
        let selection = identity.selection
        return source.profileID == selection.profileID && source.windowID == selection.windowID &&
            source.paneID == identity.paneID && source.grantID == selection.grantID &&
            source.grantRevision == selection.grantRevision && source.rootIdentity == selection.rootIdentity
    }

    fileprivate func matchesFileWriteConsentContext(_ context: ProjectFileWriteConsentContext,
                                                     identity: ProjectFileWriteConsentOwnerTicket.Identity) -> Bool {
        guard context.selection == identity.selection, context.paneID == identity.paneID,
              context.bufferID == identity.bufferID, context.documentID == identity.documentID,
              context.sourceGeneration == identity.sourceGeneration,
              context.attemptOwnerGeneration == identity.attemptOwnerGeneration,
              matchesFileWriteConsentTicket(identity),
              document.revision == context.revision,
              document.source == context.source else { return false }
        return true
    }

    fileprivate func matchesPostMintFileWriteSource(_ context: ProjectFileWriteConsentContext,
                                                     identity: ProjectFileWriteConsentOwnerTicket.Identity) -> Bool {
        guard sourceStatus == .suppliedBytes, !session.isClosed,
              id == identity.bufferID, document.id == identity.documentID,
              sourceGeneration == identity.sourceGeneration,
              context.selection == identity.selection, context.paneID == identity.paneID,
              context.bufferID == identity.bufferID, context.documentID == identity.documentID,
              context.sourceGeneration == identity.sourceGeneration,
              context.attemptOwnerGeneration == identity.attemptOwnerGeneration,
              document.source == context.source else { return false }
        let source = context.source, selection = context.selection
        return source.profileID == selection.profileID && source.windowID == selection.windowID &&
            source.paneID == identity.paneID && source.grantID == selection.grantID &&
            source.grantRevision == selection.grantRevision && source.rootIdentity == selection.rootIdentity
    }

    fileprivate func captureFileWritePrecondition(identity: ProjectFileWriteConsentOwnerTicket.Identity)
        -> ProjectFileWriteConsentCapture? {
        guard matchesFileWriteConsentTicket(identity),
              let precondition = document.makeSavePrecondition(),
              let source = precondition.source else { return nil }
        let context = ProjectFileWriteConsentContext(selection: identity.selection, paneID: identity.paneID,
            bufferID: identity.bufferID, documentID: identity.documentID,
            sourceGeneration: identity.sourceGeneration,
            attemptOwnerGeneration: identity.attemptOwnerGeneration,
            preconditionID: precondition.id, revision: precondition.revision, source: source)
        return .init(context: context, precondition: precondition, format: document.baseline.format)
    }
}
