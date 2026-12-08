import Foundation
import FusionCore
import Observation

/// Only the explicit native consent broker can construct this human-only,
/// single-request authorization. A source binding is not an authorization.
struct ProjectFileReadAuthorization: Sendable, CustomStringConvertible {
    let selection: ProjectSelectionContext
    let source: EditorSourceBinding
    private let ownerIsCurrent: @MainActor @Sendable () -> Bool
    private let mintClaim = MintClaim()
    fileprivate init(selection: ProjectSelectionContext, source: EditorSourceBinding,
                     ownerIsCurrent: @escaping @MainActor @Sendable () -> Bool) {
        self.selection = selection; self.source = source; self.ownerIsCurrent = ownerIsCurrent
    }
    func validateOwner() async throws {
        try Task.checkCancellation()
        guard await ownerIsCurrent() else { throw ProjectError.cancelled }
        try Task.checkCancellation()
    }
    func claimMint() throws { try mintClaim.claim() }
    var description: String { "ProjectFileReadAuthorization([redacted])" }

    private final class MintClaim: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() throws {
            lock.lock(); defer { lock.unlock() }
            guard !claimed else { throw ProjectAccessError.staleSelection }
            claimed = true
        }
    }
}

protocol ProjectContentAccessServing: Sendable {
    func contentLease(authorization: ProjectFileReadAuthorization) async throws -> any ProjectContentReadLease
}

/// Metadata-only provenance for production source-editor admission. Only the
/// exact live preview transfer or verified native create can mint it. A low-level buffer/ticket fixture is
/// not production Save eligibility; every production ingress must check its
/// retained pane registry as well as current project authority.
@MainActor
final class ProjectSourceEditorAdmission {
    let documentID: UUID
    private let source: EditorSourceBinding
    private var ownerIsCurrent: (() -> Bool)?
    private weak var buffer: EditorBufferStore?
    private var sourceGeneration: UUID?
    private var claimed = false
    private var committed = false

    fileprivate init(documentID: UUID, source: EditorSourceBinding, ownerIsCurrent: @escaping () -> Bool) {
        self.documentID = documentID; self.source = source; self.ownerIsCurrent = ownerIsCurrent
    }

    /// The other production ingress is an actual exclusively-created file.
    /// Generic export success and supplied source bindings cannot call through
    /// without consuming a private writer-created receipt for this ancestor.
    static func adoptCreatedFile(_ receipt: VerifiedCreatedFile, into candidate: EditorBufferStore,
                                 selection: ProjectSelectionContext, paneID: UUID, authorityEpoch: UUID,
                                 ownerIsCurrent: @escaping () -> Bool) -> ProjectSourceEditorAdmission? {
        guard receipt.belongs(to: candidate), let relativePath = receipt.relativePath(in: selection.rootIdentity),
              let submitted = try? EditorTextCodec.decodeOwnedSubmittedBytes(receipt.bytes, format: candidate.document.baseline.format),
              let source = try? EditorSourceBinding(profileID: selection.profileID, windowID: selection.windowID,
                paneID: paneID, grantID: selection.grantID, grantRevision: selection.grantRevision,
                authorityEpoch: authorityEpoch, rootIdentity: selection.rootIdentity,
                relativePath: relativePath, fileIdentity: receipt.fileIdentity) else { return nil }
        var admission: ProjectSourceEditorAdmission?
        _ = receipt.consume {
            guard ownerIsCurrent(), receipt.belongs(to: candidate), candidate.document.source == nil,
                  candidate.adoptCreatedSource(submitted: submitted, source: source, name: receipt.displayName),
                  ownerIsCurrent() else { return false }
            let created = ProjectSourceEditorAdmission(documentID: candidate.id, source: source, ownerIsCurrent: ownerIsCurrent)
            guard created.claim(candidate), created.commit(candidate), ownerIsCurrent() else { return false }
            candidate.retainSourceDisplayPath(selection.capturedDisplayPath(for: relativePath))
            admission = created
            return true
        }
        return admission
    }

    func claim(_ candidate: EditorBufferStore) -> Bool {
        guard !claimed else { return false }
        claimed = true
        buffer = candidate; sourceGeneration = candidate.sourceGeneration
        return validatePending(candidate)
    }

    func validatePending(_ candidate: EditorBufferStore) -> Bool {
        guard claimed, !committed, matchesLifetime(candidate), ownerIsCurrent?() == true else { return false }
        return matchesLifetime(candidate)
    }

    func commit(_ candidate: EditorBufferStore) -> Bool {
        guard validatePending(candidate) else { return false }
        committed = true
        ownerIsCurrent = nil // Never retain the preview or its payload after transfer.
        return true
    }

    func matches(_ candidate: EditorBufferStore) -> Bool { committed && matchesLifetime(candidate) }

    private func matchesLifetime(_ candidate: EditorBufferStore) -> Bool {
        buffer === candidate && candidate.id == documentID && !candidate.session.isClosed &&
        candidate.sourceGeneration == sourceGeneration && candidate.sourceStatus == .suppliedBytes &&
        candidate.document.originalReadSource == source
    }
}

/// One explicitly requested, read-only snapshot per window. Preview requests
/// retain their separate content confirmation; an explicit IDE file-open intent
/// can start the same bounded reader under the already selected project root.
@MainActor @Observable
final class ProjectFilePreviewStore {
    enum State: Equatable { case idle, awaitingConsent, reading, cancelling, preview, failed, closed }
    struct Consent: Identifiable {
        let id: UUID
        let selection: ProjectSelectionContext
        let source: EditorSourceBinding
        let displayName: String
        let displayPath: String
        var opensInEditor = false
    }
    let windowID: UUID
    @ObservationIgnored var inputBlockWillBegin: @MainActor () -> Void = {}
    private(set) var state: State = .idle {
        willSet { if newValue == .awaitingConsent { inputBlockWillBegin() } }
    }
    private(set) var consent: Consent?
    private(set) var session: NativeEditorSession?
    private(set) var errorMessage: String?
    var document: EditorDocument? { session?.document }
    var ownerPaneID: UUID? { consent?.source.paneID }
    var hasPendingConsent: Bool { state == .awaitingConsent }

    @ObservationIgnored private let access: any ProjectContentAccessServing
    @ObservationIgnored private let reader: any ProjectFileContentReading
    @ObservationIgnored private let budget: ProjectResourceBudget
    @ObservationIgnored private var slot: ProjectResourceBudget.Reservation?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var ownerIsCurrent: (@MainActor @Sendable () -> Bool)?
    @ObservationIgnored private var outstandingConsentID: UUID?
    @ObservationIgnored private var activeRequestID: UUID?
    @ObservationIgnored private var onReadReady: ((UUID, UUID) -> Void)?
    @ObservationIgnored private var isRetired = false
    @ObservationIgnored private var isTransferringCopy = false
    @ObservationIgnored private var isReadingAttachment = false

    init(windowID: UUID, access: any ProjectContentAccessServing, reader: any ProjectFileContentReading,
         budget: ProjectResourceBudget) {
        self.windowID = windowID; self.access = access; self.reader = reader; self.budget = budget
    }

    @discardableResult
    func request(selection: ProjectSelectionContext, entry: ProjectEntry, paneID: UUID,
                 authorityEpoch: UUID, opensInEditor: Bool = false,
                 onReadReady: ((UUID, UUID) -> Void)? = nil,
                 isCurrent: @escaping @MainActor @Sendable () -> Bool) -> Bool {
        beginRequest(selection: selection, entry: entry, paneID: paneID,
            authorityEpoch: authorityEpoch, opensInEditor: opensInEditor,
            onReadReady: onReadReady, requiresConsent: true, isCurrent: isCurrent)
    }

    /// A regular-file click in the native IDE is the content intent. This does
    /// not broaden access: the existing exact selection/source/owner checks and
    /// bounded content lease still govern the read and editor transfer.
    @discardableResult
    func requestApprovedFile(selection: ProjectSelectionContext, entry: ProjectEntry, paneID: UUID,
                             authorityEpoch: UUID,
                             onReadReady: @escaping (UUID, UUID) -> Void,
                             isCurrent: @escaping @MainActor @Sendable () -> Bool) -> Bool {
        beginRequest(selection: selection, entry: entry, paneID: paneID,
            authorityEpoch: authorityEpoch, opensInEditor: true,
            onReadReady: onReadReady, requiresConsent: false, isCurrent: isCurrent)
    }

    private func beginRequest(selection: ProjectSelectionContext, entry: ProjectEntry, paneID: UUID,
                              authorityEpoch: UUID, opensInEditor: Bool,
                              onReadReady: ((UUID, UUID) -> Void)?, requiresConsent: Bool,
                              isCurrent: @escaping @MainActor @Sendable () -> Bool) -> Bool {
        guard state == .idle, !isRetired, !isTransferringCopy, !isReadingAttachment,
              task == nil, slot == nil, isCurrent(),
              selection.windowID == windowID, entry.id.grantID == selection.grantID,
              entry.kind == .regularFile, let identity = entry.fileIdentity else { return false }
        do {
            let source = try EditorSourceBinding(profileID: selection.profileID, windowID: windowID,
                paneID: paneID, grantID: selection.grantID, grantRevision: selection.grantRevision,
                authorityEpoch: authorityEpoch, rootIdentity: selection.rootIdentity,
                relativePath: entry.id.relativePath, fileIdentity: identity)
            let reserved = try budget.reserve([.init(.contentPreview)], windowID: windowID)
            let id = UUID()
            slot = reserved
            let intent = Consent(id: id, selection: selection, source: source,
                displayName: Self.consentName(entry.name),
                displayPath: entry.id.relativePath.components.map(Self.consentName).joined(separator: "/"),
                opensInEditor: opensInEditor)
            consent = intent
            self.onReadReady = opensInEditor ? onReadReady : nil
            ownerIsCurrent = isCurrent; outstandingConsentID = id
            errorMessage = nil
            state = requiresConsent ? .awaitingConsent : .reading
            if !requiresConsent {
                outstandingConsentID = nil
                startRead(id: id, consent: intent)
            }
            return true
        } catch {
            errorMessage = "A file preview is unavailable. Close another preview and try again."
            return false
        }
    }

    @discardableResult
    func confirmConsent(id: UUID) -> Bool {
        guard !isRetired, state == .awaitingConsent, outstandingConsentID == id,
              let consent, consent.id == id else { return false }
        guard ownerIsCurrent?() == true else { closePreview(); return false }
        outstandingConsentID = nil; state = .reading
        startRead(id: id, consent: consent)
        return true
    }

    private func startRead(id: UUID, consent: Consent) {
        activeRequestID = id
        let authorization = ProjectFileReadAuthorization(selection: consent.selection, source: consent.source,
            ownerIsCurrent: { [weak self] in self?.isCurrent(id) == true })
        // Retain this owner through pre-lease awaits and actual reader cleanup.
        task = Task { [self] in
            do {
                let lease = try await access.contentLease(authorization: authorization)
                // A cancelled mint may return a handle. Its original owner must
                // close it even though no reader ever acquired a claim.
                guard !Task.isCancelled, isCurrent(id) else {
                    await lease.close(); throw ProjectError.cancelled
                }
                let document = try await reader.read(consuming: lease)
                try Task.checkCancellation()
                guard isCurrent(id), document.source == consent.source, !document.isModified else {
                    throw ProjectError.cancelled
                }
                session = NativeEditorSession(document: document, mode: .readOnlySnapshot)
                state = .preview
            } catch {
                if isCurrent(id) {
                    errorMessage = Self.message(error)
                    state = .failed
                }
            }
            task = nil
            if activeRequestID != id || isRetired || state == .cancelling || state == .reading {
                clearSnapshot()
                state = isRetired ? .closed : .idle
            } else if state == .failed {
                // No bytes are retained after failure. Keep the failure visible
                // until closed, but do not occupy a global preview slot.
                slot?.release(); slot = nil
                onReadReady = nil
            } else if state == .preview, activeRequestID == id, let session, consent.opensInEditor {
                // Consume after reader cleanup and task retirement. The normal
                // exact-preview transfer revalidates all authority and ownership.
                let ready = onReadReady; onReadReady = nil
                ready?(id, session.document.id)
            }
        }
    }

    /// An admitted source editor can request one fresh file snapshot for Chat.
    /// Its live owner and the current project grant must survive both lease checks.
    func readAttachment(selection: ProjectSelectionContext, source: EditorSourceBinding,
                        isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> EditorDocument {
        guard !isRetired, state == .idle, !isReadingAttachment, isCurrent(), selection.windowID == windowID,
              source.profileID == selection.profileID, source.windowID == windowID,
              source.grantID == selection.grantID, source.grantRevision == selection.grantRevision,
              source.rootIdentity == selection.rootIdentity else { throw ProjectAccessError.staleSelection }
        isReadingAttachment = true
        defer { isReadingAttachment = false }
        let current: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return !self.isRetired && self.state == .idle && self.isReadingAttachment && isCurrent()
        }
        let authorization = ProjectFileReadAuthorization(selection: selection, source: source, ownerIsCurrent: current)
        let lease = try await access.contentLease(authorization: authorization)
        guard !Task.isCancelled, current() else {
            await lease.close()
            throw ProjectError.cancelled
        }
        let document = try await reader.read(consuming: lease)
        guard !Task.isCancelled, current(), document.source == source, !document.isModified else {
            throw ProjectError.cancelled
        }
        return document
    }

    @discardableResult
    func cancelConsent(id: UUID) -> Bool {
        guard state == .awaitingConsent, outstandingConsentID == id else { return false }
        closePreview(); return true
    }

    /// Copies already supplied bytes only. Admission and exact-preview retirement
    /// are one MainActor transaction with no await, reread or authority upgrade.
    @discardableResult
    func editCopy(into editors: EditorWindowStore, previewID: UUID, documentID: UUID,
                  paneID: UUID) throws -> EditorBufferStore {
        guard !isRetired, !isTransferringCopy, state == .preview, task == nil, let consent, consent.id == previewID,
              activeRequestID == previewID, let session, !session.isClosed,
              session.mode == .readOnlySnapshot, session.document.id == documentID,
              session.document.source == consent.source, !session.document.isModified,
              consent.source.paneID == paneID, editors.windowID == windowID else { throw EditorPaneError.stalePreview }
        isTransferringCopy = true
        defer { isTransferringCopy = false }
        let inserted = try editors.insertCopy(document: session.document, displayName: consent.displayName, paneID: paneID)
        inserted.retainSourceDisplayPath(consent.selection.capturedDisplayPath(for: consent.source.relativePath))
        // insertCopy can fail without consuming preview state or its reservation.
        if state == .preview, self.consent?.id == previewID, self.session === session { closePreview() }
        return inserted
    }

    /// Transfer exact supplied preview bytes into a fresh editable lifetime.
    /// The original read owner closure rechecks selection, epoch and tree row;
    /// the caller also binds the still-live workspace/window/pane owner.
    @discardableResult
    func openInEditor(into editors: EditorWindowStore, previewID: UUID, documentID: UUID,
                      paneID: UUID, isCurrent: @escaping () -> Bool = { true }) throws -> EditorBufferStore {
        guard let consent, let session, editors.windowID == windowID,
              sourceTransferIsCurrent(previewID: previewID, documentID: documentID, paneID: paneID,
                                      session: session), isCurrent() else { throw EditorPaneError.stalePreview }
        isTransferringCopy = true
        defer { isTransferringCopy = false }
        let document = EditorDocument(source: consent.source, baseline: session.document.baseline)
        let admission = ProjectSourceEditorAdmission(documentID: document.id, source: consent.source) { [weak self, weak session] in
            guard let self, let session else { return false }
            return self.sourceTransferIsCurrent(previewID: previewID, documentID: documentID,
                paneID: paneID, session: session, acceptingTransfer: true) && isCurrent()
        }
        let inserted = try editors.insertSourceEditor(document: document, displayName: consent.displayName,
                                                       paneID: paneID, admission: admission)
        inserted.retainSourceDisplayPath(consent.selection.capturedDisplayPath(for: consent.source.relativePath))
        closePreview()
        return inserted
    }

    private func sourceTransferIsCurrent(previewID: UUID, documentID: UUID, paneID: UUID,
                                         session: NativeEditorSession, acceptingTransfer: Bool = false) -> Bool {
        !isRetired && (!isTransferringCopy || acceptingTransfer) && state == .preview && task == nil &&
        activeRequestID == previewID && consent?.id == previewID && self.session === session &&
        !session.isClosed && session.mode == .readOnlySnapshot && session.document.id == documentID &&
        session.document.source == consent?.source && !session.document.isModified &&
        consent?.source.paneID == paneID && ownerIsCurrent?() == true
    }

    /// Invalidate first. A blocked syscall/lease mint retains its slot until the
    /// owned task finishes; a newer request cannot occupy this store meanwhile.
    func closePreview() {
        outstandingConsentID = nil; activeRequestID = nil; ownerIsCurrent = nil
        session?.dispose(); session = nil; errorMessage = nil
        if let task {
            state = isRetired ? .closed : .cancelling
            task.cancel()
        } else {
            clearSnapshot(); state = isRetired ? .closed : .idle
        }
    }
    func retire() { isRetired = true; closePreview() }
    func drain() async { let pending = task; await pending?.value }

    private func isCurrent(_ id: UUID) -> Bool {
        !isRetired && state == .reading && activeRequestID == id && consent?.id == id && ownerIsCurrent?() == true
    }
    private func clearSnapshot() {
        session?.dispose(); session = nil
        consent = nil; ownerIsCurrent = nil; outstandingConsentID = nil; activeRequestID = nil
        onReadReady = nil
        slot?.release(); slot = nil
    }
    /// Invalid UTF-8 names must not collapse into the same replacement glyph at
    /// the human consent boundary. Valid literal backslashes are already escaped
    /// by ProjectRawName, keeping them distinct from this raw-byte notation.
    static func consentName(_ name: ProjectRawName) -> String {
        ProjectDisplayPath.component(name)
    }

    private static func message(_ error: Error) -> String {
        switch error {
        case EditorTextError.byteLimit: "This file is larger than the 1 MiB preview limit."
        case EditorTextError.unsupportedEncoding: "This file's encoding is not supported. Preview currently requires UTF-8."
        case EditorTextError.invalidUTF8, EditorTextError.binaryContent: "This file is not supported UTF-8 text. No partial preview was opened."
        case ProjectFileContentError.busy: "Other file reads are still finishing. Close this preview and try again."
        case ProjectFileContentError.changed: "The file or its folder changed during the read. No partial preview was opened."
        case ProjectFileContentError.hardLink, ProjectFileContentError.notRegularFile: "Linked or special files cannot be previewed. Choose an ordinary text file."
        case ProjectFileContentError.unsupportedVolume: "Preview currently supports ordinary files on local APFS volumes."
        case ProjectFileContentError.unavailableContent: "This file is not locally available. Fusion has not requested a download."
        default: "The file could not be read safely. It may have changed or its access may be unavailable. Close this preview and try again."
        }
    }
}
