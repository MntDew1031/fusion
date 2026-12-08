import Foundation
import FusionCore
import Observation

enum EditorPaneError: String, Error, LocalizedError {
    case closed, wrongOwner, duplicateDocument, bufferLimit, invalidDisplayName
    case missingBuffer, confirmationPending, changedSinceConfirmation, editingInProgress, modifiedBuffers
    case editingSuspended, missingPane, stalePreview

    var errorDescription: String? {
        switch self {
        case .closed: "This editor pane has closed."
        case .wrongOwner: "The document belongs to another editor pane."
        case .duplicateDocument: "This document is already open in the pane."
        case .bufferLimit: "Close a tab before opening another document."
        case .invalidDisplayName: "The document label is invalid."
        case .missingBuffer: "The document is no longer open."
        case .confirmationPending: "Finish the current close confirmation first."
        case .changedSinceConfirmation: "The document changed. Review its current edits before closing."
        case .editingInProgress: "Finish the current text composition before closing."
        case .modifiedBuffers: "Close or explicitly discard modified tabs before retiring this pane."
        case .editingSuspended: "Editing is paused while this workspace finishes closing."
        case .missingPane: "The editor pane is no longer available."
        case .stalePreview: "That file preview is no longer available to copy."
        }
    }
}

/// The window owns this across layouts. Filesystem observations confer no rights.
@MainActor
@Observable
final class EditorPaneStore {
    static let maximumBufferCount = 8
    static let maximumDisplayNameBytes = 1_024

    enum CloseResult: Equatable {
        case closed
        case confirmationRequired(UUID)
    }

    let windowID: UUID
    let paneID: UUID
    let ownerID = UUID()
    private(set) var sourceGeneration = UUID()
    private(set) var buffers: [EditorBufferStore] = []
    private(set) var selectedBufferID: UUID?
    private(set) var pendingClose: EditorCloseIntent?
    private(set) var isRetired = false
    private(set) var errorMessage: String?
    private(set) var isEditingSuspended = false
    @ObservationIgnored private let budget: ProjectResourceBudget
    @ObservationIgnored private var isClosingBuffers = false
    @ObservationIgnored private var pendingObservation: CloseObservation?
    @ObservationIgnored private var sourceAdmissions: [UUID: ProjectSourceEditorAdmission] = [:]
    @ObservationIgnored private var isAdmittingSource = false
    @ObservationIgnored private var isPublishingLanguageBindings = false
    @ObservationIgnored var languageBindingsWillChange: @MainActor (UUID) -> Void = { _ in }
    @ObservationIgnored var languageBindingsDidChange: @MainActor (UUID) -> Void = { _ in }

    @ObservationIgnored var documentAdmission: @MainActor () -> Bool = { true }
    private struct CloseObservation {
        let intent: EditorCloseIntent
        let paneGeneration: UUID
        let bufferGeneration: UUID
    }

    var selectedBuffer: EditorBufferStore? { buffer(selectedBufferID) }
    var hasModifiedBuffers: Bool { buffers.contains { $0.isModified } }
    var hasActiveCloseTransaction: Bool { isClosingBuffers }

    /// The isolated default supports supplied-byte fixtures. Production owners
    /// always inject the application-wide shared ledger through EditorWindowStore.
    init(windowID: UUID, paneID: UUID, budget: ProjectResourceBudget = ProjectResourceBudget()) {
        self.windowID = windowID
        self.paneID = paneID
        self.budget = budget
    }

    @discardableResult
    func createUntitledDraft(suggestedName: String? = nil) throws -> EditorBufferStore {
        if let suggestedName {
            return try insert(EditorDocument(baseline: EditorTextCodec.decode(Data())), displayName: suggestedName)
        }
        let existingNames = Set(buffers.map(\.displayName))
        var number = 1
        var name = "Untitled"
        while existingNames.contains(name) {
            number += 1
            name = "Untitled \(number)"
        }
        return try insert(EditorDocument(baseline: EditorTextCodec.decode(Data())), displayName: name)
    }

    func insertBrowserSnapshot(text: String) throws -> EditorBufferStore {
        guard !text.isEmpty, text.utf8.count <= NativeBrowserDOMEngine.maximumTextBytes else {
            throw NativeBrowserDOMEngineError.invalidText
        }
        let snapshot = try EditorTextCodec.decode(Data(text.utf8))
        return try insert(EditorDocument(baseline: snapshot), displayName: "Browser Snapshot.txt", isBrowserSnapshot: true)
    }

    @discardableResult
    func insert(_ document: EditorDocument, displayName: String, copyExport: EditedCopyExportStore? = nil,
                isBrowserSnapshot: Bool = false) throws -> EditorBufferStore {
        guard documentAdmission() else { throw EditorPaneError.editingSuspended }
        guard !isRetired else { throw EditorPaneError.closed }
        guard !isEditingSuspended, !isClosingBuffers, !isAdmittingSource,
              !isPublishingLanguageBindings else { throw EditorPaneError.editingSuspended }
        guard pendingClose == nil else { throw EditorPaneError.confirmationPending }
        if let source = document.source {
            guard source.windowID == windowID, source.paneID == paneID else { throw EditorPaneError.wrongOwner }
        }
        guard buffer(document.id) == nil else { throw EditorPaneError.duplicateDocument }
        guard buffers.count < Self.maximumBufferCount else { throw EditorPaneError.bufferLimit }
        guard !displayName.isEmpty, displayName.utf8.count <= Self.maximumDisplayNameBytes,
              !displayName.unicodeScalars.contains(where: { $0.value < 32 || (127...159).contains($0.value) }) else {
            throw EditorPaneError.invalidDisplayName
        }
        let reservation: ProjectResourceBudget.Reservation
        do { reservation = try budget.reserve([.init(.editorBuffer)], windowID: windowID) }
        catch { throw EditorPaneError.bufferLimit }
        let opened = EditorBufferStore(document: document, displayName: displayName, reservation: reservation,
                                       copyExport: copyExport, isBrowserSnapshot: isBrowserSnapshot)
        let generation = sourceGeneration
        let previousSelection = selectedBufferID
        let previousBuffers = buffers
        let previousBufferGenerations = previousBuffers.map(\.sourceGeneration)
        publishLanguageBindingsWillChange()
        guard documentAdmission(), !isRetired, !isEditingSuspended, !isClosingBuffers, !isAdmittingSource,
              pendingClose == nil, sourceGeneration == generation,
              selectedBufferID == previousSelection, buffers.count == previousBuffers.count,
              zip(buffers, previousBuffers).allSatisfy({ current, expected in current === expected }),
              zip(previousBuffers, previousBufferGenerations).allSatisfy({ buffer, generation in
                  !buffer.session.isClosed && buffer.sourceGeneration == generation
              }), buffer(document.id) == nil, buffers.count < Self.maximumBufferCount else {
            opened.session.dispose()
            publishLanguageBindingsDidChange()
            throw EditorPaneError.changedSinceConfirmation
        }
        buffers.append(opened)
        selectedBufferID = opened.id
        errorMessage = nil
        publishLanguageBindingsDidChange()
        return opened
    }

    /// Presentation may distinguish an admitted source from a detached copy
    /// even while a temporary editor suspension prevents starting another save.
    func isAdmittedSourceEditor(_ bufferID: UUID) -> Bool {
        guard let buffer = buffer(bufferID) else { return false }
        return sourceAdmissions[bufferID]?.matches(buffer) == true
    }

    func isSourceSaveEligible(_ bufferID: UUID) -> Bool {
        guard !isRetired, !isEditingSuspended, !isClosingBuffers, !isAdmittingSource,
              !isPublishingLanguageBindings,
              let buffer = buffer(bufferID) else { return false }
        return sourceAdmissions[bufferID]?.matches(buffer) == true
    }

    func enrollSourceSaveReconciliation(operation: ProjectFileWriteOperation, bufferID: UUID,
                                        ownerIsCurrent: @escaping () -> Bool) -> Bool {
        guard isSourceSaveEligible(bufferID), let buffer = buffer(bufferID),
              let admission = sourceAdmissions[bufferID], ownerIsCurrent() else { return false }
        return buffer.enrollSourceSaveReconciliation(operation: operation, admission: admission) { [weak self, weak buffer] in
            guard let self, let buffer else { return false }
            return self.buffer(bufferID) === buffer && self.isSourceSaveEligible(bufferID) && ownerIsCurrent()
        }
    }

    /// Publish a provisional, editing-paused candidate without granting source
    /// eligibility. Every observable setter is followed by owner revalidation;
    /// failed admission removes only this candidate and never renews its leaf.
    func insertSourceEditor(document: EditorDocument, displayName: String,
                            admission: ProjectSourceEditorAdmission,
                            ownerIsCurrent: () -> Bool) throws -> EditorBufferStore {
        guard documentAdmission() else { throw EditorPaneError.editingSuspended }
        guard !isRetired, !isEditingSuspended, !isClosingBuffers, !isAdmittingSource,
              !isPublishingLanguageBindings, pendingClose == nil, ownerIsCurrent(), let source = document.source,
              source.windowID == windowID, source.paneID == paneID,
              document.id == admission.documentID, !document.isModified,
              buffer(document.id) == nil else { throw EditorPaneError.stalePreview }
        guard buffers.count < Self.maximumBufferCount else { throw EditorPaneError.bufferLimit }
        guard !displayName.isEmpty, displayName.utf8.count <= Self.maximumDisplayNameBytes,
              !displayName.unicodeScalars.contains(where: { $0.value < 32 || (127...159).contains($0.value) }) else {
            throw EditorPaneError.invalidDisplayName
        }
        let reservation: ProjectResourceBudget.Reservation
        do { reservation = try budget.reserve([.init(.editorBuffer)], windowID: windowID) }
        catch { throw EditorPaneError.bufferLimit }
        let opened = EditorBufferStore(document: document, displayName: displayName, reservation: reservation)
        let generation = sourceGeneration, previousSelection = selectedBufferID
        isAdmittingSource = true
        defer { isAdmittingSource = false }
        opened.session.suspendEditing(true)
        func current() -> Bool {
            documentAdmission() && !isRetired && !isEditingSuspended && !isClosingBuffers && pendingClose == nil &&
            sourceGeneration == generation && ownerIsCurrent() && !opened.session.isClosed &&
            admission.validatePending(opened)
        }
        var bindingChangeBegan = false
        do {
            guard admission.claim(opened), current() else { throw EditorPaneError.stalePreview }
            publishLanguageBindingsWillChange()
            bindingChangeBegan = true
            guard current() else { throw EditorPaneError.stalePreview }
            buffers.append(opened)
            guard current() else { throw EditorPaneError.stalePreview }
            selectedBufferID = opened.id
            guard current() else { throw EditorPaneError.stalePreview }
            errorMessage = nil
            guard current() else { throw EditorPaneError.stalePreview }
            opened.session.suspendEditing(false)
            guard current(), admission.commit(opened), !isRetired, !isEditingSuspended,
                  sourceGeneration == generation, ownerIsCurrent() else { throw EditorPaneError.stalePreview }
            sourceAdmissions[opened.id] = admission
            bindingChangeBegan = false
            publishLanguageBindingsDidChange()
            return opened
        } catch {
            opened.session.dispose()
            sourceAdmissions.removeValue(forKey: opened.id)
            buffers.removeAll { $0 === opened }
            if selectedBufferID == opened.id {
                selectedBufferID = buffers.contains(where: { $0.id == previousSelection }) ? previousSelection : nil
            }
            if bindingChangeBegan { publishLanguageBindingsDidChange() }
            throw error
        }
    }

    @discardableResult
    func adoptCreatedFile(_ receipt: VerifiedCreatedFile, bufferID: UUID,
                          selection: ProjectSelectionContext, authorityEpoch: UUID,
                          ownerIsCurrent: @escaping () -> Bool) -> Bool {
        guard !isRetired, !isEditingSuspended, !isClosingBuffers, !isAdmittingSource,
              !isPublishingLanguageBindings,
              pendingClose == nil, selection.windowID == windowID,
              let candidate = buffer(bufferID), candidate.document.source == nil,
              ownerIsCurrent() else { return false }
        let generation = sourceGeneration, candidateGeneration = candidate.sourceGeneration
        isAdmittingSource = true
        defer { isAdmittingSource = false }
        let current = { [weak self, weak candidate] in
            guard let self, let candidate else { return false }
            return !self.isRetired && !self.isEditingSuspended && !self.isClosingBuffers &&
                self.pendingClose == nil && self.sourceGeneration == generation &&
                self.buffer(bufferID) === candidate && candidate.sourceGeneration == candidateGeneration &&
                !candidate.session.isClosed && candidate.sourceStatus == .suppliedBytes && ownerIsCurrent()
        }
        let changesSelectedBinding = selectedBufferID == bufferID
        if changesSelectedBinding {
            publishLanguageBindingsWillChange()
            guard current() else {
                publishLanguageBindingsDidChange()
                return false
            }
        }
        guard let admission = ProjectSourceEditorAdmission.adoptCreatedFile(receipt, into: candidate,
            selection: selection, paneID: paneID, authorityEpoch: authorityEpoch, ownerIsCurrent: current),
              current(), admission.matches(candidate) else {
            if changesSelectedBinding { publishLanguageBindingsDidChange() }
            return false
        }
        sourceAdmissions[bufferID] = admission
        if changesSelectedBinding { publishLanguageBindingsDidChange() }
        return true
    }

    func select(_ id: UUID, isOriginCurrent: () -> Bool = { true }) throws {
        guard isOriginCurrent(), !isRetired else { throw EditorPaneError.closed }
        guard !isEditingSuspended, !isClosingBuffers, !isAdmittingSource,
              !isPublishingLanguageBindings else { throw EditorPaneError.editingSuspended }
        guard buffer(id) != nil else { throw EditorPaneError.missingBuffer }
        guard selectedBufferID != id else { return }
        let generation = sourceGeneration
        let previousSelection = selectedBufferID
        let previousBuffers = buffers
        let previousBufferGenerations = previousBuffers.map(\.sourceGeneration)
        publishLanguageBindingsWillChange()
        guard isOriginCurrent(), !isRetired, !isEditingSuspended, !isClosingBuffers, !isAdmittingSource,
              sourceGeneration == generation, selectedBufferID == previousSelection,
              buffers.count == previousBuffers.count,
              zip(buffers, previousBuffers).allSatisfy({ current, expected in current === expected }),
              zip(previousBuffers, previousBufferGenerations).allSatisfy({ buffer, generation in
                  !buffer.session.isClosed && buffer.sourceGeneration == generation
              }), buffer(id) != nil else {
            publishLanguageBindingsDidChange()
            throw EditorPaneError.changedSinceConfirmation
        }
        selectedBufferID = id
        publishLanguageBindingsDidChange()
    }

    func move(_ id: UUID, to index: Int) throws {
        guard !isRetired else { throw EditorPaneError.closed }
        guard !isEditingSuspended, !isClosingBuffers,
              !isPublishingLanguageBindings else { throw EditorPaneError.editingSuspended }
        guard pendingClose == nil else { throw EditorPaneError.confirmationPending }
        guard let oldIndex = buffers.firstIndex(where: { $0.id == id }), buffers.indices.contains(index) else {
            throw EditorPaneError.missingBuffer
        }
        let retained = buffers.remove(at: oldIndex)
        buffers.insert(retained, at: index)
    }

    func requestClose(_ id: UUID) throws -> CloseResult {
        guard !isRetired else { throw EditorPaneError.closed }
        guard !isEditingSuspended, !isClosingBuffers,
              !isPublishingLanguageBindings else { throw EditorPaneError.editingSuspended }
        guard let opened = buffer(id) else { throw EditorPaneError.missingBuffer }
        if let pendingClose {
            guard pendingClose.documentID == id else { throw EditorPaneError.confirmationPending }
            return .confirmationRequired(pendingClose.id)
        }
        isClosingBuffers = true
        defer { isClosingBuffers = false }
        guard let intent = opened.session.prepareForClose() else { throw EditorPaneError.editingInProgress }
        let observation = observe(opened, intent: intent)
        guard opened.isModified else {
            try remove(opened, matching: observation)
            errorMessage = nil
            return .closed
        }
        pendingObservation = observation
        pendingClose = intent
        guard matches(opened, observation) else {
            pendingObservation = nil
            pendingClose = nil
            throw EditorPaneError.changedSinceConfirmation
        }
        errorMessage = nil
        return .confirmationRequired(intent.id)
    }

    @discardableResult
    func cancelClose(_ intentID: UUID) -> Bool {
        guard !isClosingBuffers, !isPublishingLanguageBindings,
              pendingClose?.id == intentID else { return false }
        isClosingBuffers = true
        defer { isClosingBuffers = false }
        pendingObservation = nil
        pendingClose = nil
        return true
    }

    /// Consume only the exact outstanding action. A late callback must not close
    /// a reopened tab or discard a newer revision, including edit-then-undo ABA.
    @discardableResult
    func confirmDiscard(_ intentID: UUID) -> Bool {
        guard !isRetired, !isEditingSuspended, !isClosingBuffers, !isPublishingLanguageBindings,
              let intent = pendingClose, intent.id == intentID,
              let observation = pendingObservation, observation.intent.id == intentID else { return false }
        isClosingBuffers = true
        defer { isClosingBuffers = false }
        pendingObservation = nil
        pendingClose = nil
        guard let opened = buffer(intent.documentID) else {
            errorMessage = EditorPaneError.changedSinceConfirmation.localizedDescription
            return false
        }
        do { try remove(opened, matching: observation) }
        catch {
            errorMessage = error.localizedDescription
            return false
        }
        errorMessage = nil
        return true
    }

    /// Recovery or revoked access detaches observations, not the user's edits.
    /// No read or write service is present and no permission is recreated.
    func detachSources() {
        guard !isRetired else { return }
        let publishesBindingChange = !isPublishingLanguageBindings
        if publishesBindingChange { publishLanguageBindingsWillChange() }
        sourceAdmissions.removeAll()
        sourceGeneration = UUID()
        pendingObservation = nil
        pendingClose = nil
        for opened in buffers { opened.detachSource() }
        if publishesBindingChange { publishLanguageBindingsDidChange() }
    }

    /// Called deliberately by a future owning-window lifecycle, never on a
    /// temporary SwiftUI disappearance. Dirty/composing tabs refuse retirement.
    @discardableResult
    func retireIfUnmodified() -> Bool {
        guard !isRetired else { return true }
        guard !isEditingSuspended, !isClosingBuffers else { return false }
        isClosingBuffers = true
        defer { isClosingBuffers = false }
        guard pendingClose == nil else {
            errorMessage = EditorPaneError.confirmationPending.localizedDescription
            return false
        }
        let targets = buffers
        let observations = targets.compactMap { opened in
            opened.session.prepareForClose().map { observe(opened, intent: $0) }
        }
        guard observations.count == targets.count else {
            errorMessage = EditorPaneError.editingInProgress.localizedDescription
            return false
        }
        guard !hasModifiedBuffers else {
            errorMessage = EditorPaneError.modifiedBuffers.localizedDescription
            return false
        }
        let priorHolds = targets.map { $0.session.isEditingSuspended }
        targets.forEach { $0.session.suspendEditing(true) }
        guard buffers.map(\.id) == targets.map(\.id),
              zip(targets, observations).allSatisfy({ opened, observation in
                  opened.session.prepareForClose() != nil && matches(opened, observation)
              }), !hasModifiedBuffers else {
            for (opened, held) in zip(targets, priorHolds) { restoreEditingHold(opened.session, prior: held) }
            errorMessage = EditorPaneError.changedSinceConfirmation.localizedDescription
            return false
        }
        let publishesBindingChange = !isPublishingLanguageBindings
        if publishesBindingChange { publishLanguageBindingsWillChange() }
        guard buffers.map(\.id) == targets.map(\.id),
              zip(targets, observations).allSatisfy({ opened, observation in
                  opened.session.prepareForClose() != nil && matches(opened, observation)
              }), !hasModifiedBuffers else {
            for (opened, held) in zip(targets, priorHolds) { restoreEditingHold(opened.session, prior: held) }
            errorMessage = EditorPaneError.changedSinceConfirmation.localizedDescription
            if publishesBindingChange { publishLanguageBindingsDidChange() }
            return false
        }
        targets.forEach { $0.session.dispose() }
        isRetired = true
        sourceAdmissions.removeAll()
        buffers.removeAll()
        selectedBufferID = nil
        errorMessage = nil
        if publishesBindingChange { publishLanguageBindingsDidChange() }
        return true
    }

    func suspendEditing(_ suspended: Bool) {
        guard !isRetired else { return }
        // Owner holds remain effective during AppKit callbacks. A nested
        // resume cannot release a hold while a transition is still publishing.
        guard suspended || (!isClosingBuffers && !isPublishingLanguageBindings) else { return }
        isEditingSuspended = suspended
        buffers.forEach { $0.session.suspendEditing(suspended) }
    }

    /// The window has already checked the complete affected snapshot and frozen
    /// every affected pane. Do not perform piecemeal confirmation here.
    func retireAfterWindowPreflight() {
        guard !isClosingBuffers, !isRetired else { return }
        isClosingBuffers = true
        defer { isClosingBuffers = false }
        let publishesBindingChange = !isPublishingLanguageBindings
        if publishesBindingChange { publishLanguageBindingsWillChange() }
        isRetired = true
        sourceAdmissions.removeAll()
        pendingObservation = nil
        pendingClose = nil
        buffers.forEach { $0.session.dispose() }
        buffers.removeAll()
        selectedBufferID = nil
        errorMessage = nil
        if publishesBindingChange { publishLanguageBindingsDidChange() }
    }

    private func buffer(_ id: UUID?) -> EditorBufferStore? {
        guard let id else { return nil }
        return buffers.first { $0.id == id }
    }

    private func observe(_ opened: EditorBufferStore, intent: EditorCloseIntent) -> CloseObservation {
        CloseObservation(intent: intent, paneGeneration: sourceGeneration, bufferGeneration: opened.sourceGeneration)
    }

    private func matches(_ opened: EditorBufferStore, _ observation: CloseObservation) -> Bool {
        !isRetired && buffer(opened.id) === opened && !opened.session.isClosed &&
            sourceGeneration == observation.paneGeneration && opened.sourceGeneration == observation.bufferGeneration &&
            opened.document.matches(observation.intent)
    }

    private func publishLanguageBindingsWillChange() {
        isPublishingLanguageBindings = true
        languageBindingsWillChange(paneID)
    }

    private func restoreEditingHold(_ session: NativeEditorSession, prior: Bool) {
        session.suspendEditing(prior || isEditingSuspended)
        // A new owner hold may arrive from the observable thaw callback while
        // the session refuses nested suspension. Reconcile after it returns.
        if isEditingSuspended { session.suspendEditing(true) }
    }

    private func publishLanguageBindingsDidChange() {
        defer { isPublishingLanguageBindings = false }
        languageBindingsDidChange(paneID)
    }

    /// Claim, freeze and recheck before any observed membership publication.
    /// Disposal precedes removal so callbacks cannot edit the retiring payload.
    private func remove(_ opened: EditorBufferStore, matching observation: CloseObservation) throws {
        let priorHold = opened.session.isEditingSuspended
        opened.session.suspendEditing(true)
        var committed = false
        var bindingChangeBegan = false
        defer {
            if !committed { restoreEditingHold(opened.session, prior: priorHold) }
            if bindingChangeBegan { publishLanguageBindingsDidChange() }
        }
        guard opened.session.prepareForClose() != nil else { throw EditorPaneError.editingInProgress }
        guard matches(opened, observation), let index = buffers.firstIndex(where: { $0 === opened }) else {
            throw EditorPaneError.changedSinceConfirmation
        }
        if selectedBufferID == opened.id {
            publishLanguageBindingsWillChange()
            bindingChangeBegan = true
            guard matches(opened, observation), buffers.indices.contains(index), buffers[index] === opened else {
                throw EditorPaneError.changedSinceConfirmation
            }
        }
        committed = true
        sourceAdmissions.removeValue(forKey: opened.id)
        opened.session.dispose()
        buffers.remove(at: index)
        if selectedBufferID == opened.id {
            selectedBufferID = buffers.isEmpty ? nil : buffers[min(index, buffers.count - 1)].id
        }
    }
}
