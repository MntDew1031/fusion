import Foundation
import FusionCore
import Observation

/// Retained by a workspace, never a disposable Code-pane view. This owner holds
/// supplied snapshots only: no filesystem service, URL, lease or saved outcome.
@MainActor @Observable
final class EditorWindowStore {
    struct Snapshot: Sendable {
        let windowID: UUID
        let affectedPaneIDs: Set<UUID>
        let hasModifiedBuffers: Bool
        fileprivate let ownerID: UUID
        fileprivate let sourceGeneration: UUID
        fileprivate let panes: [PaneSnapshot]
    }
    fileprivate struct PaneSnapshot: Sendable {
        let paneID: UUID
        let ownerID: UUID?
        let sourceGeneration: UUID?
        let selectedBufferID: UUID?
        let buffers: [BufferSnapshot]
    }
    fileprivate struct BufferSnapshot: Sendable {
        let recoveryRevision: UInt64
        let intent: EditorCloseIntent
        let sourceGeneration: UUID
    }

    let windowID: UUID
    private(set) var panes: [UUID: EditorPaneStore] = [:]
    private(set) var isEditingSuspended = false
    private var sourceGeneration = UUID()
    @ObservationIgnored private let ownerID = UUID()
    @ObservationIgnored private let budget: ProjectResourceBudget
    @ObservationIgnored private var isCommittingDiscard = false
    @ObservationIgnored private var languageBindingPublicationDepth = 0
    @ObservationIgnored var languageBindingsWillChange: @MainActor (UUID) -> Void = { _ in }
    @ObservationIgnored var languageBindingsDidChange: @MainActor (UUID) -> Void = { _ in }
    var hasModifiedBuffers: Bool { panes.values.contains { $0.hasModifiedBuffers } }
    var hasPendingClose: Bool { panes.values.contains { $0.pendingClose != nil } }
    @ObservationIgnored var documentAdmission: @MainActor () -> Bool = { true }
    private var isPublishingLanguageBindings: Bool { languageBindingPublicationDepth > 0 }

    init(windowID: UUID, budget: ProjectResourceBudget) {
        self.windowID = windowID; self.budget = budget
    }

    func pane(paneID: UUID) -> EditorPaneStore? { panes[paneID] }

    func isSourceSaveEligible(bufferID: UUID, paneID: UUID) -> Bool {
        !isEditingSuspended && !isCommittingDiscard && panes[paneID]?.isSourceSaveEligible(bufferID) == true
    }

    func enrollSourceSaveReconciliation(operation: ProjectFileWriteOperation, bufferID: UUID,
                                        paneID: UUID, ownerIsCurrent: @escaping () -> Bool) -> Bool {
        guard isSourceSaveEligible(bufferID: bufferID, paneID: paneID),
              let pane = panes[paneID], ownerIsCurrent() else { return false }
        return pane.enrollSourceSaveReconciliation(operation: operation, bufferID: bufferID) { [weak self, weak pane] in
            guard let self, let pane else { return false }
            return self.panes[paneID] === pane &&
                self.isSourceSaveEligible(bufferID: bufferID, paneID: paneID) && ownerIsCurrent()
        }
    }

    func insertSourceEditor(document: EditorDocument, displayName: String, paneID: UUID,
                            admission: ProjectSourceEditorAdmission) throws -> EditorBufferStore {
        guard !isEditingSuspended, !isCommittingDiscard, !isPublishingLanguageBindings,
              let pane = panes[paneID] else { throw EditorPaneError.stalePreview }
        return try pane.insertSourceEditor(document: document, displayName: displayName, admission: admission) {
            !self.isEditingSuspended && !self.isCommittingDiscard && self.panes[paneID] === pane
        }
    }

    /// The workspace synchronously checks its current layout before admission;
    /// a stale view must not invoke this to recreate a removed pane.
    @discardableResult
    func ensurePane(paneID: UUID) throws -> EditorPaneStore {
        guard !isEditingSuspended, !isCommittingDiscard,
              !isPublishingLanguageBindings else { throw EditorPaneError.editingSuspended }
        if let existing = panes[paneID] {
            guard !existing.isRetired else { throw EditorPaneError.closed }
            return existing
        }
        let created = EditorPaneStore(windowID: windowID, paneID: paneID, budget: budget)
        created.documentAdmission = { [weak self, weak created] in
            guard let self, let created else { return false }
            return self.panes[paneID] === created && !self.isCommittingDiscard && self.documentAdmission()
        }
        created.languageBindingsWillChange = { [weak self] paneID in
            self?.publishLanguageBindingsWillChange(paneID)
        }
        created.languageBindingsDidChange = { [weak self] paneID in
            self?.publishLanguageBindingsDidChange(paneID)
        }
        panes[paneID] = created
        return created
    }

    /// New drafts share the same retained pane, lifecycle, and buffer budget.
    @discardableResult
    func createUntitledDraft(paneID: UUID, suggestedName: String? = nil) throws -> EditorBufferStore {
        guard !isEditingSuspended, !isCommittingDiscard,
              !isPublishingLanguageBindings else { throw EditorPaneError.editingSuspended }
        guard let pane = panes[paneID] else { throw EditorPaneError.missingPane }
        return try pane.createUntitledDraft(suggestedName: suggestedName)
    }

    /// Only clean supplied previews enter this API. Each copy has a fresh UUID,
    /// independent undo and the same exact baseline. Its source is inert history.
    @discardableResult
    func insertCopy(document: EditorDocument, displayName: String, paneID: UUID) throws -> EditorBufferStore {
        guard !isEditingSuspended, !isCommittingDiscard,
              !isPublishingLanguageBindings else { throw EditorPaneError.editingSuspended }
        guard let pane = panes[paneID] else { throw EditorPaneError.missingPane }
        guard !document.isModified else { throw EditorPaneError.modifiedBuffers }
        if let source = document.source {
            guard source.windowID == windowID, source.paneID == paneID else { throw EditorPaneError.wrongOwner }
        }
        let copy = EditorDocument(source: document.source, baseline: document.baseline)
        let inserted = try pane.insert(copy, displayName: displayName)
        inserted.detachSource()
        return inserted
    }

    /// Includes absent requested panes, clean buffers and order. A newly created
    /// pane/tab, edit-undo ABA or detached source invalidates this observation.
    func snapshot(paneIDs: Set<UUID>) throws -> Snapshot {
        guard !isCommittingDiscard else { throw EditorPaneError.editingSuspended }
        try prepare(paneIDs)
        let captured = paneIDs.sorted { $0.uuidString < $1.uuidString }.map { id -> PaneSnapshot in
            guard let pane = panes[id] else {
                return PaneSnapshot(paneID: id, ownerID: nil, sourceGeneration: nil, selectedBufferID: nil, buffers: [])
            }
            return PaneSnapshot(paneID: id, ownerID: pane.ownerID, sourceGeneration: pane.sourceGeneration, selectedBufferID: pane.selectedBufferID,
                buffers: pane.buffers.map { BufferSnapshot(recoveryRevision: $0.session.recoveryRevision, intent: $0.document.makeCloseIntent(), sourceGeneration: $0.sourceGeneration) })
        }
        let result = Snapshot(windowID: windowID, affectedPaneIDs: paneIDs,
            hasModifiedBuffers: paneIDs.contains { panes[$0]?.hasModifiedBuffers == true },
            ownerID: ownerID, sourceGeneration: sourceGeneration, panes: captured)
        guard matches(result) else { throw EditorPaneError.changedSinceConfirmation }
        return result
    }

    /// Only the privately verified target baseline may advance after a save.
    /// Created-file adoption may change its nil source; existing source saves
    /// retain their bound-source requirement. Text revisions, owner lifetimes
    /// and sibling membership must remain unchanged.
    func refreshCloseSnapshotAfterVerifiedSave(_ prior: Snapshot, bufferID: UUID,
                                              createdFile: Bool = false) -> Snapshot? {
        guard let current = try? snapshot(paneIDs: prior.affectedPaneIDs),
              current.windowID == prior.windowID, current.ownerID == prior.ownerID,
              current.sourceGeneration == prior.sourceGeneration,
              current.panes.count == prior.panes.count else { return nil }
        var found = false
        for (oldPane, newPane) in zip(prior.panes, current.panes) {
            guard oldPane.paneID == newPane.paneID, oldPane.ownerID == newPane.ownerID,
                  oldPane.sourceGeneration == newPane.sourceGeneration,
                  oldPane.selectedBufferID == newPane.selectedBufferID,
                  oldPane.buffers.count == newPane.buffers.count else { return nil }
            for (old, new) in zip(oldPane.buffers, newPane.buffers) {
                guard old.sourceGeneration == new.sourceGeneration,
                      old.intent.documentID == new.intent.documentID,
                      old.intent.revision == new.intent.revision else { return nil }
                if new.intent.documentID == bufferID {
                    guard let buffer = panes[oldPane.paneID]?.buffers.first(where: { $0.id == bufferID }),
                          buffer.session.permitsVerifiedBaselineRefresh(from: old.recoveryRevision) else { return nil }
                    if createdFile {
                        guard !buffer.isModified else { return nil }
                        if old.intent.source != nil {
                            guard buffer.sourceStatus == .detachedSnapshot,
                                  old.intent.source == new.intent.source else { return nil }
                        }
                    } else {
                        guard old.intent.source != nil, new.intent.source != nil else { return nil }
                    }
                    found = true
                } else if old.intent.source != new.intent.source || old.recoveryRevision != new.recoveryRevision { return nil }
            }
        }
        guard found, matches(current) else { return nil }
        return current
    }

    func matches(_ snapshot: Snapshot) -> Bool {
        guard !isCommittingDiscard else { return false }
        return matchesState(snapshot)
    }

    private func matchesState(_ snapshot: Snapshot) -> Bool {
        guard snapshot.windowID == windowID, snapshot.ownerID == ownerID,
              snapshot.sourceGeneration == sourceGeneration else { return false }
        // Preparation is the native composition edge. Recheck all values after
        // every session has had that opportunity, never validate/dispose in pairs.
        guard (try? prepare(snapshot.affectedPaneIDs)) != nil else { return false }
        guard snapshot.sourceGeneration == sourceGeneration else { return false }
        return snapshot.panes.allSatisfy { expected in
            guard let pane = panes[expected.paneID] else { return expected.ownerID == nil }
            guard !pane.isRetired, pane.ownerID == expected.ownerID,
                  pane.sourceGeneration == expected.sourceGeneration, pane.pendingClose == nil,
                  pane.selectedBufferID == expected.selectedBufferID,
                  pane.buffers.map(\.id) == expected.buffers.map({ $0.intent.documentID }) else { return false }
            return zip(pane.buffers, expected.buffers).allSatisfy { buffer, observed in
                !buffer.session.isClosed && buffer.sourceGeneration == observed.sourceGeneration &&
                    buffer.session.recoveryRevision == observed.recoveryRevision &&
                    buffer.document.matches(observed.intent)
            }
        }
    }

    /// A snapshot is not confirmation; its owning UI must consume its own exact
    /// intent first. Once validated, freeze every target before any disposal.
    @discardableResult
    func discard(_ snapshot: Snapshot) -> Bool {
        guard matches(snapshot) else { return false }
        isCommittingDiscard = true
        defer { isCommittingDiscard = false }
        let affected = snapshot.affectedPaneIDs.compactMap { panes[$0] }
        let priorHolds = affected.map(\.isEditingSuspended)
        affected.forEach { $0.suspendEditing(true) }
        // Observation/native callbacks during the freeze are synchronous but
        // may be reentrant. Recheck the whole set after every target is held.
        guard matchesState(snapshot) else {
            for (pane, held) in zip(affected, priorHolds) {
                pane.suspendEditing(held || isEditingSuspended)
                if isEditingSuspended { pane.suspendEditing(true) }
            }
            return false
        }
        for id in snapshot.affectedPaneIDs { panes.removeValue(forKey: id) }
        affected.forEach { $0.retireAfterWindowPreflight() }
        return true
    }

    func detachSources() {
        sourceGeneration = UUID()
        panes.values.forEach { $0.detachSources() }
    }

    func suspendEditing(_ suspended: Bool) {
        guard suspended || (!isCommittingDiscard && !isPublishingLanguageBindings) else { return }
        isEditingSuspended = suspended
        panes.values.forEach { $0.suspendEditing(suspended) }
    }

    private func publishLanguageBindingsWillChange(_ paneID: UUID) {
        languageBindingPublicationDepth += 1
        languageBindingsWillChange(paneID)
    }

    private func publishLanguageBindingsDidChange(_ paneID: UUID) {
        defer { languageBindingPublicationDepth -= 1 }
        languageBindingsDidChange(paneID)
    }

    private func prepare(_ paneIDs: Set<UUID>) throws {
        for id in paneIDs {
            guard let pane = panes[id] else { continue }
            guard !pane.isRetired else { throw EditorPaneError.closed }
            guard !pane.hasActiveCloseTransaction else { throw EditorPaneError.confirmationPending }
            guard pane.pendingClose == nil else { throw EditorPaneError.confirmationPending }
            for buffer in pane.buffers {
                guard buffer.session.prepareForClose() != nil else { throw EditorPaneError.editingInProgress }
            }
        }
    }
}
