import Foundation
import FusionCore
import Observation

/// The single process-wide owner of project recovery admission. Hosted identity
/// and WorkspaceStore drafts/layout never enter this coordinator.
@MainActor
@Observable
final class NativeProjectServices {
    struct ProfileRecoveryConfirmation: Identifiable, Equatable {
        let id: UUID
        let ownerWindowID: UUID
    }
    struct ProfileRecoveryFailure: Equatable {
        let recoveryID: UUID
        let retryID: UUID
        let message: String
    }
    enum ProfileRecoveryState: Equatable {
        case idle
        case awaitingConfirmation(ProfileRecoveryConfirmation)
        case recovering(recoveryID: UUID)
        case failed(ProfileRecoveryFailure)
    }

    let budget: ProjectResourceBudget
    let access: any ProjectProfileRecovering
    private(set) var reader: any ProjectDirectoryReading
    var cleanupWarning: String?
    private(set) var hasProfileConflict = false
    private(set) var recoveryState: ProfileRecoveryState = .idle

    @ObservationIgnored private let readerFactory: @MainActor (ProjectResourceBudget) -> any ProjectDirectoryReading
    @ObservationIgnored private let writeAccess: (any ProjectFileWriteAccessServing)?
    @ObservationIgnored private let sourceSaveRuntime: (any ProjectSourceSaveExecuting)?
    @ObservationIgnored private let savePickerFactory: @MainActor () -> any ProjectSourceSaveFolderPicking
    @ObservationIgnored private let contentAccess: (any ProjectContentAccessServing)?
    @ObservationIgnored private let languageServiceAccess: (any ProjectLanguageServiceReadServing)?
    @ObservationIgnored private let fileContentReader: any ProjectFileContentReading
    @ObservationIgnored private var windows: [UUID: WeakWindow] = [:]
    @ObservationIgnored private var recoveryTask: Task<Void, Never>?
    @ObservationIgnored private var attemptID: UUID?
    @ObservationIgnored private var recoveryCleanupWarning = false
    private var agentMutationID: UUID?

    init(profileID: LocalProfileID, budget: ProjectResourceBudget = ProjectResourceBudget(),
         access: (any ProjectProfileRecovering)? = nil,
         projectStorage: (any ProjectGrantStoring)? = nil,
         contentAccess: (any ProjectContentAccessServing)? = nil,
         languageServiceAccess: (any ProjectLanguageServiceReadServing)? = nil,
         writeAccess: (any ProjectFileWriteAccessServing)? = nil,
         sourceSaveRuntime: (any ProjectSourceSaveExecuting)? = nil,
         savePickerFactory: @escaping @MainActor () -> any ProjectSourceSaveFolderPicking = { ProjectSourceSaveFolderPicker() },
         fileContentReader: (any ProjectFileContentReading)? = nil,
         readerFactory: @escaping @MainActor (ProjectResourceBudget) -> any ProjectDirectoryReading = { LocalDirectoryReader(budget: $0) }) {
        self.budget = budget
        if let access {
            self.access = access
            // Injected metadata-only test services do not implicitly acquire
            // content authority through a conditional protocol cast.
            self.contentAccess = contentAccess
            self.languageServiceAccess = languageServiceAccess
            self.writeAccess = writeAccess
            self.sourceSaveRuntime = sourceSaveRuntime
        } else {
            let production = ProjectAccessService(
                storage: projectStorage ?? ProjectGrantStorage(budget: budget),
                budget: budget,
                profileID: profileID
            )
            self.access = production
            self.contentAccess = contentAccess ?? production
            self.languageServiceAccess = languageServiceAccess ?? production
            self.writeAccess = writeAccess ?? production
            self.sourceSaveRuntime = sourceSaveRuntime ?? ProjectSourceSaveRuntime(budget: budget)
        }
        self.savePickerFactory = savePickerFactory
        self.fileContentReader = fileContentReader ?? LocalProjectFileContentReader(budget: budget)
        self.readerFactory = readerFactory
        reader = readerFactory(budget)
    }

    var recoveryConfirmation: ProfileRecoveryConfirmation? {
        if case .awaitingConfirmation(let confirmation) = recoveryState { return confirmation }
        return nil
    }
    var profileRecoveryFailure: ProfileRecoveryFailure? {
        if case .failed(let failure) = recoveryState { return failure }
        return nil
    }
    var isRecovering: Bool {
        if case .recovering = recoveryState { return true }
        return false
    }
    var localProjectAdmissionSuspended: Bool { activeRecoveryID != nil }
    private var activeRecoveryID: UUID? {
        switch recoveryState {
        case .recovering(let id): return id
        case .failed(let failure): return failure.recoveryID
        default: return nil
        }
    }

    func makeWindow() -> ProjectWindowStore {
        let windowID = UUID()
        let preview = contentAccess.map { ProjectFilePreviewStore(windowID: windowID, access: $0,
            reader: fileContentReader, budget: budget) }
        let sourceSaves: ProjectSourceSaveController?
        if let writeAccess, let sourceSaveRuntime {
            sourceSaves = ProjectSourceSaveController(access: writeAccess, runtime: sourceSaveRuntime,
                picker: savePickerFactory(), budget: budget)
        } else { sourceSaves = nil }
        let languagePrepare: NativeLanguageServiceRegistry.Prepare? = languageServiceAccess.map { service in
            let factory = NativeLanguageServiceFactory(service: service, budget: budget)
            return { authorization in try await factory.prepare(authorization) }
        }
        let window = ProjectWindowStore(windowID: windowID, access: access, reader: reader, budget: budget, filePreview: preview, sourceSaves: sourceSaves,
            languageServicePrepare: languagePrepare,
            cleanupIssue: { [weak self] message in self?.cleanupWarning = message },
            profileConflict: { [weak self] id in
                guard let self, self.windows[id]?.value != nil else { return }
                self.hasProfileConflict = true
            },
            windowClosing: { [weak self] id in self?.windowWillClose(id) },
            windowClosed: { [weak self] id in self?.windows.removeValue(forKey: id) })
        windows[window.windowID] = WeakWindow(window)
        window.makeChatProjectWindow = { [weak self] in self?.makeWindow() }
        if agentMutationID != nil {
            window.agentMutationHold = true
            window.editors.suspendEditing(true)
        }
        if let id = activeRecoveryID {
            window.beginProfileRecovery(recoveryID: id)
            if case .failed = recoveryState { window.failProfileRecovery(id) }
        }
        return window
    }

    @discardableResult
    func requestProfileRecovery(from windowID: UUID) -> UUID? {
        guard agentMutationID == nil, recoveryState == .idle, let owner = windows[windowID]?.value else { return nil }
        let id = UUID()
        guard owner.holdProfileRecoveryConfirmation(id) else { return nil }
        recoveryState = .awaitingConfirmation(.init(id: id, ownerWindowID: windowID))
        return id
    }
    @discardableResult
    func cancelProfileRecoveryConfirmation(_ id: UUID) -> Bool {
        guard let confirmation = recoveryConfirmation, confirmation.id == id else { return false }
        windows[confirmation.ownerWindowID]?.value?.releaseProfileRecoveryConfirmation(id)
        recoveryState = .idle
        return true
    }
    @discardableResult
    func confirmProfileRecovery(_ id: UUID) -> Bool {
        guard let confirmation = recoveryConfirmation, confirmation.id == id,
              let owner = windows[confirmation.ownerWindowID]?.value,
              owner.ownsProfileRecoveryConfirmation(id) else { return false }
        owner.releaseProfileRecoveryConfirmation(id)
        recoveryCleanupWarning = false
        startRecovery(recoveryID: id)
        return true
    }
    @discardableResult
    func retryProfileRecovery(_ retryID: UUID) -> Bool {
        guard let failure = profileRecoveryFailure, failure.retryID == retryID else { return false }
        startRecovery(recoveryID: failure.recoveryID)
        return true
    }

    private func startRecovery(recoveryID: UUID) {
        let attempt = UUID(); attemptID = attempt
        recoveryState = .recovering(recoveryID: recoveryID)
        // Every registered window is gated before the first asynchronous call.
        // New windows see recoveryState and are suspended before makeWindow returns.
        let initialWindows = liveWindows()
        for window in initialWindows {
            window.beginProfileRecovery(recoveryID: recoveryID)
            window.retryProfileRecovery(recoveryID)
        }
        let retiringReader = reader
        recoveryTask = Task { [self] in
            do {
                try await access.beginProfileRecovery(recoveryID: recoveryID)
                var drainedWindows: Set<UUID> = []
                // A normal close may unregister during the actor-begin await.
                // Retain every synchronously suspended window through its drain.
                while let window = (initialWindows + liveWindows()).first(where: { !drainedWindows.contains($0.windowID) }) {
                    let outcome = await window.drainProfileRecovery(recoveryID: recoveryID)
                    guard !outcome.languageServiceCleanupPending else {
                        throw ProjectProfileRecoveryError.notQuiescent
                    }
                    recoveryCleanupWarning = recoveryCleanupWarning || outcome.cleanupWarning
                    drainedWindows.insert(window.windowID)
                }
                // cancel() only signals active workers; shutdown() is the actual
                // descriptor/child-lease barrier and makes this reader terminal.
                await retiringReader.shutdown()
                let outcome = try await access.drainProfileRecovery(recoveryID: recoveryID)
                recoveryCleanupWarning = recoveryCleanupWarning || outcome.cleanupWarning
                let snapshot = try await access.reloadProfileAfterClosingRoots(recoveryID: recoveryID)
                let replacement = readerFactory(budget)
                reader = replacement
                await bindAllWindows(recoveryID: recoveryID, reader: replacement, snapshot: snapshot)
                try await access.completeProfileRecovery(recoveryID: recoveryID)
                // A window/pane can be created during the actor release await.
                // Bind it while UI admission is STILL closed, then unlock without
                // another await between the final registry sweep and state change.
                await bindAllWindows(recoveryID: recoveryID, reader: replacement, snapshot: snapshot)
                guard attemptID == attempt else { return }
                for window in liveWindows() { window.finishProfileRecovery(recoveryID) }
                hasProfileConflict = false
                if recoveryCleanupWarning {
                    cleanupWarning = "Local roots were closed, but some saved access may remain. Review saved projects and use Forget Access if needed; no project files were deleted."
                }
                recoveryState = .idle
            } catch {
                guard attemptID == attempt else { return }
                for window in liveWindows() { window.failProfileRecovery(recoveryID) }
                recoveryState = .failed(.init(recoveryID: recoveryID, retryID: UUID(),
                    message: "Local projects remain suspended. Profile metadata or resource cleanup could not be verified. Retry Reload or quit; no folders were reopened and no saved records were reset."))
            }
        }
    }

    private func bindAllWindows(recoveryID: UUID, reader: any ProjectDirectoryReading,
                                snapshot: ProjectProfileSnapshot) async {
        while let window = liveWindows().first(where: { !$0.isBoundForProfileRecovery(recoveryID) }) {
            await window.bindProfileRecovery(recoveryID: recoveryID, reader: reader, snapshot: snapshot)
        }
    }
    private func windowWillClose(_ id: UUID) {
        if let confirmation = recoveryConfirmation, confirmation.ownerWindowID == id {
            _ = cancelProfileRecoveryConfirmation(confirmation.id)
        }
        // Once confirmed, the coordinator owns the task; closing its former
        // presenter cannot cancel shared cleanup or profile adoption.
    }
    private func liveWindows() -> [ProjectWindowStore] {
        windows = windows.filter { $0.value.value != nil }
        return windows.values.compactMap(\.value)
    }

    func acquireAgentMutation(selection: ProjectSelectionContext, review: NativeAgentMutationReview) throws -> NativeAgentEditorMutationLease {
        let current = liveWindows()
        guard agentMutationID == nil, recoveryState == .idle,
              windows[selection.windowID]?.value?.selection == selection,
              current.allSatisfy({ $0.canPrepareForQuit && $0.phase == .idle && !$0.editors.isEditingSuspended && $0.sourceSaves?.isBusy != true && $0.sourceSaves?.needsReview != true }) else {
            throw NativeAgentEditorMutationError.busy
        }
        guard current.allSatisfy({ window in window.editors.panes.values.allSatisfy { pane in
            pane.buffers.allSatisfy { $0.session.canBeginAgentMutationHold }
        } }) else { throw NativeAgentEditorMutationError.busy }
        var settlements: [(NativeAgentMutationDisposition) -> Void] = []
        for window in current {
            for (paneID, pane) in window.editors.panes {
                for buffer in pane.buffers {
                    guard let source = buffer.document.source else { continue }
                    let path = source.relativePath.components.map { String(decoding: $0.bytes, as: UTF8.self) }.joined(separator: "/")
                    let sameRoot = source.rootIdentity == selection.rootIdentity
                    let affected = source.fileIdentity == review.sourceIdentity || (sameRoot && review.affectedPaths.contains {
                        path.compare($0, options: [.caseInsensitive, .diacriticInsensitive],
                                     locale: Locale(identifier: "en_US_POSIX")) == .orderedSame
                    })
                    guard affected else { continue }
                    // shortcut: aliases and path operations remain blocked, expand only with an authenticated multi-path settlement.
                    guard review.operation == .replaceFile, sameRoot,
                          path.utf8.elementsEqual(review.path.utf8) else { throw NativeAgentEditorMutationError.openFile }
                    let document = buffer.document, generation = buffer.sourceGeneration
                    let ownerSelection = window.selection
                    let admitted = window.isSourceSaveEligible(bufferID: buffer.id, paneID: paneID)
                    settlements.append { disposition in
                        if case .noCommit = disposition { return }
                        if case .verified(let receipt) = disposition,
                           receipt.reviewID == review.id, receipt.rootIdentity == selection.rootIdentity,
                           admitted, window.selection == ownerSelection,
                           window.editors.panes[paneID] === pane,
                           pane.buffers.contains(where: { $0 === buffer }),
                           pane.isAdmittedSourceEditor(buffer.id),
                           buffer.reconcileAgentReplacement(receipt, expected: document, sourceGeneration: generation) {
                            return
                        }
                        buffer.detachSourceAfterAgentMutation()
                    }
                }
            }
        }
        return beginAgentHold(selection: selection, current: current, settlement: { disposition in
            for settle in settlements { settle(disposition) }
        })
    }

    func acquireAgentCommand(selection: ProjectSelectionContext) throws -> NativeAgentEditorMutationLease {
        let current = liveWindows()
        guard agentMutationID == nil, recoveryState == .idle,
              windows[selection.windowID]?.value?.selection == selection,
              current.allSatisfy({ $0.canPrepareForQuit && $0.phase == .idle && !$0.editors.isEditingSuspended && $0.sourceSaves?.isBusy != true && $0.sourceSaves?.needsReview != true }) else {
            throw NativeAgentEditorMutationError.busy
        }
        try validateCommandBuffers(current, held: false)
        let lease = beginAgentHold(selection: selection, current: current)
        do {
            // Observable hold setters can reenter admission; inspect the current registry after freezing.
            let held = liveWindows()
            guard recoveryState == .idle, windows[selection.windowID]?.value?.selection == selection,
                  held.allSatisfy({ $0.canContinueHeldAgentCommand }) else {
                throw NativeAgentEditorMutationError.busy
            }
            try validateCommandBuffers(held, held: true)
            return lease
        } catch {
            lease.release()
            throw error
        }
    }

    func agentCommandTabBlockers(selection: ProjectSelectionContext, scope: NativeAgentCommandEditorScope) throws
        -> [NativeAgentCommandTabBlocker] {
        let current = try chatCommandWindows(selection)
        return commandSourceTabs(current, selection: selection, scope: scope)
            .filter { $0.buffer.isModified }.map(\.reference)
    }

    func acquireChatAgentCommand(selection: ProjectSelectionContext, scope: NativeAgentCommandEditorScope) throws
        -> NativeAgentEditorMutationLease {
        let current = try chatCommandWindows(selection)
        guard !commandSourceTabs(current, selection: selection, scope: scope).contains(where: { $0.buffer.isModified }) else {
            throw NativeAgentEditorMutationError.dirtyCommandTabs
        }
        var snapshots: [(CommandSourceTab, AgentWorkspaceMetadata?)] = []
        let lease = beginAgentHold(selection: selection, current: current) { disposition in
            if case .noCommit = disposition { return }
            for (tab, before) in snapshots where tab.isCurrent {
                if let before, before == tab.sourceMetadata() { continue }
                // Keep the tab and its text visible, but a changed file can no
                // longer use the old source-save observation.
                tab.buffer.detachSourceAfterAgentMutation()
            }
        }
        do {
            let held = liveWindows()
            guard recoveryState == .idle, windows[selection.windowID]?.value?.selection == selection,
                  held.allSatisfy({ $0.canContinueHeldAgentCommand }) else {
                throw NativeAgentEditorMutationError.busy
            }
            try validateCommandBuffers(held, held: true, permitsOpenSourceTabs: true)
            let tabs = commandSourceTabs(held, selection: selection, scope: scope)
            guard !tabs.contains(where: { $0.buffer.isModified }) else {
                throw NativeAgentEditorMutationError.dirtyCommandTabs
            }
            snapshots = tabs.map { ($0, $0.sourceMetadata()) }
            return lease
        } catch {
            lease.release()
            throw error
        }
    }

    func closeAgentCommandTabs(selection: ProjectSelectionContext, scope: NativeAgentCommandEditorScope,
                               expected: [NativeAgentCommandTabBlocker],
                               isCurrent: @escaping @MainActor () -> Bool) async throws {
        guard isCurrent(), !expected.isEmpty,
              try agentCommandTabBlockers(selection: selection, scope: scope) == expected else {
            throw NativeAgentEditorMutationError.commandTabsChanged
        }
        let byWindow = Dictionary(grouping: expected, by: \.windowID)
        var remaining = expected
        for id in byWindow.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard isCurrent(), try agentCommandTabBlockers(selection: selection, scope: scope) == remaining,
                  let owner = windows[id]?.value, let close = owner.keepAndCloseAgentCommandTabs,
                  let tabs = byWindow[id] else {
                throw NativeAgentEditorMutationError.commandTabsChanged
            }
            try await close(tabs, isCurrent)
            remaining.removeAll { $0.windowID == id }
        }
    }

    private func chatCommandWindows(_ selection: ProjectSelectionContext) throws -> [ProjectWindowStore] {
        let current = liveWindows()
        guard agentMutationID == nil, recoveryState == .idle, selection.agentAccessIsCurrent,
              windows[selection.windowID]?.value?.selection == selection,
              current.allSatisfy({ $0.canPrepareForQuit && $0.phase == .idle && !$0.editors.isEditingSuspended &&
                  $0.sourceSaves?.isBusy != true && $0.sourceSaves?.needsReview != true }) else {
            throw NativeAgentEditorMutationError.busy
        }
        try validateCommandBuffers(current, held: false, permitsOpenSourceTabs: true)
        return current
    }

    @MainActor
    private struct CommandSourceTab {
        let window: ProjectWindowStore
        let pane: EditorPaneStore
        let buffer: EditorBufferStore
        let reference: NativeAgentCommandTabBlocker
        let source: EditorSourceBinding
        let location: (rootPath: String, relativePath: String)?

        var isCurrent: Bool {
            window.editors.panes[pane.paneID] === pane && pane.buffers.contains(where: { $0 === buffer }) &&
                buffer.sourceGeneration == reference.sourceGeneration && buffer.document.revision == reference.revision &&
                buffer.document.source == source
        }

        func sourceMetadata() -> AgentWorkspaceMetadata? {
            guard let location,
                  let root = try? AgentWorkspaceRoot(url: URL(fileURLWithPath: location.rootPath)),
                  (try? ProjectDescriptorIdentity.read(root.descriptor.value).fileIdentity) == source.rootIdentity,
                  let (file, _) = try? root.open(path: location.relativePath, directory: false),
                  (try? ProjectDescriptorIdentity.read(file.value).fileIdentity) == source.fileIdentity else { return nil }
            return try? file.metadata()
        }
    }

    private func commandSourceTabs(_ windows: [ProjectWindowStore], selection: ProjectSelectionContext,
                                   scope: NativeAgentCommandEditorScope) -> [CommandSourceTab] {
        if scope == .readOnly { return [] }
        let projectPath: String?
        if case .project(let path) = scope, Self.isDirectory(path, identity: selection.rootIdentity) { projectPath = path }
        else { projectPath = nil }
        return windows.flatMap { window in
            window.editors.panes.values.flatMap { pane in
                pane.buffers.compactMap { buffer -> CommandSourceTab? in
                    guard let source = buffer.document.source,
                          buffer.sourceStatus != .detachedSnapshot || pane.isAdmittedSourceEditor(buffer.id) else { return nil }
                    let location = Self.sourceLocation(source, in: window)
                    if let projectPath, let location, source.rootIdentity != selection.rootIdentity {
                        let locale = Locale(identifier: "en_US_POSIX")
                        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
                        let candidate = location.rootPath + "/" + location.relativePath
                        guard candidate.range(of: projectPath + "/", options: options.union(.anchored), locale: locale) != nil
                        else { return nil }
                    }
                    let reference = NativeAgentCommandTabBlocker(windowID: window.windowID, paneID: pane.paneID,
                        bufferID: buffer.id, sourceGeneration: buffer.sourceGeneration, revision: buffer.document.revision)
                    return CommandSourceTab(window: window, pane: pane, buffer: buffer, reference: reference,
                        source: source, location: location)
                }
            }
        }.sorted {
            ($0.reference.windowID.uuidString, $0.reference.paneID.uuidString, $0.reference.bufferID.uuidString) <
                ($1.reference.windowID.uuidString, $1.reference.paneID.uuidString, $1.reference.bufferID.uuidString)
        }
    }

    private static func sourceLocation(_ source: EditorSourceBinding, in window: ProjectWindowStore)
        -> (rootPath: String, relativePath: String)? {
        guard let selection = window.selection, selection.rootIdentity == source.rootIdentity,
              source.windowID == window.windowID, source.profileID == selection.profileID,
              let root = selection.capturedRootDisplayPath, isDirectory(root, identity: source.rootIdentity) else { return nil }
        let names = source.relativePath.components.compactMap { String(bytes: $0.bytes, encoding: .utf8) }
        guard names.count == source.relativePath.components.count else { return nil }
        return (root, names.joined(separator: "/"))
    }

    private static func isDirectory(_ path: String, identity: ProjectFileIdentity) -> Bool {
        guard let held = try? AgentWorkspaceRoot.openAbsoluteDirectory(path) else { return false }
        return (try? ProjectDescriptorIdentity.read(held.value).fileIdentity) == identity
    }

    func acquireReviewedFileWrite(selection: ProjectSelectionContext,
                                  paths: Set<ProjectRelativePath>) throws -> NativeAgentEditorMutationLease {
        let current = liveWindows()
        guard agentMutationID == nil, recoveryState == .idle,
              windows[selection.windowID]?.value?.selection == selection,
              current.allSatisfy({ $0.canPrepareForQuit && $0.phase == .idle &&
                  !$0.editors.isEditingSuspended && $0.sourceSaves?.isBusy != true && $0.sourceSaves?.needsReview != true }) else {
            throw NativeAgentEditorMutationError.busy
        }
        let targets = paths.map(\.checkpointDisplayPath)
        let affected = try current.flatMap { window in
            try window.editors.panes.values.flatMap { pane in
                try pane.buffers.filter { buffer in
                    guard buffer.session.canBeginAgentMutationHold, buffer.isSourceSaveQuiescent else {
                        throw NativeAgentEditorMutationError.busy
                    }
                    guard let source = buffer.document.source, source.rootIdentity == selection.rootIdentity,
                          targets.contains(where: {
                              $0.compare(source.relativePath.checkpointDisplayPath,
                                         options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                          }) else { return false }
                    guard !buffer.document.isModified else { throw NativeAgentEditorMutationError.openFile }
                    return true
                }
            }
        }
        return beginAgentHold(selection: selection, current: current) { disposition in
            if case .noCommit = disposition { return }
            for buffer in affected { buffer.detachSourceAfterAgentMutation() }
        }
    }

    private func validateCommandBuffers(_ windows: [ProjectWindowStore], held: Bool,
                                        permitsOpenSourceTabs: Bool = false) throws {
        for window in windows {
            for pane in window.editors.panes.values {
                for buffer in pane.buffers {
                    guard buffer.session.canBeginAgentMutationHold, buffer.isSourceSaveQuiescent,
                          buffer.session.isEditingSuspended == held else { throw NativeAgentEditorMutationError.busy }
                    // Unknown command paths still block every live source; detached bindings are origin metadata only.
                    guard permitsOpenSourceTabs || buffer.document.source == nil ||
                        (buffer.sourceStatus == .detachedSnapshot && !pane.isAdmittedSourceEditor(buffer.id)) else {
                        throw NativeAgentEditorMutationError.openCommandFiles
                    }
                }
            }
        }
    }

    private func beginAgentHold(selection: ProjectSelectionContext, current: [ProjectWindowStore],
                                settlement: ((NativeAgentMutationDisposition) -> Void)? = nil) -> NativeAgentEditorMutationLease {
        let id = UUID(); agentMutationID = id
        for window in current {
            window.agentMutationHold = true
            window.editors.suspendEditing(true)
            window.filePreview?.closePreview()
        }
        return NativeAgentEditorMutationLease(settlement: settlement) { [self] in
            guard agentMutationID == id else { return }
            agentMutationID = nil
            for window in liveWindows() where window.agentMutationHold {
                window.agentMutationHold = false
                window.editors.suspendEditing(false)
                if window.selection?.rootIdentity == selection.rootIdentity {
                    for tree in window.trees.values { Task { await tree.refresh(.root) } }
                }
            }
        }
    }
    func waitForProfileRecovery() async { await recoveryTask?.value }

    private final class WeakWindow {
        weak var value: ProjectWindowStore?
        init(_ value: ProjectWindowStore) { self.value = value }
    }
}
