import AppKit
import FusionCore
import SwiftUI
import UniformTypeIdentifiers

/// Live read authority is window-owned; only a read-only bookmark is profile-owned.
struct NativeMemoryGalaxyContainer: View {
    @Environment(NativeQuitCoordinator.self) private var quitCoordinator
    let profileID: LocalProfileID
    let createFirstNote: @MainActor (NativeMemoryGalaxyBookmarks.Record) -> Void
    let openInVault: @MainActor (String, NativeMemoryGalaxyBookmarks.Record, @MainActor () -> Bool) async throws -> Void
    @State private var bookmarks: NativeMemoryGalaxyBookmarks
    @State private var session: NativeMemoryGalaxySession
    @State private var store: NativeMemoryGalaxyStore
    @State private var bookmarkObserver: UUID?
    @State private var activeRecord: NativeMemoryGalaxyBookmarks.Record?
    @State private var isChoosingVault = false
    @State private var isVisible = false
    @State private var isChangingSelection = false
    @State private var isOpeningNote = false
    @State private var reloadAfterChange = false
    @State private var selectionAttempt: UUID?
    @State private var registrationID: UUID?
    @State private var participantID = UUID()

    init(profileID: LocalProfileID, windowID: UUID, budget: ProjectResourceBudget,
         bookmarks: NativeMemoryGalaxyBookmarks = .shared,
         createFirstNote: @escaping @MainActor (NativeMemoryGalaxyBookmarks.Record) -> Void,
         openInVault: @escaping @MainActor (String, NativeMemoryGalaxyBookmarks.Record, @MainActor () -> Bool) async throws -> Void) {
        self.profileID = profileID
        self.createFirstNote = createFirstNote
        self.openInVault = openInVault
        let session = NativeMemoryGalaxySession(profileID: profileID, windowID: windowID, budget: budget)
        _session = State(initialValue: session)
        _store = State(initialValue: NativeMemoryGalaxyStore(loader: session))
        _bookmarks = State(initialValue: bookmarks)
    }

    var body: some View {
        NativeMemoryGalaxyView(store: store, chooseVault: {
            guard !quitCoordinator.isQuitting, !isChangingSelection, !session.isBusy else { return }
            selectionAttempt = bookmarks.beginIntent(profileID)
            isChoosingVault = true
        }, refresh: {
            guard !quitCoordinator.isQuitting else { return }
            store.refresh()
        }, clear: forget, cancel: { store.cancelLoading() },
           openNote: { openNote($0, reveal: false) }, revealNote: { openNote($0, reveal: true) },
           createFirstNote: activeRecord?.version == 2 ? requestFirstNote : nil,
           opensNotesInVault: activeRecord?.version == 2,
           canForget: bookmarks.hasSavedVault(profileID), isOpeningNote: isOpeningNote)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .disabled(quitCoordinator.isQuitting || isChangingSelection)
        .overlay {
            if isChangingSelection {
                ProgressView("Updating local vault selection…")
                    .padding(16).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .background { NativeMemoryGalaxyWindowObserver(retire: retire).frame(width: 0, height: 0) }
        .fileImporter(isPresented: $isChoosingVault, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            guard isVisible, !session.isRetired, !quitCoordinator.isQuitting,
                  let attempt = selectionAttempt, bookmarks.isCurrentIntent(attempt, profile: profileID) else { return }
            switch result {
            case .success(let urls):
                guard urls.count == 1, let url = urls.first else { store.setUnavailable(.unsafeRoot); return }
                detachBookmarkObserver()
                isChangingSelection = true
                store.clearSelection()
                Task {
                    defer { finishChanging() }
                    do {
                        try await session.select(url)
                        guard isVisible, !session.isRetired, selectionAttempt == attempt,
                              bookmarks.isCurrentIntent(attempt, profile: profileID), !quitCoordinator.isQuitting else {
                            await session.clearSelection(); return
                        }
                        let record = try await bookmarks.remember(url, profile: profileID, intent: attempt)
                        try await session.validateSelection()
                        try bookmarks.requireCurrent(record, profile: profileID)
                        guard isVisible, !session.isRetired, !quitCoordinator.isQuitting else {
                            await session.clearSelection(); return
                        }
                        activeRecord = record
                        try attachBookmarkObserver(record)
                        store.setVaultPath(record.path)
                        _ = store.beginSelection()
                    } catch {
                        await session.clearSelection()
                        guard isVisible, bookmarks.isCurrentIntent(attempt, profile: profileID) else { return }
                        store.setUnavailable((error as? NativeMemoryGalaxyError) ?? .savedVaultUnavailable)
                    }
                }
            case .failure:
                bookmarks.invalidateIntent(attempt, profile: profileID)
                selectionAttempt = nil
            }
        }
        .onAppear {
            guard !session.isRetired else { return }
            isVisible = true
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
            restoreRemembered()
        }
        .onChange(of: bookmarks.revisions[profileID]) { _, _ in
            if isChangingSelection { reloadAfterChange = true } else { restoreRemembered() }
        }
        .onChange(of: bookmarks.contentRevisions[profileID]) { _, _ in
            guard isVisible, !session.isRetired, !isChangingSelection,
                  let record = activeRecord, (try? bookmarks.requireCurrent(record, profile: profileID)) != nil else { return }
            store.refresh(afterWrite: true)
        }
        .onDisappear(perform: retire)
    }

    private func requestFirstNote() {
        guard isVisible, !session.isRetired, !isChangingSelection, !quitCoordinator.isQuitting,
              store.phase == .ready, store.result?.noteCount == 0, let record = activeRecord,
              record.version == 2, (try? bookmarks.requireCurrent(record, profile: profileID)) != nil else { return }
        createFirstNote(record)
    }

    private func finishChanging() {
        isChangingSelection = false
        if reloadAfterChange {
            reloadAfterChange = false
            if activeRecord?.id != bookmarks.record(profileID)?.id { restoreRemembered() }
        }
    }

    private func restoreRemembered() {
        guard isVisible, !session.isRetired, !quitCoordinator.isQuitting, !isChangingSelection else { return }
        detachBookmarkObserver()
        store.clearSelection()
        activeRecord = bookmarks.record(profileID)
        store.setVaultPath(activeRecord?.path)
        guard let record = activeRecord else {
            if bookmarks.isUnavailable(profileID) { store.setUnavailable(.savedVaultUnavailable) }
            Task { await session.clearSelection() }
            return
        }
        isChangingSelection = true
        Task {
            defer { finishChanging() }
            do {
                let url = try await bookmarks.restoreURL(record, profile: profileID)
                try await session.select(url, vaultTypes: record.version == 2)
                try bookmarks.requireCurrent(record, profile: profileID)
                guard isVisible, !session.isRetired, !quitCoordinator.isQuitting else { await session.clearSelection(); return }
                try attachBookmarkObserver(record)
                _ = store.beginSelection()
            } catch {
                await session.clearSelection()
                guard isVisible, (try? bookmarks.requireCurrent(record, profile: profileID)) != nil else { return }
                store.setUnavailable(.savedVaultUnavailable)
            }
        }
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
        detachBookmarkObserver()
        isVisible = false
        if let selectionAttempt { bookmarks.invalidateIntent(selectionAttempt, profile: profileID) }
        selectionAttempt = nil; isChoosingVault = false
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
        guard !quitCoordinator.isQuitting else { return }
        bookmarks.forget(profileID)
        selectionAttempt = nil; activeRecord = nil
        store.clearSelection(); store.setVaultPath(nil)
        isChangingSelection = true
        Task { await session.clearSelection(); finishChanging() }
    }

    private func openNote(_ path: String, reveal: Bool) {
        guard !quitCoordinator.isQuitting, !isOpeningNote, !isChangingSelection,
              store.phase == .ready, let node = store.selectedNode, node.kind == .note,
              node.path.utf8.elementsEqual(path.utf8), let record = activeRecord else { return }
        let snapshot = store.result?.snapshotId, id = node.byteID
        let isCurrent: @MainActor () -> Bool = {
            isVisible && !session.isRetired && !quitCoordinator.isQuitting &&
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
                    if record.version == 2 {
                        try await openInVault(path, record, isCurrent)
                        return true
                    }
                    // A legacy read-only selection keeps its existing external open behavior.
                    return NSWorkspace.shared.open(url)
                })
                try bookmarks.requireCurrent(record, profile: profileID)
                if !opened { store.actionError = "The default app could not open this note." }
            } catch {
                if (try? bookmarks.requireCurrent(record, profile: profileID)) != nil {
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
