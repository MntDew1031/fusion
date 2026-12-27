import Darwin
import Foundation
import FusionCore
import Observation

/// Presentation and loss coordination for one window's manual terminals.
/// Construction, restoration and visibility never launch or stop a process.
@MainActor @Observable
final class WorkspaceTerminalStore {
    struct Receipt: Equatable {
        fileprivate let storeID: UUID
        fileprivate let registry: WorkspaceTerminalRegistry.Receipt?
        var hasSessions: Bool { registry?.bindings.isEmpty == false }
        let requiresStopReview: Bool
    }
    enum Failure: Error { case admissionClosed, staleReceipt, composition, helperChanged, unsettled }
    typealias HelperResolver = @MainActor () throws -> URL

    let windowID: UUID
    private(set) var renderers: [UUID: NativeTerminalRendererBinding] = [:]
    private(set) var launchingPaneIDs: Set<UUID> = []
    private var reservedSnippetPaneIDs: Set<UUID> = []
    private(set) var issue: String?
    private(set) var startupProfiles: [UUID: NativeTerminalStartupProfile] = [:]
    private(set) var startupDecisions: [UUID: NativeTerminalStartupStore.Decision] = [:]
    @ObservationIgnored private let startupStore = NativeTerminalStartupStore()
    private(set) var isInputFrozen = false
    @ObservationIgnored private let storeID = UUID()
    @ObservationIgnored private let resolveHelper: HelperResolver
    @ObservationIgnored private let launcher: WorkspaceTerminalRegistry.Launcher?
    @ObservationIgnored private var registry: WorkspaceTerminalRegistry?
    @ObservationIgnored private var helper: URL?
    @ObservationIgnored private var hold: Hold?
    @ObservationIgnored private var permanentlyClosed = false

    init(windowID: UUID = UUID(), resolveHelper: @escaping HelperResolver,
         launcher: WorkspaceTerminalRegistry.Launcher? = nil) {
        self.windowID = windowID; self.resolveHelper = resolveHelper; self.launcher = launcher
    }

    var hasMarkedText: Bool { renderers.values.contains(where: \.hasMarkedText) }
    var occupiedCount: Int { registry?.occupiedCount ?? 0 }

    func initialDirectory(paneID: UUID) -> URL? {
        registry?.binding(paneID: paneID)?.initialProject?.directory
    }

    func hasSession(paneID: UUID) -> Bool {
        registry?.binding(paneID: paneID) != nil
    }

    func sshHostID(paneID: UUID) -> UUID? { registry?.binding(paneID: paneID)?.sshHostID }

    func canStartSSH(paneID: UUID) -> Bool {
#if FUSION_CHATSTORE_69E_QA_PROFILE && !FUSION_SSH_RECONNECT_QA_PROFILE
        return false
#else
        guard hold == nil, !permanentlyClosed, !launchingPaneIDs.contains(paneID) else { return false }
        guard let binding = registry?.binding(paneID: paneID) else { return canStart(paneID: paneID) }
        guard binding.sshHostID != nil else { return false }
        if let renderer = renderers[paneID] { return renderer.canReconnect }
        return registry?.failedBeforeOwningSession(paneID: paneID) == true
#endif
    }

    func canStart(paneID: UUID) -> Bool {
        hold == nil && !permanentlyClosed && !launchingPaneIDs.contains(paneID) &&
        !hasSession(paneID: paneID) && occupiedCount < WorkspaceTerminalRegistry.maximumOccupiedSessions
    }

    func importStartupProfile(_ url: URL, paneID: UUID) {
        guard canStart(paneID: paneID) else { return }
        do {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let profile = try NativeTerminalStartupProfile.read(url)
            if let previous = startupProfiles[paneID] { startupStore.revoke(previous) }
            startupProfiles[paneID] = profile
            startupDecisions[paneID] = startupStore.decision(for: profile)
            issue = nil
        } catch { issue = "Profile could not be imported. Use a JSON profile with a supported system shell, bounded command and FUSION_PROFILE_ environment names." }
    }

    func decideStartup(paneID: UUID, project: WorkspaceTerminalRegistry.InitialProject?, approve: Bool,
                       shellSetup: NativeTerminalShellSetup = .isolated) {
        guard canStart(paneID: paneID), let profile = startupProfiles[paneID] else { return }
        do {
            if approve {
                guard let project else { throw NativeTerminalStartupStore.Failure.approvalRequired }
                try startupStore.approveOnce(profile, scope: .init(windowID: windowID, paneID: paneID, project: project, shellSetup: shellSetup))
            } else { try startupStore.deny(profile) }
            startupDecisions[paneID] = startupDecision(paneID: paneID, project: project, shellSetup: shellSetup)
            issue = nil
        } catch { issue = "The startup decision could not be saved. The profile will not run." }
    }

    func startupDecision(paneID: UUID, project: WorkspaceTerminalRegistry.InitialProject?,
                         shellSetup: NativeTerminalShellSetup = .isolated) -> NativeTerminalStartupStore.Decision {
        _ = startupDecisions[paneID] // Observe decision changes while the policy stays outside Observation.
        guard let profile = startupProfiles[paneID] else { return .unreviewed }
        let scope = project.map { NativeTerminalStartupScope(windowID: windowID, paneID: paneID, project: $0, shellSetup: shellSetup) }
        return startupStore.decision(for: profile, scope: scope)
    }

    func removeStartup(paneID: UUID) {
        guard canStart(paneID: paneID), let profile = startupProfiles[paneID] else { return }
        do {
            try startupStore.forget(profile)
            startupProfiles.removeValue(forKey: paneID); startupDecisions.removeValue(forKey: paneID)
            issue = nil
        } catch { issue = "The saved startup denial could not be removed." }
    }

    func stop(paneID: UUID) async {
        guard hold == nil, !permanentlyClosed, !hasMarkedText,
              let registry, let binding = registry.capture(paneIDs: [paneID]).bindings.first else { return }
        do { try await registry.stop(binding: binding); adoptRenderers() }
        catch { issue = "Terminal could not stop. Its session and output are still retained." }
    }

    func interrupt(paneID: UUID) async {
        guard hold == nil, !permanentlyClosed, !hasMarkedText,
              let binding = renderers[paneID] else { return }
        do { try await binding.session.interrupt(identity: binding.identity) }
        catch { issue = "Interrupt is unavailable or terminal input is full. You can still stop the session." }
    }

    /// Explicit manual action only. Recheck the fixed bundle helper on each
    /// launch; a surviving session keeps its original directory and generation.
    @discardableResult
    func start(paneID: UUID, project: WorkspaceTerminalRegistry.InitialProject,
               shellSetup: NativeTerminalShellSetup = .isolated, reserveInputForSnippet: Bool = false) async -> Bool {
        guard canStart(paneID: paneID) else { return false }
        if reserveInputForSnippet { reservedSnippetPaneIDs.insert(paneID) }
        return await launch(paneID: paneID, project: project, shellSetup: shellSetup)
    }

    func releaseSnippetInput(paneID: UUID) {
        guard reservedSnippetPaneIDs.remove(paneID) != nil, !isInputFrozen,
              let renderer = renderers[paneID] else { return }
        _ = renderer.setInputEnabled(true)
    }

    @discardableResult
    func startSSH(paneID: UUID, launch ssh: NativeSSHLaunch, reserveInputForSnippet: Bool = false) async -> Bool {
        guard canStartSSH(paneID: paneID) else { return false }
        let previous = registry?.binding(paneID: paneID)
        guard previous == nil || previous?.sshHostID == ssh.hostID else { return false }
        if reserveInputForSnippet { reservedSnippetPaneIDs.insert(paneID) }
        return await launch(paneID: paneID, project: nil, shellSetup: .isolated, ssh: ssh, replacing: previous)
    }

    private func launch(paneID: UUID, project: WorkspaceTerminalRegistry.InitialProject?,
                        shellSetup: NativeTerminalShellSetup, ssh: NativeSSHLaunch? = nil,
                        replacing previous: WorkspaceTerminalRegistry.Binding? = nil) async -> Bool {
        issue = nil
        do {
            let verified = try resolveHelper()
            guard hold == nil, !permanentlyClosed else { throw Failure.admissionClosed }
            if let helper, helper != verified { throw Failure.helperChanged }
            if registry == nil {
                helper = verified
                registry = WorkspaceTerminalRegistry(windowID: windowID, helper: verified, launcher: launcher)
            }
            guard let registry else { return false }
            launchingPaneIDs.insert(paneID)
            defer { launchingPaneIDs.remove(paneID) }
            // Keep launch admission closed for this pane until the registry adopts or fails.
            let approved: NativeTerminalStartupApproval?
            if let project, let profile = startupProfiles[paneID] {
                approved = try startupStore.consumeApproval(for: profile, scope: .init(windowID: windowID, paneID: paneID, project: project, shellSetup: shellSetup))
                startupDecisions[paneID] = startupStore.decision(for: profile)
            } else {
                approved = nil
            }
            _ = try await registry.launch(paneID: paneID, project: project, startup: approved, shellSetup: shellSetup,
                                          ssh: ssh, replacing: previous, admitsReplacement: { [self] in
                                              hold == nil && !permanentlyClosed
                                          })
            adoptRenderers()
            return true
        } catch {
            adoptRenderers() // A failed/cancelled launch may still own a child.
            issue = error is NativeTerminalStartupStore.Failure
                ? "Review and approve this exact startup profile once, or remove it to start the default shell."
                : (ssh == nil
                   ? "Terminal could not start. Its session is retained if cleanup is still pending."
                   : "SSH could not start. Any earlier terminal output is retained.")
            return false
        }
    }

    func capture(paneIDs: Set<UUID>? = nil) -> Receipt {
        let captured = registry?.capture(paneIDs: paneIDs)
        // Exited is final for this exact generation. This skips only the live
        // job prompt; actual actor settlement still gates drain and removal.
        let needsReview = captured?.bindings.contains(where: needsStopReview) ?? false
        return Receipt(storeID: storeID, registry: captured, requiresStopReview: needsReview)
    }

    private func needsStopReview(_ binding: WorkspaceTerminalRegistry.Binding) -> Bool {
        if binding.sshHostID != nil, registry?.failedBeforeOwningSession(paneID: binding.paneID) == true { return false }
        guard let renderer = renderers[binding.paneID], renderer.identity == binding.identity else { return true }
        return renderer.state != .exited
    }

    func hasActiveSession(projectKey: String) -> Bool {
        terminalsForUpdate(capture()).contains { $0.initialProject?.project?.key == projectKey }
    }

    func terminalsForUpdate(_ receipt: Receipt) -> [WorkspaceTerminalRegistry.Binding] {
        guard matches(receipt) else { return [] }
        return receipt.registry?.bindings.filter {
            registry?.failedBeforeOwningSession(paneID: $0.paneID) != true && needsStopReview($0)
        } ?? []
    }

    func sessionForUpdate(_ binding: WorkspaceTerminalRegistry.Binding) -> NativeTerminalSession? {
        try? registry?.session(for: binding)
    }

    func stopForUpdate(_ binding: WorkspaceTerminalRegistry.Binding, receipt: Receipt) async -> Bool {
        guard hold == nil, !permanentlyClosed, !hasMarkedText, matches(receipt),
              receipt.registry?.bindings.contains(binding) == true, let registry else { return false }
        do {
            var status = try await registry.stop(binding: binding)
            let deadline = ContinuousClock.now + .seconds(3)
            while !status.isSettled, status.session?.state != .ownershipUnknown, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
                guard matches(receipt) else { return false }
                status = try await registry.status(for: binding)
            }
            adoptRenderers()
            return status.isSettled && matches(receipt)
        } catch { return false }
    }

    func matches(_ receipt: Receipt) -> Bool {
        guard receipt.storeID == storeID else { return false }
        if let captured = receipt.registry { return registry?.matches(captured) == true }
        return registry == nil
    }

    /// Synchronous UI freeze, before the global quit barrier begins awaiting.
    /// Actor holds are acquired only by quiesce; no process is stopped here.
    func freeze(_ receipt: Receipt, attemptID: UUID) -> Bool {
        guard hold == nil, matches(receipt), !hasMarkedText else { return false }
        hold = Hold(id: attemptID, receipt: receipt)
        isInputFrozen = true
        for renderer in renderers.values { _ = renderer.setInputEnabled(false) }
        return matches(receipt) && !hasMarkedText
    }

    func quiesce(_ receipt: Receipt, attemptID: UUID) async -> Bool {
        guard let held = exactHold(receipt, attemptID), !held.released, matches(receipt) else { return false }
        guard let captured = receipt.registry, let registry else { return true }
        do {
            try registry.beginHold(receipt: captured, attemptID: attemptID)
            let ready = try await registry.acquireInputHolds(receipt: captured, attemptID: attemptID)
            adoptRenderers() // Includes owners returned by a pending launch.
            return ready && hold === held && !held.released && matches(receipt)
        } catch { return false }
    }

    /// Release exact actor holds before a caller reopens workspace admission.
    /// After committed Stop this clears coordination only; it cannot thaw a shell.
    func release(_ receipt: Receipt, attemptID: UUID) async {
        guard let held = exactHold(receipt, attemptID), !held.released else { return }
        if let removal = held.removal { _ = await removal.value }
        guard hold === held, !held.released else { return }
        if let captured = receipt.registry, let registry, registry.activeAttemptID == attemptID {
            do { try await registry.releaseInputHolds(receipt: captured, attemptID: attemptID) }
            catch { issue = "Terminal input is still held while closing finishes."; return }
        }
        guard hold === held else { return }
        held.released = true
    }

    /// Also supports cancellation before quiescence began, when no actor hold
    /// exists. Refuses to reopen UI while any acquired/committed hold remains.
    @discardableResult
    func thaw(_ receipt: Receipt, attemptID: UUID) -> Bool {
        guard let held = exactHold(receipt, attemptID), registry?.activeAttemptID != attemptID else { return false }
        held.released = true; hold = nil
        isInputFrozen = permanentlyClosed
        if !permanentlyClosed {
            for renderer in renderers.values { _ = renderer.setInputEnabled(true) }
        }
        return true
    }

    /// No owner or renderer is removed here: a later window may reject quit.
    /// The caller commits layout loss only after every required drain succeeds.
    func stopAndDrain(_ receipt: Receipt, attemptID: UUID, detachPersistent: Bool = false) async -> Bool {
        guard let held = exactHold(receipt, attemptID), !held.released, matches(receipt) else { return false }
        guard let captured = receipt.registry, let registry else { held.hasSuccessfulDrain = true; return true }
        do {
            let outcome = try await registry.commitStopAndDrain(receipt: captured, attemptID: attemptID, detachPersistent: detachPersistent)
            adoptRenderers()
            guard hold === held, matches(receipt) else { return false }
            if !outcome.isSettled {
                var programs = outcome.survivingPrograms.map { "“\($0)”" }
                if outcome.hasUnreadableProgram { programs.append("an unknown program (its name could not be read)") }
                if programs.isEmpty {
                    issue = "Terminal cleanup is incomplete. Keep the pane open and try again."
                } else {
                    issue = "Terminal cleanup is incomplete. Still running: \(programs.joined(separator: ", ")). Keep the pane open and wait for cleanup before trying again."
                }
            } else if issue?.hasPrefix("Terminal cleanup is incomplete.") == true {
                issue = nil
            }
            held.hasSuccessfulDrain = outcome.isSettled
            return outcome.isSettled
        } catch {
            issue = "Terminal could not finish closing. Its process and output remain owned by this window."
            return false
        }
    }

    /// Called after exact committed loss, never on hide or a cancelled review.
    /// Requires fresh actor settlement; retained failed launches have no renderer.
    func removeSettled(_ receipt: Receipt, attemptID: UUID) async -> Bool {
        guard let held = exactHold(receipt, attemptID), !held.released,
              held.hasSuccessfulDrain, !hasMarkedText else { return false }
        if let removal = held.removal { return await removal.value }
        guard let captured = receipt.registry, let registry else { return true }
        let removal = Task { [self, held] in
            for binding in captured.bindings where !held.removed.contains(binding.identity) {
                do {
                    guard hold === held, !held.released,
                          let status = try? await registry.status(for: binding), status.isSettled,
                          hold === held, !held.released else { return false }
                    if let renderer = renderers[binding.paneID] {
                        // A failed replacement has no child and still shows the earlier SSH transcript.
                        let retainsPriorTranscript = status.launchState == .failed && renderer.isRemote &&
                            renderer.sshHostID == binding.sshHostID
                        guard renderer.identity == binding.identity || retainsPriorTranscript,
                              await renderer.disposeIfExited(), hold === held, !held.released else { return false }
                    }
                    try await registry.removeSettled(binding: binding)
                    guard hold === held, !held.released else { return false }
                    held.removed.insert(binding.identity)
                    renderers.removeValue(forKey: binding.paneID)
                } catch { return false }
            }
            return true
        }
        held.removal = removal
        let result = await removal.value
        held.removal = nil
        return result
    }

    /// Actual native close retains this async cleanup owner even after the view
    /// disappears. Normal close already drained; forced close still fails visibly
    /// through the workspace's cleanup outcome instead of dropping a process.
    func finishClosedWindow() async -> Bool {
        closeLaunchAdmission()
        let receipt = hold?.receipt ?? capture(), id = hold?.id ?? UUID()
        if hold == nil, !freeze(receipt, attemptID: id) { return false }
        var ready = registry?.activeHoldPhase == .committed
        if !ready { ready = await quiesce(receipt, attemptID: id) }
        var removed = false
        if ready, await stopAndDrain(receipt, attemptID: id, detachPersistent: true) {
            removed = await removeSettled(receipt, attemptID: id)
        }
        // A failed acquisition must not cache failure forever. Clearing this
        // coordination attempt never reopens permanent launch/UI admission.
        await release(receipt, attemptID: id)
        _ = thaw(receipt, attemptID: id)
        return removed && occupiedCount == 0
    }

    func closeLaunchAdmission() {
        permanentlyClosed = true
        registry?.closeLaunchAdmission()
        isInputFrozen = true
        for renderer in renderers.values { _ = renderer.setInputEnabled(false) }
    }

    func status(paneID: UUID) async -> WorkspaceTerminalRegistry.Status? {
        guard let registry, let binding = registry.capture(paneIDs: [paneID]).bindings.first else { return nil }
        return try? await registry.status(for: binding)
    }

    private func adoptRenderers() {
        guard let registry else { return }
        for binding in registry.capture().bindings {
            guard let session = try? registry.session(for: binding) else { continue }
            if let existing = renderers[binding.paneID] {
                existing.reconnect(to: session,
                    inputEnabled: !isInputFrozen && !reservedSnippetPaneIDs.contains(binding.paneID))
                continue
            }
            let renderer = NativeTerminalRendererBinding(session: session)
            if isInputFrozen || reservedSnippetPaneIDs.contains(binding.paneID) {
                _ = renderer.setInputEnabled(false)
            }
            renderers[binding.paneID] = renderer
        }
    }

    private func exactHold(_ receipt: Receipt, _ id: UUID) -> Hold? {
        guard let hold, hold.id == id, hold.receipt == receipt else { return nil }
        return hold
    }
    private final class Hold {
        let id: UUID
        let receipt: Receipt
        var released = false
        var hasSuccessfulDrain = false
        var removed: Set<TerminalSessionIdentity> = []
        var removal: Task<Bool, Never>?
        init(id: UUID, receipt: Receipt) { self.id = id; self.receipt = receipt }
    }
}

@MainActor
extension WorkspaceStore {
    var terminalStartupProject: WorkspaceTerminalRegistry.InitialProject? {
        guard let directory = terminalStartDirectory, let projects, projects.phase == .idle,
              let selection = projects.selection else { return nil }
        return .init(project: selectedChatProject, grantID: selection.grantID, directory: directory)
    }
}
