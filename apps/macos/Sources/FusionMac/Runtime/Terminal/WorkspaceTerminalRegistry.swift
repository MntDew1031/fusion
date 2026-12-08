import Foundation
import FusionCore

/// Window-owned manual terminals. The registry has no visibility lifecycle,
/// persistence, automatic restart, model API or authority derived from metadata.
@MainActor
final class WorkspaceTerminalRegistry {
    struct InitialProject: Equatable, Sendable {
        let project: NativeChatProjectReference?
        let grantID: ProjectGrantID?
        let directory: URL
        let expectedRootIdentity: ProjectFileIdentity?

        init(project: NativeChatProjectReference?, grantID: ProjectGrantID?, directory: URL,
             expectedRootIdentity: ProjectFileIdentity? = nil) {
            self.project = project; self.grantID = grantID; self.directory = directory
            self.expectedRootIdentity = expectedRootIdentity
        }
    }
    struct Binding: Equatable, Sendable {
        let windowID: UUID
        let paneID: UUID
        let identity: TerminalSessionIdentity
        let initialProject: InitialProject?
        let sshHostID: UUID?
        let shellSetup: NativeTerminalShellSetup
    }
    struct Receipt: Equatable, Sendable {
        fileprivate let registryID: UUID
        fileprivate let revision: UUID
        let bindings: [Binding]
    }
    enum HoldPhase: Equatable, Sendable { case reserved, acquiring, held, releasing, committing, draining, committed }
    enum LaunchState: Equatable, Sendable { case launching, adopted, failed, identityMismatch }
    struct Status: Sendable {
        let binding: Binding
        let launchState: LaunchState
        let session: NativeTerminalSession.Snapshot?
        var isSettled: Bool {
            if let session { return session.state == .exited }
            return launchState == .failed
        }
    }
    struct DrainOutcome: Sendable {
        let statuses: [Status]
        let survivingPrograms: [String]
        let hasUnreadableProgram: Bool
        var isSettled: Bool { statuses.allSatisfy(\.isSettled) }
    }
    enum Failure: Error {
        case admissionClosed, capacity, paneOccupied, staleBinding, staleReceipt
        case attemptMismatch, invalidPhase, inputNotHeld, launchIdentityMismatch
    }
    /// Injectable factory must return every spawned owner, including when
    /// cancelled; it may throw only before it owns a child (same as native launch).
    typealias Launcher = @MainActor (URL, URL, TerminalSessionIdentity, ProjectFileIdentity?) async throws -> NativeTerminalSession

    static let maximumOccupiedSessions = 4
    let windowID: UUID
    private let registryID = UUID()
    private var revision = UUID()
    private let helper: URL
    private let launcher: Launcher?
    private var entries: [UUID: Entry] = [:]
    private var attempt: HoldAttempt?
    private var permanentlyClosed = false

    /// The helper is an internal caller dependency, never project/model config.
    /// Production must supply the verified signed bundle helper before UI launch.
    init(windowID: UUID, helper: URL, launcher: Launcher? = nil) {
        self.windowID = windowID; self.helper = helper
        self.launcher = launcher
    }

    var occupiedCount: Int { entries.count }
    var isLaunchAdmissionClosed: Bool { permanentlyClosed || attempt != nil }
    var activeAttemptID: UUID? { attempt?.id }
    var activeHoldPhase: HoldPhase? { attempt?.phase }

    /// Irreversible window shutdown admission only. It neither drops a pending
    /// launch nor stops a terminal before the caller's global approval barrier.
    func closeLaunchAdmission() { permanentlyClosed = true }

    /// Reserve capacity and immutable association before spawning. Replacing a
    /// settled SSH generation first rechecks its drained actor and admission.
    /// A registry-owned task adopts every returned actor before any later await.
    /// Cancellation may stop it, but can never free its slot or discard its owner.
    func launch(paneID: UUID, project: InitialProject? = nil, startup: NativeTerminalStartupApproval? = nil,
                shellSetup: NativeTerminalShellSetup = .isolated, ssh: NativeSSHLaunch? = nil,
                replacing previous: Binding? = nil,
                admitsReplacement: @MainActor () -> Bool = { true }) async throws -> Binding {
        guard !isLaunchAdmissionClosed else { throw Failure.admissionClosed }
        if let startup {
            guard startup.scope.windowID == windowID, startup.scope.paneID == paneID,
                  startup.scope.project == project, startup.scope.shellSetup == shellSetup else { throw NativeTerminalStartupStore.Failure.approvalRequired }
        }
        guard (project == nil) != (ssh == nil) else { throw Failure.invalidPhase }
        if let previous {
            guard let ssh, startup == nil, shellSetup == .isolated, previous.paneID == paneID,
                  previous.sshHostID == ssh.hostID else { throw Failure.staleBinding }
            let prior = try requireEntry(previous)
            guard prior.launchTask == nil else { throw Failure.invalidPhase }
            let observed = await status(prior)
            guard !isLaunchAdmissionClosed, admitsReplacement(), entries[paneID] === prior, observed.isSettled,
                  (observed.session?.pendingOutputBytes ?? 0) == 0 else { throw Failure.invalidPhase }
        } else {
            guard entries[paneID] == nil else { throw Failure.paneOccupied }
            guard entries.count < Self.maximumOccupiedSessions else { throw Failure.capacity }
        }
        try Task.checkCancellation()
        let binding = Binding(windowID: windowID, paneID: paneID, identity: .init(), initialProject: project,
                              sshHostID: ssh?.hostID, shellSetup: shellSetup)
        let entry = Entry(binding: binding)
        entries[paneID] = entry; revision = UUID()
        let launch = Task { [self, entry] in
            defer { entry.launchTask = nil }
            do {
                let owner: NativeTerminalSession
                if let launcher, let project {
                    guard startup == nil, shellSetup == .isolated else { throw NativeTerminalStartupStore.Failure.approvalRequired }
                    owner = try await launcher(helper, project.directory, binding.identity, project.expectedRootIdentity)
                } else {
                    owner = try await NativeTerminalSession.launch(helper: helper, directory: project?.directory,
                                                                  identity: binding.identity, startup: startup, shellSetup: shellSetup, ssh: ssh,
                                                                  expectedRootIdentity: project?.expectedRootIdentity)
                }
                entry.session = owner // Adopt before cancellation/identity/error handling.
                guard owner.identity == binding.identity, owner.shellSetup == binding.shellSetup,
                      owner.sshHostID == binding.sshHostID else {
                    entry.launchState = .identityMismatch
                    try? await owner.stop(identity: owner.identity)
                    throw Failure.launchIdentityMismatch
                }
                entry.launchState = .adopted
                if entry.stopRequested { try? await owner.stop(identity: owner.identity) }
                return owner
            } catch {
                if entry.session == nil { entry.launchState = .failed }
                throw error
            }
        }
        entry.launchTask = launch
        return try await withTaskCancellationHandler(operation: {
            _ = try await launch.value
            return binding
        }, onCancel: {
            Task { @MainActor [self, entry] in
                entry.stopRequested = true
                entry.launchTask?.cancel()
                if let session = entry.session { try? await session.stop(identity: session.identity) }
                // Entry cannot be replaced/removed until real settlement.
                _ = self
            }
        })
    }

    func binding(paneID: UUID) -> Binding? { entries[paneID]?.binding }

    func failedBeforeOwningSession(paneID: UUID) -> Bool { entries[paneID]?.launchState == .failed }

    func session(for binding: Binding) throws -> NativeTerminalSession? {
        let entry = try requireEntry(binding)
        guard entry.launchState != .identityMismatch else { throw Failure.launchIdentityMismatch }
        return entry.launchTask == nil ? entry.session : nil
    }

    func status(for binding: Binding) async throws -> Status {
        let entry = try requireEntry(binding)
        let status = await status(entry)
        guard entries[binding.paneID] === entry else { throw Failure.staleBinding }
        return status
    }

    func capture(paneIDs: Set<UUID>? = nil) -> Receipt {
        let bindings = entries.values.map(\.binding)
            .filter { paneIDs == nil || paneIDs!.contains($0.paneID) }
            .sorted { $0.paneID.uuidString < $1.paneID.uuidString }
        return Receipt(registryID: registryID, revision: revision, bindings: bindings)
    }

    /// Lifecycle/output ticks do not mutate membership receipts. A reserved
    /// launch adopts into the same binding; association can never be retargeted.
    func matches(_ receipt: Receipt) -> Bool {
        receipt.registryID == registryID && receipt.revision == revision &&
            receipt.bindings.allSatisfy { entries[$0.paneID]?.binding == $0 }
    }

    func beginHold(receipt: Receipt, attemptID: UUID) throws {
        if let attempt {
            guard attempt.id == attemptID, attempt.receipt == receipt else { throw Failure.attemptMismatch }
            guard attempt.phase == .reserved || attempt.phase == .acquiring || attempt.phase == .held else {
                throw Failure.invalidPhase
            }
            return
        }
        guard matches(receipt) else { throw Failure.staleReceipt }
        attempt = HoldAttempt(id: attemptID, receipt: receipt,
                              entries: try receipt.bindings.map { try requireEntry($0) })
    }

    /// Return false on partial acquisition. Keep the attempt and acquired holds
    /// until the caller awaits release; never silently reopen launch admission.
    func acquireInputHolds(receipt: Receipt, attemptID: UUID) async throws -> Bool {
        let held = try requireAttempt(receipt, attemptID)
        guard held.phase == .reserved || held.phase == .acquiring || held.phase == .held else {
            throw Failure.invalidPhase
        }
        if let acquisition = held.acquisition {
            let ready = await acquisition.value
            return ready && attempt === held && held.phase == .held && matches(receipt)
        }
        if held.phase == .held { return matches(receipt) }
        guard held.phase == .reserved else { throw Failure.invalidPhase }
        held.phase = .acquiring
        let acquisition = Task { [self, held] in
            guard matches(receipt) else { return false }
            for entry in held.entries {
                if let launch = entry.launchTask { _ = try? await launch.value }
                guard attempt === held, held.phase == .acquiring, matches(receipt) else { return false }
                guard entry.launchState != .identityMismatch else { return false }
                guard let session = entry.session else {
                    guard entry.launchState == .failed else { return false }
                    continue // Failed-before-owner launch is already settled.
                }
                let snapshot = await session.snapshot()
                guard attempt === held, held.phase == .acquiring, matches(receipt) else { return false }
                if snapshot.inputFrozen { continue }
                if snapshot.state == .starting || snapshot.state == .running {
                    do {
                        try await session.holdInput(identity: entry.binding.identity, attemptID: held.id)
                        held.acquired.insert(entry.binding.identity)
                    } catch { return false }
                } else { return false }
                guard attempt === held, held.phase == .acquiring, matches(receipt) else { return false }
            }
            held.phase = .held
            return true
        }
        held.acquisition = acquisition
        let ready = await acquisition.value
        return ready && attempt === held && held.phase == .held && matches(receipt)
    }

    /// Rollback also works after a receipt becomes stale. Identity is the exact
    /// stored attempt, not a newly captured set. Wait for any in-flight acquire
    /// before releasing so a late successful actor hold cannot escape rollback.
    func releaseInputHolds(receipt: Receipt, attemptID: UUID) async throws {
        let held = try requireAttempt(receipt, attemptID)
        if let rollback = held.rollback { await rollback.value; return }
        guard held.commit == nil else { throw Failure.invalidPhase }
        held.phase = .releasing
        let rollback = Task { [self, held] in
            if let acquisition = held.acquisition { _ = await acquisition.value }
            for entry in held.entries where held.acquired.contains(entry.binding.identity) {
                if let session = entry.session {
                    // A lifecycle/direct Stop may already have consumed our hold.
                    // Exact actor checks cannot release a different attempt.
                    try? await session.releaseInputHold(identity: entry.binding.identity, attemptID: held.id)
                }
            }
            if attempt === held { attempt = nil }
        }
        held.rollback = rollback
        await rollback.value
    }

    /// Stop every captured owner before waiting for exit. Timeout is an outcome,
    /// never disposal: unresolved owners and their original receipt stay retained.
    /// A completed unresolved drain can be retried under the same committed hold.
    func commitStopAndDrain(receipt: Receipt, attemptID: UUID, detachPersistent: Bool = false) async throws -> DrainOutcome {
        let held = try requireAttempt(receipt, attemptID)
        if let commit = held.commit { return try await commit.value }
        guard held.phase == .held || held.phase == .committed else { throw Failure.invalidPhase }
        guard matches(receipt) else { throw Failure.staleReceipt }
        held.phase = .committing
        let commit = Task { [self, held] in
            do {
                // Validate every actor before the first destructive operation.
                for entry in held.entries {
                    if let session = entry.session {
                        let snapshot = await session.snapshot()
                        guard attempt === held, matches(receipt) else { throw Failure.staleReceipt }
                        guard snapshot.inputFrozen || snapshot.inputHoldAttemptID == held.id else {
                            throw Failure.inputNotHeld
                        }
                    }
                }
                for entry in held.entries {
                    entry.stopRequested = true
                    if let session = entry.session {
                        let snapshot = await session.snapshot()
                        if snapshot.inputHoldAttemptID == held.id {
                            held.didBeginStop = true
                            try await session.commitInputHoldForStop(identity: entry.binding.identity, attemptID: held.id, detachPersistent: detachPersistent)
                        } else {
                            guard snapshot.inputFrozen else { throw Failure.inputNotHeld }
                            held.didBeginStop = true
                            try await session.stop(identity: session.identity, detachPersistent: detachPersistent)
                        }
                    }
                }
                held.phase = .draining
                let deadline = ProcessInfo.processInfo.systemUptime + 3
                var statuses: [Status] = []
                repeat {
                    statuses = []
                    for entry in held.entries { statuses.append(await status(entry)) }
                    if statuses.allSatisfy(\.isSettled) { break }
                    if statuses.contains(where: { $0.session?.state == .ownershipUnknown }) { break }
                    try? await Task.sleep(nanoseconds: 10_000_000)
                } while ProcessInfo.processInfo.systemUptime < deadline
                var names = Set<String>()
                var unreadable = false
                for (entry, observed) in zip(held.entries, statuses) where !observed.isSettled {
                    guard let session = entry.session else { unreadable = true; continue }
                    let programs = await session.survivingProgramNames()
                    names.formUnion(programs.names)
                    unreadable = unreadable || programs.unreadable
                }
                held.phase = .committed; held.commit = nil
                return DrainOutcome(statuses: statuses, survivingPrograms: names.sorted(),
                                    hasUnreadableProgram: unreadable)
            } catch {
                // Once any Stop was attempted, never represent the whole set as
                // reversibly held again, even if a later actor rejects its call.
                held.phase = held.didBeginStop ? .committed : .held
                held.commit = nil
                throw error
            }
        }
        held.commit = commit
        return try await commit.value
    }

    /// Manual Stop supersedes any actor hold but never removes this entry.
    /// Pending launches are joined and adopted before Stop can complete.
    func stop(binding: Binding) async throws -> Status {
        let entry = try requireEntry(binding)
        entry.stopRequested = true
        if let launch = entry.launchTask { launch.cancel(); _ = try? await launch.value }
        if let session = entry.session { try await session.stop(identity: session.identity, requestedByUser: true) }
        return await status(entry)
    }

    /// Explicit committed pane loss/removal only, never tab hiding. Require a
    /// fresh actual exit observation; cached state or PID guesses cannot dispose.
    func removeSettled(binding: Binding) async throws {
        let entry = try requireEntry(binding)
        if let attempt {
            guard attempt.phase == .committed, attempt.entries.contains(where: { $0 === entry }) else {
                throw Failure.invalidPhase
            }
        }
        guard entry.launchTask == nil else { throw Failure.invalidPhase }
        let observed = await status(entry)
        guard entries[binding.paneID] === entry else { throw Failure.staleBinding }
        if let attempt {
            guard attempt.phase == .committed, attempt.entries.contains(where: { $0 === entry }) else {
                throw Failure.invalidPhase
            }
        }
        guard observed.isSettled else { throw Failure.invalidPhase }
        entries.removeValue(forKey: binding.paneID); revision = UUID()
    }

    private func requireEntry(_ binding: Binding) throws -> Entry {
        guard binding.windowID == windowID, let entry = entries[binding.paneID], entry.binding == binding else {
            throw Failure.staleBinding
        }
        return entry
    }
    private func requireAttempt(_ receipt: Receipt, _ id: UUID) throws -> HoldAttempt {
        guard let attempt, attempt.id == id, attempt.receipt == receipt else { throw Failure.attemptMismatch }
        return attempt
    }
    private func status(_ entry: Entry) async -> Status {
        let snapshot = await entry.session?.snapshot()
        return Status(binding: entry.binding, launchState: entry.launchState, session: snapshot)
    }
    @MainActor private final class Entry {
        let binding: Binding
        var session: NativeTerminalSession?
        var launchTask: Task<NativeTerminalSession, Error>?
        var launchState: LaunchState = .launching
        var stopRequested = false
        init(binding: Binding) { self.binding = binding }
    }
    @MainActor private final class HoldAttempt {
        let id: UUID
        let receipt: Receipt
        let entries: [Entry]
        var phase: HoldPhase = .reserved
        var acquired: Set<TerminalSessionIdentity> = []
        var didBeginStop = false
        var acquisition: Task<Bool, Never>?
        var rollback: Task<Void, Never>?
        var commit: Task<DrainOutcome, Error>?
        init(id: UUID, receipt: Receipt, entries: [Entry]) {
            self.id = id; self.receipt = receipt; self.entries = entries
        }
    }
}
