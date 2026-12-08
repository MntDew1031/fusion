import Foundation

/// The registry owns a transferred session from before start through physical
/// settlement. Implementations must retain their process, pipes and grants until
/// `state == .settled`; cancellation alone is never a settlement receipt.
protocol NativeLanguageServiceSession: AnyObject, Sendable {
    var selection: ProjectSelectionContext { get }
    var state: NativeLanguageServiceSessionState { get }
    func start()
    func cancel()
    func submit(_ command: NativeLanguageServiceConnection.Command) async throws -> UInt64
    func takeResult(_ requestID: UInt64) async throws -> NativeLanguageServiceConnection.Outcome?
    @discardableResult func retire(_ requestID: UInt64) -> Bool
}

enum NativeLanguageServiceSessionState: Sendable, Equatable {
    case notStarted, starting, ready, stopping, settled
}

extension NativeLanguageServiceLeaseProcess: NativeLanguageServiceSession {
    var state: NativeLanguageServiceSessionState {
        let value = snapshot
        if value.isSettled { return .settled }
        switch value.phase {
        case .notStarted: return .notStarted
        case .ready: return .ready
        case .stopping, .releasingResource, .releasingLease, .settled: return .stopping
        default: return .starting
        }
    }
}

/// One registry per workspace window. No production caller yet: document routing
/// and actual close/quit receipts must integrate this owner before UI admission.
/// A single retained supervisor joins preparation even after revocation/timeouts.
/// Never cancel that task or drop a retired admission to permit a replacement.
@MainActor
final class NativeLanguageServiceRegistry {
    /// A trusted native factory transfers a fresh, unstarted session. On throw,
    /// it must already have physically cleaned up resources that it allocated.
    /// It must not publish a process elsewhere or return someone else's session.
    typealias Prepare = @Sendable (ProjectLanguageServiceReadAuthorization) async throws -> any NativeLanguageServiceSession

    struct Limits {
        var readyTimeout: Duration = .seconds(30)
        var drainTimeout: Duration = .seconds(5)
        var valid: Bool {
            readyTimeout > .zero && readyTimeout <= .seconds(30)
                && drainTimeout > .zero && drainTimeout <= .seconds(5)
        }
    }
    enum Phase: Sendable, Equatable { case idle, preparing, starting, ready, stopping, closed }
    enum Failure: Error, Sendable, Equatable {
        case preparationFailed, invalidSession, readyTimedOut, accessRevoked, sessionStopped, cancelled
    }
    struct Snapshot: Sendable {
        let revision: UInt64
        let admissionID: UUID?
        let phase: Phase
        let failure: Failure?
        let isSettled: Bool
    }

    let windowID: UUID
    private let limits: Limits
    private var admission: Admission?
    private var closed = false
    private var revision: UInt64 = 0
    private var lastFailure: Failure?

    init(windowID: UUID, limits: Limits = .init()) {
        self.windowID = windowID; self.limits = limits
    }
    var snapshot: Snapshot {
        Snapshot(revision: revision, admissionID: admission?.id,
                 phase: admission?.phase ?? (closed ? .closed : .idle),
                 failure: admission?.failure ?? lastFailure, isSettled: admission == nil)
    }
    /// Consumers must also validate their exact document revision/binding. An
    /// earlier reference is not authority after a switch; the session itself
    /// revalidates its lease on submit/readback.
    var currentSession: (any NativeLanguageServiceSession)? {
        guard !closed, let admission, admission.failure == nil,
              admission.phase == .ready, admission.scope.isCurrent,
              admission.session?.state == .ready else { return nil }
        return admission.session
    }

    @discardableResult
    func request(scope: ProjectLanguageServiceReadScope, prepare: @escaping Prepare) -> Bool {
        guard limits.valid, !closed, admission == nil, scope.isCurrent,
              scope.selection.windowID == windowID,
              let authorization = try? scope.authorizeSession() else { return false }
        let entry = Admission(scope: scope, deadline: .now.advanced(by: limits.readyTimeout))
        admission = entry; lastFailure = nil; revision += 1
        guard scope.onRevocation({ [weak self, weak entry] in
            guard let self, let entry else { return }
            self.stop(entry, reason: .accessRevoked)
        }) else {
            admission = nil; revision += 1
            return false
        }
        // Install ownership before scheduling either task. There is no await or
        // observable callback that can admit a second preparation in this gap.
        entry.supervisor = Task { [self, entry] in
            await supervise(entry, authorization: authorization, prepare: prepare)
        }
        entry.watchdog = Task { [weak self, weak entry] in
            guard let entry else { return }
            do { try await Task.sleep(until: entry.deadline, clock: .continuous) }
            catch { return }
            guard let self, self.admission === entry, entry.phase != .ready else { return }
            self.stop(entry, reason: .readyTimedOut)
        }
        return true
    }

    func cancel() {
        if let admission { stop(admission, reason: .cancelled) }
    }
    /// Permanent admission freeze. A closed registry must remain retained in
    /// its window's quit accounting until snapshot.isSettled is true.
    func close() {
        if !closed { closed = true; revision += 1 }
        cancel()
    }
    /// Bounded observation of cancellation. Repeated calls share the original
    /// deadline; false retains all owned work. Call close() first for quit so a
    /// new admission cannot invalidate the result before the caller consumes it.
    func drain() async -> Bool {
        guard let entry = admission else { return true }
        stop(entry, reason: .cancelled)
        let deadline = entry.drainDeadline!
        while admission === entry, ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(20)) }
            catch { return false }
        }
        return admission == nil
    }

    private func stop(_ entry: Admission, reason: Failure) {
        guard admission === entry else { return }
        if entry.failure == nil { entry.failure = reason; revision += 1 }
        if entry.drainDeadline == nil { entry.drainDeadline = .now.advanced(by: limits.drainTimeout) }
        setPhase(.stopping, entry)
        entry.watchdog?.cancel()
        entry.session?.cancel()
        // Flags are frozen first: the synchronous revocation callback reenters
        // stop(), but an already-revoked scope does not invoke its handler twice.
        entry.scope.revoke()
    }
    private func setPhase(_ phase: Phase, _ entry: Admission) {
        if entry.phase != phase { entry.phase = phase; revision += 1 }
    }
    private func supervise(_ entry: Admission, authorization: ProjectLanguageServiceReadAuthorization,
                           prepare: Prepare) async {
        do {
            // A close before this scheduled task runs must not mint resources.
            guard entry.failure == nil, entry.scope.isCurrent else {
                stop(entry, reason: .accessRevoked); finish(entry); return
            }
            let session = try await prepare(authorization)
            // Own the returned session immediately, including a late result
            // from a factory that ignored revocation or took past its deadline.
            entry.session = session
            if session.selection != entry.scope.selection || session.state != .notStarted {
                stop(entry, reason: .invalidSession)
            } else if !entry.scope.isCurrent {
                stop(entry, reason: .accessRevoked)
            } else if ContinuousClock.now >= entry.deadline {
                stop(entry, reason: .readyTimedOut)
            }
            if entry.failure == nil { setPhase(.starting, entry); session.start() }
            else { session.cancel() }
            while session.state != .settled {
                if entry.failure == nil {
                    if !entry.scope.isCurrent { stop(entry, reason: .accessRevoked) }
                    else if session.state == .ready {
                        // Timer delivery can lag behind readiness when the main
                        // actor is busy. Recheck the original deadline before
                        // first publication; an already-ready session has no TTL.
                        if entry.phase != .ready && ContinuousClock.now >= entry.deadline {
                            stop(entry, reason: .readyTimedOut)
                        } else {
                            setPhase(.ready, entry); entry.watchdog?.cancel()
                        }
                    } else if session.state == .stopping { stop(entry, reason: .sessionStopped) }
                    else if ContinuousClock.now >= entry.deadline { stop(entry, reason: .readyTimedOut) }
                }
                // This task is intentionally never cancelled. It owns the join
                // even if a UI observer gives up waiting or the registry closes.
                try? await Task.sleep(for: .milliseconds(20))
            }
            if entry.failure == nil { stop(entry, reason: .sessionStopped) }
        } catch {
            stop(entry, reason: .preparationFailed)
        }
        finish(entry)
    }
    private func finish(_ entry: Admission) {
        guard admission === entry else { return }
        // Preparation returned/threw and every transferred owner settled. Do not
        // clear this slot from cancel(), timeout observation or scope revocation.
        precondition(entry.session == nil || entry.session?.state == .settled)
        entry.watchdog?.cancel(); entry.watchdog = nil
        entry.scope.revoke()
        lastFailure = entry.failure
        entry.session = nil; entry.supervisor = nil
        admission = nil; revision += 1
    }
    private final class Admission {
        let id = UUID()
        let scope: ProjectLanguageServiceReadScope
        let deadline: ContinuousClock.Instant
        var phase: Phase = .preparing
        var failure: Failure?
        var drainDeadline: ContinuousClock.Instant?
        var session: (any NativeLanguageServiceSession)?
        var supervisor: Task<Void, Never>?
        var watchdog: Task<Void, Never>?
        init(scope: ProjectLanguageServiceReadScope, deadline: ContinuousClock.Instant) {
            self.scope = scope; self.deadline = deadline
        }
    }
}
