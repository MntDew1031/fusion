import Foundation

/// One synchronous worker invoked only inside the sealed coordinator accessor.
/// Implementations may remain observational or may own the accepted S2 commit
/// pipeline; callers cannot supply a URL, descriptor, grant or commit gate.
protocol ProjectFileWriteWorking: Sendable {
    func execute(capability: ProjectFileWriteExecutionCapability,
                 source: ProjectFileWriteSourceObservation,
                 baseline: UnsafeRawBufferPointer,
                 proposed: UnsafeRawBufferPointer) throws
}

/// Headless operation-only ingress. No key, URL, descriptor, read grant,
/// coordinator, filesystem or Save-UI input is accepted by execute(_:).
final class ProjectFileWriter: @unchecked Sendable {
    private let coordinatorFactory: any ProjectFileWriteCoordinatorMaking
    private let sourceObserver: any ProjectFileWriteSourceObserving
    private let worker: any ProjectFileWriteWorking

    init(coordinatorFactory: any ProjectFileWriteCoordinatorMaking,
         sourceObserver: any ProjectFileWriteSourceObserving = ProjectFileWriteSourceObserver(),
         worker: any ProjectFileWriteWorking) {
        self.coordinatorFactory = coordinatorFactory
        self.sourceObserver = sourceObserver
        self.worker = worker
    }

    func execute(_ operation: ProjectFileWriteOperation) async throws
        -> ProjectFileWriteOperation.TerminalObservation {
        try await withTaskCancellationHandler {
            // The handler is installed before this check or begin, so an
            // already-cancelled caller and the check -> begin race both relay
            // into the authoritative S1c state machine.
            if Task.isCancelled {
                _ = operation.requestCancellation(expecting: operation.key)
                _ = await operation.terminalObservation()
                throw CancellationError()
            }
            guard operation.begin(expecting: operation.key) else {
                if Task.isCancelled {
                    _ = operation.requestCancellation(expecting: operation.key)
                    _ = await operation.terminalObservation()
                    throw CancellationError()
                }
                throw ProjectFileWriteOperationError.invalidState
            }
            let coordinatorFactory = coordinatorFactory
            let sourceObserver = sourceObserver
            let worker = worker
            do {
                let observation = try await Task.detached(priority: .userInitiated) {
                    try await operation.executeWriter(
                        coordinatorFactory: coordinatorFactory,
                        sourceObserver: sourceObserver,
                        worker: worker)
                }.value
                if Task.isCancelled, !observation.commitMayHaveHappened { throw CancellationError() }
                return observation
            } catch {
                if Task.isCancelled {
                    let terminal = await operation.terminalObservation()
                    if !terminal.commitMayHaveHappened { throw CancellationError() }
                }
                throw error
            }
        } onCancel: {
            // Cancellation is advisory until the operation's controlled work,
            // access borrow and service retention have joined.
            _ = operation.requestCancellation(expecting: operation.key)
        }
    }
}
