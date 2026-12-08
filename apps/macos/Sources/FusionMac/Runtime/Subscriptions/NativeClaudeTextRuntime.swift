import Foundation
import FusionCore

/// Resolves the live account for each request, even when constructed before restore.
actor NativeClaudeTextRuntime: NativeChatRuntime {
    struct Binding: Sendable {
        let client: any NativeClaudeAccountConnecting
        let isCurrent: @MainActor @Sendable () -> Bool
        var waitForCatalogRefresh: @MainActor @Sendable () async -> Void = {}
        var failed: @MainActor @Sendable (Error) -> Void = { _ in }
        var completed: @MainActor @Sendable () -> Void = {}
        var admitWorkspace: @MainActor @Sendable (NativeSubscriptionRunBinding) throws -> Void = { _ in
            throw NativeRuntimeError.unsafeCapabilities
        }
        var installWorkspaceCancellation: @MainActor @Sendable (NativeSubscriptionRunBinding,
            @escaping @Sendable () async -> NativeRuntimeCleanupState) -> Void = { _, _ in }
        var finishWorkspace: @MainActor @Sendable (NativeSubscriptionRunBinding) -> Void = { _ in }
    }
    nonisolated private let sideChat: Bool
    private let resolve: @MainActor @Sendable (String?) throws -> Binding
    nonisolated private let cancellations: ClaudeTextCancellationRegistry
    private var runningID: String?
    private var runningCancellation: ClaudeTextCancellation?
    private var runningClient: (any NativeClaudeAccountConnecting)?
    private var runningWorkspace = false
    private final class WorkspaceDelivery {
        let request: NativeRuntimeGenerateRequest
        let workspace: NativeSubscriptionRunBinding
        let continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation
        let cancellation: ClaudeTextCancellation
        let candidate = NativeClaudeWorkspaceDeliveryCandidate()
        var account: Binding?
        var admitted = false
        var reservation: NativeClaudeWorkspaceReservation?
        var producer: Task<Void, Never>?
        var controller: Task<Void, Never>?
        var cleanup: Task<NativeRuntimeCleanupState, Never>?
        var cleanupMode: NativeRuntimeCleanupMode?
        var originalFinishCleanup: Task<NativeRuntimeCleanupState, Never>?
        var cleanupState: NativeRuntimeCleanupState = .pending
        var error: Error?
        var rootsJoined = false
        var observationFinished = false
        var retained: WorkspaceDelivery?
        init(request: NativeRuntimeGenerateRequest, workspace: NativeSubscriptionRunBinding,
             continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation,
             cancellation: ClaudeTextCancellation) {
            self.request = request; self.workspace = workspace
            self.continuation = continuation; self.cancellation = cancellation
        }
    }
    private var workspaceDelivery: WorkspaceDelivery?
    private let preparedWillPublish: @Sendable (NativeClaudePreparedPublicationRole) async -> Void
    private let preparedTaskDidReturnBody: @Sendable (NativeClaudePreparedTaskRole) async -> Void
    private let workspaceTaskDidReturnBody: @Sendable (NativeClaudeWorkspaceDeliveryTaskRole) async -> Void
    init(sideChat: Bool = false, cancellations: ClaudeTextCancellationRegistry = .init(),
         workspaceTaskDidReturnBody: @escaping @Sendable (NativeClaudeWorkspaceDeliveryTaskRole) async -> Void = { _ in },
         preparedTaskDidReturnBody: @escaping @Sendable (NativeClaudePreparedTaskRole) async -> Void = { _ in },
         preparedWillPublish: @escaping @Sendable (NativeClaudePreparedPublicationRole) async -> Void = { _ in },
         resolve: @escaping @MainActor @Sendable (String?) throws -> Binding) {
        self.sideChat = sideChat
        self.cancellations = cancellations
        self.resolve = resolve; self.workspaceTaskDidReturnBody = workspaceTaskDidReturnBody
        self.preparedTaskDidReturnBody = preparedTaskDidReturnBody
        self.preparedWillPublish = preparedWillPublish
    }

    private enum PreparedReceipt {
        case text(NativeClaudePreparedTextReservation), workspace(NativeClaudeWorkspaceReservation)
        func cleanup(_ mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState {
            switch self { case .text(let receipt): await receipt.cleanup(mode); case .workspace(let receipt): await receipt.cleanup(mode) }
        }
        func acknowledge() async -> Bool {
            switch self { case .text(let receipt): await receipt.acknowledge(); case .workspace(let receipt): await receipt.acknowledge() }
        }
    }
    private final class PreparedDelivery {
        let request: NativeRuntimeGenerateRequest
        let dispatchEvidence: NativeSubscriptionDispatchRecord?
        let workspace: NativeSubscriptionRunBinding?
        let cancellation: ClaudeTextCancellation
        let candidate = NativeClaudeWorkspaceDeliveryCandidate()
        weak var owner: NativeClaudePreparedRunOwner?
        var continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?
        var account: Binding?
        var admitted = false
        var receipt: PreparedReceipt?
        var lower: Task<NativeRuntimeCleanupState, Never>?
        var state: NativeRuntimeCleanupState = .pending
        var error: Error?
        var finished = false
        init(request: NativeRuntimeGenerateRequest, workspace: NativeSubscriptionRunBinding?, cancellation: ClaudeTextCancellation) {
            self.request = request; self.workspace = workspace; self.cancellation = cancellation
            self.dispatchEvidence = .capture(request)
        }
    }
    nonisolated func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool { request.provider.kind == .claude }
    nonisolated func prepareRun(for request: NativeRuntimeGenerateRequest,
        toolHandler: NativeWorkspaceToolHandler?, subscriptionBinding: NativeSubscriptionRunBinding?,
        workspaceBinding: NativeWorkspaceRunBinding?) throws -> NativePreparedRuntimeRun {
        try NativeClaudeTextProtocol.validate(request)
        guard !sideChat || (subscriptionBinding == nil && request.browserBinding == nil) else { throw NativeRuntimeError.unsafeCapabilities }
        guard request.browserBinding === subscriptionBinding?.browser, toolHandler == nil, workspaceBinding == nil,
              !request.isSubscriptionSummary || subscriptionBinding == nil else { throw NativeRuntimeError.unsafeCapabilities }
        if let binding = subscriptionBinding {
            guard binding.requestID == request.requestID, binding.subscriptionConnectionID == request.subscriptionConnectionID,
                  binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId) else {
                throw NativeRuntimeError.unsafeCapabilities
            }
        }
        let cancellation = ClaudeTextCancellation(fence: subscriptionBinding?.workspace.publicationFence)
        guard cancellations.admit(request.requestID, cancellation, replayProtected: true, prepared: true) else { throw NativeRuntimeError.busy }
        let delivery = PreparedDelivery(request: request, workspace: subscriptionBinding, cancellation: cancellation)
        let hook = preparedTaskDidReturnBody, registry = cancellations
        let owner = NativeClaudePreparedRunOwner(run: { [self] continuation in
            await producePrepared(delivery, continuation: continuation)
            await hook(.producer)
        }, cleanup: { [self] mode in
            await finishPrepared(delivery, mode: mode)
        }, beginCancellation: { [self] in await beginPreparedCancellation(delivery) },
        cancelAdmission: { cancellation.cancel() }, finishCancellation: { cancellation.finish() },
        release: { registry.release(request.requestID, cancellation) })
        delivery.owner = owner
        cancellation.installPreparedCancellation { [weak owner] in owner?.requestCancellation() }
        let lifetime = NativeClaudePreparedHandleLifetime(owner)
        let evidence = delivery.dispatchEvidence
        return NativePreparedRuntimeRun(requestID: request.requestID,
            start: { withExtendedLifetime(lifetime) { owner.events() } },
            cancel: { withExtendedLifetime(lifetime) { owner.requestCancellation() } },
            cleanup: { mode in withExtendedLifetime(lifetime) { owner.observe(mode) } },
            acknowledge: { withExtendedLifetime(lifetime) { owner.acknowledge() } },
            contextAccounting: { evidence?.snapshot.accounting })
    }
    private func producePrepared(_ delivery: PreparedDelivery,
        continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) async {
        delivery.continuation = continuation
        let cancellation = delivery.cancellation, request = delivery.request
        let willPublish = preparedWillPublish
        do {
            try cancellation.check()
            if let availability = cancellations.queuedAvailability(request.requestID, cancellation) {
                try cancellation.performPublication {
                    try delivery.candidate.receive(.waitingForConnection(.claude), continuation: continuation)
                }
                var iterator = availability.makeAsyncIterator()
                _ = await iterator.next()
                try cancellation.check()
            }
            try cancellations.requireSlot(request.requestID, cancellation)
            let account: Binding
            do { account = try await resolve(request.subscriptionConnectionID) }
            catch {
                if delivery.workspace == nil { NativeClaudePlainFailure.record(.init(.launch, error)) }
                throw error
            }
            delivery.account = account
            await account.waitForCatalogRefresh()
            try cancellation.check()
            guard await account.isCurrent() else { throw NativeRuntimeError.cancelled }
            try cancellation.check()
            if let workspace = delivery.workspace {
                let capability: NativeSubscriptionWorkspaceCapability = account.client.supportsWorkspaceCommands ? .reviewedCommands :
                    (account.client.supportsWorkspaceMutations ? .reviewedMutations : .reads)
                let catalog = try NativeSubscriptionToolCatalog(configuration: workspace.workspace.configuration, capability: capability, browser: workspace.browser?.configuration)
                guard account.client.supportsWorkspaceReads,
                      NativeSubscriptionToolCatalog.readNames.allSatisfy(catalog.names.contains) else { throw NativeRuntimeError.unsafeCapabilities }
                try await account.admitWorkspace(workspace)
                delivery.admitted = true
                await account.installWorkspaceCancellation(workspace) { [weak owner = delivery.owner] in
                    owner?.observe(.cancel) ?? .ownershipUnknown
                }
                try cancellation.check()
                let joined = NativeSubscriptionRunBinding(requestID: workspace.requestID,
                    subscriptionConnectionID: workspace.subscriptionConnectionID, workspace: workspace.workspace, browser: workspace.browser, isCurrent: {
                        guard await account.isCurrent(), await workspace.isCurrent(),
                              workspace.workspace.publicationFence.authorize(grantID: workspace.workspace.configuration.grantId) else { return false }
                        return await account.isCurrent()
                    })
                guard await joined.isCurrent() else { throw NativeRuntimeError.cancelled }
                try cancellation.check()
                let receipt = try await account.client.reserveWorkspace(request, binding: joined,
                    dispatchEvidence: delivery.dispatchEvidence)
                delivery.receipt = .workspace(receipt)
                try cancellation.check()
                let candidate = delivery.candidate
                try await receipt.run { event in
                    try cancellation.check()
                    try cancellation.performPublication { try candidate.receive(event, continuation: continuation) }
                }
            } else {
                let receipt = try await sideChat
                    ? account.client.reserveSideChat(request, dispatchEvidence: delivery.dispatchEvidence)
                    : account.client.reserveText(request, dispatchEvidence: delivery.dispatchEvidence)
                delivery.receipt = .text(receipt)
                try cancellation.check()
                let candidate = delivery.candidate
                try await receipt.run { event in
                    try await Self.publishPreparedEvent(event, account: account, cancellation: cancellation,
                        candidate: candidate, continuation: continuation, willPublish: willPublish)
                }
            }
            try cancellation.check()
        } catch {
            delivery.error = error is CancellationError ? NativeRuntimeError.cancelled : error
            beginPreparedCancellation(delivery)
        }
    }
    private func beginPreparedCancellation(_ delivery: PreparedDelivery) {
        // Included producer/dispatcher paths only initiate exact lower cleanup.
        if delivery.lower == nil, let receipt = delivery.receipt {
            delivery.lower = Task { await receipt.cleanup(.cancel) }
        }
        delivery.cancellation.cancel()
    }
    private func finishPrepared(_ delivery: PreparedDelivery, mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState {
        // Called only by the prepared owner's outside attempt after its producer
        // and sealed cancellation dispatcher have actually returned.
        if delivery.finished { return delivery.state }
        let account = delivery.account, cancellation = delivery.cancellation
        if delivery.error == nil {
            do {
                try cancellation.check()
                guard let account, await account.isCurrent() else { throw NativeRuntimeError.cancelled }
                if let workspace = delivery.workspace, !(await workspace.isCurrent()) { throw NativeRuntimeError.cancelled }
                try cancellation.check()
            } catch { delivery.error = error is CancellationError ? NativeRuntimeError.cancelled : error }
        }
        if mode == .cancel || delivery.error != nil { beginPreparedCancellation(delivery) }
        if delivery.lower == nil, let receipt = delivery.receipt {
            delivery.lower = Task { await receipt.cleanup(.finish) }
        }
        let lower = await delivery.lower?.value ?? .settled
        if lower == .ownershipUnknown { delivery.state = .ownershipUnknown }
        else if delivery.state != .ownershipUnknown { delivery.state = lower }
        if delivery.state == .settled, let receipt = delivery.receipt, !(await receipt.acknowledge()) {
            delivery.state = .ownershipUnknown
        }
        guard delivery.state == .settled else {
            if delivery.state == .pending { delivery.lower = nil }
            else { cancellations.refuseWaiting(after: delivery.request.requestID, cancellation) }
            await account?.failed(NativeClaudeAccountError.cleanupIncomplete)
            delivery.continuation?.finish(throwing: NativeClaudeAccountError.cleanupIncomplete)
            return delivery.state
        }
        var failure = delivery.error
        if failure == nil, let account, let continuation = delivery.continuation {
            do {
                try await Self.publishPreparedTerminal(delivery, account: account,
                    continuation: continuation, willPublish: preparedWillPublish)
            } catch { failure = error is CancellationError ? NativeRuntimeError.cancelled : error }
        }
        if let failure {
            cancellation.cancel()
            if let receipt = delivery.receipt {
                let final = await receipt.cleanup(.cancel)
                if final != .settled {
                    delivery.state = final
                    if final == .pending { delivery.lower = nil }
                    else { cancellations.refuseWaiting(after: delivery.request.requestID, cancellation) }
                    await account?.failed(NativeClaudeAccountError.cleanupIncomplete)
                    delivery.continuation?.finish(throwing: NativeClaudeAccountError.cleanupIncomplete)
                    return final
                }
            }
            await account?.failed(failure)
            if delivery.admitted, let workspace = delivery.workspace { await account?.finishWorkspace(workspace) }
            delivery.continuation?.finish(throwing: failure)
        }
        delivery.finished = true
        return .settled
    }

    @MainActor private static func publishPreparedEvent(_ event: NativeRuntimeEvent, account: Binding,
        cancellation: ClaudeTextCancellation, candidate: NativeClaudeWorkspaceDeliveryCandidate,
        continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation,
        willPublish: @Sendable (NativeClaudePreparedPublicationRole) async -> Void) async throws {
        try cancellation.check()
        guard account.isCurrent() else { throw NativeRuntimeError.cancelled }
        await willPublish(.event)
        guard account.isCurrent() else { throw NativeRuntimeError.cancelled }
        try cancellation.performPublication { try candidate.receive(event, continuation: continuation) }
    }
    @MainActor private static func publishPreparedTerminal(_ delivery: PreparedDelivery, account: Binding,
        continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation,
        willPublish: @Sendable (NativeClaudePreparedPublicationRole) async -> Void) async throws {
        try delivery.cancellation.check()
        guard account.isCurrent() else { throw NativeRuntimeError.cancelled }
        await willPublish(.terminal)
        guard account.isCurrent() else { throw NativeRuntimeError.cancelled }
        if let workspace = delivery.workspace,
           !workspace.workspace.publicationFence.authorize(grantID: workspace.workspace.configuration.grantId) {
            throw NativeRuntimeError.cancelled
        }
        try delivery.cancellation.performPublication { try delivery.candidate.publish(continuation: continuation) }
        account.completed()
        if delivery.admitted, let workspace = delivery.workspace { account.finishWorkspace(workspace) }
        continuation.finish()
    }

    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        events(for: request, toolHandler: nil, subscriptionBinding: nil)
    }
    nonisolated func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        events(for: request, toolHandler: toolHandler, subscriptionBinding: nil)
    }
    nonisolated func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                            subscriptionBinding: NativeSubscriptionRunBinding?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        events(for: request, toolHandler: toolHandler, subscriptionBinding: subscriptionBinding, onTermination: { _ in })
    }
    nonisolated func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
        subscriptionBinding: NativeSubscriptionRunBinding?,
        onTermination: @escaping @Sendable (AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation.Termination) -> Void
    ) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(128)) { continuation in
            guard !sideChat else { continuation.finish(throwing: NativeRuntimeError.unsafeCapabilities); return }
            guard request.browserBinding === subscriptionBinding?.browser, toolHandler == nil, !request.isSubscriptionSummary || subscriptionBinding == nil else {
                subscriptionBinding?.workspace.publicationFence.revoke()
                continuation.finish(throwing: NativeRuntimeError.unsafeCapabilities); return
            }
            let cancellation = ClaudeTextCancellation(fence: subscriptionBinding?.workspace.publicationFence)
            guard cancellations.admit(request.requestID, cancellation, replayProtected: subscriptionBinding != nil) else {
                cancellation.cancel()
                continuation.finish(throwing: NativeRuntimeError.busy); return
            }
            let task = Task {
                if let subscriptionBinding {
                    await self.runWorkspaceOutside(request, workspace: subscriptionBinding,
                        continuation: continuation, cancellation: cancellation)
                } else {
                    await self.run(request, workspace: nil, continuation: continuation, cancellation: cancellation)
                }
            }
            cancellation.install(task)
            continuation.onTermination = { reason in
                // A normal finish can still have buffered events that the pane
                // must consume under the original publication fence.
                if case .cancelled = reason { cancellation.cancel() }
                onTermination(reason)
            }
        }
    }
    private func runWorkspaceOutside(_ request: NativeRuntimeGenerateRequest, workspace: NativeSubscriptionRunBinding,
        continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation, cancellation: ClaudeTextCancellation) async {
        guard runningID == nil else {
            cancellation.cancel(); cancellations.release(request.requestID, cancellation)
            cancellation.finish(); continuation.finish(throwing: NativeRuntimeError.busy); return
        }
        let delivery = WorkspaceDelivery(request: request, workspace: workspace, continuation: continuation, cancellation: cancellation)
        delivery.retained = delivery
        workspaceDelivery = delivery
        cancellation.installInitiation { await self.startWorkspaceCancellation(delivery) }
        runningID = request.requestID; runningCancellation = cancellation; runningWorkspace = true
        let hook = workspaceTaskDidReturnBody
        let producer = Task {
            await self.produceWorkspace(delivery)
            await hook(.producer)
        }
        delivery.producer = producer
        cancellation.installProducer(producer)
        let controller = Task {
            for await _ in cancellation.signals {
                self.startWorkspaceCancellation(delivery)
                break
            }
            await hook(.controller)
        }
        delivery.controller = controller
        await producer.value
        cancellation.closeSignal()
        await controller.value
        await cancellation.joinInitiation()
        delivery.rootsJoined = true
        await finishWorkspaceDelivery(delivery)
    }

    private func produceWorkspace(_ delivery: WorkspaceDelivery) async {
        let request = delivery.request, workspace = delivery.workspace, cancellation = delivery.cancellation
        do {
            try NativeClaudeTextProtocol.validate(request)
            try cancellation.check()
            let account = try await resolve(request.subscriptionConnectionID)
            delivery.account = account
            try cancellation.check()
            guard await account.isCurrent() else { throw NativeRuntimeError.cancelled }
            try cancellation.check()
            runningClient = account.client
            let capability: NativeSubscriptionWorkspaceCapability = account.client.supportsWorkspaceCommands ? .reviewedCommands :
                (account.client.supportsWorkspaceMutations ? .reviewedMutations : .reads)
            let catalog = try NativeSubscriptionToolCatalog(configuration: workspace.workspace.configuration, capability: capability, browser: workspace.browser?.configuration)
            guard account.client.supportsWorkspaceReads, workspace.requestID == request.requestID,
                  workspace.subscriptionConnectionID == request.subscriptionConnectionID,
                  workspace.workspace.publicationFence.grantID == workspace.workspace.configuration.grantId,
                  NativeSubscriptionToolCatalog.readNames.allSatisfy(catalog.names.contains) else { throw NativeRuntimeError.unsafeCapabilities }
            try await account.admitWorkspace(workspace)
            delivery.admitted = true
            // Install even when cancellation won admission's suspension. The
            // store must be able to retry this exact dormant outer delivery.
            await account.installWorkspaceCancellation(workspace) {
                await self.cleanupWorkspaceDelivery(delivery)
            }
            try cancellation.check()
            let joined = NativeSubscriptionRunBinding(requestID: workspace.requestID,
                subscriptionConnectionID: workspace.subscriptionConnectionID, workspace: workspace.workspace, browser: workspace.browser, isCurrent: {
                    guard await account.isCurrent(), await workspace.isCurrent(),
                          workspace.workspace.publicationFence.authorize(grantID: workspace.workspace.configuration.grantId) else { return false }
                    return await account.isCurrent()
                })
            guard await joined.isCurrent() else { throw NativeRuntimeError.cancelled }
            try cancellation.check()
            let reservation = try await account.client.reserveWorkspace(request, binding: joined)
            delivery.reservation = reservation // Retain even if cancellation won the await.
            try cancellation.check()
            let candidate = delivery.candidate, continuation = delivery.continuation
            try await reservation.run { event in
                try cancellation.check()
                try candidate.receive(event, continuation: continuation)
            }
            try cancellation.check()
        } catch {
            delivery.error = error is CancellationError ? NativeRuntimeError.cancelled : error
            startWorkspaceCancellation(delivery)
        }
    }

    /// Included producer/controller paths only initiate cleanup. They never wait
    /// for the outside observation that must join those original tasks.
    private func startWorkspaceCancellation(_ delivery: WorkspaceDelivery) {
        if let reservation = delivery.reservation, delivery.cleanup == nil || delivery.cleanupMode == .finish {
            if delivery.cleanupMode == .finish { delivery.originalFinishCleanup = delivery.cleanup }
            delivery.cleanupMode = .cancel
            delivery.cleanup = Task { await reservation.cleanup(.cancel) }
        }
        delivery.cancellation.cancel()
        delivery.producer?.cancel()
    }

    private func finishWorkspaceDelivery(_ delivery: WorkspaceDelivery) async {
        guard workspaceDelivery === delivery, delivery.rootsJoined else { return }
        let account = delivery.account, workspace = delivery.workspace, cancellation = delivery.cancellation
        if delivery.error == nil {
            do {
                try cancellation.check()
                guard let account, await account.isCurrent(), await workspace.isCurrent() else { throw NativeRuntimeError.cancelled }
                try cancellation.check()
            } catch {
                delivery.error = error is CancellationError ? NativeRuntimeError.cancelled : error
                startWorkspaceCancellation(delivery)
            }
        }
        if delivery.cleanup == nil, let reservation = delivery.reservation {
            let mode: NativeRuntimeCleanupMode = delivery.error == nil ? .finish : .cancel
            delivery.cleanupMode = mode
            delivery.cleanup = Task { await reservation.cleanup(mode) }
        }
        let firstObserved = await delivery.cleanup?.value ?? .settled // No reservation means no lower resource was admitted.
        await cancellation.joinInitiation()
        let finalObserved = await delivery.cleanup?.value ?? .settled
        let finishObserved = await delivery.originalFinishCleanup?.value ?? .settled
        let observed: NativeRuntimeCleanupState = [firstObserved, finalObserved, finishObserved].contains(.ownershipUnknown)
            ? .ownershipUnknown : finalObserved
        delivery.originalFinishCleanup = nil // Every original attempt above has returned.
        if observed == .ownershipUnknown { delivery.cleanupState = .ownershipUnknown }
        else if delivery.cleanupState != .ownershipUnknown { delivery.cleanupState = observed }
        if delivery.cleanupState == .settled, let reservation = delivery.reservation,
           !(await reservation.acknowledge()) { delivery.cleanupState = .ownershipUnknown }
        guard delivery.cleanupState == .settled else {
            if delivery.cleanupState == .pending { delivery.cleanup = nil }
            await account?.failed(NativeClaudeAccountError.cleanupIncomplete)
            delivery.continuation.finish(throwing: NativeClaudeAccountError.cleanupIncomplete)
            delivery.observationFinished = true
            cancellation.finish()
            return // Original client/reservation/store registration stays quarantined.
        }
        var failure = delivery.error
        if failure == nil, let account {
            do {
                try await MainActor.run {
                    try cancellation.check()
                    guard account.isCurrent(), workspace.workspace.publicationFence.authorize(grantID: workspace.workspace.configuration.grantId) else {
                        throw NativeRuntimeError.cancelled
                    }
                    try delivery.candidate.publish(continuation: delivery.continuation)
                    account.completed()
                    account.finishWorkspace(workspace)
                }
            } catch { failure = error is CancellationError ? NativeRuntimeError.cancelled : error }
        }
        if let failure {
            cancellation.cancel()
            // Exact lower ownership is already settled; cancellation still revokes
            // buffered publication without targeting any successor account turn.
            if let reservation = delivery.reservation {
                let state = await reservation.cleanup(.cancel)
                if state != .settled {
                    delivery.cleanupState = state
                    if state == .pending { delivery.cleanup = nil }
                    await account?.failed(NativeClaudeAccountError.cleanupIncomplete)
                    delivery.continuation.finish(throwing: NativeClaudeAccountError.cleanupIncomplete)
                    delivery.observationFinished = true
                    cancellation.finish()
                    return
                }
            }
            await account?.failed(failure)
            if delivery.admitted { await account?.finishWorkspace(workspace) }
        }
        await cancellation.joinInitiation()
        runningID = nil; runningClient = nil; runningCancellation = nil; runningWorkspace = false
        workspaceDelivery = nil
        cancellations.release(delivery.request.requestID, cancellation)
        delivery.observationFinished = true
        delivery.retained = nil
        cancellation.finish()
        if let failure { delivery.continuation.finish(throwing: failure) }
        else { delivery.continuation.finish() }
    }

    private func cleanupWorkspaceDelivery(_ delivery: WorkspaceDelivery) async -> NativeRuntimeCleanupState {
        guard workspaceDelivery === delivery else { return delivery.cleanupState }
        startWorkspaceCancellation(delivery)
        if delivery.observationFinished {
            delivery.observationFinished = false
            await finishWorkspaceDelivery(delivery)
        }
        await delivery.cancellation.waitForFinish()
        return delivery.cleanupState
    }

    func workspaceCleanupState(requestID: String) -> NativeRuntimeCleanupState? {
        guard let delivery = workspaceDelivery, delivery.request.requestID == requestID else { return nil }
        return delivery.cleanupState
    }

    private func run(_ request: NativeRuntimeGenerateRequest, workspace: NativeSubscriptionRunBinding?,
                     continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation,
                     cancellation: ClaudeTextCancellation) async {
        guard runningID == nil else {
            cancellation.cancel(); cancellations.release(request.requestID, cancellation)
            cancellation.finish()
            continuation.finish(throwing: NativeRuntimeError.busy); return
        }
        runningID = request.requestID; runningCancellation = cancellation; runningWorkspace = workspace != nil
        var account: Binding?
        var admittedWorkspace = false
        var result: Error?
        do {
            try NativeClaudeTextProtocol.validate(request)
            try cancellation.check()
            let binding = try await resolve(request.subscriptionConnectionID)
            account = binding
            try cancellation.check()
            guard await binding.isCurrent() else { throw NativeRuntimeError.cancelled }
            // MainActor currentness is a suspension point. Stop may have won
            // while it was evaluated; do not enter either client path afterward.
            try cancellation.check()
            runningClient = binding.client
            if let workspace {
                let capability: NativeSubscriptionWorkspaceCapability = binding.client.supportsWorkspaceMutations ? .reviewedMutations : .reads
                let catalog = try NativeSubscriptionToolCatalog(configuration: workspace.workspace.configuration, capability: capability, browser: workspace.browser?.configuration)
                guard binding.client.supportsWorkspaceReads,
                      workspace.requestID == request.requestID,
                      workspace.subscriptionConnectionID == request.subscriptionConnectionID,
                      workspace.workspace.publicationFence.grantID == workspace.workspace.configuration.grantId,
                      NativeSubscriptionToolCatalog.readNames.allSatisfy(catalog.names.contains) else {
                    throw NativeRuntimeError.unsafeCapabilities
                }
                try await binding.admitWorkspace(workspace)
                admittedWorkspace = true
                let original = workspace
                let joined = NativeSubscriptionRunBinding(requestID: original.requestID,
                    subscriptionConnectionID: original.subscriptionConnectionID, workspace: original.workspace, browser: original.browser,
                    isCurrent: {
                        guard await binding.isCurrent() else { return false }
                        let current = await original.isCurrent()
                        guard current, original.workspace.publicationFence.authorize(grantID: original.workspace.configuration.grantId) else { return false }
                        return await binding.isCurrent()
                    })
                guard await joined.isCurrent() else { throw NativeRuntimeError.cancelled }
                try cancellation.check()
                try await binding.client.generateWorkspace(request, binding: joined) { event in
                    // The MainActor store revokes this same fence synchronously
                    // on account lifecycle changes. No async callback can strand
                    // the account owner while a consumer stops reading output.
                    try cancellation.check()
                    try Self.yield(event, to: continuation)
                }
            } else {
                try await binding.client.generateText(request) { event in
                    try await MainActor.run {
                        try cancellation.check()
                        guard binding.isCurrent() else { throw NativeRuntimeError.cancelled }
                        try Self.yield(event, to: continuation)
                    }
                }
            }
            try cancellation.check()
            try await MainActor.run {
                try cancellation.check()
                guard binding.isCurrent() else { throw NativeRuntimeError.cancelled }
                binding.completed()
            }
        } catch {
            cancellation.cancel()
            result = error is CancellationError ? NativeRuntimeError.cancelled : error
            let accountError: Error
            if workspace == nil, let runtimeError = error as? NativeRuntimeError,
               case .claudeTextProtocolRejected = runtimeError,
               !NativeClaudeTextDiagnostic.isReportedAuthenticationFailure(runtimeError) {
                accountError = NativeRuntimeError.unsafeCapabilities
            } else {
                accountError = error
            }
            await account?.failed(accountError)
        }
        // The provider method owns cleanup through return, including incomplete
        // cleanup retention. Release only the original store registration.
        if admittedWorkspace, let workspace { await account?.finishWorkspace(workspace) }
        runningID = nil; runningClient = nil; runningCancellation = nil; runningWorkspace = false
        cancellations.release(request.requestID, cancellation)
        cancellation.finish()
        if let result { continuation.finish(throwing: result) }
        else { continuation.finish() }
    }
    private nonisolated static func yield(_ event: NativeRuntimeEvent,
        to continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) throws {
        switch continuation.yield(event) {
        case .enqueued: break
        case .dropped: throw NativeRuntimeError.outputTooLarge
        case .terminated: throw NativeRuntimeError.cancelled
        @unknown default: throw NativeRuntimeError.cancelled
        }
    }
    nonisolated func cancel(requestID: String) async {
        guard let cancellation = cancellations.cancel(requestID) else { return }
        await cancelChild(requestID: requestID, cancellation: cancellation)
        // The client can settle before account/store registration is released.
        // Join this exact run, including preflight and final MainActor callbacks.
        await cancellation.waitForFinish()
    }
    private func cancelChild(requestID: String, cancellation: ClaudeTextCancellation) async {
        guard runningID == requestID, runningCancellation === cancellation else { return }
        if let delivery = workspaceDelivery, delivery.cancellation === cancellation {
            startWorkspaceCancellation(delivery)
            if delivery.observationFinished {
                delivery.observationFinished = false
                await finishWorkspaceDelivery(delivery)
            }
            return
        }
        runningCancellation?.cancel()
        if runningWorkspace { await runningClient?.cancelWorkspace(requestID: requestID) }
        else { await runningClient?.cancelText(requestID: requestID) }
    }
}

/// Bounded vendor NDJSON. Unknown tool/control activity is never executed.
struct NativeClaudeTextProtocol {
    static let maximumFrame = 1_048_576
    static let maximumWireOutput = 2_097_152
    // Blob bytes fit the shared chooser budget. Only copied image input and its
    // exact replay may exceed the normal text protocol frame.
    static let maximumImageInputFrame = maximumFrame + 4 * ((NativeComposerAttachment.Limits.maxTotalBytes + 2) / 3) + 4_096

    struct Input: Sendable {
        let bytes: Data
        let imageAllowance: Int
        var hasImages: Bool { imageAllowance > 0 }

        fileprivate init(bytes: Data, imageAllowance: Int) {
            self.bytes = bytes
            self.imageAllowance = imageAllowance
        }
    }
    static let maximumText = NativeChatLibraryLimits.maximumMessageBytes
    static func validate(_ request: NativeRuntimeGenerateRequest) throws {
        guard request.provider.kind == .claude, request.provider.providerId == "claude",
              request.provider.baseUrl.isEmpty, NativeClaudeModel.supports(request.provider.modelId),
              request.workspace == nil, request.fileAssistance == nil, request.apiKey == nil,
              request.reasoningEffort.map(NativeClaudeModel.isValidReasoningEffort) ?? true else {
            throw NativeRuntimeError.unsafeCapabilities
        }
        try NativeSubscriptionRequestContract.validate(request)
    }
    static func effortArguments(_ effort: String?) throws -> [String] {
        guard let effort else { return [] }
        guard NativeClaudeModel.isValidReasoningEffort(effort) else { throw NativeRuntimeError.unsafeCapabilities }
        return ["--effort", effort]
    }
    static func frame(_ object: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard data.count <= maximumFrame else { throw NativeRuntimeError.frameTooLarge }
        data.append(10); return data
    }
    /// One inert pre-initialize notification, with no account or tool authority.
    static func isUIInvalidation(_ frame: [String: Any], allowsMetadata: Bool = false) -> Bool {
        let required: Set<String> = ["type", "subtype", "event", "uuid", "session_id"]
        return (allowsMetadata ? required.isSubset(of: Set(frame.keys)) : Set(frame.keys) == required) &&
            frame["type"] as? String == "system" &&
            frame["subtype"] as? String == "ui_invalidate" &&
            frame["event"] as? String == "ui.render" &&
            (frame["uuid"] as? String).flatMap(UUID.init(uuidString:)) != nil &&
            (frame["session_id"] as? String).flatMap(UUID.init(uuidString:)) != nil
    }

    static func object(_ data: Data, imageInputOrReplay: Bool = false) throws -> [String: Any] {
        guard data.count <= (imageInputOrReplay ? maximumImageInputFrame : maximumFrame) else {
            throw NativeRuntimeError.frameTooLarge
        }
        // Classify only fixed parser locations. Do not retain or display raw
        // stdout: it can contain reply text or private account metadata.
        guard !data.allSatisfy({ [9, 10, 13, 32].contains($0) }) else {
            throw NativeRuntimeError.claudeMalformedResponse(.emptyFrame)
        }
        do { try NativeCodexJSONStructure.validate(data) }
        catch { throw NativeRuntimeError.claudeMalformedResponse(.jsonStructure) }
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: data) }
        catch { throw NativeRuntimeError.claudeMalformedResponse(.objectShape) }
        guard let value = object as? [String: Any] else {
            throw NativeRuntimeError.claudeMalformedResponse(.objectShape)
        }
        return value
    }
    static func input(_ request: NativeRuntimeGenerateRequest) throws -> Data {
        try composeInput(request).bytes
    }

    static func composeInput(_ request: NativeRuntimeGenerateRequest) throws -> Input {
        try validate(request)
        // One fresh, non-persisted vendor session per turn. History is explicit
        // conversation data, never injected into system instructions or CLI flags.
        let transcript = request.history.map { ["role": $0.role.rawValue, "content": $0.content] }
        let context: Data?
        let text: String
        let prompt = try NativeSubscriptionAttachmentAdmission.prompt(request)
        if transcript.isEmpty { context = nil; text = prompt }
        else {
            let encoded = try JSONSerialization.data(withJSONObject: transcript, options: [.sortedKeys])
            context = encoded
            text = "Earlier conversation (JSON data):\n" + String(decoding: encoded, as: UTF8.self) + "\n\nCurrent user message:\n" + prompt
        }
        let images = request.attachments.filter(\.isImage)
        var envelope: [String: Any] = ["type": "user", "message": ["role": "user", "content": text],
            "parent_tool_use_id": NSNull(), "session_id": ""]
        // The pinned Claude Code supports literal user input without expanding
        // path mentions or slash commands inside copied content.
        if !images.isEmpty || request.attachmentPublication != nil {
            envelope["client_composed"] = true
        }
        let plain: Data
        do { plain = try frame(envelope) }
        catch NativeRuntimeError.frameTooLarge where !request.attachments.isEmpty {
            throw NativeSubscriptionAttachmentAdmission.wireLimitError(provider: .claude)
        }
        let framed: Data
        if !images.isEmpty {
            let textBlock: [String: Any] = ["type": "text", "text": text]
            let imageBlocks = images.map { attachment -> [String: Any] in
                ["type": "image", "source": ["type": "base64", "media_type": attachment.mediaType,
                                             "data": attachment.bytes.base64EncodedString()]]
            }
            envelope["message"] = ["role": "user", "content": [textBlock] + imageBlocks] as [String: Any]
            var bytes = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .withoutEscapingSlashes])
            guard bytes.count <= maximumImageInputFrame else {
                throw NativeSubscriptionAttachmentAdmission.wireLimitError(provider: .claude)
            }
            bytes.append(10)
            framed = bytes
        } else { framed = plain }
        if request.subscriptionPurpose != nil {
            let decoded = try object(Data(framed.dropLast()), imageInputOrReplay: !images.isEmpty)
            guard let message = decoded["message"] as? [String: Any],
                  let content = images.isEmpty ? message["content"] as? String :
                      (message["content"] as? [[String: Any]])?.first?["text"] as? String else {
                throw NativeRuntimeError.unsafeCapabilities
            }
            let history = try context.map { try JSONDecoder().decode([NativeChatHistoryMessage].self, from: $0) } ?? []
            let prefix = context.map { "Earlier conversation (JSON data):\n" + String(decoding: $0, as: UTF8.self) + "\n\nCurrent user message:\n" } ?? ""
            guard content.utf8.starts(with: prefix.utf8) else { throw NativeRuntimeError.unsafeCapabilities }
            let prompt = String(decoding: content.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
            try NativeSubscriptionRequestContract.validateSerializedConversation(request, history: history, prompt: prompt)
        }
        return .init(bytes: framed, imageAllowance: images.isEmpty ? 0 : max(1, framed.count - plain.count))
    }
}

final class ClaudeTextCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var producer: Task<Void, Never>?
    private var preparedCancellation: (@Sendable () -> Void)?
    private var initiation: (@Sendable () async -> Void)?
    private var initiationTask: Task<Void, Never>?
    private var initiationSealed = false
    let signals: AsyncStream<Void>
    private let signal: AsyncStream<Void>.Continuation
    private var cancelled = false
    private var finished = false
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []
    private let fence: NativeWorkspacePublicationFence?
    init(fence: NativeWorkspacePublicationFence? = nil) {
        self.fence = fence
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        signals = pair.stream; signal = pair.continuation
    }
    func installPreparedCancellation(_ action: @escaping @Sendable () -> Void) {
        let invoke = lock.withLock { preparedCancellation = action; return cancelled }
        if invoke { action() }
    }
    /// A bounded initiation dispatcher survives the controller's stream tail. It
    /// only starts exact lower cleanup; it never joins producer/controller roots.
    func installInitiation(_ action: @escaping @Sendable () async -> Void) {
        lock.withLock {
            precondition(initiation == nil && !initiationSealed)
            initiation = action
            if cancelled, initiationTask == nil { initiationTask = Task { await action() } }
        }
    }
    func joinInitiation() async {
        let task = lock.withLock {
            // Producer and controller have returned before the outside observer
            // seals enrollment. Later cancellation still revokes authority, but
            // cannot install a new root behind this exact join.
            initiationSealed = true
            return initiationTask
        }
        await task?.value
    }
    func installProducer(_ task: Task<Void, Never>) {
        lock.withLock { producer = task; if cancelled { task.cancel() } }
    }
    func closeSignal() { signal.finish() }
    func check() throws {
        try Task.checkCancellation()
        guard !lock.withLock({ cancelled }) else { throw NativeRuntimeError.cancelled }
        if let fence, !fence.authorize(grantID: fence.grantID) {
            throw NativeRuntimeError.cancelled
        }
    }
    /// Linearizes a short event claim with synchronous cancellation. The body
    /// may only mutate the candidate and yield; it must not await, finish a
    /// continuation, or call account/store code while this lock is held.
    func performPublication(_ body: () throws -> Void) throws {
        try lock.withLock {
            try Task.checkCancellation()
            guard !cancelled else { throw NativeRuntimeError.cancelled }
            if let fence, !fence.authorize(grantID: fence.grantID) { throw NativeRuntimeError.cancelled }
            try body()
        }
    }
    func install(_ task: Task<Void, Never>) {
        lock.withLock {
            guard !finished else { return }
            self.task = task
            if cancelled { task.cancel() }
        }
    }
    /// A registry snapshot may outlive acknowledgment. Prepared cancellation
    /// must ask its owner before revoking the original successful publication.
    func requestCancellation() {
        let prepared = lock.withLock { preparedCancellation }
        if let prepared { prepared() } else { cancel() }
    }
    /// Exact admission cancellation primitive; never calls the prepared owner.
    func cancel() {
        fence?.revoke()
        lock.withLock {
            cancelled = true; task?.cancel()
            if !initiationSealed, initiationTask == nil, let initiation { initiationTask = Task { await initiation() } }
        }
        signal.yield(()); signal.finish()
    }
    func finish() {
        let waiters = lock.withLock {
            finished = true; task = nil; producer = nil
            initiation = nil; initiationTask = nil
            let waiting = finishWaiters; finishWaiters.removeAll()
            return waiting
        }
        for waiter in waiters { waiter.resume() }
    }
    func waitForFinish() async {
        await withCheckedContinuation { continuation in
            let alreadyFinished = lock.withLock {
                if finished { return true }
                finishWaiters.append(continuation)
                return false
            }
            if alreadyFinished { continuation.resume() }
        }
    }
}

final class ClaudeTextCancellationRegistry: @unchecked Sendable {
    private struct Entry {
        let id: String
        let cancellation: ClaudeTextCancellation
        let replayProtected: Bool
        let prepared: Bool
        let availability: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)?

        func matches(_ requestedID: String, _ requestedCancellation: ClaudeTextCancellation) -> Bool {
            id == requestedID && cancellation === requestedCancellation
        }
    }

    private let lock = NSLock()
    private var current: Entry?
    private var waiting: [Entry] = []
    private var cleanupUnknown = false
    private var retiredWorkspaceIDs = Set<String>()
    var isBusy: Bool { lock.withLock { current != nil } }

    func admit(_ id: String, _ cancellation: ClaudeTextCancellation, replayProtected: Bool = false, prepared: Bool = false) -> Bool {
        lock.withLock {
            guard !cleanupUnknown, !retiredWorkspaceIDs.contains(id), current?.id != id,
                  !waiting.contains(where: { $0.id == id }) else { return false }
            if replayProtected {
                let reserved = (current?.replayProtected == true ? 1 : 0) + waiting.filter(\.replayProtected).count
                guard retiredWorkspaceIDs.count + reserved < 4096 else { return false }
            }
            if current == nil {
                current = Entry(id: id, cancellation: cancellation, replayProtected: replayProtected,
                    prepared: prepared, availability: nil)
                return true
            }
            // A verified account can use only one private-state child at a time.
            // Legacy request strings have no queue ownership for exact cancellation.
            guard prepared, waiting.count < 16 else { return false }
            let availability = AsyncStream<Void>.makeStream()
            waiting.append(Entry(id: id, cancellation: cancellation, replayProtected: replayProtected,
                prepared: prepared, availability: availability))
            return true
        }
    }

    func queuedAvailability(_ id: String, _ cancellation: ClaudeTextCancellation) -> AsyncStream<Void>? {
        lock.withLock { waiting.first(where: { $0.matches(id, cancellation) })?.availability?.stream }
    }

    func requireSlot(_ id: String, _ cancellation: ClaudeTextCancellation) throws {
        try lock.withLock {
            guard !cleanupUnknown else { throw NativeClaudeAccountError.cleanupIncomplete }
            guard current?.matches(id, cancellation) == true else { throw NativeRuntimeError.cancelled }
        }
    }

    func refuseWaiting(after id: String, _ cancellation: ClaudeTextCancellation) {
        let blocked = lock.withLock {
            guard current?.matches(id, cancellation) == true else { return [AsyncStream<Void>.Continuation]() }
            cleanupUnknown = true
            return waiting.compactMap { $0.availability?.continuation }
        }
        for continuation in blocked { continuation.finish() }
    }

    func cancel(_ id: String) -> ClaudeTextCancellation? {
        let cancellation = lock.withLock { () -> ClaudeTextCancellation? in
            // Legacy request strings cannot identify an opaque prepared successor.
            guard let current, current.id == id, !current.prepared else { return nil }
            return current.cancellation
        }
        cancellation?.requestCancellation()
        return cancellation
    }

    @discardableResult func release(_ id: String, _ cancellation: ClaudeTextCancellation) -> Bool {
        let (removed, wake) = lock.withLock { () -> (Bool, AsyncStream<Void>.Continuation?) in
            if let original = current, original.matches(id, cancellation) {
                if original.replayProtected { retiredWorkspaceIDs.insert(id) }
                current = waiting.isEmpty ? nil : waiting.removeFirst()
                return (true, current?.availability?.continuation)
            }
            guard let index = waiting.firstIndex(where: { $0.matches(id, cancellation) }) else { return (false, nil) }
            let removed = waiting.remove(at: index)
            if removed.replayProtected { retiredWorkspaceIDs.insert(id) }
            return (true, removed.availability?.continuation)
        }
        wake?.finish()
        return removed
    }
}
