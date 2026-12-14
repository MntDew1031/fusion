import Foundation
import FusionCore
import Observation

struct WorkspaceSavedDraftWindowOffer: Equatable, Sendable {
    let sceneID: UUID
    let revision: UInt64
    let composerDraftCount: Int
    let editorDraftCount: Int
}

struct WorkspaceSavedDraftDiscardConfirmation: Equatable, Sendable {
    let id: UUID
    let offer: WorkspaceSavedDraftWindowOffer
    fileprivate let ownerID: LocalProfileID
    fileprivate let requesterSceneID: UUID
    fileprivate let requesterLeaseID: UUID
}

/// Presentation metadata only. Scene leases cannot authorize files or executions.
@MainActor @Observable
final class WorkspacePresentationCoordinator {
    let ownerID: LocalProfileID
    private(set) var notice: String?
    private(set) var recoveryNotice: String?
    private(set) var savedDraftWindowOffer: WorkspaceSavedDraftWindowOffer?
    var savedDraftWindowID: UUID? { savedDraftWindowOffer?.sceneID }
    private(set) var isReadOnly = false
    private(set) var isSavingDisabled = false
    private(set) var isSaving = false
    private(set) var isDiscardingSavedDraft = false
    var canContinueWithoutSaving: Bool { notice != nil && !isReadOnly && !isSaving && !hasUnsavedDrafts }
    @ObservationIgnored private let storage: any WorkspacePresentationStoring
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var persisted: WorkspacePresentationDocument?
    @ObservationIgnored private var scenes: [UUID: WorkspaceScenePresentation] = [:]
    @ObservationIgnored private var composerAttachments: [UUID: Data] = [:]
    @ObservationIgnored private var projectLayouts: [ProjectGrantID: WorkspaceLayout] = [:]
    @ObservationIgnored private var sceneRecency: [UUID] = []
    @ObservationIgnored private var unrecordedScenes: Set<UUID> = []
    @ObservationIgnored private var unrecordedDraftScenes: Set<UUID> = []
    @ObservationIgnored private var durableScenes: [UUID: WorkspaceScenePresentation] = [:]
    @ObservationIgnored private var preferredSceneID: UUID?
    @ObservationIgnored private var leases: [UUID: UUID] = [:]
    @ObservationIgnored private var hasClaimedWindow = false
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var savedGeneration: UInt64 = 0
    @ObservationIgnored private var saveTask: Task<Bool, Never>?
    @ObservationIgnored private var pendingDiscard: PendingSavedDraftDiscard?
    @ObservationIgnored private var discardDurabilityDebt: DiscardDurabilityDebt?

    /// Nil means draft recovery was not verified; deletion must stay disabled.
    var protectedChatThreadIDsForCleanup: Set<UUID>? {
        guard loaded, !isReadOnly, !isSavingDisabled, unrecordedDraftScenes.isEmpty else { return nil }
        return Set(scenes.values.flatMap { $0.composerDrafts.compactMap(\.threadID) })
    }

    private struct DiscardDurabilityDebt {
        let original: WorkspacePresentationDocument?
        var knownCurrent: WorkspacePresentationDocument
        var attemptedRestoration: WorkspacePresentationDocument?
    }

    private final class PendingSavedDraftDiscard {
        let confirmation: WorkspaceSavedDraftDiscardConfirmation
        let original: WorkspaceScenePresentation
        var succeeded = false
        init(confirmation: WorkspaceSavedDraftDiscardConfirmation, original: WorkspaceScenePresentation) {
            self.confirmation = confirmation; self.original = original
        }
    }
    init(ownerID: LocalProfileID, storage: any WorkspacePresentationStoring) {
        self.ownerID = ownerID
        self.storage = storage
    }

    func load() async {
        if let loadTask { await loadTask.value; return }
        guard !loaded else { return }
        let task = Task { [self] in await loadOnce(); loaded = true; loadTask = nil }
        loadTask = task
        await task.value
    }

    private func loadOnce() async {
        do {
            let startup = try await storage.loadForStartup(ownerID: ownerID)
            let document = startup.document
            guard document == nil || document?.profileID == ownerID else {
                throw WorkspacePresentationCoordinatorError.ownerMismatch
            }
            persisted = document
            scenes = Dictionary(uniqueKeysWithValues: (document?.scenes ?? []).map { ($0.sceneID, $0) })
            if let ids = document?.attachmentSnapshotIDs, !ids.isEmpty {
                composerAttachments = (try? await storage.loadComposerAttachments(snapshotIDs: ids)) ?? [:]
            }
            projectLayouts = document?.projectLayouts ?? [:]
            durableScenes = scenes
            if startup.recovered {
                recoveryNotice = (document?.scenes.isEmpty ?? true)
                    ? "Fusion restored the default window arrangement."
                    : "Fusion restored the default window arrangement. Your recovered drafts are available in the workspace."
            } else if startup.recoveryUnavailable {
                isReadOnly = true
                notice = "Your saved workspace is open. Fusion could not verify the draft recovery copy and has paused saving."
            }
            sceneRecency = document?.scenes.map(\.sceneID) ?? []
            preferredSceneID = document?.preferredSceneID
            refreshSavedDraftWindow()
        } catch {
            isReadOnly = true
            notice = "Your saved window layouts could not be opened. This session will not replace them."
        }
    }

    func claim(sceneID requested: UUID?) -> WorkspacePresentationSession {
        precondition(loaded, "Load presentation metadata before creating a workspace")
        let candidate: UUID?
        if !hasClaimedWindow, recoveryNotice != nil, requested.map({ scenes[$0] == nil }) ?? true {
            candidate = preferredSceneID
        } else {
            candidate = requested ?? (!hasClaimedWindow ? preferredSceneID : nil)
        }
        hasClaimedWindow = true
        let id: UUID
        if let candidate, leases[candidate] == nil,
           pendingDiscard?.original.sceneID != candidate { id = candidate }
        else { id = UUID() }
        let lease = UUID()
        leases[id] = lease
        refreshSavedDraftWindow()
        return WorkspacePresentationSession(sceneID: id, leaseID: lease,
            initialPresentation: scenes[id], coordinator: self)
    }

    fileprivate func update(sceneID: UUID, leaseID: UUID, layout: WorkspaceLayout,
                            chatSelections: [WorkspaceChatSelection],
                            composerDrafts: [WorkspaceComposerDraft]? = nil,
                            attachmentSnapshots: [UUID: Data] = [:],
                            retainedEditorDrafts: [WorkspaceRetainedEditorDraft]? = nil,
                            projectSelection: WorkspaceProjectSelection? = nil,
                            hasUnrecordedDrafts: Bool = false, rememberProjectLayout: Bool = false) {
        guard loaded, leases[sceneID] == leaseID else { return }
        let previous = scenes[sceneID]
        let drafts = composerDrafts ?? previous?.composerDrafts ?? []
        let editors = retainedEditorDrafts ?? previous?.retainedEditorDrafts ?? []
        let durable = durableScenes[sceneID]
        let draftsChanged = drafts != (durable?.composerDrafts ?? []) || editors != (durable?.retainedEditorDrafts ?? [])
        if hasUnrecordedDrafts { unrecordedDraftScenes.insert(sceneID) }
        else { unrecordedDraftScenes.remove(sceneID) }
        guard !isReadOnly else {
            if draftsChanged { unrecordedDraftScenes.insert(sceneID) }
            return
        }
        var remembered = projectLayouts
        if rememberProjectLayout, case let .remembered(grantID, _) = projectSelection,
           previous?.layout.projectArrangement != layout.projectArrangement || previous?.projectSelection != projectSelection,
           remembered[grantID] != nil || remembered.count < WorkspacePresentationDocument.maximumProjectLayouts {
            remembered[grantID] = layout.projectArrangement
        }
        guard previous?.layout != layout || previous?.chatSelections != chatSelections ||
                previous?.composerDrafts != drafts || previous?.retainedEditorDrafts != editors || previous?.projectSelection != projectSelection ||
                preferredSceneID != sceneID || remembered != projectLayouts else {
            unrecordedScenes.remove(sceneID)
            if unrecordedScenes.isEmpty, generation == savedGeneration, discardDurabilityDebt == nil, !isSavingDisabled { notice = nil }
            return
        }
        do {
            let revision = try next(previous?.revision ?? 0)
            let scene = try WorkspaceScenePresentation(sceneID: sceneID, revision: revision,
                layout: layout, chatSelections: chatSelections, composerDrafts: drafts, retainedEditorDrafts: editors,
                projectSelection: projectSelection,
                editorRecoveryReserved: previous?.editorRecoveryReserved ?? false,
                editorRecoveryReference: previous?.editorRecoveryReference)
            var updated = scenes
            updated[sceneID] = scene
            var recency = sceneRecency.filter { $0 != sceneID } + [sceneID]
            while updated.count > WorkspacePresentationDocument.maximumScenes {
                guard let retired = recency.first(where: { leases[$0] == nil && updated[$0]?.composerDrafts.isEmpty == true && updated[$0]?.retainedEditorDrafts.isEmpty == true }) else {
                    throw WorkspacePresentationCoordinatorError.tooManyLiveScenes
                }
                updated.removeValue(forKey: retired)
                recency.removeAll { $0 == retired }
            }
            // Validate the complete catalog, including cross-window pane identities.
            _ = try WorkspacePresentationDocument(profileID: ownerID, revision: 1,
                preferredSceneID: sceneID, scenes: ordered(updated, recency: recency), projectLayouts: remembered).encoded()
            let newGeneration = try next(generation)
            scenes = updated
            for id in drafts.compactMap(\.attachmentSnapshotID) {
                if let bytes = attachmentSnapshots[id] { composerAttachments[id] = bytes }
            }
            projectLayouts = remembered
            sceneRecency = recency
            unrecordedScenes.remove(sceneID)
            if !hasUnrecordedDrafts { unrecordedDraftScenes.remove(sceneID) }
            preferredSceneID = sceneID
            generation = newGeneration
            queueSave()
        } catch {
            unrecordedScenes.insert(sceneID)
            if draftsChanged { unrecordedDraftScenes.insert(sceneID) }
            notice = "Fusion could not save the window layout and drafts. Your current text is retained. Retry saving before closing."
        }
    }

    fileprivate func attachmentSnapshot(_ id: UUID, sceneID: UUID, leaseID: UUID) -> Data? {
        guard leases[sceneID] == leaseID,
              scenes[sceneID]?.composerDrafts.contains(where: { $0.attachmentSnapshotID == id }) == true else { return nil }
        return composerAttachments[id]
    }

    fileprivate func projectLayout(_ grantID: ProjectGrantID, sceneID: UUID, leaseID: UUID) -> WorkspaceLayout? {
        guard loaded, leases[sceneID] == leaseID else { return nil }
        return projectLayouts[grantID]
    }

    fileprivate func release(sceneID: UUID, leaseID: UUID) {
        guard leases[sceneID] == leaseID else { return }
        leases.removeValue(forKey: sceneID)
        refreshSavedDraftWindow()
    }

    private func refreshSavedDraftWindow() {
        let next = sceneRecency.reversed().first { id in
            guard leases[id] == nil, let scene = durableScenes[id] else { return false }
            return !scene.composerDrafts.isEmpty || !scene.retainedEditorDrafts.isEmpty
        }
        let offer = next.flatMap { id -> WorkspaceSavedDraftWindowOffer? in
            guard let scene = durableScenes[id] else { return nil }
            return WorkspaceSavedDraftWindowOffer(sceneID: id, revision: scene.revision,
                composerDraftCount: scene.composerDrafts.count, editorDraftCount: scene.retainedEditorDrafts.count)
        }
        if savedDraftWindowOffer != offer { savedDraftWindowOffer = offer }
    }

    fileprivate func ownsSession(sceneID: UUID, leaseID: UUID) -> Bool {
        loaded && leases[sceneID] == leaseID
    }

    fileprivate func discardSavedDraftWindow(_ confirmation: WorkspaceSavedDraftDiscardConfirmation) async -> Bool {
        guard !Task.isCancelled, !isReadOnly, !isSavingDisabled, pendingDiscard == nil, discardDurabilityDebt == nil,
              confirmation.ownerID == ownerID,
              ownsSession(sceneID: confirmation.requesterSceneID, leaseID: confirmation.requesterLeaseID),
              let original = durableScenes[confirmation.offer.sceneID],
              original.revision == confirmation.offer.revision,
              leases[original.sceneID] == nil, scenes[original.sceneID] == original,
              !original.composerDrafts.isEmpty || !original.retainedEditorDrafts.isEmpty else { return false }
        let request = PendingSavedDraftDiscard(confirmation: confirmation, original: original)
        pendingDiscard = request
        isDiscardingSavedDraft = true
        defer {
            if pendingDiscard === request { pendingDiscard = nil }
            isDiscardingSavedDraft = false
        }
        queueSave()
        guard let task = saveTask else { return false }
        _ = await task.value
        return request.succeeded
    }

    private func discardIsCurrent(_ request: PendingSavedDraftDiscard) -> Bool {
        let confirmation = request.confirmation
        return ownsSession(sceneID: confirmation.requesterSceneID, leaseID: confirmation.requesterLeaseID) &&
            leases[request.original.sceneID] == nil && scenes[request.original.sceneID] == request.original &&
            durableScenes[request.original.sceneID] == request.original
    }

    private func clearingDrafts(in original: WorkspaceScenePresentation) throws -> WorkspaceScenePresentation {
        try WorkspaceScenePresentation(sceneID: original.sceneID, revision: next(original.revision),
            layout: original.layout, chatSelections: original.chatSelections,
            composerDrafts: [], retainedEditorDrafts: [], projectSelection: original.projectSelection,
            editorRecoveryReserved: original.editorRecoveryReserved, editorRecoveryReference: original.editorRecoveryReference)
    }

    fileprivate func recordUnboundDraft(sceneID: UUID, leaseID: UUID, hasText: Bool) {
        guard loaded, leases[sceneID] == leaseID else { return }
        if hasText { unrecordedDraftScenes.insert(sceneID) }
        else { unrecordedDraftScenes.remove(sceneID) }
    }

    func flush() async -> Bool {
        if isReadOnly || isSavingDisabled { return !hasUnsavedDrafts }
        guard unrecordedScenes.isEmpty, unrecordedDraftScenes.isEmpty else { return false }
        while generation != savedGeneration || pendingDiscard != nil || discardDurabilityDebt != nil {
            queueSave()
            guard let task = saveTask else { return false }
            if !(await task.value) { return isSavingDisabled && !hasUnsavedDrafts }
            if isSavingDisabled { return !hasUnsavedDrafts }
            guard unrecordedScenes.isEmpty else { return false }
        }
        return unrecordedScenes.isEmpty && !hasUnsavedDrafts
    }

    private var hasUnsavedDrafts: Bool {
        discardDurabilityDebt != nil || !unrecordedDraftScenes.isEmpty || Set(scenes.keys).union(durableScenes.keys).contains {
            (scenes[$0]?.composerDrafts ?? []) != (durableScenes[$0]?.composerDrafts ?? []) ||
                (scenes[$0]?.retainedEditorDrafts ?? []) != (durableScenes[$0]?.retainedEditorDrafts ?? [])
        }
    }

    func retrySave() async -> Bool {
        guard !isReadOnly else { return false }
        requestRetrySave()
        return await flush()
    }

    /// Admit the user action synchronously, before a later opt-out can occur.
    func requestRetrySave() {
        guard !isReadOnly else { return }
        isSavingDisabled = false
        guard unrecordedScenes.isEmpty else { return }
        if generation == savedGeneration, discardDurabilityDebt == nil { notice = nil }
        else { queueSave() }
    }

    /// Explicit user choice after a write failure; existing disk data is retained.
    func continueWithoutSaving() {
        guard canContinueWithoutSaving else { return }
        isSavingDisabled = true
        notice = "Window layouts are not being saved for this session. Your previous saved layouts are retained."
    }

    private func queueSave() {
        guard !isReadOnly, !isSavingDisabled, saveTask == nil,
              generation != savedGeneration || pendingDiscard != nil || discardDurabilityDebt != nil else { return }
        isSaving = true
        saveTask = Task { [self] in
            let success = await writePending()
            saveTask = nil
            isSaving = false
            return success
        }
    }

    private func writePending() async -> Bool {
        while (generation != savedGeneration || pendingDiscard != nil || discardDurabilityDebt != nil), !isSavingDisabled {
            if discardDurabilityDebt != nil {
                guard await restoreDiscardDurabilityDebt() else {
                    pendingDiscard = nil
                    notice = "Fusion could not save the window layouts and drafts. Your current text is retained. Retry saving before closing."
                    return false
                }
                if generation == savedGeneration, pendingDiscard == nil {
                    if !isSavingDisabled, unrecordedScenes.isEmpty { notice = nil }
                    return true
                }
            }
            if let request = pendingDiscard, !discardIsCurrent(request) {
                pendingDiscard = nil
                if generation == savedGeneration { return false }
            }
            let capturedGeneration = generation
            let prior = persisted
            let discard = pendingDiscard
            do {
                var replacementScenes = scenes
                if let discard {
                    // Reserve the unleased scene while storage is suspended. Its
                    // draft arrays remain published until verified replacement.
                    replacementScenes[discard.original.sceneID] = try clearingDrafts(in: discard.original)
                }
                let document = try WorkspacePresentationDocument(profileID: ownerID,
                    revision: next(prior?.revision ?? 0), preferredSceneID: preferredSceneID,
                    scenes: ordered(replacementScenes), projectLayouts: projectLayouts)
                do {
                    guard try await replace(document, expecting: prior) else {
                        throw WorkspacePresentationCoordinatorError.changedOnDisk
                    }
                } catch {
                    // A rename can succeed before sync/readback fails. An exact
                    // readback permits rebasing a retry, not acknowledging durability.
                    if discard != nil {
                        // Record uncertainty before readback: readback itself may
                        // fail after the primary already lost its draft arrays.
                        discardDurabilityDebt = DiscardDurabilityDebt(original: prior, knownCurrent: document, attemptedRestoration: nil)
                        _ = await restoreDiscardDurabilityDebt()
                    } else if let actual = try? await storage.load(), actual == document {
                        persisted = document
                    }
                    throw error
                }
                persisted = document
                durableScenes = Dictionary(uniqueKeysWithValues: document.scenes.map { ($0.sceneID, $0) })
                if let discard {
                    scenes[discard.original.sceneID] = replacementScenes[discard.original.sceneID]
                    discard.succeeded = true
                    pendingDiscard = nil
                }
                let usedAttachments = Set(scenes.values.flatMap { $0.composerDrafts.compactMap(\.attachmentSnapshotID) })
                composerAttachments = composerAttachments.filter { usedAttachments.contains($0.key) }
                discardDurabilityDebt = nil
                refreshSavedDraftWindow()
                savedGeneration = capturedGeneration
                if !isSavingDisabled, unrecordedScenes.isEmpty { notice = nil }
            } catch {
                pendingDiscard = nil
                notice = "Fusion could not save the window layouts and drafts. Your current text is retained. Retry saving before closing."
                return false
            }
        }
        return true
    }

    private func restoreDiscardDurabilityDebt() async -> Bool {
        guard var debt = discardDurabilityDebt else { return true }
        do {
            let actual = try await storage.load()
            if actual == debt.original {
                // This exact document was already durable before the attempt.
                persisted = actual
                discardDurabilityDebt = nil
                return true
            }
            guard let actual,
                  actual == debt.knownCurrent || actual == debt.attemptedRestoration else {
                // Never adopt an unrelated writer's document as discard authority.
                return false
            }
            persisted = actual
            let capturedGeneration = generation
            let retained = try WorkspacePresentationDocument(profileID: ownerID,
                revision: next(actual.revision), preferredSceneID: preferredSceneID,
                scenes: ordered(scenes), projectLayouts: projectLayouts)
            // Bound evidence to the original plus this known CAS base and one
            // restoration candidate, even across repeated uncertain repairs.
            debt.knownCurrent = actual
            debt.attemptedRestoration = retained
            discardDurabilityDebt = debt
            guard try await replace(retained, expecting: actual) else { return false }
            persisted = retained
            durableScenes = Dictionary(uniqueKeysWithValues: retained.scenes.map { ($0.sceneID, $0) })
            savedGeneration = capturedGeneration
            discardDurabilityDebt = nil
            refreshSavedDraftWindow()
            return true
        } catch {
            // Keep original drafts reopenable and non-waivable independently of
            // the ordinary layout generation until a verified retry repairs them.
            return false
        }
    }

    private func replace(_ document: WorkspacePresentationDocument,
                         expecting prior: WorkspacePresentationDocument?) async throws -> Bool {
        let added = document.attachmentSnapshotIDs.subtracting(prior?.attachmentSnapshotIDs ?? [])
        return try await storage.replace(document, expecting: prior,
            composerAttachments: composerAttachments.filter { added.contains($0.key) })
    }

    private func ordered(_ records: [UUID: WorkspaceScenePresentation], recency: [UUID]? = nil) -> [WorkspaceScenePresentation] {
        (recency ?? sceneRecency).compactMap { records[$0] }
    }

    private func next(_ value: UInt64) throws -> UInt64 {
        guard value < UInt64.max else { throw WorkspacePresentationCoordinatorError.revisionOverflow }
        return value + 1
    }
}

private enum WorkspacePresentationCoordinatorError: Error {
    case ownerMismatch, changedOnDisk, revisionOverflow, tooManyLiveScenes
}

@MainActor @Observable
final class WorkspacePresentationSession {
    let sceneID: UUID
    let initialPresentation: WorkspaceScenePresentation?
    private let leaseID: UUID
    private let coordinator: WorkspacePresentationCoordinator
    private var dismissedSavedDraftOffer: WorkspaceSavedDraftWindowOffer?

    fileprivate init(sceneID: UUID, leaseID: UUID, initialPresentation: WorkspaceScenePresentation?,
                     coordinator: WorkspacePresentationCoordinator) {
        self.sceneID = sceneID
        self.leaseID = leaseID
        self.initialPresentation = initialPresentation
        self.coordinator = coordinator
    }

    var notice: String? { coordinator.notice ?? coordinator.recoveryNotice }
    var ownerID: LocalProfileID { coordinator.ownerID }
    var protectedChatThreadIDsForCleanup: Set<UUID>? { coordinator.protectedChatThreadIDsForCleanup }
    var canRetrySave: Bool { !coordinator.isReadOnly && (coordinator.notice != nil || coordinator.recoveryNotice == nil) }
    var isSavingDisabled: Bool { coordinator.isSavingDisabled }
    var canRetireKeptCopies: Bool { !coordinator.isReadOnly && !coordinator.isSavingDisabled }
    var savedDraftWindowOffer: WorkspaceSavedDraftWindowOffer? {
        guard coordinator.ownsSession(sceneID: sceneID, leaseID: leaseID),
              let offer = coordinator.savedDraftWindowOffer, offer != dismissedSavedDraftOffer else { return nil }
        return offer
    }
    var savedDraftWindowID: UUID? { savedDraftWindowOffer?.sceneID }
    var isDiscardingSavedDraft: Bool { coordinator.isDiscardingSavedDraft }
    func dismissSavedDraftWindow(_ displayedOffer: WorkspaceSavedDraftWindowOffer? = nil) {
        guard let current = savedDraftWindowOffer, displayedOffer == nil || displayedOffer == current else { return }
        dismissedSavedDraftOffer = current
    }
    func makeSavedDraftDiscardConfirmation(_ displayedOffer: WorkspaceSavedDraftWindowOffer? = nil) -> WorkspaceSavedDraftDiscardConfirmation? {
        guard !isDiscardingSavedDraft, let offer = savedDraftWindowOffer,
              displayedOffer == nil || displayedOffer == offer,
              !coordinator.isReadOnly, !coordinator.isSavingDisabled else { return nil }
        return WorkspaceSavedDraftDiscardConfirmation(id: UUID(), offer: offer, ownerID: ownerID,
            requesterSceneID: sceneID, requesterLeaseID: leaseID)
    }
    func discardSavedDraftWindow(_ confirmation: WorkspaceSavedDraftDiscardConfirmation) async -> Bool {
        guard confirmation.requesterSceneID == sceneID, confirmation.requesterLeaseID == leaseID,
              savedDraftWindowOffer == confirmation.offer else { return false }
        return await coordinator.discardSavedDraftWindow(confirmation)
    }
    var canContinueWithoutSaving: Bool { coordinator.canContinueWithoutSaving }
    func update(layout: WorkspaceLayout, chatSelections: [WorkspaceChatSelection],
                composerDrafts: [WorkspaceComposerDraft]? = nil,
                attachmentSnapshots: [UUID: Data] = [:],
                retainedEditorDrafts: [WorkspaceRetainedEditorDraft]? = nil,
                projectSelection: WorkspaceProjectSelection? = nil, hasUnrecordedDrafts: Bool = false,
                rememberProjectLayout: Bool = false) {
        coordinator.update(sceneID: sceneID, leaseID: leaseID, layout: layout,
                           chatSelections: chatSelections, composerDrafts: composerDrafts,
                           attachmentSnapshots: attachmentSnapshots, retainedEditorDrafts: retainedEditorDrafts,
                           projectSelection: projectSelection,
                           hasUnrecordedDrafts: hasUnrecordedDrafts, rememberProjectLayout: rememberProjectLayout)
    }
    func attachmentSnapshot(_ id: UUID) -> Data? {
        coordinator.attachmentSnapshot(id, sceneID: sceneID, leaseID: leaseID)
    }
    func projectLayout(_ grantID: ProjectGrantID) -> WorkspaceLayout? {
        coordinator.projectLayout(grantID, sceneID: sceneID, leaseID: leaseID)
    }
    func flush() async -> Bool { await coordinator.flush() }
    func recordUnboundDraft(hasText: Bool) {
        coordinator.recordUnboundDraft(sceneID: sceneID, leaseID: leaseID, hasText: hasText)
    }
    func retrySave() async -> Bool { await coordinator.retrySave() }
    func requestRetrySave() { coordinator.requestRetrySave() }
    func continueWithoutSaving() { coordinator.continueWithoutSaving() }
    func release() { coordinator.release(sceneID: sceneID, leaseID: leaseID) }
}

/// Explicit fixture storage; production uses the bounded private file adapter.
actor WorkspacePresentationMemoryStorage: WorkspacePresentationStoring {
    private var document: WorkspacePresentationDocument?
    init(_ document: WorkspacePresentationDocument? = nil) { self.document = document }
    func load() -> WorkspacePresentationDocument? { document }
    func replace(_ replacement: WorkspacePresentationDocument, expecting prior: WorkspacePresentationDocument?) -> Bool {
        guard document == prior else { return false }
        document = replacement
        return true
    }
}
