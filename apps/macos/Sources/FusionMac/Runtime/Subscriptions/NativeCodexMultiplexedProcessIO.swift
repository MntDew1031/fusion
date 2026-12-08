import Darwin
import Foundation

/// Owns one actual child, reader and serialized writer. This component never
/// releases the account lease or substitutes for run/native settlement. The
/// enclosing account must retain it and its external RPC/startup caller roots.
final class NativeCodexMultiplexedProcessIO: @unchecked Sendable {
    enum Root: Sendable { case reader, writer, rpc, models, prepare }

    /// Only this original process owner can create this limited observation.
    /// Account startup/delivery callers and native/run finalization are NOT covered.
    /// The future account physical witness must additionally join those roots.
    final class Identity: Sendable { fileprivate init() {} }
    final class JoinedProcessIO: Sendable {
        private let identity: Identity
        private let lease: NativeCodexStateLease
        fileprivate init(_ owner: NativeCodexMultiplexedProcessIO) {
            identity = owner.identity; lease = owner.lease
        }
        func identifies(_ identity: Identity?, lease: NativeCodexStateLease?) -> Bool {
            self.identity === identity && self.lease === lease && self.lease.isHeld
        }
        func belongs(to owner: NativeCodexMultiplexedProcessIO) -> Bool {
            identity === owner.identity && lease === owner.lease
        }
    }
    private let identity = Identity()

    let transport: NativeCodexMultiplexedTransport
    let writer: NativeCodexMultiplexedWriter
    private let child: NativeCodexChildProcess
    private let lease: NativeCodexStateLease
    private let lock = NSLock()
    private let cleanup = NativeRuntimeCleanupOwner()
    private var reader: Task<Void, Never>?
    private var stopped = false
    private var joined: JoinedProcessIO?
    private let modelTimeout: Duration
    private let rootDidReturnBody: @Sendable (Root) async -> Void
    private var modelLoad: (id: UUID, task: Task<[NativeCodexModel], Error>)?
    private var modelCache: [NativeCodexModel]?
    private var preparation: Task<Void, Error>?
    private var prepared = false

    /// Child setup is the only throwing operation after checking the lease.
    /// The account passes its original launch values; no credential inspection,
    /// duplicate state lease or copied account environment is performed here.
    init(executable: URL, arguments: [String], directory: URL,
         environment: [String: String] = [:], lease: NativeCodexStateLease,
         modelTimeout: Duration = .seconds(10),
         rootDidReturnBody: @escaping @Sendable (Root) async -> Void = { _ in }) throws {
        guard lease.isHeld, modelTimeout > .zero, modelTimeout <= .seconds(10) else {
            throw NativeCodexTransportError.invalidRequest
        }
        self.lease = lease; self.modelTimeout = modelTimeout
        self.rootDidReturnBody = rootDidReturnBody
        let process = try NativeCodexChildProcess(executable: executable, arguments: arguments,
            directory: directory, environment: environment, lifetime: lease)
        child = process
        let writer = NativeCodexMultiplexedWriter(write: {
            do { try process.write($0) }
            catch { process.stop(); throw error }
        },
            didReturnBody: { await rootDidReturnBody(.writer) })
        self.writer = writer
        let budget = NativeCodexMultiplexedRPCBudget()
        let router = NativeCodexMultiplexedResponseRouter(budget: budget, writer: writer)
        let transport = NativeCodexMultiplexedTransport(budget: budget, writer: writer,
            router: router, bindings: NativeCodexMultiplexedBindings(budget: budget,
                physicalIdentity: identity, physicalLease: lease),
            nativeAccountLease: lease, physicalIdentity: identity, launchedDirectory: directory.path, controllerDidReturnBody: { kind in
                if case .rpc = kind { await rootDidReturnBody(.rpc) }
            })
        self.transport = transport
        // Enrollment occurs under the same lock as closure; a fast EOF cannot
        // snapshot an empty reader registry while this task is being installed.
        lock.withLock {
            reader = Task.detached { [weak self, process, transport] in
                do {
                    while let bytes = try process.readChunk() {
                        if !(await transport.consume(bytes)) { break }
                    }
                } catch {}
                // Never await the cleanup observer from the reader it joins.
                self?.stop()
                await rootDidReturnBody(.reader)
            }
        }
    }

    deinit { stop() }

    /// Tests authority against this original child, never the account's latest
    /// process. This is liveness, not a cleanup or lease-release witness.
    func acceptsWorkspaceLease(_ candidate: NativeCodexStateLease) -> Bool {
        lock.withLock { !stopped && lease === candidate && lease.isHeld }
    }

    /// Synchronous physical write closure and exact-child stop. Native grant
    /// revocation remains the enclosing account/run owner's separate first step.
    /// This method registers one outside observer and never awaits its reader.
    func stop() {
        lock.withLock {
            guard !stopped else { return }
            stopped = true
            writer.sealAccount()
            child.stop()
            let process = child, transport = transport, originalReader = reader
            let originalModels = modelLoad?.task, originalPreparation = preparation
            modelCache = nil
            let originalLease = lease
            // Reaping must progress independently of a held reader/writer root.
            let processStep = Task { await process.retireWithoutReaper() }
            let join = Task {
                await transport.sealAccount(.childExited)
                _ = await transport.sealAndJoinTransportIO()
                _ = await originalPreparation?.result
                _ = await originalModels?.result
                await originalReader?.value
                await processStep.value
                process.closePipesAfterIOJoined()
            }
            cleanup.begin(tasks: [join], finalObservation: {
                // Pending/unknown cleanup keeps the exact lease, process and
                // transport retained even if all public observers are dropped.
                withExtendedLifetime((originalLease, transport)) { process.physicalCleanupState }
            })
        }
    }

    /// Complete the pinned protocol handshake exactly once. The future shared
    /// account calls this before authentication/catalogue/chat APIs. A failed or
    /// cancelled bootstrap stops this original process; no duplicate retry is
    /// submitted. Concurrent observers join the same original preparation root.
    func prepare() async throws {
        try Task.checkCancellation()
        let root: Task<Void, Error>? = try lock.withLock {
            guard !stopped, lease.isHeld else { throw NativeCodexTransportError.cancelled }
            if prepared { return nil }
            if let preparation { return preparation }
            let transport = transport, hook = rootDidReturnBody
            let timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(10)) }
                catch { return }
                self?.stop()
            }
            let task = Task { [weak self] in
                let result: Result<Void, Error>
                do { try await transport.initialize(); result = .success(()) }
                catch { self?.stop(); result = .failure(error) }
                timer.cancel()
                await timer.value
                await hook(.prepare)
                return try result.get()
            }
            preparation = task
            return task
        }
        if let root {
            try await withTaskCancellationHandler {
                try await root.value
            } onCancel: { [weak self] in self?.stop() }
        }
        try lock.withLock {
            guard !stopped, lease.isHeld else { throw NativeCodexTransportError.cancelled }
            prepared = true
        }
        try Task.checkCancellation()
    }

    /// One model preflight per original process. A cancelled caller joins the
    /// bounded lookup but cannot publish its result or cancel a sibling's RPC. The
    /// original lookup (including its timer/return) is registered under the same
    /// lock as stop, so physical settlement cannot miss a returning controller.
    func models() async throws -> [NativeCodexModel] {
        try Task.checkCancellation()
        let selected: (cached: [NativeCodexModel]?, id: UUID?, task: Task<[NativeCodexModel], Error>?) = try lock.withLock {
            guard !stopped, lease.isHeld else { throw NativeCodexTransportError.cancelled }
            guard preparation == nil || prepared else { throw NativeCodexTransportError.notStarted }
            if let modelCache { return (modelCache, nil, nil) }
            if let modelLoad { return (nil, modelLoad.id, modelLoad.task) }
            let id = UUID(), transport = transport, hook = rootDidReturnBody
            let timeout = modelTimeout
            let timer = Task { [weak self] in
                do { try await Task.sleep(for: timeout) }
                catch { return }
                // The account preflight timed out, not a particular chat. Stop
                // the exact original process; do not replay on a new process.
                self?.stop()
            }
            let task = Task {
                let result: Result<[NativeCodexModel], Error>
                do {
                    result = .success(try await NativeCodexModel.loadCatalog { cursor in
                        try await transport.accountRequest(.models(cursor: cursor))
                    })
                }
                catch { result = .failure(error) }
                timer.cancel()
                await timer.value
                await hook(.models)
                return try result.get()
            }
            modelLoad = (id, task)
            return (nil, id, task)
        }
        if let cached = selected.cached { return cached }
        guard let task = selected.task, let id = selected.id else {
            throw NativeCodexTransportError.invalidRequest
        }
        let result = await task.result
        // Never publish a cache or free a failed attempt while its original
        // controller is still returning. A late waiter may clear only its ID.
        try lock.withLock {
            if modelLoad?.id == id {
                if !stopped, case .success(let models) = result { modelCache = models }
                modelLoad = nil
            }
            guard !stopped, lease.isHeld else { throw NativeCodexTransportError.cancelled }
        }
        try Task.checkCancellation()
        return try result.get()
    }

    var cleanupState: NativeRuntimeCleanupState { cleanup.state }

    /// Cancellation of one waiter cannot cancel the retained physical cleanup.
    /// Pending waitpid observation is retryable on this same owner; unknown is
    /// sticky via NativeRuntimeCleanupOwner and can never mint an observation.
    func settleProcessIO() async -> JoinedProcessIO? {
        stop()
        await cleanup.waitForInitialJoin()
        guard cleanup.state == .settled else { return nil }
        return lock.withLock {
            if let joined { return joined }
            let result = JoinedProcessIO(self)
            joined = result
            return result
        }
    }
}
