import AppKit
import FusionCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor struct NativeVaultSyncPanel: View {
    @Environment(NativeVaultSyncDriver.self) private var driver: NativeVaultSyncDriver?
    let profile: LocalProfileID
    let vault: NativeMemoryVault?
    let bookmarks: NativeMemoryGalaxyBookmarks
    let canChangeVault: @MainActor () -> Bool
    let refreshLocal: @MainActor () async -> Void

    private struct Review: Identifiable {
        let id = UUID()
        let session: NativeVaultSyncDriver.Session
        let archive: NativeMemoryVaultPortability.Archive
        let backup: Data
        let mappings: [NativeVaultSyncWorkspaceMapping]
        let preview: NativeVaultSyncMigrationPreview
    }

    private struct UndoReview {
        let session: NativeVaultSyncDriver.Session
        let receipt: NativeVaultSyncJournal.MigrationReceipt
    }

    private struct InboundReview: Identifiable {
        let id = UUID()
        let session: NativeVaultSyncDriver.Session
        let current: NativeMemoryGalaxyBookmarks.Record
        let archive: NativeVaultSyncCapturedArchive
    }

    private struct LocalUndoReview {
        let current: NativeMemoryGalaxyBookmarks.Record
        let undo: NativeMemoryGalaxyBookmarks.HostedUndo
    }

    @State private var inboundReview: InboundReview?
    @State private var localUndo: LocalUndoReview?
    @State private var showingLocalUndo = false
    @State private var showingBackupRemoval = false
    @State private var outboundConfirmation: NativeVaultSyncDriver.Session?
    @State private var undoConfirmation: UndoReview?
    @State private var task: Task<Void, Never>?
    @State private var hold: UUID?
    @State private var review: Review?
    @State private var savedBackup = false
    @State private var showingOutbound = false
    @State private var showingUndo = false
    @State private var showingConflicts = false
    @State private var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(heading).font(.callout.weight(.medium))
                    .accessibilityIdentifier("fusion.memory.vault.sync.status")
                Spacer(minLength: 10)
                if let current = bookmarks.record(profile), let undo = bookmarks.hostedUndo(profile) {
                    Button("Undo local move…") {
                        localUndo = LocalUndoReview(current: current, undo: undo)
                        showingLocalUndo = true
                    }
                    .disabled(task != nil || driver?.syncing == true || !canChangeVault())
                    Button("Remove previous-vault backup…") {
                        localUndo = LocalUndoReview(current: current, undo: undo)
                        showingBackupRemoval = true
                    }
                    .disabled(task != nil || driver?.syncing == true || !canChangeVault())
                }
                if driver?.session != nil {
                    Button("Sync now") { driver?.checkSoon() }.disabled(driver?.syncing == true)
                    Menu("Hosted vault") {
                        Button("Review transfer to hosted…") {
                            outboundConfirmation = driver?.session
                            showingOutbound = outboundConfirmation != nil
                        }
                        Button("Move hosted vault to this Mac…", action: reviewInbound)
                            .disabled(!canChangeVault())
                        Button("Undo hosted transfer…") {
                            if let session = driver?.session, let receipt = driver?.status?.migration {
                                undoConfirmation = UndoReview(session: session, receipt: receipt)
                                showingUndo = true
                            }
                        }
                            .disabled(driver?.status?.migration == nil)
                        if driver?.status?.migrationPaused == true || bookmarks.isLocalMovePaused(profile) {
                            Button("Resume sync") { resume() }
                        }
                        if driver?.status?.conflicts.isEmpty == false {
                            Button("Review conflicts…") { showingConflicts = true }
                        }
                    }.disabled(task != nil || driver?.syncing == true)
                }
            }
            if let settings = driver?.status?.settings, vault != nil {
                Text("Source of truth: " + (settings.sourceOfTruth == .mac ? "This Mac" : "Hosted"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let detail = note ?? driver?.notice {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .onChange(of: driver?.session?.access.generation) { _, _ in clear() }
        .onChange(of: bookmarks.revisions[profile]) { _, _ in clear() }
        .onDisappear { clear() }
        .confirmationDialog("Review transfer to hosted?", isPresented: $showingOutbound, titleVisibility: .visible,
                            presenting: outboundConfirmation) { session in
            Button("Request Preview") { beginOutbound(session) }
        } message: { _ in
            Text("The signed-in Fusion server receives a copy of the reviewed local vault archive to calculate the preview.")
        }
        .confirmationDialog("Undo hosted transfer?", isPresented: $showingUndo, titleVisibility: .visible,
                            presenting: undoConfirmation) { confirmed in
            Button("Undo Hosted Transfer") { undoHosted(confirmed) }
        } message: { _ in
            Text("Restore the hosted vault from its retained checkpoint. Sync will pause to keep the restored state.")
        }
        .confirmationDialog("Undo local vault move?", isPresented: $showingLocalUndo, titleVisibility: .visible,
                            presenting: localUndo) { confirmed in
            Button("Restore Previous Vault") { undoLocal(confirmed) }
        } message: { _ in
            Text("Restore the previous vault selection and pause sync. The transferred vault and backup are kept.")
        }
        .confirmationDialog("Remove previous-vault backup?", isPresented: $showingBackupRemoval,
                            titleVisibility: .visible, presenting: localUndo) { confirmed in
            Button("Move Backup to Trash", role: .destructive) { removeBackup(confirmed) }
        } message: { _ in
            Text("This moves the backup to the macOS Trash and removes Undo for this transfer. Your original and current vault stay intact.")
        }
        .sheet(item: $inboundReview, onDismiss: {
            endReview()
        }) { value in inboundSheet(value) }
        .sheet(item: $review, onDismiss: endReview) { value in reviewSheet(value) }
        .sheet(isPresented: $showingConflicts) { conflictSheet }
    }

    private var heading: String {
        guard vault != nil, let driver, driver.session != nil else { return "Local only" }
        if bookmarks.isLocalMovePaused(profile) { return "Local only" }
        if driver.syncing { return "Syncing" }
        if let status = driver.status {
            if status.migrationPaused { return "Local only" }
            if status.offline { return "Offline (\(status.queued) queued)" }
            if !status.conflicts.isEmpty { return "Conflicts (\(status.conflicts.count))" }
            if status.queued > 0 { return "Syncing" }
            return "Synced"
        }
        return "Local only"
    }

    private func clear() {
        task?.cancel()
        task = nil
        review = nil
        inboundReview = nil
        localUndo = nil
        showingLocalUndo = false
        showingBackupRemoval = false
        showingConflicts = false
        showingOutbound = false
        showingUndo = false
        outboundConfirmation = nil
        undoConfirmation = nil
        note = nil
        endReview()
    }

    private func endReview() {
        if let hold { driver?.endReview(hold) }
        hold = nil
        savedBackup = false
    }

    private func beginOutbound(_ confirmed: NativeVaultSyncDriver.Session) {
        guard (try? confirmed.check()) != nil, let driver, let token = driver.beginReview() else { return }
        hold = token
        perform { session, vault in
            let backup = try await vault.exportArchive(includeHistory: true)
            let archive = try Self.hostedArchive(NativeMemoryVaultPortability.decode(backup))
            let mappings = NativeMemoryVaultPortability.archiveWorkspaceKeys(archive).map {
                NativeVaultSyncWorkspaceMapping(sourceWorkspaceKey: $0, targetWorkspaceKey: $0)
            }
            let plan = try await session.access.client.previewMigration(archive: archive, workspaceMappings: mappings,
                importWorkspaceConfigs: true, importHistory: true)
            try session.check()
            review = Review(session: session, archive: archive, backup: backup, mappings: mappings, preview: plan)
        } onFailure: {
            endReview()
        }
    }

    private func reviewSheet(_ value: Review) -> some View {
        let counts = value.preview.counts
        return VStack(alignment: .leading, spacing: 10) {
            Text("Hosted vault preview").font(.headline)
            Text("\(counts.create) new · \(counts.update) updates · \(counts.conflict) conflicts · \(counts.unchanged) unchanged")
            Text("\(value.archive.stats.bytes.formatted()) bytes · \(value.preview.directories) folders · \(value.preview.revisions) revisions")
            if !value.preview.items.isEmpty {
                List(value.preview.items, id: \.targetPath) { item in
                    LabeledContent(item.status.rawValue.capitalized, value: item.targetPath)
                }.frame(height: 175)
            }
            if !value.preview.directoryConflicts.isEmpty {
                Text("Folder conflicts: " + value.preview.directoryConflicts.joined(separator: ", "))
                    .foregroundStyle(.secondary)
            }
            if let note { Text(note).font(.caption) }
            HStack {
                Button("Save Full Local Backup…") { saveBackup(value) }.disabled(task != nil)
                Button("Apply Reviewed Transfer") { applyOutbound(value) }
                    .disabled(!savedBackup || task != nil || counts.create + counts.update + value.preview.directories == 0)
                Spacer()
                Button("Done") { review = nil }.disabled(task != nil)
            }
        }
        .padding(20)
        .frame(width: 580)
    }

    private func saveBackup(_ value: Review) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "fusion-vault-before-hosted-migration.json"
        panel.prompt = "Save Backup"
        panel.begin { response in
            guard response == .OK, let url = panel.url, review?.id == value.id else { return }
            perform { _, vault in
                try value.session.check()
                try await vault.publishExport(value.backup, to: url)
                try value.session.check()
                savedBackup = true
                note = "Full local backup saved."
            }
        }
    }

    private func applyOutbound(_ value: Review) {
        guard savedBackup else { return }
        perform { _, vault in
            try value.session.check()
            // Export timestamps vary. Compare the entire portable payload other
            // than that timestamp before authorizing the reviewed upload.
            let current = try NativeMemoryVaultPortability.decode(await vault.exportArchive(includeHistory: true))
            func fingerprint(_ archive: NativeMemoryVaultPortability.Archive) throws -> Data {
                var json = try JSONSerialization.jsonObject(with: NativeMemoryVaultPortability.encode(archive)) as? [String: Any] ?? [:]
                json.removeValue(forKey: "exportedAt")
                return try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
            }
            guard try fingerprint(current) == fingerprint(NativeMemoryVaultPortability.decode(value.backup)) else { throw NativeMemoryVault.Failure.conflict }
            let selected = value.preview.items.filter { $0.status == .create || $0.status == .update }.map(\.targetPath)
            let request = try value.session.access.client.prepareMigrationApply(archive: value.archive,
                workspaceMappings: value.mappings, importWorkspaceConfigs: true, importHistory: true,
                planId: value.preview.planId, selectedPaths: selected)
            let outcome = try await value.session.coordinator.performMigration(request, client: value.session.access.client, check: value.session.check)
            try value.session.check()
            guard case .migrationApplied = outcome else { throw NativeVaultSyncError.migrationConflict }
            review = nil
            endReview()
            note = "Hosted transfer committed. Sync paused to preserve Undo."
        }
    }

    private func undoHosted(_ confirmed: UndoReview) {
        guard (try? confirmed.session.check()) != nil, let driver, let token = driver.beginReview() else { return }
        hold = token
        perform { session, _ in
            defer { endReview() }
            let request = try await session.coordinator.undoRequest(expecting: confirmed.receipt, client: session.access.client, check: session.check)
            let outcome = try await session.coordinator.performMigration(request, client: session.access.client, check: session.check)
            try session.check()
            guard case .migrationUndone = outcome else { throw NativeVaultSyncError.migrationConflict }
            note = "Hosted vault restored. Sync paused."
        } onFailure: { endReview() }
    }

    private func resume() {
        guard let current = bookmarks.record(profile) else { return }
        perform { session, _ in
            try await session.coordinator.resumeAfterMigration(check: session.check)
            try session.check()
            try bookmarks.resumeAfterLocalMove(current)
            driver?.checkSoon()
        }
    }

    static func hostedArchive(_ full: NativeMemoryVaultPortability.Archive) throws -> NativeMemoryVaultPortability.Archive {
        let syncable = NativeVaultSyncCoordinator.shouldSync
        let directories = full.directories.filter(syncable)
        let documents = full.documents.filter { syncable($0.path) }
        let history = full.history?.filter { syncable($0.path) }
        let settings = full.workspaceConfigs.map { item in
            NativeMemoryVaultPortability.WorkspaceConfig(workspaceKey: item.workspaceKey, config: .init(
                version: item.config.version, includeShared: item.config.includeShared,
                selectedPaths: item.config.selectedPaths.filter(syncable),
                defaultWriteFolder: item.config.defaultWriteFolder.flatMap { syncable($0) ? $0 : nil },
                workspacePresentation: item.config.workspacePresentation))
        }
        let versions = history?.flatMap(\.revisions) ?? []
        let bytes = documents.reduce(0) { $0 + $1.size } + versions.reduce(0) { $0 + $1.size }
        let result = NativeMemoryVaultPortability.Archive(kind: full.kind, version: full.version,
            exportedAt: full.exportedAt, directories: directories, documents: documents,
            workspaceConfigs: settings, history: history,
            stats: .init(directories: directories.count, documents: documents.count, revisions: versions.count, bytes: bytes))
        try NativeMemoryVaultPortability.validate(result)
        return result
    }

    private func reviewInbound() {
        guard task == nil, canChangeVault(), let current = bookmarks.record(profile),
              let driver, let token = driver.beginReview() else { return }
        hold = token
        perform { session, _ in
            let archive = try await driver.archiveCapture.collect(using: session.access.client)
            try session.check()
            try bookmarks.requireCurrent(current, profile: profile)
            inboundReview = InboundReview(session: session, current: current, archive: archive)
        } onFailure: { endReview() }
    }

    private func inboundSheet(_ value: InboundReview) -> some View {
        let counts = value.archive.stats
        return VStack(alignment: .leading, spacing: 10) {
            Text("Move hosted vault to this Mac").font(.headline)
            Text("\(counts.documents) notes · \(counts.directories) folders · \(counts.revisions) revisions")
            Text("\(counts.bytes.formatted()) bytes · \(value.archive.workspaceKeys.count) workspaces")
            Text("Fusion will save a full backup and open a new local vault. The previous vault stays intact.")
                .foregroundStyle(.secondary)
            if let note { Text(note).font(.caption) }
            HStack {
                Button("Choose Folder and Move…") { chooseInboundParent(value) }
                    .disabled(task != nil || !canChangeVault())
                Spacer()
                Button("Cancel") {
                    driver?.discardArchiveReview()
                    inboundReview = nil
                }.disabled(task != nil)
            }
        }.padding(20).frame(width: 530)
    }

    private func chooseInboundParent(_ value: InboundReview) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Move Vault Here"
        panel.begin { response in
            guard response == .OK, let parent = panel.url, inboundReview?.id == value.id else { return }
            perform { _, source in
                _ = try await NativeHostedVaultMove.apply(value.archive, into: parent, source: source,
                    current: value.current, bookmarks: bookmarks, session: value.session, canChangeVault: canChangeVault)
                inboundReview = nil
                endReview()
            }
        }
    }

    private func undoLocal(_ confirmed: LocalUndoReview) {
        guard task == nil, canChangeVault(), driver?.syncing != true else { return }
        if let driver, driver.session != nil {
            guard let token = driver.beginReview() else { return }
            hold = token
        }
        task = Task {
            defer {
                if !Task.isCancelled {
                    task = nil
                    endReview()
                }
            }
            do {
                try await NativeHostedVaultMove.undo(confirmed.undo, current: confirmed.current,
                    bookmarks: bookmarks, canChangeVault: canChangeVault)
            } catch {
                guard !Task.isCancelled else { return }
                note = "The previous vault or backup could not be verified. The current vault is still selected."
            }
        }
    }

    private func removeBackup(_ confirmed: LocalUndoReview) {
        guard task == nil, canChangeVault(), driver?.syncing != true else { return }
        task = Task {
            defer { if !Task.isCancelled { task = nil } }
            do {
                try await NativeHostedVaultMove.removePreviousBackup(confirmed.undo, current: confirmed.current,
                                                                     bookmarks: bookmarks)
                if !Task.isCancelled { note = "Previous vault backup moved to the Trash." }
            } catch {
                if !Task.isCancelled { note = "Fusion could not move the verified backup to the Trash. Your vaults were kept." }
            }
        }
    }

    private var conflictSheet: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Vault conflicts").font(.headline)
            Text("Your originals are kept. Verified hosted versions can be saved separately on this Mac.")
                .foregroundStyle(.secondary)
            List(driver?.status?.conflicts ?? []) { conflict in
                LabeledContent(conflict.path, value: conflict.hosted == nil ? "Missing on server" : "Hosted version available")
            }.frame(height: 160)
            if let note { Text(note).font(.caption) }
            HStack {
                Button("Save Hosted Conflict Copies", action: saveConflictCopies)
                    .disabled(task != nil || driver?.status?.conflicts.contains(where: { $0.hosted != nil }) != true)
                Spacer()
                Button("Done") { showingConflicts = false }.disabled(task != nil)
            }
        }.padding(20).frame(width: 530)
    }

    private func saveConflictCopies() {
        guard let conflicts = driver?.status?.conflicts else { return }
        perform { session, vault in
            var notes = [NativeVaultSyncNote]()
            for conflict in conflicts {
                guard let hosted = conflict.hosted else { continue }
                let remote = try await session.access.client.note(path: conflict.path)
                guard remote.revision == hosted else { throw NativeVaultSyncError.feedGap }
                notes.append(remote)
            }
            try session.check()
            let archive = Self.conflictCopyArchive(notes)
            let preview = try await vault.previewArchive(archive, mappings: [], includeHistory: false)
            try await vault.applyImport(preview, publication: session.access.publication)
            try session.check()
            await refreshLocal()
            note = "Hosted conflict copies are kept in Shared › Hosted conflicts."
        }
    }

    static func conflictCopyArchive(_ notes: [NativeVaultSyncNote]) -> NativeMemoryVaultPortability.Archive {
        let documents = notes.map { note in
            let ext = (note.path as NSString).pathExtension
            let name = NativeMemoryVaultPortability.digest(note.path + ":" + note.revision)
            return NativeMemoryVaultPortability.Document(path: "\(NativeVaultSyncCoordinator.conflictFolder)/\(name).\(ext)",
                size: note.size, updatedAt: note.updatedAt, hash: note.revision, content: note.content)
        }
        let directories = documents.isEmpty ? [] : [NativeVaultSyncCoordinator.conflictFolder]
        return .init(kind: "fusion.memory-vault", version: 1,
            exportedAt: ISO8601DateFormatter().string(from: Date()), directories: directories, documents: documents,
            workspaceConfigs: [], history: nil, stats: .init(directories: directories.count, documents: documents.count, revisions: 0,
                bytes: documents.reduce(0) { $0 + $1.size }))
    }

    private func perform(
        _ operation: @escaping @MainActor (NativeVaultSyncDriver.Session, NativeMemoryVault) async throws -> Void,
        onFailure: @escaping @MainActor () -> Void = {}
    ) {
        guard task == nil, let session = driver?.session, let vault else { onFailure(); return }
        note = nil
        task = Task {
            defer { if !Task.isCancelled { task = nil } }
            do {
                try session.check()
                try await operation(session, vault)
            } catch {
                guard !Task.isCancelled, driver?.session?.access.generation == session.access.generation else { return }
                note = error as? NativeVaultSyncError == .migrationConflict
                    ? "The vault changed. Review a new plan before trying again."
                    : "This action could not be verified. Any journaled request will be checked before it is retried."
                onFailure()
            }
        }
    }
}
