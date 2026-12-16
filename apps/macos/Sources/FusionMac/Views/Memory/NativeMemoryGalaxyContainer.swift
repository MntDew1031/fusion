import AppKit
import FusionCore
import SwiftUI
import UniformTypeIdentifiers

/// Live read authority is window-owned; the picker bookmark is shared with Vault.
struct NativeMemoryGalaxyContainer: View {
    @Environment(NativeQuitCoordinator.self) private var quitCoordinator
    let profileID: LocalProfileID
    let isActive: Bool
    let isPresentationCurrent: @MainActor () -> Bool
    let createFirstNote: @MainActor (NativeMemoryGalaxyBookmarks.Record) -> Void
    let openInVault: @MainActor (String, NativeMemoryGalaxyBookmarks.Record, @MainActor () -> Bool) async throws -> Void
    @State private var bookmarks: NativeMemoryGalaxyBookmarks
    @State private var session: NativeMemoryGalaxySession
    @State private var store: NativeMemoryGalaxyStore
    @State private var bookmarkObserver: UUID?
    @State private var activeRecord: NativeMemoryGalaxyBookmarks.Record?
    @State private var loadedBookmarkRevision: UInt64?
    @State private var requestedContentRevision: UInt64?
    @State private var isChoosingVault = false
    @State private var isMounted = false
    @State private var presentationID: UUID?
    @State private var revisionCheck: Task<Void, Never>?
    @State private var checkAfterLoad: UUID?
    @State private var isChangingSelection = false
    @State private var isOpeningNote = false
    @State private var selectionAttempt: UUID?
    @State private var registrationID: UUID?
    @State private var participantID = UUID()

    init(profileID: LocalProfileID, windowID: UUID, budget: ProjectResourceBudget,
         bookmarks: NativeMemoryGalaxyBookmarks = .shared,
         isActive: Bool = true, session: NativeMemoryGalaxySession? = nil, store: NativeMemoryGalaxyStore? = nil,
         isPresentationCurrent: @escaping @MainActor () -> Bool = { true },
         createFirstNote: @escaping @MainActor (NativeMemoryGalaxyBookmarks.Record) -> Void,
         openInVault: @escaping @MainActor (String, NativeMemoryGalaxyBookmarks.Record, @MainActor () -> Bool) async throws -> Void) {
        self.profileID = profileID
        self.isActive = isActive
        self.isPresentationCurrent = isPresentationCurrent
        self.createFirstNote = createFirstNote
        self.openInVault = openInVault
        let session = session ?? NativeMemoryGalaxySession(profileID: profileID, windowID: windowID, budget: budget)
        let store = store ?? NativeMemoryGalaxyStore(loader: session)
#if FUSION_VISUAL_QA_PROFILE
        // The window snapshot includes the Canvas graph; it cannot capture Metal frames.
        if ProcessInfo.processInfo.environment["FUSION_QA_78A_SCREEN"] == "memory-galaxy" {
            store.displayMode = .graph
        }
#endif
        _session = State(initialValue: session)
        _store = State(initialValue: store)
        _bookmarks = State(initialValue: bookmarks)
    }

    var body: some View {
        let pickerAttempt = selectionAttempt
        let presented = presentationID
        NativeMemoryGalaxyView(store: store, chooseVault: {
            guard isPresented(presented), !isChoosingVault, !isChangingSelection, !isOpeningNote, !session.isBusy else { return }
            selectionAttempt = bookmarks.beginIntent(profileID)
            isChoosingVault = true
        }, refresh: refresh, clear: forget, cancel: { if isPresented(presented) { store.cancelLoading() } },
           openNote: { openNote($0, reveal: false) }, revealNote: { openNote($0, reveal: true) },
           createFirstNote: canCreateFirstNote ? requestFirstNote : nil,
           opensNotesInVault: activeRecord?.version == 2,
           needsEditingPermission: activeRecord?.version == 1,
           canForget: bookmarks.hasSavedVault(profileID), isOpeningNote: isOpeningNote, isActive: isActive)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .disabled(!isActive || quitCoordinator.isQuitting || isChangingSelection)
        .overlay {
            if isChangingSelection {
                ProgressView("Updating local vault selection…")
                    .padding(16).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .background { NativeMemoryGalaxyWindowObserver(retire: retire).frame(width: 0, height: 0) }
        .fileImporter(isPresented: $isChoosingVault, allowedContentTypes: [.folder], allowsMultipleSelection: false,
            onCompletion: { pickerCompleted($0, attempt: pickerAttempt, presentation: presented) },
            onCancellation: { endPicker(pickerAttempt) })
        .fileDialogDefaultDirectory(bookmarks.pickerDirectory(profileID))
        .onAppear {
            guard !session.isRetired else { return }
            isMounted = true
            bookmarks.load(profileID)
            session.progressHandler = { [weak store] generation, value in store?.updateProgress(value, generation: generation) }
            if registrationID == nil {
                registrationID = quitCoordinator.register(id: participantID, owner: session,
                    refusalReason: {
                        (isChoosingVault || isChangingSelection || isOpeningNote)
                            ? "Finish the local Memory vault operation before quitting." : session.quitRefusalReason
                    }, prepare: {
                        guard !isChoosingVault && !isChangingSelection && !isOpeningNote else { return nil }
                        return session.makeQuitPreparation(onWillDrain: { store.clearSelection() })
                    })
            }
            if isActive { activate() }
        }
        .onChange(of: isActive) { _, active in
            if active { activate() } else { deactivate() }
        }
        .onChange(of: bookmarks.revisions[profileID]) { _, _ in
            restoreRemembered()
        }
        .onChange(of: bookmarks.contentRevisions[profileID]) { _, _ in
            _ = refreshForKnownChanges()
        }
        .onChange(of: store.phase) { _, phase in
            guard phase != .loading, let presentation = checkAfterLoad else { return }
            checkAfterLoad = nil
            if phase == .ready { checkRetainedSnapshot(presentation) }
        }
        .onDisappear(perform: retire)
    }

    private var bookmarkRevision: UInt64 { bookmarks.revisions[profileID] ?? 0 }
    private var contentRevision: UInt64? { bookmarks.contentRevisions[profileID] }

    private func isPresented(_ presentation: UUID?) -> Bool {
        presentation != nil && presentation == presentationID && isMounted && isPresentationCurrent() &&
            !session.isRetired && !quitCoordinator.isQuitting
    }

    private func activate() {
        guard isMounted, !session.isRetired, presentationID == nil else { return }
        let presentation = UUID()
        presentationID = presentation
        if loadedBookmarkRevision != bookmarkRevision {
            restoreRemembered()
        } else if !isChangingSelection, !refreshForKnownChanges() {
            if store.phase == .loading { checkAfterLoad = presentation }
            else { checkRetainedSnapshot(presentation) }
        }
    }

    private func deactivate() {
        presentationID = nil
        checkAfterLoad = nil
        endPicker(selectionAttempt)
        revisionCheck?.cancel()
    }

    private func endPicker(_ attempt: UUID?) {
        guard let attempt, selectionAttempt == attempt else { return }
        bookmarks.invalidateIntent(attempt, profile: profileID)
        selectionAttempt = nil
        isChoosingVault = false
    }

    private func pickerCompleted(_ result: Result<[URL], Error>, attempt: UUID?, presentation: UUID?) {
        guard let attempt, selectionAttempt == attempt else { return }
        let isCurrent = {
            isPresented(presentation) && selectionAttempt == attempt && bookmarks.isCurrentIntent(attempt, profile: profileID)
        }
        guard isCurrent(), case .success(let urls) = result else { endPicker(attempt); return }
        guard urls.count == 1, let url = urls.first else { endPicker(attempt); return }
        detachBookmarkObserver()
        session.invalidateSelection()
        store.clearSelection()
        isChangingSelection = true
        Task {
            defer { endPicker(attempt); finishChanging() }
            do {
                guard isCurrent() else { throw NativeMemoryGalaxyError.cancelled }
                try await session.select(url)
                guard isCurrent() else { throw NativeMemoryGalaxyError.cancelled }
                let record = try await bookmarks.rememberPickedFolder(url, profile: profileID, intent: attempt)
                try await session.validateSelection()
                try bookmarks.requireCurrent(record, profile: profileID)
                guard isCurrent() else { throw NativeMemoryGalaxyError.cancelled }
                try attachBookmarkObserver(record)
                activeRecord = record
                loadedBookmarkRevision = bookmarkRevision
                store.setVaultPath(record.path)
                beginScan()
            } catch {
                await session.clearSelection()
                guard isCurrent() else { loadedBookmarkRevision = nil; return }
                store.setUnavailable((error as? NativeMemoryGalaxyError) ?? .savedVaultUnavailable)
            }
        }
    }

    private func finishChanging() {
        isChangingSelection = false
        restoreRemembered()
    }

    private func restoreRemembered() {
        guard isPresented(presentationID), !isChangingSelection, loadedBookmarkRevision != bookmarkRevision else { return }
        loadedBookmarkRevision = bookmarkRevision
        detachBookmarkObserver()
        session.invalidateSelection()
        store.clearSelection()
        activeRecord = bookmarks.record(profileID)
        store.setVaultPath(activeRecord?.path)
        guard let record = activeRecord else {
            if bookmarks.isUnavailable(profileID) { store.setUnavailable(.savedVaultUnavailable) }
            return
        }
        isChangingSelection = true
        Task {
            defer { finishChanging() }
            do {
                let url = try await bookmarks.restoreURL(record, profile: profileID)
                // The bookmark version governs edit authority. Galaxy scans the same Markdown paths for both versions.
                try await session.select(url)
                try bookmarks.requireCurrent(record, profile: profileID)
                guard isMounted, !session.isRetired, !quitCoordinator.isQuitting else { await session.clearSelection(); return }
                try attachBookmarkObserver(record)
                beginScan()
            } catch {
                await session.clearSelection()
                guard isMounted, !session.isRetired,
                      (try? bookmarks.requireCurrent(record, profile: profileID)) != nil else { return }
                store.setUnavailable(.savedVaultUnavailable)
            }
        }
    }

    private func beginScan() {
        requestedContentRevision = contentRevision
        store.beginSelection()
    }

    private func refreshForKnownChanges() -> Bool {
        guard isMounted, !session.isRetired, !quitCoordinator.isQuitting, !isChangingSelection,
              store.hasSelection, isPresented(presentationID) || store.phase == .loading,
              let record = activeRecord, (try? bookmarks.requireCurrent(record, profile: profileID)) != nil,
              requestedContentRevision != contentRevision else { return false }
        requestedContentRevision = contentRevision
        store.refresh(afterWrite: true)
        return true
    }

    private func refresh() {
        guard isPresented(presentationID), store.phase != .loading, store.hasSelection,
              let record = activeRecord, (try? bookmarks.requireCurrent(record, profile: profileID)) != nil else { return }
        requestedContentRevision = contentRevision
        store.refresh()
    }

    private func checkRetainedSnapshot(_ presentation: UUID) {
        guard store.phase == .ready, let record = activeRecord else { return }
        let generation = store.selectionGeneration
        let preceding = revisionCheck
        revisionCheck = Task {
            await preceding?.value
            let isCurrent = {
                !Task.isCancelled && isPresented(presentation) && store.phase == .ready &&
                    store.selectionGeneration == generation &&
                    (try? bookmarks.requireCurrent(record, profile: profileID)) != nil
            }
            guard isCurrent(), !session.isBusy else { return }
            do {
                if try await session.retainedSnapshotChanged(), isCurrent() { refresh() }
            } catch NativeMemoryGalaxyError.cancelled {
                return
            } catch {
                guard isCurrent() else { return }
                let failure = (error as? NativeMemoryGalaxyError) ?? .unavailable
                switch failure {
                case .savedVaultUnavailable, .permissionLost, .unsafeRoot:
                    session.invalidateSelection()
                    store.setUnavailable(failure)
                default:
                    store.actionError = failure.message
                }
            }
        }
    }

    private var canCreateFirstNote: Bool {
        guard activeRecord?.version == 2, let result = store.result, result.noteCount == 0,
              result.layout == .fusion else { return false }
        return NativeMemoryVault.scopes.allSatisfy { scope in
            result.nodes.contains { $0.kind != .note && $0.path.utf8.elementsEqual(scope.utf8) }
        }
    }

    private func requestFirstNote() {
        guard isPresented(presentationID), !isChangingSelection,
              store.phase == .ready, canCreateFirstNote, let record = activeRecord,
              (try? bookmarks.requireCurrent(record, profile: profileID)) != nil else { return }
        createFirstNote(record)
    }

    private func detachBookmarkObserver() {
        if let bookmarkObserver { bookmarks.removeObserver(bookmarkObserver) }
        bookmarkObserver = nil
    }

    private func attachBookmarkObserver(_ record: NativeMemoryGalaxyBookmarks.Record) throws {
        detachBookmarkObserver()
        bookmarkObserver = try bookmarks.observe(record, owner: session) { [weak session, weak store] in
            session?.invalidateSelection()
            store?.clearSelection()
            store?.setVaultPath(nil)
            store?.actionError = nil
        }
    }

    private func retire() {
        guard isMounted || !session.isRetired else { return }
        detachBookmarkObserver()
        isMounted = false
        deactivate()
        session.progressHandler = nil
        session.retire()
        store.clearSelection()
        if let registrationID {
            self.registrationID = nil
            quitCoordinator.retainClosedWindow(id: participantID, registrationID: registrationID,
                owner: session) {
                    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                    while (isChangingSelection || isOpeningNote), ContinuousClock.now < deadline {
                        do { try await Task.sleep(for: .milliseconds(10)) } catch { return false }
                    }
                    guard !isChangingSelection && !isOpeningNote else { return false }
                    return await session.cleanup()
                }
        }
    }

    private func forget() {
        guard isPresented(presentationID), !isChangingSelection else { return }
        endPicker(selectionAttempt)
        bookmarks.forget(profileID)
        restoreRemembered()
    }

    private func openNote(_ path: String, reveal: Bool) {
        let presentation = presentationID
        guard isPresented(presentation), !isOpeningNote, !isChangingSelection,
              store.phase == .ready, let node = store.selectedNode, node.kind == .note,
              node.path.utf8.elementsEqual(path.utf8), let record = activeRecord else { return }
        let snapshot = store.result?.snapshotId, id = node.byteID
        let generation = store.selectionGeneration
        let isCurrent: @MainActor () -> Bool = {
            isPresented(presentation) && store.selectionGeneration == generation &&
                (try? bookmarks.requireCurrent(record, profile: profileID)) != nil &&
                store.phase == .ready && store.selectedNode?.byteID == id && store.result?.snapshotId == snapshot
        }
        isOpeningNote = true; store.actionError = nil
        Task {
            defer { isOpeningNote = false }
            do {
                let opened = try await NativeMemoryGalaxyNoteAction.perform(validate: {
                    try bookmarks.requireCurrent(record, profile: profileID)
                    let url = try await session.noteURL(relativePath: path)
                    try bookmarks.requireCurrent(record, profile: profileID)
                    return url
                }, isCurrent: isCurrent, handoff: { url in
                    if reveal { NSWorkspace.shared.activateFileViewerSelecting([url]); return true }
                    if record.version == 2, NativeMemoryGalaxySelection.supportsVaultNote(path) {
                        try await openInVault(path, record, isCurrent)
                        return true
                    }
                    // Ordinary Markdown and legacy read-only notes retain their external open behavior.
                    return NSWorkspace.shared.open(url)
                })
                if !opened, isCurrent() { store.actionError = "The default app could not open this note." }
            } catch {
                if isCurrent() {
                    store.actionError = "The note or vault changed. Refresh or choose the vault again."
                }
            }
        }
    }
}

/// Recheck live UI authority after the awaited filesystem validation, before either OS action.
@MainActor enum NativeMemoryGalaxyNoteAction {
    static func perform(validate: () async throws -> URL, isCurrent: () -> Bool,
                        handoff: (URL) async throws -> Bool) async throws -> Bool {
        let url = try await validate()
        guard !Task.isCancelled, isCurrent() else { throw NativeMemoryGalaxyError.cancelled }
        return try await handoff(url)
    }
}
