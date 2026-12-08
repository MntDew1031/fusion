import Foundation

/// Owns a native lease from first claim through launch work, persistent helper
/// settlement and physical security-scope release. Register this owner before
/// start(), wire scope revocation to cancel(), and keep it in close/quit receipts.
/// No production caller yet. Executable policy is the prepared native launcher's
/// responsibility; an arbitrary URL or this configuration is not authorization.
final class NativeLanguageServiceLeaseProcess: @unchecked Sendable {
    struct Launch: Sendable {
        let executable: URL
        let arguments: [String]
        let environment: [String: String]
        let retainedContext: any Sendable
        /// Rechecks the exact prepared helper/toolchain/root/cache identities.
        /// Must not spawn work. Tests supply a synthetic peer-only validator.
        let validate: @Sendable () throws -> Void
        let resource: (any NativeLanguageServiceLaunchResource)?
        init(executable: URL, arguments: [String], environment: [String: String], retainedContext: any Sendable,
             validate: @escaping @Sendable () throws -> Void, resource: (any NativeLanguageServiceLaunchResource)? = nil) {
            self.executable = executable; self.arguments = arguments; self.environment = environment
            self.retainedContext = retainedContext; self.validate = validate; self.resource = resource
        }
    }
    struct Limits: Sendable {
        var launchTimeout: Duration = .seconds(30)
        var drainTimeout: Duration = .seconds(5)
        var connection: NativeLanguageServiceConnection.Limits = .production
        var valid: Bool {
            launchTimeout > .zero && launchTimeout <= .seconds(30) &&
            drainTimeout > .zero && drainTimeout <= .seconds(5) && connection.valid
        }
    }
    enum Phase: Sendable, Equatable { case notStarted, claiming, preparing, starting, ready, stopping, releasingResource, releasingLease, settled }
    enum Failure: Error, Sendable, Equatable {
        case invalidConfiguration, leaseNotOwned, accessRevoked, cancelled, launchTimedOut
        case launchFailed, connectionFailed, unavailable
        case resourceUnavailable
    }
    struct Snapshot: Sendable {
        let id: UUID
        let phase: Phase
        let failure: Failure?
        let ownsLease: Bool
        let ownsResource: Bool
        let resourceDisposition: NativeLanguageServiceResourceDisposition?
        let isSettled: Bool
        let activeLeaseChecks: Int
        let connection: NativeLanguageServiceConnection.Snapshot?
    }
    let id = UUID()
    let selection: ProjectSelectionContext
    private let lease: any ProjectLanguageServiceReadLease
    private let launch: Launch
    private let limits: Limits
    private let launchDeadline: ContinuousClock.Instant
    private let lock = NSLock()
    private var phase = Phase.notStarted
    private var failure: Failure?
    private var ownsLease = false
    private var ownsResource = false
    private var resourceDisposition: NativeLanguageServiceResourceDisposition?
    private var settled = false
    private var activeLeaseChecks = 0
    private var task: Task<Void, Never>?
    private var admission: NativeOwnedDuplexProcess.Admission?
    private var process: NativeOwnedDuplexProcess?
    private var connection: NativeLanguageServiceConnection?
    private var drainDeadline: ContinuousClock.Instant?

    init(lease: any ProjectLanguageServiceReadLease, launch: Launch, limits: Limits = .init()) {
        self.lease = lease; self.launch = launch; self.limits = limits
        selection = lease.selection
        launchDeadline = .now.advanced(by: limits.launchTimeout)
    }
    var isSettled: Bool { lock.withLock { settled } }
    var snapshot: Snapshot {
        lock.withLock { Snapshot(id: id, phase: phase, failure: failure, ownsLease: ownsLease,
            ownsResource: ownsResource, resourceDisposition: resourceDisposition,
            isSettled: settled, activeLeaseChecks: activeLeaseChecks, connection: connection?.snapshot) }
    }

    /// One retained task for the service lifetime, never one Task per keystroke.
    /// Cancellation before start still claims/closes an unclaimed minted lease.
    func start() {
        lock.withLock {
            guard task == nil else { return }
            task = Task { [self] in await run() }
        }
    }
    func cancel() { fail(.cancelled); start() }

    /// A bounded observation, not permission to release on timeout. The retained
    /// task continues joining a late claim, validation, child or lease release.
    func drain() async -> Bool {
        if isSettled { return true }
        cancel()
        let end = lock.withLock { drainDeadline ?? .now }
        while !isSettled, ContinuousClock.now < end {
            await pause(.milliseconds(20))
        }
        return isSettled
    }

    /// The document coordinator must additionally validate exact editor binding,
    /// revision, selection and IME state. This owner checks live project authority.
    func submit(_ command: NativeLanguageServiceConnection.Command) async throws -> UInt64 {
        try await validateCurrentLease()
        return try lock.withLock {
            guard phase == .ready, failure == nil, let connection else { throw Failure.unavailable }
            return try connection.submit(command)
        }
    }
    func takeResult(_ requestID: UInt64) async throws -> NativeLanguageServiceConnection.Outcome? {
        try await validateCurrentLease()
        return try lock.withLock {
            guard phase == .ready, failure == nil, let connection else { throw Failure.unavailable }
            return connection.takeResult(requestID)
        }
    }
    @discardableResult func retire(_ requestID: UInt64) -> Bool {
        lock.withLock {
            guard phase == .ready, failure == nil else { return false }
            return connection?.retire(requestID) == true
        }
    }

    private func validateCurrentLease() async throws {
        try lock.withLock {
            guard phase == .ready, failure == nil, ownsLease, activeLeaseChecks < 8 else { throw Failure.unavailable }
            activeLeaseChecks += 1
        }
        defer { lock.withLock { activeLeaseChecks -= 1 } }
        do { try await lease.validate() }
        catch { fail(.accessRevoked); throw Failure.accessRevoked }
        do { try launch.resource?.revalidate() }
        catch { fail(.resourceUnavailable); throw Failure.resourceUnavailable }
        guard lock.withLock({ phase == .ready && failure == nil && ownsLease }) else { throw Failure.unavailable }
    }
    private func checkLaunch() throws {
        try lock.withLock {
            if let failure { throw failure }
            guard ContinuousClock.now < launchDeadline else { throw Failure.launchTimedOut }
        }
    }
    private func setPhase(_ value: Phase) { lock.withLock { if failure == nil { phase = value } } }
    private func run() async {
        setPhase(.claiming)
        do {
            // Claim both independent resources even if one is unavailable:
            // a failed lease claim must still drain a freshly claimed cache;
            // a duplicate cache claim must not abandon our unclaimed lease.
            var resourceClaimFailed = false
            if let resource = launch.resource {
                do {
                    try resource.claim()
                    lock.withLock { ownsResource = true }
                } catch { resourceClaimFailed = true }
            }
            do { try await lease.claim() } catch { throw Failure.leaseNotOwned }
            // No await between successful claim and recording cleanup ownership.
            lock.withLock { ownsLease = true }
            if resourceClaimFailed { throw Failure.resourceUnavailable }
            guard limits.valid else { throw Failure.invalidConfiguration }
            try checkLaunch()
            setPhase(.preparing)
            do { try await lease.validate() } catch { throw Failure.accessRevoked }
            try checkLaunch()
            try launch.validate()
            try launch.resource?.revalidate()
            do { try await lease.validate() } catch { throw Failure.accessRevoked }
            try launch.resource?.revalidate()
            try checkLaunch()
            let admission = NativeOwnedDuplexProcess.Admission(deadline: launchDeadline)
            lock.withLock {
                self.admission = admission
                if failure != nil { admission.cancel() }
            }
            setPhase(.starting)
            let child = try NativeOwnedDuplexProcess.launch(executable: launch.executable,
                arguments: launch.arguments, cwdDescriptor: lease.descriptor, environment: launch.environment,
                lifetime: Lifetime(lease: lease, context: launch.retainedContext), admission: admission)
            // Record the exact child without any throwing/await gap after spawn.
            lock.withLock { process = child }
            let connection = try NativeLanguageServiceConnection(process: child, limits: limits.connection)
            lock.withLock { self.connection = connection }
            if lock.withLock({ failure != nil }) { connection.cancel() }
            while connection.snapshot.phase == .initializing {
                await pause(.milliseconds(20))
            }
            if connection.snapshot.phase == .ready {
                do { try await lease.validate() } catch { throw Failure.accessRevoked }
                try launch.resource?.revalidate()
                // Launch timeout only spans launch preparation. Initialization
                // has its own connection deadline; a ready service has no TTL.
                lock.withLock { if failure == nil { phase = .ready } }
            } else if lock.withLock({ failure == nil }) { throw Failure.connectionFailed }
        } catch let reason as Failure { fail(reason) }
        catch { fail(.launchFailed) }

        // A healthy session remains retained here. A failed/retired owner waits
        // for both process ownership and pipe readers, even past a drain timeout.
        while let child = lock.withLock({ process }), child.snapshot.cleanup != .settled {
            let current = lock.withLock { connection }
            if let current, current.snapshot.failure != nil { fail(.connectionFailed) }
            await pause(.milliseconds(20))
        }
        // Connection processing must also settle; the child can already be
        // reaped while a last reply is awaiting its supervisor's queue.
        while let current = lock.withLock({ connection }), current.snapshot.phase != .settled {
            if current.snapshot.failure != nil { fail(.connectionFailed) }
            await pause(.milliseconds(20))
        }
        if let current = lock.withLock({ connection }), current.snapshot.failure != nil { fail(.connectionFailed) }
        lock.withLock { if phase != .releasingLease { phase = .stopping } }
        // Public validation awaits are owned work too. No new checks can enter
        // once stopping; late existing checks must finish before physical close.
        while lock.withLock({ activeLeaseChecks > 0 }) { await pause(.milliseconds(20)) }
        if let resource = launch.resource, lock.withLock({ ownsResource }) {
            lock.withLock { phase = .releasingResource }
            let disposition = await resource.finishAfterDrain()
            lock.withLock { resourceDisposition = disposition; ownsResource = false }
        }
        if lock.withLock({ ownsLease }) {
            lock.withLock { phase = .releasingLease }
            await lease.closeAfterDrain()
            lock.withLock { ownsLease = false }
        }
        lock.withLock { phase = .settled; settled = true }
    }
    private func fail(_ reason: Failure) {
        let children = lock.withLock { () -> (NativeLanguageServiceConnection?, NativeOwnedDuplexProcess?) in
            guard !settled else { return (nil, nil) }
            if failure == nil { failure = reason }
            if drainDeadline == nil { drainDeadline = .now.advanced(by: limits.valid ? limits.drainTimeout : .seconds(5)) }
            if phase != .releasingLease && phase != .releasingResource { phase = .stopping }
            admission?.cancel()
            return (connection, process)
        }
        if let connection = children.0 { connection.cancel() }
        else { children.1?.cancel() }
    }
    private func pause(_ duration: Duration) async {
        // Uncancelled owner task; caller cancellation cannot spin the join loop.
        try? await Task.sleep(for: duration)
    }
    private struct Lifetime: Sendable {
        let lease: any ProjectLanguageServiceReadLease
        let context: any Sendable
    }
}
