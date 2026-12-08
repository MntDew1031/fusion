import Foundation

/// One fresh-process turn constrained by explicit provider and native project admission.
/// The account owner must retain its reservation through
/// run(), final event delivery, and a successful cancelAndDrain on failure.
actor NativeClaudeWorkspaceRun {
    struct Outcome: Sendable {
        let candidate: NativeClaudeWorkspaceSession.TerminalCandidate
        let metrics: NativeClaudeWorkspaceTransport.Metrics
    }
    private let request: NativeRuntimeGenerateRequest
    private let input: NativeClaudeTextProtocol.Input
    private let binding: NativeSubscriptionRunBinding
    private let budget: NativeSubscriptionRunBudget
    private let protocolProfile: NativeClaudeProtocolProfile
    private let dispatchEvidence: NativeSubscriptionDispatchRecord?
    private let workspaceCapability: NativeSubscriptionWorkspaceCapability
    private nonisolated let commandOwnership: NativeSubscriptionCommandOwnership?
    private nonisolated let transport: NativeClaudeWorkspaceTransport
    private let scope: NativeSubscriptionVendorScope
    // A bounded continuation yield, not an arbitrary async operation whose
    // non-cooperative suspension could strand account ownership on cancellation.
    private let onEvent: @Sendable (NativeRuntimeEvent) throws -> Void
    private var protocolSession: NativeClaudeWorkspaceSession
    private var nativeSession: NativeSubscriptionToolSession?
    private var setupTasks: [NativeClaudeWorkspaceSession.SetupWriteToken: Task<Void, Error>] = [:]
    private var nativeTail: Task<Void, Error>?
    private var reservations: [NativeSubscriptionVendorCallIdentity: NativeClaudeWorkspaceCallLedger.Reservation] = [:]
    private var firstFailure: Error?
    private var started = false
    private var finished = false
    private var cleanupJoined = false
    private var nativeCleanupSettled = false

    var cleanupState: NativeRuntimeCleanupState {
        let physical = transport.cleanupState
        let commands = commandOwnership?.cleanupState ?? .settled
        if physical == .ownershipUnknown || commands == .ownershipUnknown { return .ownershipUnknown }
        guard (finished || cleanupJoined), (finished || nativeCleanupSettled),
              physical == .settled, commands == .settled else { return .pending }
        return .settled
    }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState {
        _ = await cancelAndDrain()
        return cleanupState
    }

    init(process: NativeClaudeAccountProcess, lease: NativeClaudeStateLease? = nil, request: NativeRuntimeGenerateRequest,
         binding: NativeSubscriptionRunBinding,
         deadline: ContinuousClock.Instant? = nil,
         budget suppliedBudget: NativeSubscriptionRunBudget? = nil,
         workspaceCapability: NativeSubscriptionWorkspaceCapability = .reads,
         protocolProfile: NativeClaudeProtocolProfile = .pinned2_1_133,
         transportLimits: NativeClaudeWorkspaceTransport.Limits = .production,
         dispatchEvidence: NativeSubscriptionDispatchRecord? = nil,
         onEvent: @escaping @Sendable (NativeRuntimeEvent) throws -> Void) throws {
        guard !request.isSubscriptionSummary else { throw NativeRuntimeError.unsafeCapabilities }
        let input = try NativeClaudeTextProtocol.composeInput(request)
        self.input = input
        guard request.browserBinding === binding.browser, request.requestID == binding.requestID,
              request.subscriptionConnectionID == binding.subscriptionConnectionID else {
            throw NativeSubscriptionToolError.invalidIdentity
        }
        if workspaceCapability.allowsReviewedCommands {
            guard let lease, lease.isHeld, process.retainsLease(lease) else { throw NativeSubscriptionToolError.invalidIdentity }
        }
        let catalog = try NativeSubscriptionToolCatalog(configuration: binding.workspace.configuration, capability: workspaceCapability, browser: binding.browser?.configuration)
        guard NativeSubscriptionToolCatalog.readNames.allSatisfy(catalog.names.contains) else { throw NativeSubscriptionToolError.unsupported }
        self.workspaceCapability = workspaceCapability
        self.protocolProfile = protocolProfile
        self.dispatchEvidence = dispatchEvidence
        let runID = UUID(), fence = binding.workspace.publicationFence
        let budget: NativeSubscriptionRunBudget
        if let suppliedBudget {
            guard deadline == nil else { throw NativeSubscriptionToolError.invalidPhase }
            try suppliedBudget.check()
            guard try suppliedBudget.remainingGeneration() <= request.timeout else { throw NativeSubscriptionToolError.limit }
            budget = suppliedBudget
        } else {
            let deadline = deadline ?? ContinuousClock.now.advanced(by: request.timeout)
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero, remaining <= request.timeout else { throw NativeClaudeAccountError.timedOut }
            budget = try NativeSubscriptionRunBudget(remaining: remaining, onExpiry: { fence.revoke() })
        }
        let admission = NativeSubscriptionCancellationAdmission(fence: fence, budget: budget)
        self.transport = try .init(process: process, admission: admission, limits: transportLimits,
                                   dispatchEvidence: dispatchEvidence)
        self.request = request; self.binding = binding; self.budget = budget; self.onEvent = onEvent
        self.scope = .claude(session: runID)
        self.protocolSession = try .init(runID: runID, initializeID: .init(request.requestID),
                                        selectedModel: request.provider.modelId, reasoningEffort: request.reasoningEffort,
                                        catalog: catalog, protocolProfile: protocolProfile, requiresImageInput: input.hasImages)
        // Last throwing construction: no self-retaining registry is orphaned if
        // request, protocol, budget or transport validation above fails.
        if workspaceCapability.allowsReviewedCommands, let lease {
            self.commandOwnership = try .init(lease: lease, publicationFence: fence)
        } else { self.commandOwnership = nil }
    }

    deinit {
        guard !finished, let commands = commandOwnership else { return }
        let transport = transport, pending = nativeTail, setup = Array(setupTasks.values)
        transport.cancelAdmission(); commands.cancelNative()
        pending?.cancel(); setup.forEach { $0.cancel() }
        Task {
            _ = try? await pending?.value
            for task in setup { _ = try? await task.value }
            commands.closeRegistrationAfterHandlerJoin()
            let drained = await transport.cancelAndDrain()
            commands.vendorDrained(drained)
            transport.observeCommandVendorAfterIOJoin(commands)
        }
    }

    func run() async throws -> Outcome {
        guard !started else { throw NativeSubscriptionToolError.replay }
        started = true
        do {
            return try await withTaskCancellationHandler {
                try await checkCurrent()
                let transport = transport, commands = commandOwnership
                nativeSession = try NativeSubscriptionToolSession(binding: binding, scope: scope,
                    capability: .init(claudeProfile: protocolProfile,
                        transfer: .init(frameBytes: 4_194_304, replyBytesPerTurn: 33_554_432,
                                        maximumProjectedTextUTF16Units: 500_000), workspaceCapability: workspaceCapability),
                    publisher: .init(prepare: { [weak self] identity, projection in
                        guard let self else { throw NativeSubscriptionToolError.stale }
                        return try await self.prepare(identity, projection: projection)
                    }, publish: { [weak self] reply, ticket in
                        guard let self else { throw NativeSubscriptionToolError.stale }
                        try await self.publish(reply, ticket: ticket)
                    }, cancelAndDrain: {
                        let settled = await transport.cancelAndDrain()
                        if let commands { transport.observeCommandVendorAfterIOJoin(commands) }
                        return settled
                    }, historySaveFailed: { [weak self] in
                        await self?.recordFailure(NativeChatToolHistoryCapture.storageFailure)
                    }), budget: budget, commandOwnership: commands)
                try transport.startReading()
                // The reader already runs: a nested MCP request may precede the
                // initialize acknowledgement. This small first write is local.
                try await transport.sendControl(NativeClaudeTextProtocol.frame([
                    "type": "control_request", "request_id": request.requestID,
                    "request": ["subtype": "initialize", "hooks": [:], "sdkMcpServers": ["fusion"], "agents": [:]]]))
                while protocolSession.terminalCandidate == nil {
                    guard let frame = try await transport.nextFrame() else { throw NativeClaudeAccountError.childExited }
                    try await checkCurrent()
                    let actions = try protocolSession.receiveForRuntime(frame)
                    dispatchEvidence?.observeClaudeIgnoredMetadata(protocolSession.ignoredMetadata.frameCount)
                    try await dispatch(actions)
                }
                // All vendor facts are now present. Join local acknowledgements
                // that may lag the reader, never infer them from vendor echoes.
                for task in setupTasks.values { try await task.value }
                try await nativeTail?.value
                try await checkCurrent()
                guard protocolSession.readyToCloseInput,
                      let candidate = protocolSession.terminalCandidate,
                      let nativeSession else { throw NativeSubscriptionToolError.invalidPhase }
                let metrics = try await transport.finishNaturally { [self] frame in
                    try await receiveTrailing(frame)
                }
                try await checkCurrent()
                commandOwnership?.vendorDrained(true)
                try await nativeSession.finishVendorTurn()
                try await checkCurrent()
                try budget.finish()
                // The shared budget is settled, but the original account/project
                // identity still controls final delivery by the outer owner.
                try Task.checkCancellation()
                guard await binding.isCurrent(),
                      binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId) else {
                    throw NativeSubscriptionToolError.stale
                }
                finished = true
                return Outcome(candidate: candidate, metrics: metrics)
            } onCancel: { self.cancelAdmission() }
        } catch {
            let original = firstFailure ?? failureBeforeCancellation(error)
            let settled = await cancelAndDrain()
            if !settled { throw NativeClaudeAccountError.cleanupIncomplete }
            throw original
        }
    }

    nonisolated func cancelAdmission() {
        // Transport closes the original fence/budget before native cancellation.
        transport.cancelAdmission()
        commandOwnership?.cancelNative()
    }

    func cancelAndDrain() async -> Bool {
        if finished { return cleanupState == .settled }
        cancelAdmission(); protocolSession.reject()
        nativeTail?.cancel()
        for task in setupTasks.values { task.cancel() }
        let native = await nativeSession?.cancelAndDrain()
        _ = try? await nativeTail?.value
        for task in setupTasks.values { _ = try? await task.value }
        commandOwnership?.closeRegistrationAfterHandlerJoin()
        let pipes = await transport.cancelAndDrain()
        if let commandOwnership {
            commandOwnership.vendorDrained(pipes)
            transport.observeCommandVendorAfterIOJoin(commandOwnership)
        }
        cleanupJoined = true
        nativeCleanupSettled = nativeCleanupSettled || native == nil || native == .settled
        return cleanupState == .settled
    }

    private func checkCurrent() async throws {
        if let firstFailure { throw firstFailure }
        try Task.checkCancellation(); try budget.check()
        let current = await binding.isCurrent()
        try Task.checkCancellation(); try budget.check()
        guard current, binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId) else {
            throw NativeSubscriptionToolError.stale
        }
        if let firstFailure { throw firstFailure }
    }

    private func receiveTrailing(_ frame: Data) async throws {
        try await checkCurrent()
        let actions = try protocolSession.receiveForRuntime(frame)
        guard actions.isEmpty else { throw NativeSubscriptionToolError.terminal }
        dispatchEvidence?.observeClaudeIgnoredMetadata(protocolSession.ignoredMetadata.frameCount)
    }

    private func dispatch(_ actions: [NativeClaudeWorkspaceSession.Action]) async throws {
        for action in actions {
            try await checkCurrent()
            switch action {
            case .sendControl(let token, let frame):
                try scheduleSetup(token, bytes: frame.bytes, isInput: false)
            case .sendUserInput(let token):
                try scheduleSetup(token, bytes: input.bytes, isInput: true)
            case .accepted:
                try onEvent(.accepted); try await checkCurrent()
            case .textDelta(let text):
                try onEvent(.delta(text)); try await checkCurrent()
            case .nativeCall(let reservation):
                guard reservations[reservation.call.identity] == nil else { throw NativeSubscriptionToolError.replay }
                reservations[reservation.call.identity] = reservation
                let predecessor = nativeTail
                nativeTail = Task {
                    do {
                        // An echo/write acknowledgement can reserve B before
                        // submit(A) returns. Its shared native budget must settle
                        // first; only one native handler runs at a time.
                        try await predecessor?.value
                        try await self.execute(reservation)
                    } catch { self.recordFailure(error); throw error }
                }
            case .terminalCandidate: break
            }
        }
    }

    private func scheduleSetup(_ token: NativeClaudeWorkspaceSession.SetupWriteToken,
                               bytes: Data, isInput: Bool) throws {
        guard setupTasks[token] == nil else { throw NativeSubscriptionToolError.replay }
        try protocolSession.setupWriteBegan(token)
        setupTasks[token] = Task {
            do {
                if isInput {
                    try await transport.sendInput(input, memoryPublication: request.attachmentPublication)
                } else { try await transport.sendControl(bytes) }
                try await checkCurrent()
                try await dispatch(protocolSession.setupWriteSucceeded(token))
            } catch { recordFailure(error); throw error }
        }
    }

    private func execute(_ reservation: NativeClaudeWorkspaceCallLedger.Reservation) async throws {
        try await checkCurrent()
        guard let nativeSession else { throw NativeSubscriptionToolError.invalidPhase }
        try protocolSession.nativeStarted(reservation)
        try await nativeSession.submit(reservation.call)
        try await checkCurrent()
        reservations.removeValue(forKey: reservation.call.identity)
    }

    private func prepare(_ identity: NativeSubscriptionVendorCallIdentity,
                         projection: NativeSubscriptionToolProjection) async throws -> NativeSubscriptionPreparedReply {
        try await checkCurrent()
        guard let reservation = reservations[identity] else { throw NativeSubscriptionToolError.invalidIdentity }
        let reply = try NativeSubscriptionPreparedReply.encode(identity: identity, projection: projection)
        try protocolSession.prepared(reply, for: reservation)
        return reply
    }

    private func publish(_ reply: NativeSubscriptionPreparedReply,
                         ticket: NativeSubscriptionPublicationAdmission) async throws {
        try await checkCurrent()
        guard let reservation = reservations[reply.identity] else { throw NativeSubscriptionToolError.invalidIdentity }
        let write = try protocolSession.publicationBegan(reservation, admission: ticket)
        try await transport.publish(reply, admission: ticket)
        try await checkCurrent()
        try await dispatch(protocolSession.publicationSucceeded(write))
    }

    private func recordFailure(_ error: Error) {
        if firstFailure == nil {
            firstFailure = error
            // Native retirement may already have recorded cleanup cancellation.
            if error as? NativeSubscriptionToolError == .stale,
               let recorded = transport.recordedFailure,
               recorded as? NativeClaudeAccountError != .cancelled {
                firstFailure = recorded
            }
        }
        protocolSession.reject(); cancelAdmission()
    }

    private func failureBeforeCancellation(_ error: Error) -> Error {
        // Snapshot the transport cause before our own cleanup records cancellation.
        if error as? NativeSubscriptionToolError == .stale, let recorded = transport.recordedFailure {
            return recorded
        }
        return error
    }
}
