import Foundation

/// Why the vendor side of one run is settled. The transport derives this from
/// its own observations; no caller asserts it.
enum NativeCodexRunTerminalProof: Equatable, Sendable {
    /// A terminal status for this exact vendor thread and turn was observed.
    case vendorTerminal
    /// Authoritative no-start: no physical turn/start write was ever claimed and
    /// the thread/start accounting settled unwritten. A claimed, partial or
    /// ambiguous write can never reach this case.
    case neverStarted
    /// The exact child's I/O has joined after loss; native settlement is still
    /// independently required. This never releases the account lease.
    case processExited
}

/// Identity a native session must be constructed against. The transport mints
/// exactly one per admitted run and never re-mints it, so a native session is
/// bound to its original run and connection at construction time rather than
/// being selected by whoever happens to call retirement.
final class NativeCodexRunNativeAdmission: @unchecked Sendable {
    fileprivate let connection: UUID
    fileprivate let owner: ObjectIdentifier

    fileprivate init(connection: UUID, owner: ObjectIdentifier) {
        self.connection = connection; self.owner = owner
    }
}

/// Opaque run-scoped settlement receipt. Its initializer is file-private and the
/// transport below is the only minter, so there is no module-visible way to
/// construct one. It is not process cleanup proof, not an account lease release,
/// and it identifies exactly one retired owner on one connection.
struct NativeCodexMultiplexedRunReceipt: Sendable {
    fileprivate let owner: ObjectIdentifier
    fileprivate let connection: UUID
    /// The run's original admission token, so a consumer that cannot read the
    /// file-private fields above can still prove the receipt is its own.
    let admissionIdentity: NativeCodexRunNativeAdmission
    let proof: NativeCodexRunTerminalProof
    /// Recorded because a failed write may already have put bytes on the wire.
    let encounteredWriteFailure: Bool

    fileprivate init(owner: ObjectIdentifier, connection: UUID,
                     admissionIdentity: NativeCodexRunNativeAdmission,
                     proof: NativeCodexRunTerminalProof, encounteredWriteFailure: Bool) {
        self.owner = owner; self.connection = connection
        self.admissionIdentity = admissionIdentity
        self.proof = proof; self.encounteredWriteFailure = encounteredWriteFailure
    }

    /// A receipt releases admission only for the identical retired owner on the
    /// identical connection, so a stale ticket cannot release a successor.
    func identifies(_ run: NativeCodexMultiplexedRPCBudget.Run, connection: UUID) -> Bool {
        owner == ObjectIdentifier(run) && self.connection == connection
    }
}

/// Actor-owned frame pump for one shared Codex connection. It sequences every
/// response effect, bounded early-event replay, notification attribution and
/// server-request routing around the existing RPCBudget, Writer, ResponseRouter
/// and Bindings components, which it reuses without modification.
///
/// Ordering contract, matching `NativeCodexAppServerClient.consume`: a decoded
/// frame's identity effects are applied synchronously, inside this actor, before
/// the next frame of the same reader is consumed and before the awaiting RPC
/// continuation observes its value. Nothing here schedules a detached task to
/// establish identity, and nothing here awaits a model RPC or native handler.
///
/// This transport does not own the child process, the reader task, the account
/// or store. The account owner feeds bytes and joins its original reader. Native
/// runs capture that account's lease and project authority before startup; the
/// transport owns their concrete native sessions and original native root joins.
actor NativeCodexMultiplexedTransport {
    typealias Run = NativeCodexMultiplexedRPCBudget.Run
    typealias Ticket = NativeCodexMultiplexedRPCBudget.Ticket
    typealias Phase = NativeCodexMultiplexedRPCBudget.Phase
    typealias Route = NativeCodexMultiplexedBindings.Route
    /// Returns false when the consumer can accept no further output, which is an
    /// attributed per-run excess rather than a shared transport fault.
    typealias EventSink = @Sendable (NativeCodexTextEvent) -> Bool
    /// Immutable native authority captured before thread/start. The transport
    /// constructs the actual session and publisher; callers cannot substitute
    /// a token or an unrelated callback at dispatch time.
    struct Workspace: Sendable {
        let binding: NativeSubscriptionRunBinding
        let capability: NativeSubscriptionReadCapability
        let runBudget: NativeSubscriptionRunBudget
        let lease: NativeCodexStateLease
    }
    enum ServerRequestPolicy: Sendable {
        case deny
        case native(Workspace)
    }
    private final class NativeOwner {
        let workspace: Workspace
        let catalog: NativeSubscriptionToolCatalog
        var session: NativeSubscriptionToolSession?
        var ledger: NativeCodexWorkspaceSession?
        var commands: NativeSubscriptionCommandOwnership?
        var pending: [Data] = []
        var pendingBytes = 0
        var workers: [Task<Void, Never>] = []
        init(workspace: Workspace, catalog: NativeSubscriptionToolCatalog) {
            self.workspace = workspace; self.catalog = catalog
        }
    }
    typealias AccountSink = @Sendable (String, Data) -> Void

    /// Retired or sealed traffic is answered without dispatch and charged here.
    static let maximumIgnoredFrames = NativeCodexProtocol.maximumRequests
    static let maximumAccountNotifications = 128
    /// Four admitted owners each keep the existing per-run transfer ceiling, plus
    /// one bounded allowance for account control traffic. Charging a decoded
    /// frame to its owner is what keeps A's excess away from B.
    static let maximumAccountBytes = NativeCodexProtocol.maximumSessionOutputBytes
    /// Native call capacity. Each admitted native run reserves its whole per-run
    /// budget so siblings cannot steal unspent capacity, and the connection's
    /// server-ID retention must cover every reserved call plus bounded refusals.
    /// Retained IDs are released only by physical process rotation, which is step
    /// D's obligation: rotate only when no live or settling native owner remains.
    static let nativeCallsPerRun = NativeCodexMultiplexedRunBinding.maximumServerRequestsPerRun
    static let maximumNativeRuns = 4
    static let maximumRefusedServerRequests = NativeCodexProtocol.maximumServerRequests
    static let maximumRetainedServerIDs =
        maximumNativeRuns * nativeCallsPerRun + maximumRefusedServerRequests
    static let maximumConnectionBytes =
        4 * NativeCodexProtocol.maximumSessionOutputBytes + maximumAccountBytes
    private static let accountMethods: Set<String> = [
        "account/updated", "account/login/completed", "remoteControl/status/changed",
    ]

    let connectionID = UUID()
    private let budget: NativeCodexMultiplexedRPCBudget
    private let writer: NativeCodexMultiplexedWriter
    private let router: NativeCodexMultiplexedResponseRouter
    private let bindings: NativeCodexMultiplexedBindings
    private let accountSink: AccountSink
    private let nativeAccountLease: NativeCodexStateLease?
    private let physicalIdentity: NativeCodexMultiplexedProcessIO.Identity?
    private let launchedDirectory: String?

    private struct PendingRequest {
        let ticket: Ticket
        let run: Run?
        let phase: Phase?
        let initializes: Bool
    }
    private var hasAdmittedRun = false
    private var initializationStarted = false
    private var initializationReady = false
    private var decoder = NativeCodexLineDecoder()
    private var runs: [ObjectIdentifier: NativeCodexMultiplexedRunBinding] = [:]
    private var sinks: [ObjectIdentifier: EventSink] = [:]
    private var jobs: [ObjectIdentifier: [NativeCodexMultiplexedWriter.Job]] = [:]
    private var pendingRequests: [Int: PendingRequest] = [:]
    private var admissions: [ObjectIdentifier: NativeCodexRunNativeAdmission] = [:]
    private var policies: [ObjectIdentifier: ServerRequestPolicy] = [:]
    private var nativeOwners: [ObjectIdentifier: NativeOwner] = [:]
    private var reservedNativeCalls = 0
    /// Monotonic until physical rotation, never reduced by retirement.
    private var retainedServerIDs = 0
    private var admittedNativeCalls = 0
    private var refusedServerRequests = 0
    /// Native request reservations, including buffered requests not yet executed.
    /// Used only for capacity; actual session/worker ownership proves settlement.
    private var nativeDispatches: [ObjectIdentifier: Int] = [:]
    private var serverIDs: [NativeCodexProtocol.ID] = []
    private var receivedBytes = 0
    private var runBytes: [ObjectIdentifier: Int] = [:]
    private var accountBytes = 0
    private var ignoredFrames = 0
    private var writeFailures: Set<ObjectIdentifier> = []
    private var accountJobs: [NativeCodexMultiplexedWriter.Job] = []
    /// Observer roots this transport created. Joining a writer job is not joining
    /// the controller that observes it, and a receipt must wait for both.
    enum ControllerKind: Sendable { case io, rpc, nativeTerminal }
    private let controllerDidReturnBody: @Sendable (ControllerKind) async -> Void
    private var controllers: [ObjectIdentifier: [UUID: Task<Void, Never>]] = [:]
    // Native-dependent completion must never enter the physical I/O join set.
    private var nativeControllers: [ObjectIdentifier: [UUID: Task<Void, Never>]] = [:]
    private var accountControllers: [UUID: Task<Void, Never>] = [:]
    // Original RPC dispatch roots, including their return hooks. Response/writer
    // budget release alone must not erase a still-returning startup controller.
    private var requestRoots: [UUID: (run: Run?, cleanup: Bool, task: Task<Data, Error>)] = [:]
    private static let maximumRequestRootsPerLane = 4
    private var accountWriteFailed = false
    private var retirements: [ObjectIdentifier: (id: UUID, task: Task<NativeCodexMultiplexedRunReceipt, Error>)] = [:]
    // Keep the outer join through native registry discharge, not only the vendor
    // receipt. Strong original Run ownership prevents identity reuse; admission's
    // connection-lifetime limit bounds successful records until physical rotation.
    private var nativeRetirements: [ObjectIdentifier: (run: Run, id: UUID,
        task: Task<NativeCodexMultiplexedRunReceipt, Error>)] = [:]
    private var accountNotifications = 0
    private(set) var failure: NativeCodexTransportError?

    init(budget: NativeCodexMultiplexedRPCBudget,
         writer: NativeCodexMultiplexedWriter,
         router: NativeCodexMultiplexedResponseRouter,
         bindings: NativeCodexMultiplexedBindings,
         nativeAccountLease: NativeCodexStateLease? = nil,
         physicalIdentity: NativeCodexMultiplexedProcessIO.Identity? = nil,
         launchedDirectory: String? = nil,
         accountSink: @escaping AccountSink = { _, _ in },
         controllerDidReturnBody: @escaping @Sendable (ControllerKind) async -> Void = { _ in }) {
        self.budget = budget; self.writer = writer; self.router = router
        self.bindings = bindings; self.accountSink = accountSink
        self.nativeAccountLease = nativeAccountLease
        self.physicalIdentity = physicalIdentity
        self.launchedDirectory = launchedDirectory
        self.controllerDidReturnBody = controllerDidReturnBody
    }

    // MARK: - Admission

    /// Reserve one opaque owner. A fresh owner is minted even when the user's
    /// request identity repeats; nothing here reuses a retired token.
    func admit(model: String, reasoningEffort: String? = nil, deliver: @escaping EventSink,
               serverRequests: ServerRequestPolicy = .deny) throws -> Run {
        try checkOpen()
        guard reasoningEffort.map(NativeModelReasoningEffort.isValid) ?? true else { throw NativeCodexTransportError.invalidRequest }
        guard !initializationStarted || initializationReady else { throw NativeCodexTransportError.notStarted }
        // Preflight capacity before anything is registered, so a refusal cannot
        // leave a live route or a stranded reservation behind. Retained ids are
        // never released, and every live run's unspent reservation is still owed
        // retention, so both must fit inside the native allocation together.
        if case .native = serverRequests {
            let outstanding = reservedNativeCalls - nativeDispatches.values.reduce(0, +)
            guard reservedNativeCalls + Self.nativeCallsPerRun
                    <= Self.maximumNativeRuns * Self.nativeCallsPerRun,
                  admittedNativeCalls + max(0, outstanding) + Self.nativeCallsPerRun
                    <= Self.maximumNativeRuns * Self.nativeCallsPerRun else {
                throw NativeCodexTransportError.sessionExhausted
            }
        }
        let nativeOwner: NativeOwner?
        if case .native(let workspace) = serverRequests {
            guard workspace.capability.provider == .codex, workspace.lease.isHeld,
                  workspace.lease === nativeAccountLease,
                  UUID(uuidString: workspace.binding.subscriptionConnectionID) == connectionID,
                  workspace.binding.workspace.publicationFence.authorize(
                    grantID: workspace.binding.workspace.configuration.grantId) else {
                throw NativeSubscriptionToolError.invalidIdentity
            }
            guard !nativeOwners.values.contains(where: {
                $0.workspace.binding.workspace.publicationFence === workspace.binding.workspace.publicationFence ||
                $0.workspace.runBudget === workspace.runBudget
            }) else { throw NativeSubscriptionToolError.invalidIdentity }
            try workspace.runBudget.check()
            nativeOwner = NativeOwner(workspace: workspace, catalog: try .init(
                configuration: workspace.binding.workspace.configuration,
                capability: workspace.capability.workspaceCapability, browser: workspace.binding.browser?.configuration))
        } else { nativeOwner = nil }
        let run = try budget.reserveRun()
        do { try bindings.register(run) }
        catch {
            // No RPC was ever issued for this token, so returning it keeps
            // accounting idle and leaves rotation capacity available.
            budget.seal(run); budget.retireReservation(run)
            throw error
        }
        let key = ObjectIdentifier(run)
        runs[key] = NativeCodexMultiplexedRunBinding(run: run, model: model, reasoningEffort: reasoningEffort, cwd: launchedDirectory)
        sinks[key] = deliver
        if case .native = serverRequests { reservedNativeCalls += Self.nativeCallsPerRun }
        admissions[key] = NativeCodexRunNativeAdmission(connection: connectionID, owner: key)
        policies[key] = serverRequests
        nativeOwners[key] = nativeOwner
        hasAdmittedRun = true
        return run
    }

    /// The token a native session for this run must be constructed against.
    /// Step C takes it at session construction, never at retirement.
    func nativeAdmission(for run: Run) throws -> NativeCodexRunNativeAdmission {
        guard let admission = admissions[ObjectIdentifier(run)] else {
            throw NativeCodexTransportError.invalidRequest
        }
        return admission
    }

    func binding(for run: Run) -> NativeCodexMultiplexedRunBinding? { runs[ObjectIdentifier(run)] }
    var ignoredFrameCount: Int { ignoredFrames }

    // MARK: - Outgoing requests

    /// Serialized only for the thread allocation handshake. A sibling that is
    /// already bound keeps generating while this one waits for its slot.
    func startThread(_ run: Run) async throws {
        let state = try owned(run)
        try bindings.beginThread(run)
        let request: NativeCodexProtocol.Request
        if let owner = nativeOwners[ObjectIdentifier(run)] {
            request = .workspaceThread(model: state.model, catalog: owner.catalog)
        } else { request = .textThread(model: state.model) }
        _ = try await perform(request, run: run, phase: .threadStart, lane: .ordinary(run))
    }

    func startTurn(_ run: Run, prompt: String) async throws {
        let state = try owned(run)
        guard let thread = state.threadID else { throw NativeCodexTransportError.notStarted }
        try bindings.beginTurn(run)
        let request = NativeCodexProtocol.Request.textTurn(threadID: thread, prompt: prompt, reasoningEffort: state.reasoningEffort)
        _ = try await perform(request, run: run, phase: .turnStart, lane: .ordinary(run))
    }

    /// Resolve a created vendor thread that never started a turn. The reviewed
    /// no-start receipt requires this before retirement, so a thread Fusion
    /// created is never abandoned on the account.
    func unsubscribe(_ run: Run) async throws {
        let state = try owned(run)
        guard let thread = state.threadID else { throw NativeCodexTransportError.notStarted }
        let request = NativeCodexProtocol.Request.unloadTextThread(threadID: thread)
        _ = try await perform(request, run: run, phase: .unsubscribe, lane: .cleanup(run))
    }

    /// Stop for a run whose thread and turn are both known. Sealing publication
    /// is the caller's synchronous first step; this only sends the vendor call.
    func interrupt(_ run: Run) async throws {
        let state = try owned(run)
        guard let thread = state.threadID, let turn = state.turnID else {
            throw NativeCodexTransportError.notStarted
        }
        let request = NativeCodexProtocol.Request.interrupt(threadID: thread, turnID: turn)
        _ = try await perform(request, run: run, phase: .interrupt, lane: .cleanup(run))
    }

    /// Register the response route before the writer can claim the ID, enqueue,
    /// then await the reply. The write is joined from this caller's task, which
    /// is outside both the writer root and the reader pump, and is joined on
    /// every exit including cancellation.
    private func perform(_ request: NativeCodexProtocol.Request, run: Run, phase: Phase,
                         lane: NativeCodexMultiplexedWriter.Lane) async throws -> Data {
        try checkOpen()
        return try await dispatch(request: request, run: run, phase: phase, lane: lane)
    }

    /// The account bootstrap uses this once, before any run/control request.
    /// The physical owner retains the complete caller through return. Fixture
    /// transports may be driven directly; a bootstrap can never be retrofitted
    /// onto one that already issued RPCs or admitted runs.
    func initialize() async throws {
        try checkOpen()
        guard !initializationStarted, !hasAdmittedRun, budget.snapshot.lastIssuedID == 0 else {
            throw NativeCodexTransportError.invalidRequest
        }
        initializationStarted = true
        do {
            _ = try await dispatch(request: .initialize, run: nil, phase: nil, lane: .ordinary(nil))
            try checkOpen()
            let frame = try NativeCodexProtocol.encode(["method": "initialized", "params": [:]])
            let router = router
            let job = try writer.enqueue(frame, lane: .ordinary(nil), authorize: {
                guard router.terminalError == nil else { throw NativeCodexTransportError.cancelled }
            })
            accountJobs.append(job)
            let outcome = try await writer.join(job)
            record(outcome, run: nil); release(job, run: nil)
            guard outcome == .written else { throw NativeCodexTransportError.writeFailed }
            try checkOpen()
            initializationReady = true
        } catch {
            sealAccount(error as? NativeCodexTransportError ?? .malformedFrame)
            throw error
        }
    }

    /// Account-scoped control RPCs share the connection but own no run. They keep
    /// progressing while a thread allocation handshake is outstanding.
    func accountRequest(_ request: NativeCodexProtocol.Request) async throws -> Data {
        try checkOpen()
        guard Self.isAccountControl(request) else { throw NativeCodexTransportError.invalidRequest }
        guard !initializationStarted || initializationReady else { throw NativeCodexTransportError.notStarted }
        return try await dispatch(request: request, run: nil, phase: nil,
                                  lane: .ordinary(nil))
    }

    /// Metadata, login and catalogue calls only. Thread and turn lifecycle must
    /// go through run admission and ownership, never this account-scoped lane.
    private static func isAccountControl(_ request: NativeCodexProtocol.Request) -> Bool {
        switch request {
        case .accountRead, .loginChatGPT, .cancelLogin, .models: true
        case .initialize, .startThread, .textThread, .workspaceThread, .textTurn, .unloadTextThread, .startTurn, .interrupt, .ephemeralChatGPTBearer: false
        }
    }

    private func dispatch(request: NativeCodexProtocol.Request, run: Run?,
                          phase: Phase?, lane: NativeCodexMultiplexedWriter.Lane) async throws -> Data {
        try checkOpen()
        let cleanup = phase?.isCleanup == true
        guard requestRoots.values.filter({ $0.cleanup == cleanup }).count < Self.maximumRequestRootsPerLane,
              !cleanup || !requestRoots.values.contains(where: { $0.cleanup && $0.run === run }) else {
            throw NativeCodexTransportError.busy
        }
        // Preflight the retained-root lane before consuming monotonic RPC IDs.
        // Four ordinary returning roots cannot take the four cleanup roots.
        let ticket: Ticket
        if let run, let phase { ticket = try budget.begin(phase, for: run) }
        else { ticket = try budget.beginAccountRequest() }
        let identity = UUID(), returned = controllerDidReturnBody
        let root = Task { [self] in
            let result: Result<Data, Error>
            do { result = .success(try await dispatchBody(ticket: ticket, request: request,
                run: run, phase: phase, lane: lane)) }
            catch { result = .failure(error) }
            await returned(.rpc)
            return try result.get()
        }
        requestRoots[identity] = (run, cleanup, root)
        let value = await withTaskCancellationHandler {
            await root.result
        } onCancel: { [budget, writer] in
            // Close ordinary write admission synchronously even if the owned
            // task has not started yet. Cleanup replies remain owned separately.
            if let run, phase?.isCleanup == false { budget.seal(run); writer.seal(run) }
            root.cancel()
        }
        requestRoots.removeValue(forKey: identity) // original Task has returned
        return try value.get()
    }

    private func dispatchBody(ticket: Ticket, request: NativeCodexProtocol.Request, run: Run?,
                              phase: Phase?, lane: NativeCodexMultiplexedWriter.Lane) async throws -> Data {
        let frame: Data
        do { try checkOpen(); frame = try request.envelope(id: ticket.id) }
        catch {
            // Encoding or size refusal after the ticket was issued: nothing was
            // routed and nothing can be written, so discharge both obligations
            // and leave any retained startup state reconcilable.
            discharge(ticket)
            throw error
        }
        let box = ResponseBox()
        do { try router.register(ticket) { box.deliver($0) } }
        catch {
            discharge(ticket)
            throw error
        }
        let initializes: Bool
        if case .initialize = request { initializes = true } else { initializes = false }
        pendingRequests[ticket.id] = PendingRequest(ticket: ticket, run: run, phase: phase, initializes: initializes)
        let job: NativeCodexMultiplexedWriter.Job
        do {
            job = try writer.enqueue(frame, lane: lane, authorize: { [budget] in
                // Synchronous, non-I/O admission immediately before the write.
                guard budget.claimWrite(ticket) else { throw NativeCodexTransportError.cancelled }
            })
        } catch {
            pendingRequests.removeValue(forKey: ticket.id)
            router.cancel(ticket)
            budget.writerJoined(ticket)
            throw error
        }
        if let run { jobs[ObjectIdentifier(run), default: []].append(job) }
        // Cancellation closes ordinary admission synchronously, from outside the
        // actor, so the still-queued root fails its own admission check instead
        // of writing after the caller gave up. Both seals are lock-guarded and
        // take no actor hop. Cleanup lanes are exempt: they exist to run after a
        // seal. A claimed write keeps its route for the late acknowledgement.
        let closeAdmission: @Sendable () -> Void = { [budget, writer] in
            guard let run, phase?.isCleanup == false else { return }
            budget.seal(run); writer.seal(run)
        }
        do {
            let value = try await withTaskCancellationHandler {
                try await box.wait()
            } onCancel: {
                closeAdmission()
            }
            await joinWrite(job, ticket: ticket, run: run)
            return value
        } catch {
            if error is CancellationError || (error as? NativeCodexTransportError) == .cancelled {
                closeAdmission()
            }
            await joinWrite(job, ticket: ticket, run: run)
            if let run, Task.isCancelled { sealRun(run) }
            throw error
        }
    }

    private func joinWrite(_ job: NativeCodexMultiplexedWriter.Job, ticket: Ticket,
                           run: Run?) async {
        let outcome = try? await writer.join(job)
        budget.writerJoined(ticket)
        record(outcome, run: run)
        release(job, run: run)
    }

    /// Return an issued ticket that can never be written or answered, so RPC
    /// accounting stays idle and the owner remains rotatable.
    private func discharge(_ ticket: Ticket) {
        budget.responseResolved(ticket); budget.writerJoined(ticket)
    }

    /// The single place a write failure is remembered. A job may be joined by
    /// either its dispatching task or the retirement owner; only the first join
    /// returns an outcome, so the flag has to live outside both.
    private func record(_ outcome: NativeCodexMultiplexedWriter.Outcome?, run: Run?) {
        guard outcome == .writeFailed else { return }
        if let run { writeFailures.insert(ObjectIdentifier(run)) } else { accountWriteFailed = true }
        // Bytes may already have escaped and the writer has sealed itself, so the
        // router, budget and every waiting response must settle with it. Leaving
        // this as a flag would strand continuations on a broken connection.
        sealAccount(.writeFailed)
    }

    private func release(_ job: NativeCodexMultiplexedWriter.Job, run: Run?) {
        guard let run else { accountJobs.removeAll { $0 === job }; return }
        let key = ObjectIdentifier(run)
        jobs[key]?.removeAll { $0 === job }
        if jobs[key]?.isEmpty == true { jobs.removeValue(forKey: key) }
    }

    /// Retain an accepted reply and join it from an observer outside the writer
    /// root, so the finished job stops occupying its lane and a run-less reply
    /// still has an owner.
    private func retainAndDrain(_ job: NativeCodexMultiplexedWriter.Job, run: Run?) {
        if let run { jobs[ObjectIdentifier(run), default: []].append(job) }
        else { accountJobs.append(job) }
        let identity = UUID()
        let returned = controllerDidReturnBody
        let controller = Task {
            await self.drain(job, run: run)
            await returned(.io)
        }
        if let run { controllers[ObjectIdentifier(run), default: [:]][identity] = controller }
        else { accountControllers[identity] = controller }
    }

    /// Observes one accepted reply. It deliberately does not deregister itself:
    /// a controller that removed its own record before returning could be missed
    /// by a retirement joining at that moment.
    private func drain(_ job: NativeCodexMultiplexedWriter.Job, run: Run?) async {
        record(try? await writer.join(job), run: run)
        release(job, run: run)
    }

    /// Join every controller root this owner created, releasing each record only
    /// after its original root returned. Roots created while awaiting are joined
    /// by the same loop. Never called from inside one of these tasks.
    private func joinControllers(of run: Run?) async {
        if let run {
            let key = ObjectIdentifier(run)
            while let controller = controllers[key]?.first {
                await controller.value.value
                controllers[key]?.removeValue(forKey: controller.key)
            }
            controllers.removeValue(forKey: key)
            while let controller = nativeControllers[key]?.first {
                await controller.value.value
                nativeControllers[key]?.removeValue(forKey: controller.key)
            }
            nativeControllers.removeValue(forKey: key)
            return
        }
        while let controller = accountControllers.first {
            await controller.value.value
            accountControllers.removeValue(forKey: controller.key)
        }
    }

    /// The account owner must join connection-scoped work before releasing the
    /// connection; it is not owned by any single run's retirement.
    private func joinRequestRoots(of run: Run?) async {
        while let root = requestRoots.first(where: { $0.value.run === run }) {
            _ = await root.value.task.result
            requestRoots.removeValue(forKey: root.key)
        }
    }

    func joinAccountWork() async {
        await joinRequestRoots(of: nil)
        while let job = accountJobs.first {
            record(try? await writer.join(job), run: nil)
            release(job, run: nil)
        }
        await joinControllers(of: nil)
    }

    /// Close this transport's I/O admission and join its writer and I/O-only
    /// observers. Native/terminal/retirement controllers are deliberately excluded:
    /// they may need the future physical owner's process witness to finish.
    /// This is NOT physical cleanup proof. The outside physical owner must also
    /// join its reader and account-level callers, reap its exact child,
    /// close endpoints, then separately join native/run finalization before release.
    func sealAndJoinTransportIO() async -> NativeCodexMultiplexedWriter.JoinedWrites {
        sealAccount()
        let writes = await writer.sealAndJoin()
        while let root = requestRoots.first {
            _ = await root.value.task.result
            requestRoots.removeValue(forKey: root.key)
        }
        // No new writer observer can register after sealAccount; its synchronous
        // admission checks reject every late frame/publication before enrollment.
        // Other retirement observers may join/remove the same roots concurrently;
        // each local task reference still waits for the original return.
        while let key = controllers.keys.first {
            while let controller = controllers[key]?.first {
                await controller.value.value
                controllers[key]?.removeValue(forKey: controller.key)
            }
            controllers.removeValue(forKey: key)
        }
        while let controller = accountControllers.first {
            await controller.value.value
            accountControllers.removeValue(forKey: controller.key)
        }
        return writes
    }

    /// Hands one router completion to one awaiting task exactly once, without
    /// the reader ever suspending on the awaiting side.
    private final class ResponseBox: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<Data, NativeCodexTransportError>?
        private var waiter: CheckedContinuation<Data, Error>?

        func deliver(_ value: Result<Data, NativeCodexTransportError>) {
            let pending: CheckedContinuation<Data, Error>? = lock.withLock {
                guard result == nil else { return nil }
                result = value
                let current = waiter; waiter = nil
                return current
            }
            pending?.resume(with: value)
        }

        /// Cancellation resumes the waiter without resolving the RPC route: a
        /// claimed write may still be answered, and that late acknowledgement is
        /// what cleanup needs.
        func wait() async throws -> Data {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let ready: Result<Data, NativeCodexTransportError>? = lock.withLock {
                        if let result { return result }
                        waiter = continuation
                        return nil
                    }
                    if let ready { continuation.resume(with: ready) }
                }
            } onCancel: {
                deliver(.failure(.cancelled))
            }
        }
    }

    // MARK: - Frame pump

    /// One reader chunk. Every complete line is fully applied before the next is
    /// decoded, so a response and a notification arriving together still take
    /// effect in wire order.
    @discardableResult func consume(_ bytes: Data) -> Bool {
        guard failure == nil else { return false }
        do {
            receivedBytes += bytes.count
            guard receivedBytes <= Self.maximumConnectionBytes else {
                throw NativeCodexTransportError.outputLimit
            }
            for line in try decoder.append(bytes) {
                try step(line)
                if failure != nil { return false }
            }
            return true
        } catch {
            sealAccount(error as? NativeCodexTransportError ?? .malformedFrame)
            return false
        }
    }

    private var frameRefusalRecorded = false
    private func recordFrameRefusal() {
        guard !frameRefusalRecorded else { return }
        frameRefusalRecorded = true
        NativeCLIDisplayDiagnostics.shared.recordRefusal(vendor: .codex)
    }
    private func step(_ line: Data) throws {
        frameRefusalRecorded = false
        do {
            switch try NativeCodexProtocol.decode(line) {
            case .response(let id, let value, let failed):
                try handleResponse(id: id, value: value, failed: failed, line: line)
            case .request(let id, _, let value):
                try handleServerRequest(id: id, frame: value)
            case .notification(let method, let value):
                try handleNotification(method: method, frame: value)
            }
        } catch {
            if NativeCodexProtocol.isRefusal(error) { recordFrameRefusal() }
            throw error
        }
    }

    private func handleResponse(id: Int, value: Data, failed: Bool, line: Data) throws {
        guard let request = pendingRequests[id] else {
            // The router classifies this: a cancelled retired ID is ignored and
            // charged, anything else is broken shared state.
            do {
                if try router.consumeResponse(line) == .ignoredCancelled { try chargeIgnored() }
            } catch {
                NativeCLIDisplayDiagnostics.shared.recordRefusal(vendor: .codex, check: .identity, kind: .reply)
                frameRefusalRecorded = true
                throw error
            }
            return
        }
        // Reader provenance requires an actually claimed write, not merely an
        // issued numeric ID. Check before any identity effect is applied.
        guard budget.writeWasClaimed(request.ticket) == true else {
            NativeCLIDisplayDiagnostics.shared.recordRefusal(vendor: .codex, check: .identity, kind: .reply)
            frameRefusalRecorded = true
            throw NativeCodexTransportError.unexpectedResponse
        }
        pendingRequests.removeValue(forKey: id)
        try charge(line.count, to: request.run)
        if !failed, request.initializes { try NativeCodexProtocol.validateInitializeResult(value) }
        if !failed, let run = request.run, let phase = request.phase {
            try applyStartupEffect(phase: phase, run: run, value: value)
        }
        _ = try router.consumeResponse(line)
    }

    /// Identity binding and buffered replay happen here, synchronously, before
    /// the continuation is resumed and before the next frame is decoded.
    private func applyStartupEffect(phase: Phase, run: Run, value: Data) throws {
        let key = ObjectIdentifier(run)
        guard var state = runs[key] else { throw NativeCodexTransportError.unexpectedResponse }
        switch phase {
        case .threadStart:
            let thread = try state.applyThreadResponse(value)
            _ = try bindings.confirmThread(thread, for: run)
            runs[key] = state
            try replay(run)
        case .turnStart:
            let turn = try state.applyTurnResponse(value)
            _ = try bindings.confirmTurn(turn, for: run)
            runs[key] = state
            if nativeOwners[key] != nil {
                do { try constructNativeSession(for: run) }
                catch { sealRun(run) }
            }
            try replay(run)
        case .unsubscribe:
            // Only the exact acknowledgement the app server client accepts may
            // resolve a created thread. An empty or malformed success is not a
            // resolution and must never become a no-start proof.
            guard try NativeCodexProtocol.acceptUnsubscribe(value, acceptsAdditiveFields: true) else {
                throw NativeCodexTransportError.malformedFrame
            }
            state.threadResolved = true
            runs[key] = state
        case .interrupt:
            break
        }
    }

    private func replay(_ run: Run) throws {
        let key = ObjectIdentifier(run)
        guard var state = runs[key] else { return }
        if let owner = nativeOwners[key] {
            guard state.turnConfirmed else { return }
            let pending = owner.pending
            owner.pending.removeAll(); owner.pendingBytes = 0
            for frame in pending {
                do { try receiveNative(frame, for: run, owner: owner) }
                catch { sealRun(run) }
                // Continue cleanup-only replay after a rejected frame. A later
                // exact terminal in this original batch must not be discarded.
            }
            return
        }
        let events = try state.drainEarly()
        runs[key] = state
        deliver(events, to: run)
    }

    private func deliver(_ events: [NativeCodexTextEvent], to run: Run) {
        let key = ObjectIdentifier(run)
        guard var state = runs[key] else { return }
        var refused = false
        for event in events {
            if case .completed = event { state.terminalObserved = true }
            // A sealed run keeps advancing its reducer but publishes nothing.
            guard !state.publicationSealed, budget.isRunOpen(run) else { continue }
            if sinks[key]?(event) != true { refused = true }
        }
        runs[key] = state
        // A consumer that can take no more output is this run's excess alone.
        if refused { sealRun(run) }
    }

    /// Charge a decoded frame to its owner, or to the bounded account allowance.
    /// Only the account allowance is shared, so one run cannot spend another's.
    private func charge(_ count: Int, to run: Run?) throws {
        guard let run else {
            accountBytes += count
            guard accountBytes <= Self.maximumAccountBytes else {
                throw NativeCodexTransportError.outputLimit
            }
            return
        }
        let key = ObjectIdentifier(run)
        runBytes[key, default: 0] += count
        if runBytes[key, default: 0] > NativeCodexProtocol.maximumSessionOutputBytes {
            sealRun(run)
        }
    }

    private func handleNotification(method: String, frame: Data) throws {
        if Self.accountMethods.contains(method) {
            guard accountNotifications < Self.maximumAccountNotifications else {
                throw NativeCodexTransportError.outputLimit
            }
            accountNotifications += 1
            try charge(frame.count, to: nil)
            accountSink(method, frame)
            return
        }
        if !NativeCodexProtocol.consumesNotification(method) {
            try charge(frame.count, to: nil); try chargeIgnored(); return
        }
        let identity = try NativeCodexMultiplexedFrameFields.identity(frame)
        guard let thread = identity.threadID else { throw NativeCodexTransportError.unexpectedResponse }
        if bindings.isRetired(thread: thread) {
            try charge(frame.count, to: nil); try chargeIgnored(); return
        }
        let route: Route
        if method == "turn/started", let turn = identity.turnID {
            route = try bindings.observedTurn(turn, thread: thread)
        } else {
            route = try bindings.observedThread(thread)
        }
        try charge(frame.count, to: route.run)
        let key = ObjectIdentifier(route.run)
        guard var state = runs[key] else { throw NativeCodexTransportError.unexpectedResponse }
        if let owner = nativeOwners[key] {
            do { try receiveNative(frame, for: route.run, owner: owner) }
            catch { sealRun(route.run) }
            return
        }
        // A sealed route keeps consuming identity and terminal events so Stop can
        // still retire on an observed terminal. Publication and native dispatch
        // remain closed in `deliver`; sealing is not deafness.
        if state.isEarly(method: method, identity: identity) {
            do { try state.bufferEarly(method: method, frame: frame) }
            catch { runs[key] = state; try attribute(error, to: route.run); return }
            runs[key] = state
            return
        }
        let event = try state.receive(method: method, frame: frame)
        runs[key] = state
        if let event { deliver([event], to: route.run) }
    }

    /// Server-originated requests are attributed exactly, by wire ID and by the
    /// owning thread. Generation capability is not admitted, so the reply is a
    /// denial on that owner's own native-reply lane. Step C supplies an
    /// executing policy; routing here does not create an executable binding.
    private func handleServerRequest(id: NativeCodexProtocol.ID, frame: Data) throws {
        // Seen IDs are retained for the connection's lifetime, so this ceiling
        // is sized for every reserved native call plus bounded refusals rather
        // than the legacy single-run cap, which is left untouched.
        guard retainedServerIDs < Self.maximumRetainedServerIDs else {
            throw NativeCodexTransportError.outputLimit
        }
        guard !serverIDs.contains(where: { previous in
            switch (previous, id) {
            case (.integer(let a), .integer(let b)): return a == b
            case (.string(let a), .string(let b)): return Data(a.utf8) == Data(b.utf8)
            default: return false
            }
        }) else { throw NativeCodexTransportError.unexpectedResponse }
        serverIDs.append(id); retainedServerIDs += 1
        let identity = try NativeCodexMultiplexedFrameFields.identity(frame)
        guard let thread = identity.threadID else {
            try charge(frame.count, to: nil)
            try chargeRefusal()
            try enqueueDenial(id, lane: .ordinary(nil), run: nil); return
        }
        if bindings.isRetired(thread: thread) {
            try charge(frame.count, to: nil)
            try chargeRefusal()
            try chargeIgnored()
            try enqueueDenial(id, lane: .ordinary(nil), run: nil)
            return
        }
        let route = try bindings.observedThread(thread)
        try charge(frame.count, to: route.run)
        let key = ObjectIdentifier(route.run)
        guard var state = runs[key] else { throw NativeCodexTransportError.unexpectedResponse }
        guard !state.publicationSealed, budget.isRunOpen(route.run) else {
            try chargeRefusal(); return
        }
        do { try state.admitServerRequest() }
        catch { runs[key] = state; try chargeRefusal(); try attribute(error, to: route.run); return }
        runs[key] = state
        guard let owner = nativeOwners[key] else {
            // Text-only denial stays explicit, and is charged to the bounded
            // refusal allowance so it can never consume reserved native calls.
            try chargeRefusal()
            try enqueueDenial(id, lane: .nativeReply(route.run), run: route.run)
            return
        }
        // The original owner owns both the strict call ledger and the actual
        // native handler. No separately supplied callback can execute a sibling.
        guard !route.sealed, !state.publicationSealed, budget.isRunOpen(route.run) else {
            try chargeRefusal(); return
        }
        nativeDispatches[key, default: 0] += 1
        admittedNativeCalls += 1
        do { try receiveNative(frame, for: route.run, owner: owner) }
        catch { sealRun(route.run) }
    }

    /// Pinned 0.149.1 TurnStatus includes completed, interrupted and failed.
    /// Cleanup may observe an exact terminal even with unfinished tool mirrors;
    /// it never publishes success and is not native settlement. A normal completed
    /// turn still passes the full native mirror ledger before output is delivered.
    private func observeNativeCleanupTerminal(method: String, frame: Data, run: Run) throws -> Bool {
        guard method == "turn/completed" else { return false }
        let key = ObjectIdentifier(run)
        guard let state = runs[key], let thread = state.threadID, let turnID = state.turnID,
              let object = try JSONSerialization.jsonObject(with: frame) as? [String: Any],
              let params = object["params"] as? [String: Any],
              let turn = params["turn"] as? [String: Any], let status = turn["status"] as? String else {
            throw NativeSubscriptionToolError.invalidIdentity
        }
        if !state.publicationSealed, status == "completed" { return false }
        guard NativeCodexWorkspaceSession.exact(params["threadId"], thread),
              NativeCodexWorkspaceSession.exact(turn["id"], turnID),
              params["turnId"] == nil || NativeCodexWorkspaceSession.exact(params["turnId"], turnID),
              ["completed", "interrupted", "failed"].contains(status) else {
            throw NativeSubscriptionToolError.invalidIdentity
        }
        sealRun(run)
        runs[key]?.terminalObserved = true
        return true
    }

    private func constructNativeSession(for run: Run) throws {
        let key = ObjectIdentifier(run)
        guard let owner = nativeOwners[key], owner.session == nil,
              let state = runs[key], let thread = state.threadID, let turn = state.turnID,
              let admission = admissions[key] else { throw NativeSubscriptionToolError.invalidIdentity }
        // A stopped startup may still acknowledge identity; no new native
        // session is created after the original grant has been revoked.
        guard !state.publicationSealed, budget.isRunOpen(run) else { return }
        let scope = NativeSubscriptionVendorScope.codex(session: state.id,
            thread: try .init(thread), turn: try .init(turn))
        let ledger = try NativeCodexWorkspaceSession(scope: scope, catalog: owner.catalog,
            maximumCalls: Self.nativeCallsPerRun, namespace: "fusion", settings: state.session.settings)
        let publisher = NativeSubscriptionToolPublisher(prepare: { [weak self] identity, projection in
            guard let self else { throw NativeSubscriptionToolError.stale }
            return try await self.prepareNativeReply(identity, projection: projection, for: run)
        }, publish: { [weak self] reply, publication in
            guard let self else { throw NativeSubscriptionToolError.stale }
            try await self.publishNativeReply(reply, publication: publication, for: run)
        }, cancelAndDrain: {
            // Native-only session cleanup cannot assert shared vendor or process
            // settlement. The outer owner obtains the typed run receipt later.
            false
        })
        let commands = try NativeSubscriptionCommandOwnership(lease: owner.workspace.lease,
            publicationFence: owner.workspace.binding.workspace.publicationFence,
            obligation: .sharedRun(admission))
        // Retain the exact registry even if a later constructor fails; an
        // unknown native owner must not release the account lease optimistically.
        owner.commands = commands
        let session = try NativeSubscriptionToolSession(binding: owner.workspace.binding,
            scope: scope, capability: owner.workspace.capability, publisher: publisher,
            budget: owner.workspace.runBudget, commandOwnership: commands, sharedAdmission: admission)
        owner.ledger = ledger; owner.session = session
        deliver([.accepted], to: run)
    }

    private func receiveNative(_ frame: Data, for run: Run, owner: NativeOwner) throws {
        do { try receiveNativeChecked(frame, for: run, owner: owner) }
        catch {
            if NativeCodexProtocol.isRefusal(error) { recordFrameRefusal() }
            throw error
        }
    }

    private func receiveNativeChecked(_ frame: Data, for run: Run, owner: NativeOwner) throws {
        let state = runs[ObjectIdentifier(run)]
        if owner.session == nil, state?.turnConfirmed == true,
           state?.publicationSealed == true {
            // Stop can precede the ACK and prevent session construction. Exact
            // confirmed shutdown is still observable without native execution.
            // Buffered tool requests are discarded, never replayed into a handler.
            if case .notification(let method, _) = try NativeCodexProtocol.decode(frame) {
                _ = try observeNativeCleanupTerminal(method: method, frame: frame, run: run)
            }
            return
        }
        guard owner.session != nil else {
            guard owner.pending.count < NativeCodexMultiplexedRunBinding.maximumEarlyEvents,
                  owner.pendingBytes <= NativeCodexMultiplexedRunBinding.maximumEarlyEventBytes - frame.count else {
                sealRun(run); return
            }
            // Keep request/notification wire order together. Identity will be
            // checked by the native ledger after the same turn ACK binds it.
            owner.pending.append(frame); owner.pendingBytes += frame.count
            return
        }
        try dispatchNative(frame, for: run, owner: owner)
    }

    private func dispatchNative(_ frame: Data, for run: Run, owner: NativeOwner) throws {
        let key = ObjectIdentifier(run)
        guard var ledger = owner.ledger, let native = owner.session else {
            throw NativeSubscriptionToolError.invalidPhase
        }
        switch try NativeCodexProtocol.decode(frame) {
        case .request:
            guard runs[key]?.publicationSealed == false, budget.isRunOpen(run),
                  owner.workers.count < Self.nativeCallsPerRun else { return }
            let call: NativeSubscriptionVendorCall
            do { call = try ledger.reserve(frame) }
            catch let refusal as NativeCodexRequestRefusal {
                owner.ledger = ledger
                try chargeRefusal()
                NativeCLIDisplayDiagnostics.shared.recordRefusal(vendor: .codex,
                    check: refusal.isTool ? .tool : .approval, kind: .request, method: refusal.method)
                let router = self.router
                let job = try writer.enqueue(refusal.bytes, lane: .nativeReply(run), authorize: {
                    guard router.terminalError == nil else {throw NativeCodexTransportError.cancelled}
                })
                retainAndDrain(job, run: run)
                return
            }
            owner.ledger = ledger
            let previous = owner.workers.last
            let worker = Task { [weak self] in
                await previous?.value
                do { try await native.submit(call) }
                catch { await self?.sealRun(run) }
            }
            owner.workers.append(worker)
        case .notification(let method, _):
            if try observeNativeCleanupTerminal(method: method, frame: frame, run: run) { return }
            let delta = try ledger.receive(frame)
            owner.ledger = ledger
            if let delta { deliver([.delta(delta)], to: run) }
            if ledger.terminal {
                runs[key]?.terminalObserved = true
                let roots = owner.workers, text = ledger.text
                let identity = UUID()
                let returned = controllerDidReturnBody
                let terminal = Task { [weak self] in
                    for root in roots { await root.value }
                    do {
                        try await native.finishVendorTurn()
                        await self?.deliver([.completed(text)], to: run)
                    } catch { await self?.sealRun(run) }
                    await returned(.nativeTerminal)
                }
                nativeControllers[key, default: [:]][identity] = terminal
            }
        case .response: throw NativeSubscriptionToolError.invalidPhase
        }
    }

    private func prepareNativeReply(_ identity: NativeSubscriptionVendorCallIdentity,
                                    projection: NativeSubscriptionToolProjection, for run: Run) throws
        -> NativeSubscriptionPreparedReply {
        let key = ObjectIdentifier(run)
        guard runs[key]?.publicationSealed == false, budget.isRunOpen(run),
              let owner = nativeOwners[key], var ledger = owner.ledger,
              projection.publicationFence === owner.workspace.binding.workspace.publicationFence else {
            throw NativeSubscriptionToolError.stale
        }
        let reply = try NativeSubscriptionPreparedReply.encode(identity: identity, projection: projection)
        try ledger.prepared(reply); owner.ledger = ledger
        return reply
    }

    private func publishNativeReply(_ reply: NativeSubscriptionPreparedReply,
                                    publication: NativeSubscriptionPublicationAdmission, for run: Run) async throws {
        let key = ObjectIdentifier(run)
        guard runs[key]?.publicationSealed == false, budget.isRunOpen(run),
              let owner = nativeOwners[key], var ledger = owner.ledger,
              reply.projection.publicationFence === owner.workspace.binding.workspace.publicationFence else {
            throw NativeSubscriptionToolError.stale
        }
        try ledger.publishing(reply, publication); owner.ledger = ledger
        let router = self.router, budget = self.budget
        let job = try writer.enqueue(reply.bytes, lane: .nativeReply(run), authorize: {
            guard router.terminalError == nil, budget.isRunOpen(run) else {
                throw NativeSubscriptionToolError.stale
            }
            try publication.perform {}
        })
        jobs[key, default: []].append(job)
        let outcome = try await writer.join(job)
        record(outcome, run: run); release(job, run: run)
        guard outcome == .written else { throw NativeCodexTransportError.writeFailed }
    }

    /// Outside-owned native join, followed by the transport's independent vendor
    /// proof. No native worker calls this method or joins a root containing itself.
    func retireNative(_ run: Run) async throws -> NativeCodexMultiplexedRunReceipt {
        try await retireNative(run, process: nil)
    }

    /// Vendor-side recovery for this original process only. A receipt still
    /// requires the run's original native work; account callers and final account
    /// release remain the enclosing account owner's separate obligations.
    func retireAfterProcessLoss(_ run: Run,
        process: NativeCodexMultiplexedProcessIO.JoinedProcessIO) async throws
        -> NativeCodexMultiplexedRunReceipt {
        try validateProcessLoss(process)
        if nativeOwners[ObjectIdentifier(run)] != nil || nativeRetirements[ObjectIdentifier(run)] != nil {
            return try await retireNative(run, process: process)
        }
        return try await settle(run, process: process)
    }

    private func validateProcessLoss(_ process: NativeCodexMultiplexedProcessIO.JoinedProcessIO) throws {
        guard failure != nil, process.identifies(physicalIdentity, lease: nativeAccountLease) else {
            throw NativeCodexTransportError.invalidRequest
        }
    }

    private func retireNative(_ run: Run, process: NativeCodexMultiplexedProcessIO.JoinedProcessIO?)
        async throws -> NativeCodexMultiplexedRunReceipt {
        let key = ObjectIdentifier(run)
        if let existing = nativeRetirements[key] { return try await existing.task.value }
        guard let owner = nativeOwners[key] else { throw NativeSubscriptionToolError.invalidPhase }
        sealRun(run)
        let identity = UUID()
        let task = Task { try await performNativeRetirement(run, owner: owner, process: process) }
        nativeRetirements[key] = (run, identity, task)
        do { return try await task.value }
        catch {
            // A failed native join remains retryable. An old waiter must never
            // remove a newer attempt after actor reentrancy.
            if nativeRetirements[key]?.id == identity { nativeRetirements.removeValue(forKey: key) }
            throw error
        }
    }

    private func performNativeRetirement(_ run: Run, owner: NativeOwner,
        process: NativeCodexMultiplexedProcessIO.JoinedProcessIO?) async throws
        -> NativeCodexMultiplexedRunReceipt {
        for worker in owner.workers { await worker.value }
        if owner.session == nil, owner.commands == nil, owner.workers.isEmpty {
            // No concrete native session or work was ever created. The original
            // vendor startup/terminal observations must still settle independently.
            if let process { try validateProcessLoss(process) }
            else { _ = try derivedProof(run) }
            return try await settle(run, process: process)
        }
        guard let native = owner.session, let witness = await native.settleNatively() else {
            throw NativeSubscriptionToolError.invalidPhase
        }
        let receipt = try await retire(run, settlement: witness, process: process)
        owner.commands?.observeSharedRunSettlement(receipt)
        return receipt
    }

    private func enqueueDenial(_ id: NativeCodexProtocol.ID,
                               lane: NativeCodexMultiplexedWriter.Lane, run: Run?) throws {
        let frame = try NativeCodexProtocol.denied(id)
        let router = self.router
        do {
            let job = try writer.enqueue(frame, lane: lane, authorize: {
                guard router.terminalError == nil else { throw NativeCodexTransportError.cancelled }
            })
            retainAndDrain(job, run: run)
        } catch {
            let cause = error as? NativeCodexTransportError ?? .writeFailed
            if let run, cause == .busy { try attribute(cause, to: run); return }
            throw cause
        }
    }

    /// Refused server requests are bounded separately from reserved native calls,
    /// so a flood of unattributable requests cannot consume a run's capacity.
    private func chargeRefusal() throws {
        guard refusedServerRequests < Self.maximumRefusedServerRequests else {
            throw NativeCodexTransportError.outputLimit
        }
        refusedServerRequests += 1
        recordFrameRefusal()
    }

    private func chargeIgnored() throws {
        guard ignoredFrames < Self.maximumIgnoredFrames else {
            throw NativeCodexTransportError.outputLimit
        }
        ignoredFrames += 1
    }

    /// Bounded, attributable per-run excess seals only that run. Anything the
    /// transport cannot attribute seals the shared connection instead.
    private func attribute(_ error: Error, to run: Run) throws {
        let cause = error as? NativeCodexTransportError ?? .malformedFrame
        switch cause {
        case .outputLimit, .busy: sealRun(run)
        default: throw cause
        }
    }

    // MARK: - Sealing and retirement

    /// Local Stop: publication and native dispatch close synchronously while the
    /// startup controller and writer joins stay owned by this run.
    func sealRun(_ run: Run) {
        let key = ObjectIdentifier(run)
        if var state = runs[key] { state.publicationSealed = true; runs[key] = state }
        if let owner = nativeOwners[key] {
            owner.workspace.binding.workspace.publicationFence.revoke()
            owner.workspace.runBudget.cancel()
            owner.session?.cancelAdmission()
        }
        bindings.seal(run)
        writer.seal(run)
        // Discharge only ordinary routes whose physical write was never claimed.
        // Interrupt and unsubscribe stay: they are how a sealed run stops its
        // turn and resolves its thread, and discharging them would suppress Stop.
        // The budget reservation is already sealed above, so an ordinary write
        // can no longer be claimed between this check and the cancellation.
        for (id, request) in pendingRequests where request.run === run {
            guard request.phase?.isCleanup == false,
                  budget.writeWasClaimed(request.ticket) == false else { continue }
            pendingRequests.removeValue(forKey: id)
            router.cancel(request.ticket)
        }
    }

    func sealAccount(_ error: NativeCodexTransportError = .cancelled) {
        guard failure == nil else { return }
        failure = error
        bindings.sealAccount(error)
        writer.sealAccount()
        router.seal(error)
        for key in runs.keys {
            runs[key]?.publicationSealed = true
            if let owner = nativeOwners[key] {
                owner.workspace.binding.workspace.publicationFence.revoke()
                owner.workspace.runBudget.cancel()
                owner.session?.cancelAdmission()
            }
        }
    }

    /// Retire a text-only run. No caller supplies native proof: the transport
    /// records every server request it denied and never dispatched, so it can
    /// establish no-native-admission from its own state. A run that ever reached
    /// a native dispatch is refused here and needs step C's witness instead.
    func retire(_ run: Run) async throws -> NativeCodexMultiplexedRunReceipt {
        guard nativeOwners[ObjectIdentifier(run)] == nil else {
            throw NativeCodexTransportError.invalidRequest
        }
        return try await settle(run)
    }

    /// One retirement owner per run. A reentrant call joins the original task
    /// instead of starting a second pass that could miss a held writer.
    private func settle(_ run: Run, process: NativeCodexMultiplexedProcessIO.JoinedProcessIO? = nil)
        async throws -> NativeCodexMultiplexedRunReceipt {
        let key = ObjectIdentifier(run)
        if let existing = retirements[key] { return try await existing.task.value }
        let identity = UUID()
        let task = Task { try await performRetirement(run, process: process) }
        retirements[key] = (identity, task)
        do { return try await task.value }
        catch {
            // A refused retirement must stay retryable once its cause is fixed.
            // Only this attempt's own record may be withdrawn, so a concurrent
            // retry that already replaced it is never cancelled by this failure.
            if retirements[key]?.id == identity { retirements.removeValue(forKey: key) }
            throw error
        }
    }

    /// Retire a run that owned native work. The witness must be the one minted
    /// for this exact run's admission token, so a sibling's settled native
    /// session can never stand in for this one.
    func retire(_ run: Run, settlement: NativeCodexRunNativeSettlement) async throws
        -> NativeCodexMultiplexedRunReceipt {
        try await retire(run, settlement: settlement, process: nil)
    }

    private func retire(_ run: Run, settlement: NativeCodexRunNativeSettlement,
        process: NativeCodexMultiplexedProcessIO.JoinedProcessIO?) async throws
        -> NativeCodexMultiplexedRunReceipt {
        let key = ObjectIdentifier(run)
        // Both the admission token and the exact adopted session must match, so
        // neither a borrowed token nor a sibling session can settle this run.
        guard admissions[key] === settlement.admission,
              settlement.admission.connection == connectionID,
              settlement.admission.owner == key,
              let adopted = nativeOwners[key]?.session?.nativeIdentity, settlement.identifies(adopted) else {
            throw NativeCodexTransportError.invalidRequest
        }
        return try await settle(run, process: process)
    }

    /// Mint this run's scoped receipt. The terminal proof is derived from what
    /// this transport observed, never asserted by a caller.
    private func performRetirement(_ run: Run, process: NativeCodexMultiplexedProcessIO.JoinedProcessIO?)
        async throws -> NativeCodexMultiplexedRunReceipt {
        let key = ObjectIdentifier(run)
        guard runs[key] != nil else { throw NativeCodexTransportError.invalidRequest }
        sealRun(run)
        let proof: NativeCodexRunTerminalProof
        if let process { try validateProcessLoss(process); proof = .processExited }
        else { proof = try derivedProof(run) }
        await joinRequestRoots(of: run)
        // Join from outside every task in the join set, and drop a job only once
        // its join has returned. Work enqueued during an await is joined too.
        while let job = jobs[key]?.first {
            record(try? await writer.join(job), run: run)
            release(job, run: run)
        }
        // Observer roots are joined after their jobs, and work created while
        // awaiting is picked up by the same loops.
        await joinControllers(of: run)
        if let process {
            try validateProcessLoss(process)
            // The router resolved all cancelled continuations at seal; original
            // dispatch roots and their writes have now actually returned. Only
            // stale attribution metadata remains, never a live RPC obligation.
            pendingRequests = pendingRequests.filter { $0.value.run !== run }
        }
        guard !pendingRequests.values.contains(where: { $0.run === run }) else {
            throw NativeCodexTransportError.invalidRequest
        }
        // One retirement transaction. The preflight validates every RPC
        // prerequisite, captures the thread-start observation while the
        // reservation still exists, and freezes further issuance for that exact
        // reservation under the budget's own lock. A refused routing retirement
        // aborts the freeze and leaves the run exactly as it was, including its
        // sealed cleanup-only issuance, so a legal interrupt or unsubscribe can
        // still run and retirement can be retried.
        guard let authority = budget.prepareRetirement(run) else {
            throw NativeCodexTransportError.invalidRequest
        }
        do {
            if let process { try bindings.retireAfterProcessLoss(run, authority: authority, process: process) }
            else { try bindings.retire(run, authority: authority) }
        }
        catch {
            budget.abortRetirement(authority)
            throw error
        }
        guard budget.commitRetirement(authority) else {
            // Unreachable: the freeze makes the commit's preconditions immutable
            // from outside. If it ever fires, the route is already gone, so the
            // reservation stays frozen and quarantined rather than reopening
            // issuance for a run that can no longer be routed.
            throw NativeCodexTransportError.invalidRequest
        }
        guard let admission = admissions[key] else { throw NativeCodexTransportError.invalidRequest }
        runs.removeValue(forKey: key); sinks.removeValue(forKey: key)
        admissions.removeValue(forKey: key); nativeDispatches.removeValue(forKey: key)
        runBytes.removeValue(forKey: key); nativeOwners.removeValue(forKey: key)
        // Reserved call capacity returns only here, after this run's outside
        // retirement observer joined its writes. Retained server IDs do not:
        // they stay until physical rotation.
        if case .native = policies.removeValue(forKey: key) {
            reservedNativeCalls = max(0, reservedNativeCalls - Self.nativeCallsPerRun)
        }
        return NativeCodexMultiplexedRunReceipt(
            owner: key, connection: connectionID, admissionIdentity: admission, proof: proof,
            encounteredWriteFailure: writeFailures.contains(key))
    }

    /// Normal retirement derives only these two protocol observations. Claimed,
    /// ambiguous startup requires the separate exact process-loss observation;
    /// a sealed connection alone can never substitute for it.
    private func derivedProof(_ run: Run) throws -> NativeCodexRunTerminalProof {
        let state = runs[ObjectIdentifier(run)]
        if state?.terminalObserved == true { return .vendorTerminal }
        // No turn ever started physically, and either no thread/start write was
        // claimed at all or the thread it created has since been unsubscribed.
        guard budget.turnStartWriteWasClaimed(run) != true else {
            throw NativeCodexTransportError.invalidRequest
        }
        if budget.unwrittenThreadStartSettled(run) || state?.threadResolved == true {
            return .neverStarted
        }
        throw NativeCodexTransportError.invalidRequest
    }

    private func owned(_ run: Run) throws -> NativeCodexMultiplexedRunBinding {
        try checkOpen()
        guard let state = runs[ObjectIdentifier(run)] else {
            throw NativeCodexTransportError.invalidRequest
        }
        return state
    }
    private func checkOpen() throws { if let failure { throw failure } }
}
