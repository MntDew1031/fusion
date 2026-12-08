import Foundation
@testable import FusionMac

/// Explicit compatibility for synthetic runtimes that exercise pane behavior
/// rather than adapter capability negotiation. Production runtimes must opt in
/// to retained prepared-run ownership independently.
protocol LegacyPreparedTestRuntime: AnyObject, NativeChatRuntime {}

extension LegacyPreparedTestRuntime {
    nonisolated func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool {
        request.contextPolicy != nil
    }

    nonisolated func prepareRun(
        for request: NativeRuntimeGenerateRequest,
        toolHandler: NativeWorkspaceToolHandler?,
        subscriptionBinding: NativeSubscriptionRunBinding?,
        workspaceBinding: NativeWorkspaceRunBinding?
    ) throws -> NativePreparedRuntimeRun {
        guard let policy = request.contextPolicy else {
            throw NativeRuntimeError.unsupportedContextPolicy
        }
        let bridge = try LegacyPreparedTestRunBridge(
            requestID: request.requestID,
            policy: policy,
            makeEvents: { [self] in
                events(
                    for: request,
                    toolHandler: toolHandler,
                    subscriptionBinding: subscriptionBinding,
                    workspaceBinding: workspaceBinding
                )
            },
            cancelLegacy: { [self] in await cancel(requestID: request.requestID) }
        )
        return bridge.preparedRun()
    }
}

final class LegacyPreparedTestRunBridge: @unchecked Sendable {
    private let requestID: String
    private let ledger: NativeRuntimeContextAccounting
    private let makeEvents: @Sendable () -> AsyncThrowingStream<NativeRuntimeEvent, Error>
    private let cancelLegacy: @Sendable () async -> Void
    private let lock = NSLock()
    private var started = false
    private var streamEnded = false
    private var cancellationRequested = false
    private var cancellationReturned = false
    private var cancellationTask: Task<Void, Never>?
    private var acknowledged = false

    init(
        requestID: String,
        policy: NativeRuntimeContextPolicy,
        makeEvents: @escaping @Sendable () -> AsyncThrowingStream<NativeRuntimeEvent, Error>,
        cancelLegacy: @escaping @Sendable () async -> Void
    ) throws {
        guard !requestID.isEmpty else { throw NativeRuntimeError.malformedResponse }
        self.requestID = requestID
        ledger = NativeRuntimeContextAccounting(requestID: requestID, policy: policy)
        self.makeEvents = makeEvents
        self.cancelLegacy = cancelLegacy
    }

    func preparedRun() -> NativePreparedRuntimeRun {
        NativePreparedRuntimeRun(
            requestID: requestID,
            start: { [self] in events() },
            cancel: { [self] in requestCancellation() },
            cleanup: { [self] mode in await cleanup(mode) },
            acknowledge: { [self] in acknowledgeCleanup() },
            contextAccounting: { [self] in ledger.snapshot }
        )
    }

    private func events() -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        lock.withLock { started = true }
        let upstream = makeEvents()
        return AsyncThrowingStream { continuation in
            let forwarder = Task { [self] in
                defer { ledger.freeze() }
                do {
                    for try await event in upstream {
                        let isTerminal: Bool
                        switch event {
                        case .contextProgress(let progress):
                            isTerminal = false
                            try ledger.record(progress: progress)
                        case .contextSettled(let settlement):
                            isTerminal = false
                            try ledger.record(settlement: settlement)
                        case .completed, .fileProposal:
                            isTerminal = true
                            if ledger.snapshot.finalReceipt == .pending {
                                let settlement = try NativeRuntimeContextSettlement(
                                    charges: ledger.snapshot.charges,
                                    cleanupConfirmed: true
                                )
                                try ledger.record(settlement: settlement)
                                continuation.yield(.contextSettled(settlement))
                            }
                        default:
                            isTerminal = false
                            break
                        }
                        // The legacy test runtimes define completion and file
                        // proposals as terminal events. The pane intentionally
                        // stops consuming there, so record that producer proof
                        // before yielding the terminal event downstream.
                        if isTerminal { lock.withLock { streamEnded = true } }
                        continuation.yield(event)
                        if isTerminal {
                            continuation.finish()
                            return
                        }
                    }
                    lock.withLock { streamEnded = true }
                    continuation.finish()
                } catch {
                    lock.withLock { streamEnded = true }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in forwarder.cancel() }
        }
    }

    private func requestCancellation() {
        ledger.freeze()
        let shouldStart = lock.withLock { () -> Bool in
            guard !cancellationRequested else { return false }
            cancellationRequested = true
            if streamEnded {
                cancellationReturned = true
                return false
            }
            return true
        }
        guard shouldStart else { return }
        let task = Task { [self] in
            await cancelLegacy()
            lock.withLock { cancellationReturned = true }
        }
        lock.withLock { cancellationTask = task }
    }

    private func cleanup(_ mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState {
        if mode == .cancel { requestCancellation() }
        return lock.withLock {
            let producerSettled = streamEnded || (cancellationRequested && !started)
            let cancellationSettled = !cancellationRequested || cancellationReturned
            return producerSettled && cancellationSettled ? .settled : .pending
        }
    }

    private func acknowledgeCleanup() -> Bool {
        lock.withLock {
            let producerSettled = streamEnded || (cancellationRequested && !started)
            let cancellationSettled = !cancellationRequested || cancellationReturned
            guard producerSettled, cancellationSettled else { return false }
            acknowledged = true
            cancellationTask = nil
            return acknowledged
        }
    }
}
