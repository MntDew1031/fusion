import Foundation
import FusionCore

struct NativeSubscriptionRunBinding: Sendable {
    let requestID: String
    let subscriptionConnectionID: String
    let workspace: NativeWorkspaceRunBinding
    let browser: NativeBrowserRunBinding?
    let isCurrent: @Sendable () async -> Bool

    init(requestID: String, subscriptionConnectionID: String, workspace: NativeWorkspaceRunBinding,
         browser: NativeBrowserRunBinding? = nil, isCurrent: @escaping @Sendable () async -> Bool) {
        self.requestID = requestID; self.subscriptionConnectionID = subscriptionConnectionID
        self.workspace = workspace; self.browser = browser; self.isCurrent = isCurrent
    }
}

struct NativeSubscriptionVendorCall: Sendable {
    let identity: NativeSubscriptionVendorCallIdentity
    let nativeToolName: String
    /// Original JSON argument slice after strict raw provider-envelope validation.
    let argumentsJSON: Data
}

/// Revokes without entering the actor; owner changes call cancelAdmission before
/// their first await. No cancellation lock is held during filesystem work or IPC.
final class NativeSubscriptionCancellationAdmission: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    let fence: NativeWorkspacePublicationFence
    private let budget: NativeSubscriptionRunBudget?
    init(fence: NativeWorkspacePublicationFence, budget: NativeSubscriptionRunBudget) { self.fence = fence; self.budget = budget }
    /// Compatibility for standalone publication tests; expired/invalid deadlines
    /// create closed admission rather than adding a new generation allowance.
    init(fence: NativeWorkspacePublicationFence, deadline: ContinuousClock.Instant) {
        self.fence = fence
        budget = try? NativeSubscriptionRunBudget(remaining: ContinuousClock.now.duration(to: deadline), onExpiry: { fence.revoke() })
    }
    func cancel() { lock.withLock { cancelled = true }; fence.revoke(); budget?.cancel() }
    /// After verified terminal settlement, prevent any further write admission
    /// while the outer chat owner still validates/delivers the final result.
    func closePublication() { lock.withLock { cancelled = true } }
    func check() throws {
        guard lock.withLock({ !cancelled }), let budget else { throw NativeSubscriptionToolError.stale }
        try budget.check()
        guard fence.authorize(grantID: fence.grantID) else { throw NativeSubscriptionToolError.stale }
    }
}

/// A provider writer must consume this immediately before synchronous pipe-write
/// admission, after constructing bytes. Never hold a fence lock around I/O.
final class NativeSubscriptionPublicationAdmission: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    private let cancellation: NativeSubscriptionCancellationAdmission
    private let beforeWrite: @Sendable () throws -> Void
    init(cancellation: NativeSubscriptionCancellationAdmission,
         beforeWrite: @escaping @Sendable () throws -> Void = {}) {
        self.cancellation = cancellation; self.beforeWrite = beforeWrite
    }
    var wasUsed: Bool { lock.withLock { used } }
    func perform(_ write: () throws -> Void) throws {
        try lock.withLock {
            guard !used else { throw NativeSubscriptionToolError.replay }
            try beforeWrite()
            try cancellation.check()
            used = true
        }
        // Publication linearization has occurred; no await between it and write.
        try write()
    }
}

private final class NativeSubscriptionHistoryPublication: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var delivered = false
    func writeStarted() { lock.withLock { started = true } }
    func handedOff() { lock.withLock { delivered = true } }
    var delivery: NativeChatToolDelivery {
        lock.withLock { delivered ? .delivered : started ? .uncertain : .notDelivered }
    }
}

struct NativeSubscriptionToolPublisher: Sendable {
    let prepare: @Sendable (NativeSubscriptionVendorCallIdentity, NativeSubscriptionToolProjection) async throws -> NativeSubscriptionPreparedReply
    let publish: @Sendable (NativeSubscriptionPreparedReply, NativeSubscriptionPublicationAdmission) async throws -> Void
    /// Must be idempotent for exact owned process; true only after real drain.
    let cancelAndDrain: @Sendable () async -> Bool
    var historySaveFailed: @Sendable () async -> Void = {}
}

struct NativeSubscriptionRunDeadline: Sendable {
    let instant: ContinuousClock.Instant
    init(remaining: Duration) throws {
        guard remaining > .zero, remaining <= .seconds(120) else { throw NativeSubscriptionToolError.limit }
        instant = ContinuousClock.now.advanced(by: remaining)
    }
}

enum NativeSubscriptionToolSettlement: Equatable, Sendable { case settled, cleanupIncomplete }

/// Concrete lifetime token for one native session. Held by the transport at
/// adoption and by the witness, so identity survives object recycling: an
/// `ObjectIdentifier` alone can be reused by a later allocation, this cannot.
final class NativeSubscriptionNativeSessionIdentity: Sendable {
    /// A lifetime token, not an authority. Holding one proves nothing: the
    /// witness initializer stays file-private, so an identity cannot be turned
    /// into settlement without this file's coordinator.
    init() {}
}

/// Native settlement witness for one exact shared run.
///
/// Its initializer is file-private and its only producer is the retained
/// settlement coordinator below, so no module caller, protocol conformer or
/// Boolean constructor can create one, and no sibling session can substitute
/// itself. The transport reads `admission` and `identifies(_:)` to verify the
/// run it belongs to; it can construct neither.
struct NativeCodexRunNativeSettlement: Sendable {
    let admission: NativeCodexRunNativeAdmission
    private let session: NativeSubscriptionNativeSessionIdentity

    fileprivate init(admission: NativeCodexRunNativeAdmission,
                     session: NativeSubscriptionNativeSessionIdentity) {
        self.admission = admission; self.session = session
    }

    func identifies(_ candidate: NativeSubscriptionNativeSessionIdentity) -> Bool {
        session === candidate
    }
}

/// Retained outside owner of one shared run's native settlement.
///
/// It holds the immutable root snapshot, the original admission, fence and
/// command registry, and is the single idempotent path that both a normal Stop
/// and deinitialization transfer to. The session actor does not self-retain;
/// this coordinator does, until a witness is issued or ownership is declared
/// lost. Cancellation and timeout revoke execution and publication, never the
/// ability to prove settlement afterwards.
/// Constructed only by the native session below: its initializer and its
/// snapshot adoption are file-private, so no module caller can pair a borrowed
/// identity and admission with an unrelated registry to mint a matching witness.
final class NativeSubscriptionNativeSettlementCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private let admission: NativeCodexRunNativeAdmission
    private let identity: NativeSubscriptionNativeSessionIdentity
    private let fence: NativeWorkspacePublicationFence
    private let commands: NativeSubscriptionCommandOwnership
    private var roots: Task<Void, Never>?
    private var settlement: NativeCodexRunNativeSettlement?
    private var retained: NativeSubscriptionNativeSettlementCoordinator?
    private var join: (id: UUID, task: Task<Bool, Never>)?
    private let taskDidReturnBody: @Sendable (NativeSubscriptionToolTaskRole) async -> Void

    fileprivate init(admission: NativeCodexRunNativeAdmission,
                     identity: NativeSubscriptionNativeSessionIdentity,
                     fence: NativeWorkspacePublicationFence,
                     commands: NativeSubscriptionCommandOwnership,
                     taskDidReturnBody: @escaping @Sendable (NativeSubscriptionToolTaskRole) async -> Void) {
        self.taskDidReturnBody = taskDidReturnBody
        self.admission = admission; self.identity = identity
        self.fence = fence; self.commands = commands
        retained = self
    }

    #if DEBUG && !FUSION_RELEASE_BUILD
    /// Read-only observation for a held-waiter regression; it grants no authority.
    var activeAttemptID: UUID? { lock.withLock { join?.id } }
    var hasCachedSettlement: Bool { lock.withLock { settlement != nil } }
    #endif

    /// Installed once, when the session snapshots its original roots. A later
    /// snapshot never replaces the first: retries reuse the same closed set.
    fileprivate func adoptRootSnapshot(_ snapshot: Task<Void, Never>) {
        lock.withLock { if roots == nil { roots = snapshot } }
    }

    /// Idempotent. Joins the original roots from outside, closes the registry
    /// barrier, then issues the witness only if native work truly settled.
    /// Concurrent callers share one join; a refusal stays retryable.
    private enum SettlementDecision {
        case cached(NativeCodexRunNativeSettlement)
        case join(id: UUID, task: Task<Bool, Never>)
        case unclosed
    }

    func settleNatively() async -> NativeCodexRunNativeSettlement? {
        // Cache lookup and join selection are one decision. A caller that saw
        // no witness cannot later create a redundant join after another caller
        // has published success.
        let decision: SettlementDecision = lock.withLock {
            if let settlement { return .cached(settlement) }
            if let join { return .join(id: join.id, task: join.task) }
            // No witness without the original closed root snapshot.
            guard let snapshot = roots else { return .unclosed }
            let id = UUID()
            let task = Task { [self] () -> Bool in
                await snapshot.value
                commands.closeRegistrationAfterHandlerJoin()
                let result = commands.registrationBarrierClosed && commands.nativeConfirmed
                await taskDidReturnBody(.nativeSettlementJoin(id))
                return result
            }
            join = (id, task)
            return .join(id: id, task: task)
        }
        let attempt: (id: UUID, task: Task<Bool, Never>)
        switch decision {
        case .cached(let witness): return witness
        case .unclosed: return nil
        case .join(let id, let task): attempt = (id, task)
        }
        let result = await attempt.task.value
        await taskDidReturnBody(.nativeSettlementWaiter(attempt.id))
        return lock.withLock {
            // The original join has returned. Publish success and retire that
            // attempt atomically, so no caller can start a new join in between.
            if result, settlement == nil {
                settlement = NativeCodexRunNativeSettlement(admission: admission, session: identity)
                retained = nil
            }
            // Old failed waiters never clear a newer retry's owned root.
            if join?.id == attempt.id { join = nil }
            return result ? settlement : nil
        }
    }

    /// Revoke execution and publication without giving up the ability to prove
    /// later settlement. This is what Stop, timeout and destruction all use.
    func revokeExecution() {
        fence.revoke()
        commands.cancelNative()
    }
}

enum NativeSubscriptionToolTaskRole: Hashable, Sendable {
    case work(Int), timeout, nativeSettlementJoin(UUID), nativeSettlementWaiter(UUID)
}

/// Native read session shared by subscription adapters. Provider frame routing,
/// handshake verification and wire receive budgets remain adapter responsibilities.
actor NativeSubscriptionToolSession {
    private let binding: NativeSubscriptionRunBinding
    private let scope: NativeSubscriptionVendorScope
    private let catalog: NativeSubscriptionToolCatalog
    private let capability: NativeSubscriptionReadCapability
    private let publisher: NativeSubscriptionToolPublisher
    private nonisolated let cancellation: NativeSubscriptionCancellationAdmission
    private nonisolated let commandOwnership: NativeSubscriptionCommandOwnership?
    private var activeBrowserReviewID: UUID?
    private var browserReviewOpenToken: UUID?
    private var endedBrowserReviews: [UUID: UUID] = [:]
    private var browserReviewIDs = Set<UUID>()
    private var browserCalls = 0
    private var browserResultBytes = 0
    private var usedRPCs = Set<NativeSubscriptionRPCID>()
    private var usedCalls = Set<NativeSubscriptionOpaqueID>()
    private var usedOuterControls = Set<NativeSubscriptionOpaqueID>()
    private var pending: UUID?
    // The ledger bounds admitted work. Retain original roots until an outside
    // snapshot joins them; submit callers and workspace workers are not roots.
    private var workRoots: [Task<Void, Error>] = []
    private var rootJoin: Task<Void, Never>?
    private var registrationClosed = false
    private let taskDidReturnBody: @Sendable (NativeSubscriptionToolTaskRole) async -> Void
    private var drain: (id: UUID, task: Task<Bool, Never>)?
    private var terminal = false
    private let budget: NativeSubscriptionRunBudget
    private let ownsBudget: Bool
    private var timeoutTask: Task<Void, Never>?
    private(set) var ledger = NativeSubscriptionToolLedger()
    private var finishedNormally = false
    /// Non-nil only for a shared multiplexed run. Legacy sessions are unchanged.
    nonisolated let nativeIdentity: NativeSubscriptionNativeSessionIdentity?
    private nonisolated let settlementCoordinator: NativeSubscriptionNativeSettlementCoordinator?

    init(binding: NativeSubscriptionRunBinding, scope: NativeSubscriptionVendorScope,
         capability: NativeSubscriptionReadCapability, publisher: NativeSubscriptionToolPublisher,
         deadline: NativeSubscriptionRunDeadline? = nil, budget: NativeSubscriptionRunBudget? = nil,
         commandOwnership: NativeSubscriptionCommandOwnership? = nil,
         sharedAdmission: NativeCodexRunNativeAdmission? = nil,
         nativeCoordinatorDidCreate: @Sendable (NativeSubscriptionNativeSettlementCoordinator) -> Void = { _ in },
         taskDidReturnBody: @escaping @Sendable (NativeSubscriptionToolTaskRole) async -> Void = { _ in }) throws {
        guard !binding.requestID.isEmpty, binding.requestID.utf8.count <= 64,
              UUID(uuidString: binding.subscriptionConnectionID) != nil,
              binding.workspace.publicationFence.grantID == binding.workspace.configuration.grantId else { throw NativeSubscriptionToolError.invalidIdentity }
        switch (scope, capability.provider) {
        case (.codex, .codex), (.claude, .claude): break
        default: throw NativeSubscriptionToolError.unsupported
        }
        guard !capability.workspaceCapability.allowsReviewedCommands ||
                (commandOwnership?.publicationFence === binding.workspace.publicationFence &&
                 commandOwnership?.provider == capability.provider) else {
            throw NativeSubscriptionToolError.invalidPhase
        }
        // A shared run captures its admission, account connection and workspace
        // fence here, at construction, and never accepts them again later.
        if let sharedAdmission {
            guard case .codex = scope, capability.provider == .codex,
                  let commands = commandOwnership,
                  case .sharedRun(let obligation) = commands.obligation,
                  obligation === sharedAdmission,
                  commands.publicationFence === binding.workspace.publicationFence else {
                throw NativeSubscriptionToolError.invalidIdentity
            }
        }
        self.commandOwnership = commandOwnership
        self.taskDidReturnBody = taskDidReturnBody
        let runBudget: NativeSubscriptionRunBudget
        if let budget {
            guard deadline == nil else { throw NativeSubscriptionToolError.invalidPhase }
            runBudget = budget; ownsBudget = false
        } else if let deadline {
            let fence = binding.workspace.publicationFence
            runBudget = try NativeSubscriptionRunBudget(remaining: ContinuousClock.now.duration(to: deadline.instant), onExpiry: { fence.revoke() })
            ownsBudget = true
        } else { throw NativeSubscriptionToolError.invalidPhase }
        self.budget = runBudget
        self.binding = binding; self.scope = scope; self.capability = capability; self.publisher = publisher
        catalog = try NativeSubscriptionToolCatalog(configuration: binding.workspace.configuration, capability: capability.workspaceCapability, browser: binding.browser?.configuration)
        cancellation = .init(fence: binding.workspace.publicationFence, budget: runBudget)
        try cancellation.check()
        // All throwing validation is complete before this self-retaining owner
        // exists. A failed initializer must not strand an unreachable coordinator.
        if let sharedAdmission, let commands = commandOwnership {
            let identity = NativeSubscriptionNativeSessionIdentity()
            nativeIdentity = identity
            let coordinator = NativeSubscriptionNativeSettlementCoordinator(
                admission: sharedAdmission, identity: identity,
                fence: binding.workspace.publicationFence, commands: commands,
                taskDidReturnBody: taskDidReturnBody)
            settlementCoordinator = coordinator
            // Observation only: callers cannot construct a coordinator, adopt
            // its roots or mint a witness. The default callback does nothing.
            nativeCoordinatorDidCreate(coordinator)
        } else {
            nativeIdentity = nil; settlementCoordinator = nil
        }
    }

    deinit {
        // Destruction transfers to the same idempotent outside path as Stop. The
        // coordinator retains itself, so a witness can still be issued afterwards.
        settlementCoordinator?.revokeExecution()
        if finishedNormally { cancellation.closePublication() } else { binding.browser?.cancel(); cancellation.cancel() }
        for root in workRoots { root.cancel() }
        timeoutTask?.cancel()
        commandOwnership?.cancelNative()
        if drain == nil {
            let roots = workRoots, timeout = timeoutTask
            let joined = rootJoin ?? Task {
                for root in roots { _ = try? await root.value }
                await timeout?.value
            }
            // Hand the retained coordinator this exact original snapshot and
            // start its settlement, or destruction would strand a coordinator
            // that can never be reached again.
            if let coordinator = settlementCoordinator {
                coordinator.adoptRootSnapshot(joined)
                Task { _ = await coordinator.settleNatively() }
            }
            _ = Self.retire(publisher: publisher, joined: joined, commands: commandOwnership,
                             shared: settlementCoordinator != nil)
        }
        // Any existing attempt already owns its roots, publisher and commands
        // independently of this actor, including destruction after timeout.
    }

    /// Revokes execution and publication. It never revokes the ability to prove
    /// settlement afterwards: the retained coordinator can still issue a witness
    /// once the original roots and handles actually settle.
    nonisolated func cancelAdmission() {
        binding.browser?.cancel()
        cancellation.cancel(); commandOwnership?.cancelNative()
        settlementCoordinator?.revokeExecution()
    }

    /// Close native admission, snapshot the original roots, then join them from
    /// outside and issue this run's witness if native work truly settled.
    ///
    /// Closing first is what stops an empty session from minting a witness and
    /// then admitting work that was never in the joined snapshot. It closes
    /// publication and registration only: already admitted roots still run to
    /// completion, and ordinary cancellation cleanup is not triggered here.
    /// Safe after Stop, after a timeout, and repeatedly; a refusal leaves the run
    /// retryable rather than quarantined.
    func settleNatively() async -> NativeCodexRunNativeSettlement? {
        guard let settlementCoordinator else { return nil }
        terminal = true
        registrationClosed = true
        timeoutTask?.cancel()
        cancellation.closePublication()
        // joinRoots hands the coordinator this exact closed snapshot, once.
        _ = joinRoots()
        return await settlementCoordinator.settleNatively()
    }

    func submit(_ vendor: NativeSubscriptionVendorCall) async throws {
        do {
            try cancellation.check()
            guard !terminal, !registrationClosed else { throw NativeSubscriptionToolError.terminal }
            if timeoutTask == nil {
                let budget = budget, hook = taskDidReturnBody
                timeoutTask = Task { [weak self] in
                    if await budget.waitForEnd() == .expired, !Task.isCancelled {
                        self?.cancelAdmission()
                        // Initiate an outside observer and return. Awaiting its
                        // receipt here would make it join its own timeout root.
                        _ = await self?.beginCancellation()
                    }
                    await hook(.timeout)
                }
            }
            guard pending == nil else { throw NativeSubscriptionToolError.busy }
            guard vendor.identity.scope == scope else { throw NativeSubscriptionToolError.invalidIdentity }
            switch scope {
            case .codex:
                guard vendor.identity.message == nil, vendor.identity.outerControl == nil else { throw NativeSubscriptionToolError.invalidIdentity }
            case .claude:
                guard vendor.identity.message != nil, let outer = vendor.identity.outerControl,
                      !usedOuterControls.contains(outer) else { throw NativeSubscriptionToolError.invalidIdentity }
            }
            guard !usedRPCs.contains(vendor.identity.rpc), !usedCalls.contains(vendor.identity.call) else { throw NativeSubscriptionToolError.replay }
            try catalog.validate(vendor.nativeToolName)
            try ledger.admitArguments(vendor.argumentsJSON.count)
            usedRPCs.insert(vendor.identity.rpc); usedCalls.insert(vendor.identity.call)
            if let outer = vendor.identity.outerControl { usedOuterControls.insert(outer) }
            try NativeSubscriptionStrictJSON.validate(vendor.argumentsJSON, maximumBytes: NativeSubscriptionToolArgumentLimits.perCallUTF8Bytes)
            let callID = UUID().uuidString.lowercased()
            let browserCall: NativeBrowserToolCall?
            let workspaceCall: NativeWorkspaceToolCall?
            if catalog.browserNames.contains(vendor.nativeToolName) {
                guard let browser = binding.browser, browserCalls < NativeBrowserToolLimits.maximumCalls else {
                    throw NativeSubscriptionToolError.limit
                }
                let args = try JSONDecoder().decode(NativeBrowserToolArguments.self, from: vendor.argumentsJSON)
                let call = NativeBrowserToolCall(callID: callID, grantID: browser.configuration.grantId,
                                                toolName: vendor.nativeToolName, arguments: args)
                try call.validate(configuration: browser.configuration)
                browserCall = call; workspaceCall = nil; browserCalls += 1
            } else {
                let args = try JSONDecoder().decode(NativeWorkspaceToolArguments.self, from: vendor.argumentsJSON)
                let call = NativeWorkspaceToolCall(callID: callID, grantID: binding.workspace.configuration.grantId,
                                                  toolName: vendor.nativeToolName, arguments: args)
                try call.validate(configuration: binding.workspace.configuration)
                workspaceCall = call; browserCall = nil
            }
            let token = UUID()
            try budget.beginCall(callID: callID, token: token, toolName: vendor.nativeToolName)
            pending = token
            let hook = taskDidReturnBody, role = NativeSubscriptionToolTaskRole.work(usedCalls.count)
            let task = Task {
                let result: Result<Void, Error>
                do {
                    if let browserCall { try await self.performBrowser(vendor: vendor, call: browserCall, token: token) }
                    else if let workspaceCall { try await self.perform(vendor: vendor, call: workspaceCall, token: token) }
                    else { throw NativeSubscriptionToolError.invalidPhase }
                    result = .success(())
                }
                catch { result = .failure(error) }
                await hook(role)
                try result.get()
            }
            workRoots.append(task)
            try await withTaskCancellationHandler {
                try await task.value
                try cancellation.check()
            } onCancel: {
                self.cancelAdmission(); task.cancel()
            }
            guard pending == token else { throw NativeSubscriptionToolError.stale }
            pending = nil
        } catch {
            if error as? NativeRuntimeError == NativeChatToolHistoryCapture.storageFailure {
                // The owner must latch this before vendor cleanup reports cancellation.
                await publisher.historySaveFailed()
            }
            cancelAdmission()
            _ = await cancelAndDrain()
            throw error
        }
    }

    private func check(_ token: UUID) async throws {
        try cancellation.check(); try Task.checkCancellation()
        guard !terminal, pending == token else { throw NativeSubscriptionToolError.stale }
        let current = await binding.isCurrent()
        try cancellation.check(); try Task.checkCancellation()
        guard current, !terminal, pending == token else { throw NativeSubscriptionToolError.stale }
    }

    private func perform(vendor: NativeSubscriptionVendorCall, call: NativeWorkspaceToolCall, token: UUID) async throws {
        try await check(token)
        let history = binding.workspace.chatHistoryBridge
        try await history?.begin(call)
        try await check(token)
        var outcomeSaved = false
        var deliveryAttempted = false
        let publication = NativeSubscriptionHistoryPublication()
        do {
            let isCommand = capability.workspaceCapability.allowsReviewedCommands && call.toolName == "runCommand"
            let canReview = (capability.workspaceCapability.allowsReviewedMutations && NativeSubscriptionToolCatalog.mutationNames.contains(call.toolName)) || isCommand
            let begin: @Sendable () async throws -> Void = { [weak self] in
                guard canReview, let self else { throw NativeSubscriptionToolError.invalidPhase }
                try await self.changeApproval(call: call, token: token, waiting: true)
            }
            let end: @Sendable () async throws -> Void = { [weak self] in
                guard canReview, let self else { throw NativeSubscriptionToolError.invalidPhase }
                try await self.changeApproval(call: call, token: token, waiting: false)
            }
            let beginExecution: @Sendable () async throws -> Void = { [weak self] in
                guard isCommand, let self else { throw NativeSubscriptionToolError.invalidPhase }
                try await self.changeExecution(call: call, token: token, beginning: true)
            }
            let endExecution: @Sendable () async throws -> Void = { [weak self] in
                guard isCommand, let self else { throw NativeSubscriptionToolError.invalidPhase }
                try await self.changeExecution(call: call, token: token, beginning: false)
            }
            let commands = commandOwnership
            if isCommand { try commands?.beginCall(call, token: token) }
            let context = NativeWorkspaceToolExecutionContext(beginApproval: begin, endApproval: end,
                beginExecution: beginExecution, endExecution: endExecution, publicationFence: binding.workspace.publicationFence,
                registerCommandSettlement: { value in commands?.register(value, token: token) },
                registerCommandProbeSettlement: { value in commands?.register(value, token: token, readOnlyProbe: true) },
                reviewBridge: historyReviewBridge(history?.review))
            let result = await binding.workspace.handler(call, context)
            if isCommand { commands?.handlerJoined(token: token) }
            if historyReviewSaveFailed { throw NativeChatToolHistoryCapture.storageFailure }
            let commandExecuted = isCommand ? try commands!.validateResult(token: token) : false
            guard result.publicationFence === binding.workspace.publicationFence else { throw NativeSubscriptionToolError.invalidResult }
            try ledger.admitResult(result, call: call, commandExecuted: commandExecuted)
            try await history?.commit(call, result, commandExecuted)
            outcomeSaved = history != nil
            try await check(token)
            try budget.endCall(callID: call.callID, token: token)
            let projection = try NativeSubscriptionToolProjection.make(call: call, result: result,
                configuration: binding.workspace.configuration, expectedPublicationFence: binding.workspace.publicationFence,
                strategy: capability.provider == .claude
                    ? (call.toolName == "readFile" ? .claudeWholeFileBlocks
                       : call.toolName == "runCommand" ? .claudeCommandReceipt : .nativeReceiptText)
                    : .nativeReceiptText,
                capability: capability.workspaceCapability, commandExecuted: commandExecuted)
            try await check(token)
            let reply = try await publisher.prepare(vendor.identity, projection)
            try await check(token)
            guard reply.identity == vendor.identity, reply.projection === projection else { throw NativeSubscriptionToolError.invalidIdentity }
            try projection.validateSource(call: call, result: result, expectedPublicationFence: binding.workspace.publicationFence)
            try ledger.admitReply(reply, projection: projection, limits: capability.transfer)
            let admission = NativeSubscriptionPublicationAdmission(cancellation: cancellation, beforeWrite: {
                try history?.notePublication(call.callID, .writeStarted)
                publication.writeStarted()
            })
            try await publisher.publish(reply, admission)
            guard admission.wasUsed else { throw NativeSubscriptionToolError.invalidResult }
            try history?.notePublication(call.callID, .handedOff)
            publication.handedOff()
            deliveryAttempted = true
            try await history?.resolve(call.callID, .delivered)
            try cancellation.check(); try Task.checkCancellation()
        } catch {
            if outcomeSaved && !deliveryAttempted {
                try await history?.resolve(call.callID, publication.delivery)
            }
            throw error
        }
    }

    private func performBrowser(vendor: NativeSubscriptionVendorCall, call: NativeBrowserToolCall, token: UUID) async throws {
        guard let browser = binding.browser else { throw NativeSubscriptionToolError.unsupported }
        try await check(token)
        let history = browser.chatHistoryBridge
        try await history?.begin(call)
        try await check(token)
        var outcomeSaved = false
        var deliveryAttempted = false
        let publication = NativeSubscriptionHistoryPublication()
        browserReviewOpenToken = token
        defer { if browserReviewOpenToken == token { browserReviewOpenToken = nil } }
        do {
            let context = NativeBrowserTransferReviewContext(begin: { [weak self] request, remaining in
                guard let self else { throw NativeSubscriptionToolError.stale }
                try await self.beginBrowserReview(call: call, token: token, request: request, remaining: remaining)
            }, end: { [weak self] request in
                guard let self else { throw NativeSubscriptionToolError.stale }
                try await self.endBrowserReview(call: call, token: token, requestID: request.id)
            })
            let result = try await browser.execute(call, transferReview: context)
            browserReviewOpenToken = nil
            // Takeover may return before the cancelled native review callback unwinds.
            if let reviewID = activeBrowserReviewID {
                try await endBrowserReview(call: call, token: token, requestID: reviewID)
            }
            let bytes = result.output.utf8.count
            guard bytes <= (result.success ? NativeBrowserToolLimits.maximumResultBytes : 4096),
                  !result.output.contains("\0"), result.success || result.afterDelivery == nil,
                  browserResultBytes <= NativeBrowserToolLimits.maximumResultBytesPerTurn - bytes else {
                throw NativeSubscriptionToolError.limit
            }
            browserResultBytes += bytes
            try await history?.commit(call, result)
            outcomeSaved = history != nil
            try await check(token)
            try budget.endCall(callID: call.callID, token: token)
            let projection = try NativeSubscriptionToolProjection.browser(call: call, result: result,
                configuration: browser.configuration, fence: binding.workspace.publicationFence)
            let reply = try await publisher.prepare(vendor.identity, projection)
            try await check(token)
            guard reply.identity == vendor.identity, reply.projection === projection,
                  result.permit.authorize() else { throw NativeSubscriptionToolError.stale }
            try ledger.admitReply(reply, projection: projection, limits: capability.transfer)
            let admission = NativeSubscriptionPublicationAdmission(cancellation: cancellation, beforeWrite: {
                guard result.permit.authorize() else { throw NativeSubscriptionToolError.stale }
                publication.writeStarted()
            })
            try await publisher.publish(reply, admission)
            guard admission.wasUsed else { throw NativeSubscriptionToolError.invalidResult }
            publication.handedOff()
            deliveryAttempted = true
            try await history?.resolve(call.callID, .delivered)
            try await check(token)
            if let afterDelivery = result.afterDelivery, result.permit.authorize() { await afterDelivery() }
        } catch {
            if outcomeSaved && !deliveryAttempted { try await history?.resolve(call.callID, publication.delivery) }
            throw error
        }
    }

    private func beginBrowserReview(call: NativeBrowserToolCall, token: UUID,
                                    request: BrowserTransferRequest, remaining: Duration) async throws {
        try await check(token)
        guard browserReviewOpenToken == token, activeBrowserReviewID == nil, !browserReviewIDs.contains(request.id) else { throw NativeSubscriptionToolError.replay }
        try budget.beginApproval(callID: call.callID, token: token, maximumDuration: remaining)
        activeBrowserReviewID = request.id
        browserReviewIDs.insert(request.id)
    }

    private func endBrowserReview(call: NativeBrowserToolCall, token: UUID, requestID: UUID) async throws {
        if endedBrowserReviews[requestID] == token { return }
        try await check(token)
        if endedBrowserReviews[requestID] == token { return }
        guard activeBrowserReviewID == requestID else { throw NativeSubscriptionToolError.invalidIdentity }
        try budget.endApproval(callID: call.callID, token: token)
        activeBrowserReviewID = nil
        endedBrowserReviews[requestID] = token
    }

    private var historyReviewSaveFailed = false

    private func historyReviewBridge(_ review: NativeChatToolReviewBridge?) -> NativeChatToolReviewBridge? {
        guard let review else { return nil }
        return .init(chatID: review.chatID, turnID: review.turnID, prepare: { [weak self] call, request in
            do { return try await review.prepare(call, request) }
            catch { await self?.noteHistoryReviewSaveFailure(); throw error }
        }, decide: { [weak self] value, disposition in
            do { try await review.decide(value, disposition) }
            catch { await self?.noteHistoryReviewSaveFailure(); throw error }
        })
    }

    private func noteHistoryReviewSaveFailure() { historyReviewSaveFailed = true }

    private func changeApproval(call: NativeWorkspaceToolCall, token: UUID, waiting: Bool) async throws {
        try await check(token)
        if waiting { try budget.beginApproval(callID: call.callID, token: token) }
        else { try budget.endApproval(callID: call.callID, token: token) }
    }

    private func changeExecution(call: NativeWorkspaceToolCall, token: UUID, beginning: Bool) async throws {
        try await check(token)
        guard let commandOwnership else { throw NativeSubscriptionToolError.invalidPhase }
        if beginning {
            try budget.beginExecution(callID: call.callID, token: token)
            try commandOwnership.beganExecution(token: token)
        } else { try budget.endExecution(callID: call.callID, token: token) }
    }

    /// Snapshot once, after registration has closed. This task only joins roots;
    /// downstream cleanup is kept separate so it can unblock their physical I/O.
    private func joinRoots() -> Task<Void, Never> {
        if let rootJoin { return rootJoin }
        let roots = workRoots, timeout = timeoutTask
        let joined = Task {
            for root in roots { _ = try? await root.value }
            await timeout?.value
        }
        rootJoin = joined
        // The coordinator keeps this exact snapshot, so Stop, timeout, a retry
        // and destruction all join the same closed set of original roots.
        settlementCoordinator?.adoptRootSnapshot(joined)
        return joined
    }

    private nonisolated static func retire(publisher: NativeSubscriptionToolPublisher,
        joined: Task<Void, Never>, commands: NativeSubscriptionCommandOwnership?,
        shared: Bool) -> Task<Bool, Never> {
        let downstream = Task { await publisher.cancelAndDrain() }
        return Task {
            await joined.value
            commands?.closeRegistrationAfterHandlerJoin()
            let settled = await downstream.value
            // A shared run's vendor obligation is discharged by its own run
            // receipt, never by this per-run drain. Calling the legacy path here
            // would record an invalid registration, so the shared path reports
            // its own drain outcome and leaves the obligation to the receipt.
            guard !shared else { return settled }
            commands?.vendorDrained(settled)
            return settled && (commands?.settled ?? true)
        }
    }

    /// Called by the timeout root as well as outside consumers. It never awaits
    /// the receipt whose snapshot may contain its caller.
    private func beginCancellation() -> (id: UUID, task: Task<Bool, Never>) {
        cancelAdmission(); terminal = true; registrationClosed = true
        timeoutTask?.cancel()
        for root in workRoots { root.cancel() }
        let joined = joinRoots()
        if drain == nil {
            drain = (UUID(), Self.retire(publisher: publisher, joined: joined,
                                         commands: commandOwnership,
                                         shared: settlementCoordinator != nil))
        }
        return drain!
    }

    func cancelAndDrain() async -> NativeSubscriptionToolSettlement {
        let attempt = beginCancellation()
        let settled = await attempt.task.value
        // Retry only a completed incomplete retirement attempt (downstream or
        // commands). All retries keep the original closed root snapshot and
        // exact idempotent publisher/command owner.
        if !settled, drain?.id == attempt.id { drain = nil }
        pending = nil
        return settled ? .settled : .cleanupIncomplete
    }

    func finishVendorTurn() async throws {
        try await withTaskCancellationHandler {
            try cancellation.check(); try Task.checkCancellation()
            guard !terminal, pending == nil, !registrationClosed else { throw NativeSubscriptionToolError.terminal }
            terminal = true; registrationClosed = true
            // Cancelling this observer does not end a shared budget. Its owning
            // workspace still finishes the budget after its own final checks.
            timeoutTask?.cancel()
            await joinRoots().value
            try cancellation.check(); try Task.checkCancellation()
            commandOwnership?.closeRegistrationAfterHandlerJoin()
            // A shared run's registry is still waiting for its run receipt, so
            // `settled` is not its completion signal here.
            if settlementCoordinator == nil {
                guard commandOwnership?.settled ?? true else { throw NativeSubscriptionToolError.invalidPhase }
            } else {
                guard commandOwnership?.nativeConfirmed ?? true else { throw NativeSubscriptionToolError.invalidPhase }
            }
            if ownsBudget { try budget.finish() }
            finishedNormally = true; cancellation.closePublication()
        } onCancel: { self.cancelAdmission() }
        // Caller must already have observed exact vendor terminal + drain. This
        // joins native roots only, not an enclosing workspace/account producer.
    }
}
