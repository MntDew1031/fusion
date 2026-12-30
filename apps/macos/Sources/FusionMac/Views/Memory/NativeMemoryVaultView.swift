import AppKit
import FusionCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable final class NativeMemoryVaultEditorState {
    var selectedPath: String?
    var savedText = ""
    var editorText = ""
    var expectedHash: String?
    var expectedRevision: String?
    var strandedDraft: String?
    var citationRequest: NativeMemoryCitationRequest?
    var isWorking = false
    var isChoosingVault = false
    var isFrozen = false
    var canLeaveVault: Bool { !isWorking && !isChoosingVault && !isFrozen }
    private var recordID: UUID?
    private(set) var vault: NativeMemoryVault?
    private(set) var entries: [NativeMemoryVault.Entry] = []
    private(set) var treeCapacityExceeded = false
    private(set) var isPlainMarkdown = false
    private(set) var fusionFoldersReady = false
    var configuration: NativeMemoryVault.Configuration?

    func loadVault(_ access: NativeMemoryVaultAccess, profile: LocalProfileID,
                   beforePublish: () async -> Void = {}) async throws {
        let bookmarks = access.bookmarks
        guard let record = access.grant(profile) else {
            resetSelection()
            return
        }
        if recordID != record.id {
            resetSelection()
            _ = try bookmarks.observe(record, owner: self) { [weak self] in self?.resetSelection() }
            recordID = record.id
        }
        let opened = try await access.vault(profile, matching: record)
        let inventory = try await opened.editorInventory()
        let latestConfig = inventory.isPlainMarkdown ? nil : try await opened.configuration()
        await beforePublish()
        try Task.checkCancellation()
        guard recordID == record.id else { throw CancellationError() }
        vault = opened
        apply(inventory)
        configuration = latestConfig
    }

    func refresh(_ opened: NativeMemoryVault, beforePublish: () async -> Void = {}) async throws {
        try requireCurrent(opened)
        let inventory = try await opened.editorInventory()
        let latestConfig = inventory.isPlainMarkdown ? nil : try await opened.configuration()
        await beforePublish()
        try requireCurrent(opened)
        apply(inventory)
        configuration = latestConfig
    }

    private func apply(_ inventory: NativeMemoryVault.EditorInventory) {
        entries = inventory.entries
        treeCapacityExceeded = inventory.treeCapacityExceeded
        isPlainMarkdown = inventory.isPlainMarkdown
        fusionFoldersReady = inventory.fusionFoldersReady
    }

    func open(_ path: String, in vault: NativeMemoryVault, beforePublish: () async throws -> Void = {}) async throws {
        try requireCurrent(vault)
        let document = try await vault.readEditorNote(path, plainMarkdown: isPlainMarkdown)
        try await beforePublish()
        try requireCurrent(vault)
        apply(document)
    }

    func openFromGalaxy(_ path: String, access: NativeMemoryVaultAccess, profile: LocalProfileID,
                        record: NativeMemoryGalaxyBookmarks.Record,
                        isCurrent: @MainActor () -> Bool = { true },
                        beforePublish: @MainActor () async -> Void = {}) async throws {
        guard record.version == 2, !hasDraft, isCurrent() else { throw NativeMemoryGalaxyError.cancelled }
        try access.bookmarks.requireCurrent(record, profile: profile)
        try await loadVault(access, profile: profile)
        try access.bookmarks.requireCurrent(record, profile: profile)
        guard isCurrent(), let vault else { throw NativeMemoryGalaxyError.cancelled }
        try await open(path, in: vault, beforePublish: {
            await beforePublish()
            guard isCurrent() else { throw NativeMemoryGalaxyError.cancelled }
        })
        try access.bookmarks.requireCurrent(record, profile: profile)
        guard isCurrent() else {
            if selectedPath?.utf8.elementsEqual(path.utf8) == true && !hasDraft { clear() }
            throw NativeMemoryGalaxyError.cancelled
        }
    }

    func search(_ query: String, in vault: NativeMemoryVault,
                beforePublish: () async -> Void = {}) async throws -> [NativeMemoryVault.SearchResult] {
        try requireCurrent(vault)
        let results = try await vault.search(query)
        await beforePublish()
        try requireCurrent(vault)
        return results
    }

    func stageImport(_ vault: NativeMemoryVault,
                     read: () async throws -> NativeMemoryVault.ImportPreview,
                     beforePublish: () async -> Void = {}) async throws -> NativeMemoryVault.ImportPreview {
        try requireCurrent(vault)
        let preview = try await read()
        await beforePublish()
        try requireCurrent(vault)
        return preview
    }

    func requireCurrent(_ vault: NativeMemoryVault) throws {
        guard self.vault === vault, !Task.isCancelled else { throw CancellationError() }
    }

    func citationText(access: NativeMemoryVaultAccess, profile: LocalProfileID) async -> String? {
        guard let vault, let record = access.grant(profile), recordID == record.id,
              let path = selectedPath, !hasDraft,
              let hash = expectedHash, let revision = expectedRevision,
              (try? NativeMemoryCitationReceipt(vaultID: record.id, paths: [path])) != nil
        else { return nil }
        do {
            try access.bookmarks.requireCurrent(record, profile: profile)
            let saved = try await vault.read(path)
            try requireCurrent(vault)
            try access.bookmarks.requireCurrent(record, profile: profile)
            guard recordID == record.id, selectedPath?.utf8.elementsEqual(path.utf8) == true,
                  !hasDraft, expectedHash == hash, expectedRevision == revision,
                  saved.hash == hash, saved.revision == revision else { return nil }
            return "[Memory: \(path)]"
        } catch { return nil }
    }

    private func resetSelection() {
        let draft = selectedPath != nil && editorText != savedText ? editorText : strandedDraft
        clear()
        strandedDraft = draft
        if let recordID, citationRequest?.receipt.vaultID == recordID { citationRequest = nil }
        recordID = nil
        vault = nil
        entries = []
        treeCapacityExceeded = false
        isPlainMarkdown = false
        fusionFoldersReady = false
        configuration = nil
    }

    func apply(_ document: NativeMemoryVault.Document) {
        selectedPath = document.path
        savedText = document.text; editorText = document.text; expectedHash = document.hash; expectedRevision = document.revision
    }
    var hasDraft: Bool { selectedPath != nil && editorText != savedText || strandedDraft != nil }

    func clear() {
        selectedPath = nil; savedText = ""; editorText = ""; expectedHash = nil; expectedRevision = nil; strandedDraft = nil
    }
}

/// The vault and Galaxy are two presentations of the same profile-owned folder.
struct NativeMemoryVaultDestinationView: View {
    let profileID: LocalProfileID
    let windowID: UUID
    let budget: ProjectResourceBudget
    let bookmarks: NativeMemoryGalaxyBookmarks
    let editorState: NativeMemoryVaultEditorState
    var galaxySession: NativeMemoryGalaxySession? = nil
    var galaxyStore: NativeMemoryGalaxyStore? = nil
    @State private var mode = Mode.vault
    @State private var hasOpenedGalaxy = false
    @State private var showingSwitchConfirmation = false
    @State private var firstNoteRecord: NativeMemoryGalaxyBookmarks.Record?

    private enum Mode: String, CaseIterable {
        case vault = "Vault", galaxy = "Galaxy"

        var hint: String {
            switch self {
            case .vault: "Your Markdown notes"
            case .galaxy: "Connections between notes"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Picker("Memory view", selection: Binding(get: { mode }, set: { next in
                    guard mode != .vault || editorState.canLeaveVault else { return }
                    if editorState.hasDraft && next == .galaxy { showingSwitchConfirmation = true }
                    else { selectMode(next) }
                })) {
                    ForEach(Mode.allCases, id: \.self) {
                        Text($0.rawValue).lineLimit(1).tag($0)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(mode == .vault && !editorState.canLeaveVault)
                .frame(maxWidth: 240)
                .accessibilityIdentifier("fusion.memory.mode")
                Text(mode.hint)
                    .font(.caption)
                    .foregroundStyle(Spectrum.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Spectrum.rail)
            Divider()
            ZStack(alignment: .topLeading) {
                // Preserve the editor and explorer scroll views when presenting Galaxy.
                NativeMemoryVaultView(profileID: profileID, bookmarks: bookmarks, editorState: editorState,
                    firstNoteRecord: $firstNoteRecord, isActive: mode == .vault)
                    .opacity(mode == .vault ? 1 : 0)
                    .allowsHitTesting(mode == .vault)
                    .accessibilityHidden(mode != .vault)
                if hasOpenedGalaxy {
                    NativeMemoryGalaxyContainer(profileID: profileID, windowID: windowID,
                        budget: budget, bookmarks: bookmarks, isActive: mode == .galaxy,
                        session: galaxySession, store: galaxyStore, isPresentationCurrent: { mode == .galaxy },
                        createFirstNote: { record in
                            firstNoteRecord = record
                            mode = .vault
                        }, openInVault: { path, record, isCurrent in
                            try await editorState.openFromGalaxy(path, access: NativeMemoryVaultAccess(bookmarks: bookmarks),
                                profile: profileID, record: record, isCurrent: isCurrent)
                            try bookmarks.requireCurrent(record, profile: profileID)
                            guard isCurrent() else {
                                if editorState.selectedPath?.utf8.elementsEqual(path.utf8) == true && !editorState.hasDraft {
                                    editorState.clear()
                                }
                                throw NativeMemoryGalaxyError.cancelled
                            }
                            mode = .vault
                        })
                    .opacity(mode == .galaxy ? 1 : 0)
                    .allowsHitTesting(mode == .galaxy)
                    .accessibilityHidden(mode != .galaxy)
                }
            }
        }
        .onChange(of: editorState.citationRequest, initial: true) { _, request in
            if request != nil { mode = .vault }
        }
#if FUSION_VISUAL_QA_PROFILE
        .onAppear {
            if ProcessInfo.processInfo.environment["FUSION_QA_78A_SCREEN"] == "memory-galaxy",
               editorState.canLeaveVault, !editorState.hasDraft {
                selectMode(.galaxy)
            }
        }
#endif
        .alert("Discard unsaved changes?", isPresented: $showingSwitchConfirmation) {
            Button("Keep editing", role: .cancel) {}
            Button("Discard changes", role: .destructive) {
                guard editorState.canLeaveVault else { return }
                editorState.clear()
                selectMode(.galaxy)
            }
        } message: { Text("Your edits to this note have not been saved.") }
    }

    private func selectMode(_ next: Mode) {
        if next == .galaxy { hasOpenedGalaxy = true }
        mode = next
    }
}

struct NativeMemoryVaultView: View {
    @Environment(NativeQuitCoordinator.self) private var quitCoordinator
    let profileID: LocalProfileID
    @State private var bookmarks: NativeMemoryGalaxyBookmarks
    @State private var access: NativeMemoryVaultAccess
    let editorState: NativeMemoryVaultEditorState
    let isActive: Bool
    @Binding private var firstNoteRecord: NativeMemoryGalaxyBookmarks.Record?
    private var vault: NativeMemoryVault? { editorState.vault }
    private var entries: [NativeMemoryVault.Entry] { editorState.entries }
    @State private var recovery: [NativeMemoryVault.Recovery] = []
    @State private var importRecoveryNotices: [String] = []
    @State private var searchQuery = ""
    @State private var searchResults: [NativeMemoryVault.SearchResult] = []
    @State private var connected: NativeMemoryVault.Connected?
    @State private var pinContext: NativeMemoryVault.PinnedContext?
    @State private var preloadWorkspace = ""
    @State private var sharedPreloadEnabled: Bool?
    @State private var history: [NativeMemoryVault.RevisionSummary] = []
    @State private var revision: NativeMemoryVault.Revision?
    @State private var historyPath: String?
    @State private var historyIsDeleted = false
    @State private var showingTransfer = false
    @State private var transferVault: NativeMemoryVault?
    @State private var transferArchive: NativeMemoryVaultPortability.Archive?
    @State private var transferSourceURLs: [URL] = []
    @State private var transferDestination = "shared"
    @State private var workspaceMappings: [String: String] = [:]
    @State private var importHistory = true
    @State private var importWorkspaceSettings = true
    @State private var excludedTransferNotes: Set<String> = []
    @State private var transferNoteChoices: [String] = []
    @State private var transferPreview: NativeMemoryVault.ImportPreview?
    @State private var transferError: String?
    @State private var transferPreviewRequest = UUID()
    @State private var showingHistory = false
    @State private var showingRestoreConfirmation = false
    @State private var historyVault: NativeMemoryVault?
    private var configuration: NativeMemoryVault.Configuration? {
        get { editorState.configuration }
        nonmutating set { editorState.configuration = newValue }
    }
    @State private var expanded: Set<String> = ["shared", "workspaces", "handoffs"]
    @State private var errorMessage: String?
    @State private var statusMessage: String?
    @State private var pendingContentRefresh = false
    @State private var chooseIntent: UUID?
    @State private var loadRetry: UInt64 = 0
    @State private var showingRecovery = false
    @State private var showingConflict = false
    @State private var showingDiscard = false
    @State private var pendingSelection: String?
    @State private var pendingAction: Action?
    @State private var proposedPath = ""
    @State private var pendingDelete: String?
    @State private var registrationID: UUID?
    @State private var participantID = UUID()
    @State private var quitOwner = NSObject()
    @FocusState private var focusedField: Field?

    private enum Field: Hashable { case search, note, strandedDraft }

    private enum Action {
        case note(String), folder(String), rename(String), move(String)
        var title: String {
            switch self {
            case .note: "New text file"
            case .folder: "New folder"
            case .rename: "Rename"
            case .move: "Move"
            }
        }
    }

    init(profileID: LocalProfileID, bookmarks: NativeMemoryGalaxyBookmarks,
         editorState: NativeMemoryVaultEditorState,
         firstNoteRecord: Binding<NativeMemoryGalaxyBookmarks.Record?>, isActive: Bool) {
        self.profileID = profileID
        _firstNoteRecord = firstNoteRecord
        self.editorState = editorState
        self.isActive = isActive
        _bookmarks = State(initialValue: bookmarks)
        _access = State(initialValue: NativeMemoryVaultAccess(bookmarks: bookmarks))
    }

    private var selectedPath: String? {
        get { editorState.selectedPath }
        nonmutating set { editorState.selectedPath = newValue }
    }
    private var savedText: String {
        get { editorState.savedText }
        nonmutating set { editorState.savedText = newValue }
    }
    private var editorText: String {
        get { editorState.editorText }
        nonmutating set { editorState.editorText = newValue }
    }
    private var expectedHash: String? {
        get { editorState.expectedHash }
        nonmutating set { editorState.expectedHash = newValue }
    }
    private var expectedRevision: String? {
        get { editorState.expectedRevision }
        nonmutating set { editorState.expectedRevision = newValue }
    }
    private var strandedDraft: String? {
        get { editorState.strandedDraft }
        nonmutating set { editorState.strandedDraft = newValue }
    }
    private var isDirty: Bool { selectedPath != nil && editorText != savedText }
    private var hasDraft: Bool { editorState.hasDraft }
    private var hasLegacySelection: Bool { bookmarks.record(profileID)?.version == 1 }
    private var isPlainMarkdown: Bool { editorState.isPlainMarkdown }
    private var isWorking: Bool {
        get { editorState.isWorking }
        nonmutating set { editorState.isWorking = newValue }
    }
    private var isChoosingVault: Bool {
        get { editorState.isChoosingVault }
        nonmutating set { editorState.isChoosingVault = newValue }
    }
    private var isFrozen: Bool {
        get { editorState.isFrozen }
        nonmutating set { editorState.isFrozen = newValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    headerTitle
                    Spacer()
                    headerActions.fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 6) {
                    headerTitle
                    headerActions
                }
            }
            .padding(12)
            Divider()
            if isPlainMarkdown {
                VStack(alignment: .leading, spacing: 5) {
                    Text(editorState.fusionFoldersReady
                         ? "Plain Markdown folder · Fusion memory folders set up"
                         : "Plain Markdown folder · Fusion memory folders not set up")
                        .font(.caption).foregroundStyle(Spectrum.secondary)
                    if !editorState.fusionFoldersReady {
                        Button("Set up Fusion folders", action: setUpFusionFolders)
                            .disabled(isWorking)
                            .accessibilityIdentifier("fusion.memory.vault.setUpFolders")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 8)
                Divider()
            } else if isActive, let vault {
                NativeVaultSyncPanel(profile: profileID, vault: vault, bookmarks: bookmarks,
                                     canChangeVault: { !hasDraft && !isFrozen && !isWorking }) {
                    try? await refresh(vault)
                }
                Divider()
            }
            if let errorMessage {
                NativeDismissibleNoticeStrip(identity: "memoryVaultError:\(errorMessage)") {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Spectrum.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .accessibilityIdentifier("fusion.memory.vault.error")
                }
            }
            if editorState.treeCapacityExceeded {
                Label(isPlainMarkdown
                      ? "This folder exceeds the Markdown tree limit."
                      : "This vault exceeds the 1,000-entry tree limit. Tree, search, and pinned context are unavailable. Galaxy can still open individual notes for editing.",
                    systemImage: "info.circle")
                    .foregroundStyle(Spectrum.warning)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    .accessibilityIdentifier("fusion.memory.vault.treeLimit")
            }
            if !importRecoveryNotices.isEmpty {
                DisclosureGroup("Import rollback notice") {
                    ForEach(Array(importRecoveryNotices.enumerated()), id: \.offset) { _, notice in
                        Text(verbatim: notice).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .foregroundStyle(Spectrum.warning)
                .padding(8)
                .accessibilityIdentifier("fusion.memory.vault.importRecovery")
            }
            if let statusMessage {
                Text(statusMessage)
                    .font(.caption).foregroundStyle(Spectrum.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            if let strandedDraft {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Vault changed while you were editing. Your unsaved text is kept here.",
                        systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Spectrum.warning)
                    TextEditor(text: Binding(get: { strandedDraft }, set: { self.strandedDraft = $0 }))
                        .font(.system(.body, design: .monospaced)).frame(height: 90)
                        .focused($focusedField, equals: .strandedDraft)
                        .accessibilityLabel("Unsaved text from previous vault")
                    HStack {
                        Button("Copy text") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(strandedDraft, forType: .string)
                        }
                        Button("Dismiss draft", role: .destructive) { self.strandedDraft = nil }
                    }
                }.padding(12).background(Spectrum.raised)
            }
            if vault == nil, hasLegacySelection {
                Button("Allow editing", action: chooseVault)
                    .help("Choose the saved folder again to allow editing")
                    .accessibilityIdentifier("fusion.memory.vault.allowEditing")
                    .buttonStyle(.fusionProminent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if vault == nil {
                ContentUnavailableView("No vault chosen",
                    systemImage: "folder.badge.questionmark",
                    description: Text("Notes Fusion and your models can read, kept in a folder you choose."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Button("Choose vault…", action: chooseVault)
                    .help("Choose a Memory vault folder")
                    .accessibilityIdentifier("fusion.memory.vault.chooseEmpty")
                    .buttonStyle(.fusionProminent).padding(.bottom, 24)
            } else {
                HSplitView {
                    explorer.frame(minWidth: 220, idealWidth: 280, maxWidth: 420)
                    editor.frame(minWidth: 300, maxWidth: .infinity)
                }
            }
        }
        .background(Spectrum.canvas)
        .disabled(!isActive || quitCoordinator.isQuitting || isFrozen)
        .accessibilityIdentifier("fusion.memory.vault")
        .onChange(of: isActive, initial: true) { _, active in
            if active { registerQuit() } else { endPresentation() }
        }
        .onDisappear(perform: endPresentation)
        .onChange(of: bookmarks.revisions[profileID]) { _, _ in
            errorMessage = nil; statusMessage = nil
            showingDiscard = false; showingConflict = false; showingRecovery = false
            pendingSelection = nil; pendingAction = nil; pendingDelete = nil; proposedPath = ""
            recovery = []; importRecoveryNotices = []
            searchQuery = ""; searchResults = []; connected = nil; pinContext = nil
            preloadWorkspace = ""; sharedPreloadEnabled = nil
            history = []; revision = nil; historyPath = nil; historyVault = nil
            showingHistory = false; showingRestoreConfirmation = false
            showingTransfer = false; transferVault = nil; transferPreview = nil
            transferArchive = nil; transferSourceURLs = []; transferError = nil
            expanded = ["shared", "workspaces", "handoffs"]
        }
        .task(id: isActive ? [bookmarks.revisions[profileID] ?? 0, loadRetry] : nil) {
            if isActive { await loadVault() }
        }
        .onChange(of: bookmarks.contentRevisions[profileID]) { _, _ in
            guard isActive else { return }
            if isWorking { pendingContentRefresh = true } else { refreshKeepingEditor() }
        }
        .onChange(of: isWorking) { _, working in
            if !working && pendingContentRefresh {
                pendingContentRefresh = false
                refreshKeepingEditor()
            }
        }
        .onChange(of: editorState.treeCapacityExceeded) { _, limited in
            if limited { searchQuery = ""; searchResults = []; pinContext = nil }
        }
        .task(id: isActive ? preloadWorkspace : nil) {
            guard isActive, let vault, !isPlainMarkdown else { return }
            do { try await refreshPins(vault) }
            catch { if self.vault === vault, !Task.isCancelled { errorMessage = error.localizedDescription } }
        }
        .task(id: isActive ? searchQuery : nil) { if isActive { await findNotes(searchQuery) } }
        .task(id: isActive ? selectedPath : nil) { if isActive { await refreshConnections(selectedPath) } }
        .onChange(of: editorState.citationRequest, initial: true) { _, _ in openCitationIfReady() }
        .fileImporter(isPresented: Binding(get: { isChoosingVault }, set: { isChoosingVault = $0 }),
                      allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            guard let intent = chooseIntent, bookmarks.isCurrentIntent(intent, profile: profileID) else { return }
            guard case .success(let urls) = result, let url = urls.first else {
                bookmarks.invalidateIntent(intent, profile: profileID)
                return
            }
            isWorking = true
            Task {
                defer { isWorking = false }
                do {
                    let previousRecordID = bookmarks.record(profileID)?.id
                    try await access.choose(url, profile: profileID, intent: intent)
                    if let previousRecordID, bookmarks.record(profileID)?.id == previousRecordID, vault == nil {
                        // Retaining a healthy grant does not publish a revision. Retry a failed
                        // editor load explicitly; changing the task identity cancels an older load.
                        errorMessage = nil
                        loadRetry &+= 1
                    }
                }
                catch {
                    if bookmarks.isCurrentIntent(intent, profile: profileID) { errorMessage = error.localizedDescription }
                }
            }
        }
        .fileDialogDefaultDirectory(bookmarks.pickerDirectory(profileID))
        .alert("Discard unsaved changes?", isPresented: $showingDiscard) {
            Button("Keep editing", role: .cancel) { pendingSelection = nil }
            Button("Discard changes", role: .destructive) {
                let path = pendingSelection
                pendingSelection = nil
                if let path { open(path) }
            }
        } message: { Text("Your edits to this note have not been saved.") }
        .alert("The note changed on disk", isPresented: $showingConflict) {
            Button("Reload") { reloadSelected() }
            if !isPlainMarkdown { Button("Keep mine as a copy") { keepCopy() } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Save was refused because the note changed after you opened it.") }
        .alert(pendingAction?.title ?? "Vault action", isPresented: Binding(
            get: { pendingAction != nil }, set: { if !$0 { pendingAction = nil } }
        )) {
            TextField("Name or destination", text: $proposedPath)
            Button("Cancel", role: .cancel) { pendingAction = nil }
            Button("Continue") {
                guard let action = pendingAction else { return }
                pendingAction = nil
                apply(action, value: proposedPath)
            }
        } message: {
            Text(actionHelp)
        }
        .confirmationDialog("Move to Recovery?", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }
        )) {
            Button("Move to Recovery", role: .destructive) {
                if let path = pendingDelete { delete(path) }
                pendingDelete = nil
            }
        } message: { Text("You can restore this item from Recovery.") }
        .sheet(isPresented: $showingRecovery) {
            if vault != nil { recoverySheet }
        }
        .sheet(isPresented: $showingTransfer) { [transferVault] in
            if let vault, vault === transferVault { transferSheet }
        }
        .sheet(isPresented: $showingHistory) {
            if let vault, historyVault === vault { historySheet }
        }
    }

    private var headerTitle: some View {
        HStack(spacing: 10) {
            Label("Memory Vault", systemImage: "folder").font(.headline)
            if isWorking { ProgressView().controlSize(.small) }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder private var headerActions: some View {
        if vault != nil && !hasLegacySelection {
            NativeMemoryHeaderActionsLayout {
                Button("Choose vault…", action: chooseVault).disabled(isDirty || !editorState.canLeaveVault)
                    .help("Choose a Memory vault folder").accessibilityLabel("Choose vault")
                    .accessibilityIdentifier("fusion.memory.vault.choose")
                    .fixedSize()
                Button("Refresh", systemImage: "arrow.clockwise") { refreshKeepingEditor() }
                    .disabled(vault == nil || isWorking)
                    .help("Refresh the Memory vault").accessibilityLabel("Refresh")
                    .accessibilityIdentifier("fusion.memory.vault.refresh")
                    .fixedSize()
                if !isPlainMarkdown {
                    transferMenu.fixedSize()
                    Button("Recovery", systemImage: "arrow.uturn.backward") { openRecovery() }
                        .disabled(vault == nil || isWorking)
                        .help("Open Memory vault recovery").accessibilityLabel("Recovery")
                        .accessibilityIdentifier("fusion.memory.vault.recovery")
                        .fixedSize()
                }
            }
        }
    }

    private var transferMenu: some View {
        Menu("Import and Export", systemImage: "arrow.up.arrow.down") {
            Button("Export archive…") { chooseExport() }
            Button("Import archive…") { chooseImport(archive: true) }
            Button("Import folder or text files…") { chooseImport(archive: false) }
        }
        .disabled(vault == nil || isWorking || isDirty)
        .help("Import or export Memory vault notes").accessibilityLabel("Import and Export")
        .accessibilityIdentifier("fusion.memory.vault.transfer")
    }

    private func chooseExport() {
        guard let selected = vault, !isWorking, !isDirty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "fusion-memory-vault.json"
        panel.prompt = "Export"
        let history = NSButton(checkboxWithTitle: "Include version history", target: nil, action: nil)
        history.sizeToFit()
        panel.accessoryView = history
        panel.begin { result in
            guard result == .OK, let url = panel.url, vault === selected else { return }
            let includeHistory = history.state == .on
            perform { selected in
                let data = try await selected.exportArchive(includeHistory: includeHistory)
                try editorState.requireCurrent(selected)
                try await selected.publishExport(data, to: url)
                try editorState.requireCurrent(selected)
                statusMessage = "Memory Vault archive exported."
            }
        }
    }

    private func chooseImport(archive: Bool) {
        guard let selected = vault, !isWorking, !isDirty else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = !archive
        panel.allowsMultipleSelection = !archive
        panel.allowedContentTypes = archive ? [.json] : [.folder, .plainText, .json] +
            ["md", "yaml", "yml"].compactMap { UTType(filenameExtension: $0) }
        panel.prompt = "Preview"
        panel.begin { result in
            guard result == .OK, vault === selected else { return }
            let urls = panel.urls
            if archive, let url = urls.first {
                perform { selected in
                    let value = try await Task.detached(priority: .utility) {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        let parent = try AgentWorkspaceRoot(url: url.deletingLastPathComponent())
                        let bytes = try parent.read(path: url.lastPathComponent,
                            maximumBytes: NativeMemoryVaultPortability.maximumImportBytes).bytes
                        return try NativeMemoryVaultPortability.decode(bytes)
                    }.value
                    try editorState.requireCurrent(selected)
                    transferVault = selected
                    transferArchive = value
                    transferSourceURLs = []
                    importHistory = true
                    importWorkspaceSettings = true
                    resetTransferSelection()
                    workspaceMappings = Dictionary(uniqueKeysWithValues:
                        NativeMemoryVaultPortability.archiveWorkspaceKeys(value).map { ($0, $0) })
                    transferPreview = nil
                    showingTransfer = true
                    repreviewTransfer()
                }
            } else {
                transferVault = selected
                transferArchive = nil
                transferSourceURLs = urls
                transferDestination = "shared"
                resetTransferSelection()
                transferPreview = nil
                showingTransfer = true
                repreviewTransfer()
            }
        }
    }

    private func repreviewTransfer() {
        guard let selected = transferVault, selected === vault else { return }
        let archive = transferArchive
        let mappings = workspaceMappings.sorted(by: { $0.key < $1.key }).map {
            NativeMemoryVaultPortability.WorkspaceMapping(sourceWorkspaceKey: $0.key, targetWorkspaceKey: $0.value)
        }
        let urls = transferSourceURLs
        let destination = transferDestination
        let history = importHistory
        let includeSettings = importWorkspaceSettings
        let excluded = excludedTransferNotes
        transferPreview = nil
        transferError = nil
        // Archive loading can show this sheet before its existing operation unwinds.
        let request = UUID()
        transferPreviewRequest = request
        Task {
            do {
                let preview = try await editorState.stageImport(selected) {
                    if let archive {
                        return try await selected.previewArchive(archive, mappings: mappings, includeHistory: history,
                            excludingNotes: excluded, includeWorkspaceSettings: includeSettings)
                    }
                    let plan = try await Task.detached(priority: .utility) {
                        let scopes = urls.filter { $0.startAccessingSecurityScopedResource() }
                        defer { for url in scopes { url.stopAccessingSecurityScopedResource() } }
                        return try NativeMemoryVaultPortability.planFolderImport(sourceURLs: urls, destination: destination)
                    }.value
                    return try await selected.previewFolder(plan, excludingNotes: excluded)
                }
                if showingTransfer, transferPreviewRequest == request {
                    transferNoteChoices = preview.noteChoices
                    transferPreview = preview
                }
            } catch {
                if showingTransfer, vault === selected, transferPreviewRequest == request {
                    transferError = error.localizedDescription
                }
            }
        }
    }

    private func resetTransferSelection() {
        excludedTransferNotes = []
        transferNoteChoices = []
        invalidateTransferPreview()
    }

    private func invalidateTransferPreview() {
        transferPreview = nil
        transferError = nil
        transferPreviewRequest = UUID()
    }

    private var transferSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(transferArchive == nil ? "Preview folder and text file import" : "Preview Memory Vault archive")
                .font(.headline)
            if transferArchive != nil {
                ForEach(workspaceMappings.keys.sorted(), id: \.self) { source in
                    TextField("Workspace \(source)", text: Binding(get: { workspaceMappings[source, default: source] },
                        set: { workspaceMappings[source] = $0; resetTransferSelection() }))
                }
                Toggle("Import version history (up to 20 versions per note)", isOn: $importHistory)
                    .onChange(of: importHistory) { _, _ in repreviewTransfer() }
                if transferArchive?.workspaceConfigs.isEmpty == false {
                    Toggle("Import mapped workspace settings", isOn: Binding(get: { importWorkspaceSettings }, set: {
                        importWorkspaceSettings = $0
                        invalidateTransferPreview()
                    }))
                    Text("Choose a mapped Memory workspace from Chat actions to use its settings.")
                        .foregroundStyle(.secondary)
                }
            } else {
                Picker("Destination", selection: $transferDestination) {
                    Text("Shared").tag("shared")
                    Text("Handoffs").tag("handoffs")
                    ForEach(entries.filter { $0.isFolder && $0.path.hasPrefix("workspaces/") }, id: \.path) { entry in
                        Text(entry.path).tag(entry.path)
                    }
                }.onChange(of: transferDestination) { _, _ in
                    resetTransferSelection()
                    repreviewTransfer()
                }
            }
            if let transferError { Text(transferError).foregroundStyle(Spectrum.warning) }
            if !transferNoteChoices.isEmpty {
                NativeMemoryTransferNoteSelection(paths: transferNoteChoices, excluded: Binding(get: { excludedTransferNotes }, set: {
                    excludedTransferNotes = $0
                    invalidateTransferPreview()
                }))
                if transferPreview == nil && transferError == nil {
                    Text("Update Preview to review your selection. Existing notes will be kept.")
                        .foregroundStyle(.secondary)
                }
            }
            if let preview = transferPreview {
                Text("\(preview.documents.count) notes · \(preview.directories.count) folders · \(preview.revisions.reduce(0) { $0 + $1.revisions.count }) saved versions")
                    .foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(preview.conflicts, id: \.self) { Text("Conflict: \($0)").foregroundStyle(Spectrum.warning) }
                        ForEach(preview.directories, id: \.self) { Text("Create folder: \($0)") }
                        ForEach(preview.documents, id: \.path) { Text("Create note: \($0.path)") }
                        ForEach(preview.workspaceConfigs, id: \.workspaceKey) { item in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Workspace settings: \(item.workspaceKey)").fontWeight(.medium)
                                Text("Applies: Shared preload \(item.config.includeShared ? "on" : "off")")
                                Text("Applies: \(item.config.selectedPaths.count) pinned paths")
                                ForEach(Array(item.config.selectedPaths.enumerated()), id: \.offset) { _, path in
                                    Text(verbatim: path)
                                }
                                if let folder = item.config.defaultWriteFolder {
                                    Text("Applies: default write folder \(folder)")
                                }
                                if let presentation = item.config.workspacePresentation {
                                    if let label = presentation.label { Text("Kept: workspace label \(label)") }
                                    if let archived = presentation.archived { Text("Kept: archived \(archived ? "yes" : "no")") }
                                }
                            }
                        }
                        ForEach(preview.identical, id: \.self) { Text("Already identical: \($0)") }
                        ForEach(Array(preview.skipped.enumerated()), id: \.offset) { _, item in
                            Text("Skipped \(item.relativePath): \(item.reason)")
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Spacer(minLength: 0)
            HStack {
                Button("Cancel") { showingTransfer = false }
                Spacer()
                Button("Update Preview") { repreviewTransfer() }
                Button("Apply Import") {
                    guard let preview = transferPreview, transferVault === vault else { return }
                    perform { selected in
                        do {
                            try await selected.applyImport(preview)
                            try editorState.requireCurrent(selected)
                            showingTransfer = false
                            try await refresh(selected)
                            statusMessage = "Memory Vault import completed."
                        } catch {
                            try editorState.requireCurrent(selected)
                            transferError = error.localizedDescription
                        }
                    }
                }
                .disabled(transferPreview?.conflicts.isEmpty != true || isWorking)
            }
        }.padding(20).frame(minWidth: 560, minHeight: 410)
    }

    private var actionHelp: String {
        switch pendingAction {
        case .note: "Enter a file name ending in .md, .txt, .json, .yaml, or .yml."
        case .folder, .rename: "Enter a name within this folder."
        case .move: "Enter a full path under shared, workspaces or handoffs."
        case nil: ""
        }
    }

    private var preloadWorkspaceKeys: [String] {
        entries.compactMap { entry in
            let parts = entry.path.split(separator: "/")
            guard entry.isFolder, parts.count == 2, parts[0] == "workspaces",
                  NativeMemoryVault.validWorkspaceKey(parts[1]) else { return nil }
            return String(parts[1])
        }.sorted()
    }

    private func setSharedPreload(_ enabled: Bool) {
        let key = preloadWorkspace
        guard !key.isEmpty else { return }
        perform { vault in
            try await vault.setSharedPreload(enabled, workspaceKey: key)
            noteContentChanged()
            let latest = try await vault.configuration()
            try editorState.requireCurrent(vault)
            configuration = latest
            try await refreshPins(vault)
            statusMessage = "Shared preload for \(key): \(enabled ? "on" : "off")."
        }
    }

    private var explorer: some View {
        VStack(spacing: 0) {
            TextField(isPlainMarkdown ? "Find a note" : "Search memory", text: $searchQuery)
                .textFieldStyle(.roundedBorder).padding(8)
                .focused($focusedField, equals: .search)
                .disabled(editorState.treeCapacityExceeded)
                .accessibilityIdentifier("fusion.memory.vault.search")
            if !isPlainMarkdown { preloadControls }
            HStack {
                Text("EXPLORER").font(.caption.weight(.semibold)).foregroundStyle(Spectrum.secondary)
                Spacer()
                Text("\(entries.filter { !$0.isFolder }.count) notes")
                    .font(.caption).foregroundStyle(Spectrum.secondary)
                    .accessibilityIdentifier("fusion.memory.vault.noteCount")
            }.padding(.horizontal, 12).frame(height: 32)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if isPlainMarkdown || searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ForEach(visibleRows) { item in
                            row(path: item.path, title: item.title, isFolder: item.isFolder,
                                depth: item.depth, isRoot: item.isRoot)
                        }
                    } else {
                        ForEach(searchResults, id: \.path) { result in
                            Button { select(result.path) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: result.path).fontWeight(.medium)
                                    Text(verbatim: result.excerpt).font(.caption).lineLimit(3)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }.buttonStyle(.plain).padding(8)
                        }
                    }
                }.padding(.vertical, 4)
            }
        }
        .background(Spectrum.contextPanel)
        .accessibilityIdentifier("fusion.memory.vault.tree")
    }

    @ViewBuilder private var preloadControls: some View {
        NativeMemorySharedPreloadPicker(workspaceKeys: preloadWorkspaceKeys,
            workspaceKey: Binding(get: { preloadWorkspace }, set: {
                preloadWorkspace = $0; sharedPreloadEnabled = nil; pinContext = nil
            }), includeShared: sharedPreloadEnabled, isWorking: isWorking || editorState.treeCapacityExceeded,
            setIncludeShared: setSharedPreload)
            .padding(.horizontal, 8).padding(.bottom, 8)
        if let pinContext, !pinContext.loaded.isEmpty || !pinContext.omitted.isEmpty || !pinContext.outsideWorkspace.isEmpty {
            DisclosureGroup("Pinned context · \(pinContext.bytes) of 32,000 bytes") {
                ForEach(pinContext.loaded, id: \.path) { item in
                    Label(item.path, systemImage: "pin.fill").font(.caption)
                }
                ForEach(pinContext.omitted, id: \.self) { path in
                    Label("\(path) · Left out", systemImage: "exclamationmark.circle").font(.caption)
                }
                ForEach(pinContext.outsideWorkspace, id: \.self) { path in
                    Label("\(path) · Workspace only", systemImage: "folder").font(.caption)
                }
                if !pinContext.omitted.isEmpty {
                    Text("Some pinned files exceeded the preload budget.").font(.caption)
                }
            }.padding(.horizontal, 8).padding(.bottom, 6)
        }
    }

    private struct VisibleRow: Identifiable {
        let path: String
        let title: String
        let isFolder: Bool
        let depth: Int
        let isRoot: Bool
        var id: Data { Data(path.utf8) }
    }

    private var visibleRows: [VisibleRow] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if isPlainMarkdown, !query.isEmpty {
            return entries.filter { !$0.isFolder && $0.path.localizedStandardContains(query) }
                .sorted(by: entryOrder)
                .map { .init(path: $0.path, title: $0.path, isFolder: false, depth: 0, isRoot: false) }
        }
        let byParent = Dictionary(grouping: entries) { entry -> Data in
            let bytes = entry.path.utf8
            guard let slash = bytes.lastIndex(of: 47) else { return Data() }
            return Data(bytes[..<slash])
        }
        var result: [VisibleRow] = []
        func appendChildren(of parent: String, depth: Int) {
            for entry in (byParent[Data(parent.utf8)] ?? []).sorted(by: entryOrder) {
                result.append(.init(path: entry.path,
                    title: String(entry.path.split(separator: "/").last ?? ""),
                    isFolder: entry.isFolder, depth: depth, isRoot: false))
                if entry.isFolder && expanded.contains(entry.path) {
                    appendChildren(of: entry.path, depth: depth + 1)
                }
            }
        }
        if isPlainMarkdown {
            appendChildren(of: "", depth: 0)
        } else {
            for (path, title) in [("shared", "Shared"), ("workspaces", "Workspaces"), ("handoffs", "Handoffs")] {
                result.append(.init(path: path, title: title, isFolder: true, depth: 0, isRoot: true))
                if expanded.contains(path) { appendChildren(of: path, depth: 1) }
            }
        }
        return result
    }

    private func entryOrder(_ first: NativeMemoryVault.Entry, _ second: NativeMemoryVault.Entry) -> Bool {
        if first.isFolder != second.isFolder { return first.isFolder }
        let order = first.path.localizedStandardCompare(second.path)
        if order == .orderedSame { return first.path.utf8.lexicographicallyPrecedes(second.path.utf8) }
        return order == .orderedAscending
    }

    private func row(path: String, title: String, isFolder: Bool, depth: Int, isRoot: Bool) -> some View {
        let isSelected = selectedPath?.utf8.elementsEqual(path.utf8) == true
        return HStack(spacing: 0) {
            Button {
                if isFolder {
                    if expanded.contains(path) { expanded.remove(path) } else { expanded.insert(path) }
                } else { select(path) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isFolder ? (expanded.contains(path) ? "chevron.down" : "chevron.right") : "")
                        .frame(width: 12)
                    Image(systemName: isFolder ? "folder" : "doc.text")
                        .foregroundStyle(isFolder ? Spectrum.secondary : Spectrum.info)
                        .frame(width: 16)
                    Text(verbatim: title).lineLimit(1)
                    Spacer(minLength: 0)
                    if configuration?.pins.contains(path) == true {
                        Image(systemName: "pin.fill").accessibilityLabel("Pinned")
                    }
                    if configuration?.defaultFolder == path {
                        Image(systemName: "square.and.pencil").accessibilityLabel("Default write destination")
                    }
                }
                .padding(.leading, CGFloat(depth) * 16 + 8).padding(.trailing, 6)
                .frame(height: 29)
                .contentShape(Rectangle())
                .background(isSelected ? Spectrum.raised : Color.clear)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title), \(isFolder ? "folder" : "note")")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            if !isPlainMarkdown {
                Menu {
                    if isFolder {
                        Button("New note") { prompt(.note(path), initial: "Untitled.md") }
                            .disabled(path == "workspaces")
                        Button(path == "workspaces" ? "New workspace folder" : "New folder") {
                            prompt(.folder(path), initial: "New folder")
                        }
                        if path != "workspaces" {
                            Button("Set as default write destination") { setDefault(path) }
                        }
                    } else {
                        Button(configuration?.pins.contains(path) == true ? "Unpin" : "Pin") { togglePin(path) }
                    }
                    if !isRoot {
                        Divider()
                        Button("Rename") { prompt(.rename(path), initial: title) }
                        Button("Move…") { prompt(.move(path), initial: path) }
                        Button("Delete…", role: .destructive) { pendingDelete = path }
                    }
                } label: { Image(systemName: "ellipsis").frame(width: 24, height: 28) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden)
                    .disabled(isWorking || isDirty)
                    .accessibilityLabel("Actions for \(title)")
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let selectedPath {
                HStack {
                    Text(verbatim: selectedPath).font(.callout.weight(.medium)).lineLimit(1)
                    if isDirty { Text("Unsaved").font(.caption).foregroundStyle(Spectrum.warning) }
                    Spacer()
                    if !isPlainMarkdown {
                        Button("Copy Citation") { copyCitation() }
                            .disabled(isWorking || hasDraft || expectedHash == nil)
                            .accessibilityIdentifier("fusion.memory.vault.copyCitation")
                        Button("History") { openHistory(selectedPath, deleted: false) }.disabled(isWorking || isDirty)
                    }
                    Button("Reload") { reloadSelected() }.disabled(isWorking)
                    Button("Save") { save() }.buttonStyle(.fusionProminent)
                        .disabled(!isDirty || isWorking)
                        .keyboardShortcut("s", modifiers: .command)
                }.padding(12)
                Divider()
                TextEditor(text: Binding(get: { editorText }, set: { editorText = $0 }))
                    .font(.system(.body, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .focused($focusedField, equals: .note)
                    .disabled(isWorking)
                    .accessibilityLabel(selectedPath.lowercased().hasSuffix(".md") ? "Markdown editor" : "Plain text editor")
                    .accessibilityIdentifier("fusion.memory.vault.editor")
                if let connected {
                    DisclosureGroup("Connected memories") {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) {
                                connectionList("References", paths: connected.outgoing)
                                connectionList("Backlinks", paths: connected.incoming)
                                if connected.unresolved > 0 {
                                    Text("\(connected.unresolved) unresolved references").font(.caption)
                                }
                                if connected.partial {
                                    Text("Backlinks are partial because link parsing reached its responsive content budget.")
                                        .font(.caption).foregroundStyle(Spectrum.secondary)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 130)
                    }.padding(12)
                }
            } else {
                ContentUnavailableView(isPlainMarkdown ? "Select a Markdown note" : "Select a text file",
                    systemImage: "doc.text", description: Text(isPlainMarkdown
                        ? "Choose a note in the folder tree to edit it."
                        : "Choose a note in Shared, Workspaces or Handoffs to edit it."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var recoverySheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Recovery").font(.title2.weight(.semibold))
                Spacer()
                Button("Done") { showingRecovery = false }
            }
            Text("Deleted notes and folders can be restored to their original path.")
                .foregroundStyle(Spectrum.secondary)
            if recovery.isEmpty {
                ContentUnavailableView("Nothing to recover", systemImage: "arrow.uturn.backward")
            } else {
                List(recovery, id: \.id) { item in
                    HStack {
                        Image(systemName: item.isFolder ? "folder" : "doc.text")
                        Text(verbatim: item.path).lineLimit(1)
                        Spacer()
                        if !item.isFolder {
                            Button("Versions") {
                                showingRecovery = false
                                openHistory(item.path, deleted: true)
                            }.disabled(isWorking)
                        }
                        Button("Recover") { recover(item) }.disabled(isWorking)
                    }
                }
            }
        }
        .padding(20).frame(minWidth: 540, minHeight: 360)
        .accessibilityIdentifier("fusion.memory.vault.recovery")
    }

    private func connectionList(_ title: String, paths: [String]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption.weight(.semibold))
            if paths.isEmpty { Text("None").font(.caption).foregroundStyle(Spectrum.secondary) }
            ForEach(paths, id: \.self) { path in Button(path) { select(path) }.buttonStyle(.link) }
        }
    }

    private var historySheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(historyIsDeleted ? "Recover a deleted note" : "Version history").font(.headline)
                Spacer()
                Button("Done") { showingHistory = false }
            }
            if let historyPath { Text(verbatim: historyPath).foregroundStyle(Spectrum.secondary) }
            if history.isEmpty { Text("No saved versions.") }
            else {
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(history, id: \.id) { item in
                            Button(item.created.formatted(date: .abbreviated, time: .standard)) { openRevision(item.id) }
                        }
                    }
                }.frame(maxHeight: 220)
            }
            if let revision {
                Text("Read-only revision").font(.caption).foregroundStyle(Spectrum.secondary)
                ScrollView {
                    Text(verbatim: revision.text).font(.system(.body, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button(historyIsDeleted ? "Recover this version" : "Restore this version") {
                    showingRestoreConfirmation = true
                }.disabled(isWorking)
            }
            if let errorMessage { Text(errorMessage).foregroundStyle(Spectrum.warning) }
        }
        .padding(20).frame(minWidth: 560, minHeight: 400)
        .alert(historyIsDeleted ? "Recover this version?" : "Restore this version?",
               isPresented: $showingRestoreConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button(historyIsDeleted ? "Recover" : "Restore") { restoreHistory() }
        } message: {
            Text(historyIsDeleted ? "This recreates the note at its original path." :
                 "Fusion keeps the current text as a saved version before restoring.")
        }
    }

    private func findNotes(_ query: String) async {
        searchResults = []
        guard let vault, !isPlainMarkdown, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do {
            let results = try await editorState.search(query, in: vault)
            try editorState.requireCurrent(vault)
            guard searchQuery.utf8.elementsEqual(query.utf8) else { return }
            searchResults = results
        } catch {
            if self.vault === vault, !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    private func refreshConnections(_ path: String?) async {
        connected = nil
        guard let path, let vault, !isPlainMarkdown else { return }
        do {
            let latest = try await vault.connected(path)
            try editorState.requireCurrent(vault)
            guard selectedPath?.utf8.elementsEqual(path.utf8) == true else { return }
            connected = latest
        } catch {
            if self.vault === vault, !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    private func refreshPins(_ vault: NativeMemoryVault) async throws {
        guard !isPlainMarkdown else {
            pinContext = nil
            return
        }
        let key = preloadWorkspace
        let latest = try await vault.context(workspaceKey: key)
        let includeShared = try await vault.sharedPreloadEnabled(workspaceKey: key)
        try editorState.requireCurrent(vault)
        guard preloadWorkspace == key else { return }
        pinContext = latest
        sharedPreloadEnabled = includeShared
    }

    private func openHistory(_ path: String, deleted: Bool) {
        perform { vault in
            let versions = try await vault.history(path)
            try editorState.requireCurrent(vault)
            historyVault = vault
            historyPath = path; historyIsDeleted = deleted
            history = versions; revision = nil; errorMessage = nil
            showingHistory = true
        }
    }

    private func openRevision(_ id: String) {
        guard let path = historyPath, let vault, historyVault === vault else { return }
        perform { vault in
            let item = try await vault.readRevision(path, id: id)
            try editorState.requireCurrent(vault)
            revision = item
        }
    }

    private func restoreHistory() {
        guard let path = historyPath, let revision, let vault, historyVault === vault,
              historyIsDeleted || (!isDirty && selectedPath?.utf8.elementsEqual(path.utf8) == true)
        else { return }
        let hash = historyIsDeleted ? nil : expectedHash
        let currentRevision = historyIsDeleted ? nil : expectedRevision
        guard historyIsDeleted || (hash != nil && currentRevision != nil) else { return }
        perform { vault in
            let restored = try await vault.restoreRevision(path, id: revision.id,
                expectedHash: hash, expectedRevision: currentRevision)
            try editorState.requireCurrent(vault)
            noteContentChanged()
            editorState.apply(restored)
            showingHistory = false
            try await refresh(vault)
            await refreshConnections(path)
            try editorState.requireCurrent(vault)
            statusMessage = "Restored \(path)."
        }
    }

    private func openCitationIfReady() {
        guard isActive, vault != nil, !hasDraft, !isWorking, let request = editorState.citationRequest,
              request.receipt.permits(request.path, vaultID: bookmarks.record(profileID)?.id) else { return }
        editorState.citationRequest = nil
        open(request.path)
    }

    private func copyCitation() {
        Task {
            guard let citation = await editorState.citationText(access: access, profile: profileID) else {
                errorMessage = "This note is no longer saved in the selected vault."
                return
            }
            NSPasteboard.general.clearContents()
            if NSPasteboard.general.setString(citation, forType: .string) {
                errorMessage = nil
                statusMessage = "Citation copied."
            } else {
                errorMessage = "The citation could not be copied."
            }
        }
    }

    private func chooseVault() {
        guard editorState.canLeaveVault, !quitCoordinator.isQuitting else { return }
        chooseIntent = bookmarks.beginIntent(profileID)
        isChoosingVault = true
    }

    private func loadVault() async {
        bookmarks.load(profileID)
        let revision = bookmarks.revisions[profileID]
        do {
            try await editorState.loadVault(access, profile: profileID)
            if let vault, !isPlainMarkdown {
                let notices = try await vault.importRecoveryNotices()
                try editorState.requireCurrent(vault)
                importRecoveryNotices = notices
                if editorState.treeCapacityExceeded { pinContext = nil }
                else { try await refreshPins(vault) }
            } else {
                importRecoveryNotices = []
                pinContext = nil
            }
            openCitationIfReady()
            if let record = firstNoteRecord, !Task.isCancelled {
                firstNoteRecord = nil
                if vault != nil, !isPlainMarkdown, !quitCoordinator.isQuitting,
                   (try? bookmarks.requireCurrent(record, profile: profileID)) != nil {
                    prompt(.note("shared"), initial: "Untitled.md")
                }
            }
        } catch {
            if bookmarks.revisions[profileID] == revision, !Task.isCancelled {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func noteContentChanged() {
        if let record = bookmarks.record(profileID) { bookmarks.noteDidChange(in: record) }
    }

    private func setUpFusionFolders() {
        perform { vault in
            do { try await vault.setUpFusionFolders() }
            catch NativeMemoryVault.Failure.conflict {
                if self.vault === vault { errorMessage = "A Fusion folder name is occupied or changed during setup." }
                return
            }
            try editorState.requireCurrent(vault)
            noteContentChanged()
            try await refresh(vault)
        }
    }

    private func refresh(_ opened: NativeMemoryVault) async throws {
        try await editorState.refresh(opened)
        if isPlainMarkdown {
            pinContext = nil
            importRecoveryNotices = []
        } else {
            if editorState.treeCapacityExceeded { pinContext = nil }
            else { try await refreshPins(opened) }
            let notices = try await opened.importRecoveryNotices()
            try editorState.requireCurrent(opened)
            importRecoveryNotices = notices
        }
        errorMessage = nil
    }

    private func perform(_ operation: @escaping @MainActor (NativeMemoryVault) async throws -> Void) {
        guard let vault, !isWorking else { return }
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                try editorState.requireCurrent(vault)
                try await operation(vault)
            } catch {
                if self.vault === vault, !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }

    private func refreshKeepingEditor() {
        perform { vault in
            try await refresh(vault)
            await refreshConnections(selectedPath)
            try editorState.requireCurrent(vault)
            statusMessage = "Vault tree refreshed."
        }
    }

    private func select(_ path: String) {
        guard !isWorking else { return }
        guard selectedPath?.utf8.elementsEqual(path.utf8) != true else { return }
        if isDirty { pendingSelection = path; showingDiscard = true }
        else { open(path) }
    }

    private func open(_ path: String) {
        perform { vault in
            try await editorState.open(path, in: vault)
            try editorState.requireCurrent(vault)
            errorMessage = nil; statusMessage = nil
        }
    }

    private func reloadSelected() {
        guard let selectedPath else { return }
        open(selectedPath)
    }

    private func save() {
        guard let selectedPath, let expectedHash, let expectedRevision else { return }
        let text = editorText
        perform { vault in
            _ = await saveNow(vault, path: selectedPath, text: text, hash: expectedHash, revision: expectedRevision)
        }
    }

    private func saveNow(_ vault: NativeMemoryVault, path: String, text: String, hash: String, revision: String) async -> Bool {
        do {
            try editorState.requireCurrent(vault)
            let document = try await vault.saveEditorNote(path, text: text, expectedHash: hash,
                expectedRevision: revision, plainMarkdown: isPlainMarkdown)
            try editorState.requireCurrent(vault)
            noteContentChanged()
            editorState.apply(document)
            try await refresh(vault)
            await refreshConnections(path)
            try editorState.requireCurrent(vault)
            statusMessage = "Saved \(path)."
            return true
        } catch NativeMemoryVault.Failure.conflict {
            if self.vault === vault, !Task.isCancelled { showingConflict = true }
        } catch {
            if self.vault === vault, !Task.isCancelled { errorMessage = error.localizedDescription }
        }
        return false
    }

    private func keepCopy() {
        guard let selectedPath else { return }
        let text = editorText
        perform { vault in
            let copy = try await vault.keepCopy(selectedPath, text: text)
            noteContentChanged()
            try await refresh(vault)
            try editorState.requireCurrent(vault)
            editorState.apply(copy)
            statusMessage = "Saved your edits as \(copy.path)."
        }
    }

    private func prompt(_ action: Action, initial: String) {
        proposedPath = initial; pendingAction = action
    }

    private func apply(_ action: Action, value: String) {
        perform { vault in
            switch action {
            case .note(let parent):
                let document = try await vault.save(parent + "/" + value, text: "", expectedHash: nil)
                noteContentChanged()
                try await refresh(vault)
                try editorState.requireCurrent(vault)
                expanded.insert(parent)
                editorState.apply(document)
            case .folder(let parent):
                try await vault.makeFolder(parent + "/" + value)
                try editorState.requireCurrent(vault)
                noteContentChanged()
                try await refresh(vault)
                try editorState.requireCurrent(vault)
                expanded.insert(parent)
            case .rename(let old):
                let parent = old.split(separator: "/").dropLast().joined(separator: "/")
                let new = parent + "/" + value
                try await vault.move(old, to: new)
                noteContentChanged()
                try await refresh(vault)
                try await reopenMoved(old: old, new: new, vault: vault)
            case .move(let old):
                try await vault.move(old, to: value)
                noteContentChanged()
                try await refresh(vault)
                try await reopenMoved(old: old, new: value, vault: vault)
            }
            try editorState.requireCurrent(vault)
            statusMessage = "Vault updated."
        }
    }

    private func reopenMoved(old: String, new: String, vault: NativeMemoryVault) async throws {
        try editorState.requireCurrent(vault)
        guard let selectedPath, selectedPath == old || selectedPath.hasPrefix(old + "/") else { return }
        let movedPath = new + String(selectedPath.dropFirst(old.count))
        try await editorState.open(movedPath, in: vault)
        try editorState.requireCurrent(vault)
        let parts = movedPath.split(separator: "/")
        for index in 1..<parts.count { expanded.insert(parts.prefix(index).joined(separator: "/")) }
    }

    private func endPresentation() {
        focusedField = nil
        if let chooseIntent { bookmarks.invalidateIntent(chooseIntent, profile: profileID) }
        chooseIntent = nil
        isChoosingVault = false
        if let registrationID { quitCoordinator.unregister(id: participantID, registrationID: registrationID) }
        registrationID = nil
        showingRecovery = false
        showingTransfer = false
        showingHistory = false
        showingConflict = false
        showingDiscard = false
        pendingSelection = nil
        pendingAction = nil
        pendingDelete = nil
    }

    private func registerQuit() {
        guard registrationID == nil else { return }
        registrationID = quitCoordinator.register(id: participantID, owner: quitOwner,
            refusalReason: {
                (isWorking || isChoosingVault) ? "Finish the Memory Vault operation before quitting." : nil
            }, prepare: {
                guard !isWorking && !isChoosingVault else { return nil }
                let path = selectedPath, hash = expectedHash, fileRevision = expectedRevision, text = editorText
                let draft = strandedDraft
                let revision = bookmarks.revisions[profileID]
                var currentHash = hash, currentFileRevision = fileRevision, currentText = text
                let current: @MainActor () -> Bool = {
                    selectedPath == path && expectedHash == currentHash && expectedRevision == currentFileRevision && editorText == currentText &&
                        strandedDraft == draft &&
                        bookmarks.revisions[profileID] == revision && !isWorking
                }
                return NativeQuitPreparation(hasUnsavedChanges: hasDraft, isCurrent: current,
                    freeze: {
                        guard current() else { return false }
                        isFrozen = true
                        return true
                    }, cancel: { isFrozen = false }, drain: { !isWorking },
                    save: {
                        guard strandedDraft == nil else { return false }
                        guard isDirty, let vault, let path, let hash, let fileRevision else { return true }
                        let saved = await saveNow(vault, path: path, text: text, hash: hash, revision: fileRevision)
                        if saved { currentHash = expectedHash; currentFileRevision = expectedRevision; currentText = editorText }
                        return saved
                    })
            })
    }

    private func delete(_ path: String) {
        perform { vault in
            try await vault.remove(path)
            noteContentChanged()
            try editorState.requireCurrent(vault)
            if selectedPath == path || selectedPath?.hasPrefix(path + "/") == true {
                selectedPath = nil; expectedHash = nil; expectedRevision = nil; savedText = ""; editorText = ""
            }
            try await refresh(vault)
            try editorState.requireCurrent(vault)
            statusMessage = "Moved to Recovery."
        }
    }

    private func openRecovery() {
        perform { vault in
            let items = try await vault.recovery()
            try editorState.requireCurrent(vault)
            recovery = items
            showingRecovery = true
        }
    }

    private func recover(_ item: NativeMemoryVault.Recovery) {
        perform { vault in
            try await vault.recover(item)
            noteContentChanged()
            let items = try await vault.recovery()
            try await refresh(vault)
            try editorState.requireCurrent(vault)
            recovery = items
            statusMessage = "Recovered \(item.path)."
        }
    }

    private func setDefault(_ path: String) {
        perform { vault in
            try await vault.setDefault(path)
            let latest = try await vault.configuration()
            try editorState.requireCurrent(vault)
            configuration = latest
            statusMessage = "Default write destination: \(path)."
        }
    }

    private func togglePin(_ path: String) {
        perform { vault in
            try await vault.togglePin(path)
            let latest = try await vault.configuration()
            try editorState.requireCurrent(vault)
            configuration = latest
            try await refreshPins(vault)
        }
    }
}
