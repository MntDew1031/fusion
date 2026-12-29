import Foundation

/// A pane owns this router. Selection is captured by the request, never reread on Stop.
actor NativeProviderRoutingRuntime: NativeChatRuntime {
    typealias Resolve = @MainActor @Sendable (NativeLocalProviderKind, String?) async -> (any NativeChatRuntime)?

    private let local: any NativeChatRuntime
    private let resolve: Resolve
    private nonisolated let preparedSubscriptions: Set<NativeLocalProviderKind>
    private struct Run {
        let id: String
        let runtime: any NativeChatRuntime
        let task: Task<Void, Never>
    }
    private var active: Run?
    private nonisolated let registrations = RoutingRegistrations()

    init(local: any NativeChatRuntime,
         preparedSubscriptions: Set<NativeLocalProviderKind> = [],
         resolve: @escaping Resolve) {
        self.local = local
        self.preparedSubscriptions = preparedSubscriptions
        self.resolve = resolve
    }

    nonisolated func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool {
        // Implementation capability stays stable through connection changes.
        // Resolution and the exact adapter still enforce account admission.
        if request.provider.kind.isSubscription {
            return preparedSubscriptions.contains(request.provider.kind)
        }
        return local.supportsPreparedRuns(for: request)
    }

    nonisolated func supportsBrowserOpening(for provider: NativeLocalProviderKind) -> Bool {
        if provider.isSubscription { return preparedSubscriptions.contains(provider) }
        return local.supportsBrowserOpening(for: provider)
    }

    nonisolated func prepareRun(
        for request: NativeRuntimeGenerateRequest,
        toolHandler: NativeWorkspaceToolHandler?,
        subscriptionBinding: NativeSubscriptionRunBinding?,
        workspaceBinding: NativeWorkspaceRunBinding?
    ) throws -> NativePreparedRuntimeRun {
        guard let admission = registrations.reservePrepared(
            request.requestID,
            fence: subscriptionBinding?.workspace.publicationFence ?? workspaceBinding?.publicationFence
        ) else { throw NativeRuntimeError.busy }
        return NativePreparedRuntimeRun(
            requestID: request.requestID,
            start: { [self, admission] in
                preparedEvents(for: request, admission: admission, toolHandler: toolHandler,
                    subscriptionBinding: subscriptionBinding, workspaceBinding: workspaceBinding)
            },
            cancel: { admission.cancel() },
            cleanup: { [admission] mode in await admission.cleanup(mode) },
            acknowledge: { [registrations, admission] in registrations.acknowledge(admission) },
            contextAccounting: { admission.contextAccountingSnapshot() }
        )
    }

    private nonisolated func preparedEvents(
        for request: NativeRuntimeGenerateRequest,
        admission: RoutingPreparedAdmission,
        toolHandler: NativeWorkspaceToolHandler?,
        subscriptionBinding: NativeSubscriptionRunBinding?,
        workspaceBinding: NativeWorkspaceRunBinding?
    ) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        let relay = NativeRuntimeEventRelay(maximumTextBytes: request.maximumResponseTextBytes)
        let stream = relay.stream { admission.cancel() }
        guard registrations.contains(admission), admission.activate() else {
            relay.finish(throwing: NativeRuntimeError.cancelled)
            return stream
        }
        let task = Task { [self, admission] in
            await forwardPrepared(request, admission: admission, toolHandler: toolHandler,
                subscriptionBinding: subscriptionBinding, workspaceBinding: workspaceBinding,
                relay: relay)
        }
        admission.installForwardingTask(task)
        // Cleanup samples this evidence only after the exact producer returned.
        Task.detached { [admission, task] in
            await task.value
            admission.forwardingDidJoin()
        }
        return stream
    }

    private func forwardPrepared(
        _ request: NativeRuntimeGenerateRequest,
        admission: RoutingPreparedAdmission,
        toolHandler: NativeWorkspaceToolHandler?,
        subscriptionBinding: NativeSubscriptionRunBinding?,
        workspaceBinding: NativeWorkspaceRunBinding?,
        relay: NativeRuntimeEventRelay
    ) async {
        do {
            try Task.checkCancellation()
            guard !admission.isCancelled else { throw NativeRuntimeError.cancelled }
            let runtime = try await selectedRuntime(for: request, token: admission,
                toolHandler: toolHandler, subscriptionBinding: subscriptionBinding,
                workspaceBinding: workspaceBinding)
            try Task.checkCancellation()
            guard !admission.isCancelled else { throw NativeRuntimeError.cancelled }
            if let subscriptionBinding {
                guard await Self.isCurrent(subscriptionBinding), !admission.isCancelled else {
                    throw NativeRuntimeError.cancelled
                }
            }

            // Unsupported adapters fail here, before their legacy events path can
            // activate native work.
            let inner = try runtime.prepareRun(for: request, toolHandler: toolHandler,
                subscriptionBinding: subscriptionBinding, workspaceBinding: workspaceBinding)
            guard admission.installInner(inner) else { throw NativeRuntimeError.cancelled }
            let stream = inner.events()
            for try await event in stream {
                try Task.checkCancellation()
                guard !admission.isCancelled else { throw NativeRuntimeError.cancelled }
                if request.provider.kind == .claude, let subscriptionBinding {
                    guard await subscriptionBinding.isCurrent(), !admission.isCancelled else {
                        throw NativeRuntimeError.cancelled
                    }
                    try Task.checkCancellation()
                    // Lower error cleanup revokes queued publication. Keep the
                    // same iterator to receive its terminal error; ownership and
                    // explicit cancellation above still end delivery immediately.
                    guard subscriptionBinding.workspace.publicationFence.authorize(
                        grantID: subscriptionBinding.workspace.configuration.grantId) else { continue }
                }
                try relay.yield(event)
            }
            try Task.checkCancellation()
            guard !admission.isCancelled else { throw NativeRuntimeError.cancelled }
            if request.provider.kind == .claude, let subscriptionBinding {
                guard await Self.isCurrent(subscriptionBinding), !admission.isCancelled else {
                    throw NativeRuntimeError.cancelled
                }
                try Task.checkCancellation()
            }
            relay.finish()
        } catch {
            // Seal late resolver/inner installation and target only the retained
            // inner reservation, if one exists.
            admission.cancel()
            relay.finish(throwing: error)
        }
    }

    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        events(for: request, toolHandler: nil, subscriptionBinding: nil)
    }

    nonisolated func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        events(for: request, toolHandler: toolHandler, subscriptionBinding: nil)
    }

    nonisolated func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?, subscriptionBinding: NativeSubscriptionRunBinding?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        events(for: request, toolHandler: toolHandler, subscriptionBinding: subscriptionBinding, workspaceBinding: nil)
    }

    nonisolated func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?, subscriptionBinding: NativeSubscriptionRunBinding?, workspaceBinding: NativeWorkspaceRunBinding?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        let relay = NativeRuntimeEventRelay(maximumTextBytes: request.maximumResponseTextBytes)
        guard let token = registrations.registerLegacy(request.requestID,
            fence: subscriptionBinding?.workspace.publicationFence ?? workspaceBinding?.publicationFence) else {
            relay.finish(throwing: NativeRuntimeError.busy)
            return relay.stream(onCancel: {})
        }
        let stream = relay.stream { [weak self] in
            token.cancel()
            Task { await self?.cancel(requestID: request.requestID) }
        }
        Task { await self.begin(request, token: token, toolHandler: toolHandler,
            subscriptionBinding: subscriptionBinding, workspaceBinding: workspaceBinding,
            relay: relay) }
        return stream
    }

    private func begin(
        _ request: NativeRuntimeGenerateRequest,
        token: RoutingCancellation,
        toolHandler: NativeWorkspaceToolHandler?,
        subscriptionBinding: NativeSubscriptionRunBinding?,
        workspaceBinding: NativeWorkspaceRunBinding?,
        relay: NativeRuntimeEventRelay
    ) async {
        var admitted = false
        defer {
            if !admitted {
                token.cancel()
                registrations.removeLegacy(token)
            }
        }
        guard active == nil else { relay.finish(throwing: NativeRuntimeError.busy); return }
        if token.isCancelled { relay.finish(throwing: NativeRuntimeError.cancelled); return }
        let runtime: any NativeChatRuntime
        do {
            runtime = try await selectedRuntime(for: request, token: token,
                toolHandler: toolHandler, subscriptionBinding: subscriptionBinding,
                workspaceBinding: workspaceBinding)
        } catch {
            relay.finish(throwing: error)
            return
        }
        // Resolving crosses MainActor; recheck ownership after that suspension.
        guard active == nil else { relay.finish(throwing: NativeRuntimeError.busy); return }
        if token.isCancelled { relay.finish(throwing: NativeRuntimeError.cancelled); return }
        let task = Task { [weak self] in
            var providerStarted = false
            do {
                try Task.checkCancellation()
                guard !token.isCancelled else { throw NativeRuntimeError.cancelled }
                if let subscriptionBinding {
                    guard await Self.isCurrent(subscriptionBinding), !token.isCancelled else {
                        throw NativeRuntimeError.cancelled
                    }
                }
                providerStarted = true
                let stream = runtime.events(for: request, toolHandler: toolHandler,
                    subscriptionBinding: subscriptionBinding, workspaceBinding: workspaceBinding)
                for try await event in stream {
                    try Task.checkCancellation()
                    if request.provider.kind == .claude, let subscriptionBinding {
                        guard await subscriptionBinding.isCurrent(), !token.isCancelled else {
                            throw NativeRuntimeError.cancelled
                        }
                        try Task.checkCancellation()
                        guard subscriptionBinding.workspace.publicationFence.authorize(
                            grantID: subscriptionBinding.workspace.configuration.grantId) else { continue }
                    }
                    try relay.yield(event)
                }
                try Task.checkCancellation()
                guard !token.isCancelled else { throw NativeRuntimeError.cancelled }
                if request.provider.kind == .claude, let subscriptionBinding {
                    guard await Self.isCurrent(subscriptionBinding), !token.isCancelled else {
                        throw NativeRuntimeError.cancelled
                    }
                    try Task.checkCancellation()
                }
                // Claude separates child settlement from queued delivery.
                if request.provider.kind != .claude { token.cancel() }
                relay.finish()
            } catch {
                token.cancel()
                if providerStarted { await runtime.cancel(requestID: request.requestID) }
                relay.finish(throwing: error)
            }
            await self?.finished(request.requestID, token: token)
        }
        active = Run(id: request.requestID, runtime: runtime, task: task)
        admitted = true
    }

    private func selectedRuntime(
        for request: NativeRuntimeGenerateRequest,
        token: some RoutingCancellationChecking,
        toolHandler: NativeWorkspaceToolHandler?,
        subscriptionBinding: NativeSubscriptionRunBinding?,
        workspaceBinding: NativeWorkspaceRunBinding?
    ) async throws -> any NativeChatRuntime {
        if request.provider.kind.isSubscription {
            guard request.apiKey == nil, request.workspace == nil, request.fileAssistance == nil,
                  toolHandler == nil, workspaceBinding == nil else {
                throw NativeRuntimeError.unsafeCapabilities
            }
            if let subscriptionBinding {
                guard subscriptionBinding.requestID == request.requestID,
                      subscriptionBinding.subscriptionConnectionID == request.subscriptionConnectionID else {
                    throw NativeRuntimeError.unsafeCapabilities
                }
                guard await Self.isCurrent(subscriptionBinding), !token.isCancelled else {
                    throw NativeRuntimeError.cancelled
                }
            }
            guard let selected = await resolve(request.provider.kind, request.subscriptionConnectionID) else {
                throw NativeRuntimeError.invalidRequest("Connect this subscription in Models settings before sending.")
            }
            return selected
        }
        guard subscriptionBinding == nil,
              workspaceBinding == nil || workspaceBinding?.configuration == request.workspace else {
            throw NativeRuntimeError.unsafeCapabilities
        }
        return local
    }

    nonisolated func cancel(requestID: String) async {
        // Prepared callers cancel an exact retained handle. This compatibility
        // API can safely identify only a legacy run.
        registrations.cancelLegacy(requestID)
        await cancelActive(requestID: requestID)
    }

    private func cancelActive(requestID: String) async {
        guard let run = active, run.id == requestID else { return }
        run.task.cancel()
        await run.runtime.cancel(requestID: requestID)
        await run.task.value
    }

    private func finished(_ requestID: String, token: RoutingCancellation) {
        registrations.removeLegacy(token)
        if active?.id == requestID { active = nil }
    }

    private static func isCurrent(_ binding: NativeSubscriptionRunBinding) async -> Bool {
        guard await binding.isCurrent() else { return false }
        return binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId)
    }
}

private protocol RoutingCancellationChecking: AnyObject, Sendable {
    var isCancelled: Bool { get }
}

private final class RoutingCancellation: RoutingCancellationChecking, @unchecked Sendable {
    let requestID: String
    private let lock = NSLock()
    private var cancelled = false
    private let fence: NativeWorkspacePublicationFence?

    init(requestID: String, fence: NativeWorkspacePublicationFence?) {
        self.requestID = requestID
        self.fence = fence
    }

    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() {
        lock.withLock { cancelled = true }
        fence?.revoke()
    }
}

private final class RoutingPreparedAdmission: RoutingCancellationChecking, @unchecked Sendable {
    struct AcknowledgmentCandidate { let inner: NativePreparedRuntimeRun? }

    let requestID: String
    private let lock = NSLock()
    private let fence: NativeWorkspacePublicationFence?
    private var cancelled = false
    private var activated = false
    private var forwardingTask: Task<Void, Never>?
    private var forwardingJoined = false
    private var inner: NativePreparedRuntimeRun?
    private var observed: NativeRuntimeCleanupState = .pending
    private var acknowledged = false

    init(requestID: String, fence: NativeWorkspacePublicationFence?) {
        self.requestID = requestID
        self.fence = fence
    }

    var isCancelled: Bool { lock.withLock { cancelled } }

    func activate() -> Bool {
        lock.withLock {
            guard !activated, !cancelled else { return false }
            activated = true
            return true
        }
    }

    /// Preserve the original inner handle across completion, cancellation and
    /// later provider selection. Never invoke an adapter under the router lock.
    func contextAccountingSnapshot() -> NativeRuntimeContextAccountingSnapshot? {
        let original = lock.withLock { inner }
        guard original?.requestID == requestID,
              let snapshot = original?.contextAccountingSnapshot(),
              snapshot.requestID == requestID else { return nil }
        return snapshot
    }

    func installForwardingTask(_ task: Task<Void, Never>) {
        let cancelTask = lock.withLock { () -> Bool in
            guard forwardingTask == nil else { return true }
            forwardingTask = task
            return cancelled
        }
        if cancelTask { task.cancel() }
    }

    func forwardingDidJoin() { lock.withLock { forwardingJoined = true } }

    func installInner(_ value: NativePreparedRuntimeRun) -> Bool {
        let cancelInner = lock.withLock { () -> Bool in
            guard inner == nil else {
                observed = .ownershipUnknown
                return true
            }
            inner = value
            guard value.requestID == requestID else {
                observed = .ownershipUnknown
                return true
            }
            return cancelled
        }
        if cancelInner { value.requestCancellation() }
        return !cancelInner
    }

    func cancel() {
        let targets = lock.withLock { () -> (NativePreparedRuntimeRun?, Task<Void, Never>?) in
            cancelled = true
            return (inner, forwardingTask)
        }
        fence?.revoke()
        targets.0?.requestCancellation()
        targets.1?.cancel()
    }

    func cleanup(_ mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState {
        if mode == .cancel { cancel() }
        let snapshot = lock.withLock { () -> (NativeRuntimeCleanupState, Bool, Bool, NativePreparedRuntimeRun?) in
            (observed, activated, forwardingJoined, inner)
        }
        if snapshot.0 == .ownershipUnknown {
            // Unknown remains quarantined, but the retained exact handle may
            // still be able to advance its own cancellation cleanup.
            if let inner = snapshot.3 { _ = await inner.cleanup(.cancel) }
            return .ownershipUnknown
        }
        if snapshot.0 == .settled { return .settled }

        let value: NativeRuntimeCleanupState
        if !snapshot.1 {
            value = isCancelled ? .settled : .pending
        } else if let inner = snapshot.3 {
            // Inner cleanup can be required to advance its own drain. Observe it
            // without waiting for the router producer, then compose both proofs.
            let innerState = await inner.cleanup(mode)
            if innerState == .ownershipUnknown {
                if mode != .cancel { _ = await inner.cleanup(.cancel) }
                value = .ownershipUnknown
            } else {
                value = snapshot.2 && innerState == .settled ? .settled : .pending
            }
        } else {
            value = snapshot.2 ? .settled : .pending
        }
        return publish(value)
    }

    private func publish(_ value: NativeRuntimeCleanupState) -> NativeRuntimeCleanupState {
        lock.withLock {
            if observed == .ownershipUnknown || observed == .settled { return observed }
            observed = value
            return observed
        }
    }

    var acknowledgmentCandidate: AcknowledgmentCandidate? {
        lock.withLock {
            guard !acknowledged, observed == .settled else { return nil }
            return AcknowledgmentCandidate(inner: inner)
        }
    }
    var isAcknowledged: Bool { lock.withLock { acknowledged } }
    func markAcknowledged() { lock.withLock { acknowledged = true } }
}

private final class RoutingRegistrations: @unchecked Sendable {
    private enum Entry {
        case legacy(RoutingCancellation)
        case prepared(RoutingPreparedAdmission)
    }
    private let lock = NSLock()
    private var current: Entry?

    func registerLegacy(_ id: String, fence: NativeWorkspacePublicationFence?) -> RoutingCancellation? {
        lock.withLock {
            guard current == nil else { return nil }
            let value = RoutingCancellation(requestID: id, fence: fence)
            current = .legacy(value)
            return value
        }
    }

    func reservePrepared(_ id: String, fence: NativeWorkspacePublicationFence?) -> RoutingPreparedAdmission? {
        lock.withLock {
            guard current == nil else { return nil }
            let value = RoutingPreparedAdmission(requestID: id, fence: fence)
            current = .prepared(value)
            return value
        }
    }

    func contains(_ value: RoutingPreparedAdmission) -> Bool {
        lock.withLock {
            guard case .prepared(let current) = self.current else { return false }
            return current === value
        }
    }

    func cancelLegacy(_ id: String) {
        let value = lock.withLock { () -> RoutingCancellation? in
            guard case .legacy(let current) = self.current, current.requestID == id else { return nil }
            return current
        }
        value?.cancel()
    }

    func removeLegacy(_ value: RoutingCancellation) {
        lock.withLock {
            guard case .legacy(let current) = self.current, current === value else { return }
            self.current = nil
        }
    }

    func acknowledge(_ value: RoutingPreparedAdmission) -> Bool {
        if value.isAcknowledged { return true }
        guard contains(value), let candidate = value.acknowledgmentCandidate else { return false }
        // The adapter callback must not run under either router lock.
        guard candidate.inner?.acknowledgeCleanup() ?? true else { return false }
        let removed = lock.withLock { () -> Bool in
            guard case .prepared(let current) = self.current, current === value else { return false }
            self.current = nil
            return true
        }
        if removed { value.markAcknowledged() }
        return removed
    }
}
