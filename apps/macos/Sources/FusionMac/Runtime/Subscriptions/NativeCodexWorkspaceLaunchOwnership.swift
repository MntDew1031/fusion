import Darwin
import Foundation

/// Owns the interval before a workspace transport exists. Launch, cancellation,
/// transport transfer and fallback retirement share one admission lock. No I/O
/// task may start until makeTransport has transferred the exact original child.
final class NativeCodexWorkspaceLaunchOwnership: @unchecked Sendable {
    private let lock = NSLock()
    private let closeSpawnDescriptor: @Sendable (Int32) -> Int32
    private var cancelled = false
    private var claimed = false
    private var resources: NativeCodexChildResources?
    private var child: NativeCodexChildProcess?
    private var transport: NativeCodexWorkspaceTransport?
    private var retiring = false
    private let cleanup = NativeRuntimeCleanupOwner()

    init(closeSpawnDescriptor: @escaping @Sendable (Int32) -> Int32 = { Darwin.close($0) }) {
        self.closeSpawnDescriptor = closeSpawnDescriptor
    }

    /// The trusted synchronous constructor must return its child directly and
    /// must not call back into this owner. A successful spawn is retained before
    /// cancellation can inspect ownership; failures retain preallocated handles.
    func launch(lifetime: (any Sendable)?,
                create: (NativeCodexChildResources) throws -> NativeCodexChildProcess) throws -> NativeCodexChildProcess {
        try lock.withLock {
            guard !cancelled, !claimed, !retiring else { throw NativeCodexTransportError.cancelled }
            claimed = true
            let resources = NativeCodexChildResources(lifetime: lifetime, closeSpawnDescriptor: closeSpawnDescriptor)
            self.resources = resources
            do {
                let child = try create(resources)
                self.child = child
                return child
            } catch {
                // Also covers validation that throws before child init configures
                // its I/O. Each physical close owner records its result once.
                resources.closeUnspawned()
                throw error
            }
        }
    }

    /// The initializer is inert: no callback or I/O starts under this lock.
    /// Constructing it here prevents a rejected temporary transport's deinit
    /// from becoming a second cleanup owner after fallback retirement wins.
    func makeTransport(limits: NativeCodexWorkspaceTransport.Limits,
                       receive: @escaping @Sendable (Data) async throws -> Void,
                       ended: @escaping @Sendable (Error?) async -> Void,
                       capture: @escaping @Sendable (Data) throws -> Void = { _ in }) throws -> NativeCodexWorkspaceTransport {
        try lock.withLock {
            guard !cancelled, !retiring, transport == nil, let child else {
                throw NativeCodexTransportError.cancelled
            }
            let transport = NativeCodexWorkspaceTransport(process: child, limits: limits,
                receive: receive, ended: ended, capture: capture)
            self.transport = transport
            return transport
        }
    }

    private func seal() -> NativeCodexWorkspaceTransport? {
        lock.withLock {
            cancelled = true
            child?.stop()
            return transport
        }
    }

    /// Successful completion closes launch admission without converting the
    /// already-finished transport or its queued answer into cancellation.
    func sealLaunch() { _ = seal() }

    func cancel() { seal()?.cancelAdmission() }

    /// This receipt is intentionally pre-transfer only. Once transferred, the
    /// caller must join the exact transport; this owner cannot certify its roots.
    var cleanupState: NativeRuntimeCleanupState {
        let fallback = lock.withLock { transport == nil && retiring }
        return fallback ? cleanup.state : .pending
    }

    func drain() async -> NativeRuntimeCleanupState {
        guard beginFallbackRetirement() else { return .pending }
        await cleanup.waitForInitialJoin()
        return cleanup.state
    }

    @discardableResult
    private func beginFallbackRetirement() -> Bool {
        lock.withLock {
            guard transport == nil else { return false }
            cancelled = true
            guard !retiring else { return true }
            retiring = true
            let resources = resources, child = child
            // There are no reader/writer roots before transfer. These original
            // endpoints can close now; no successor can acquire this launch.
            if let child {
                child.stop()
                child.closePipesAfterIOJoined()
                let step = Task.detached { await child.retireWithoutReaper() }
                let wait = NativeRuntimeCleanupOwner()
                wait.begin(tasks: [step], finalObservation: { child.processWaitCleanupState })
                cleanup.begin(tasks: [step], finalObservation: { child.physicalCleanupState })
            } else {
                resources?.closeUnspawned()
                cleanup.begin(tasks: [], finalObservation: { resources?.cleanupState ?? .settled })
            }
            return true
        }
    }

    deinit {
        // Fallback receipts retain uncertain resources even if their caller goes
        // away. A transferred transport has its own outside retirement observer.
        beginFallbackRetirement()
    }
}
