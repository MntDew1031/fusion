import Foundation

/// The app-lifetime Local Worker coordinator retains this narrow adapter rather
/// than a model process directly. Its input is one fresh source lease and one
/// atomic model snapshot; it has no browser, subscription, terminal, or shared
/// checkout authority. Keeping this seam injectable lets coordinator tests
/// prove Start/Stop/quit ownership without launching a provider process.
protocol NativeLocalWorkerRuntimeDriving: Sendable {
    func prepareAndStart(
        taskID: UUID,
        selection: ProjectSelectionContext,
        model: NativeModelRunConfigurationSnapshot,
        eventSink: @escaping NativeLocalWorkerRuntimeOwner.EventSink,
        completionSink: @escaping NativeLocalWorkerRuntimeOwner.CompletionSink,
        contextRejected: @escaping @Sendable () async -> Void
    ) async throws

    /// Pause is resumable only after the exact prepared runtime and retained
    /// checkout have drained. Resume will mint fresh project authority.
    func pauseAndDrain(taskID: UUID) async -> Bool
    func cancelAndDrain(taskID: UUID) async -> Bool
}

/// Production-only construction of the exact private-checkout Qwen runtime.
/// The source lease is supplied by a visible fresh action and the private
/// checkout parent comes from the app-lifetime task coordinator; neither is
/// decoded from a task record or supplied by the model.
actor NativeLocalWorkerProductionRuntimeDriver: NativeLocalWorkerRuntimeDriving {
    private let bindingOwner: NativeLocalWorkerFullAccessBindingOwner
    private let worktrees: NativeLocalWorkerPrivateWorktreeService
    private let coordinator: NativeLocalWorkerRunCoordinator
    private let runtime: NativeLocalWorkerRuntimeOwner

    init(sourceLease: any ProjectRepositoryReadLease,
         privateParent: NativeLocalWorkerPrivateCheckoutParent,
         store: NativeLocalWorkerTaskStore) {
        let bindingOwner = NativeLocalWorkerFullAccessBindingOwner()
        self.bindingOwner = bindingOwner
        let worktrees = NativeLocalWorkerPrivateWorktreeService(
            sourceLease: sourceLease,
            privateParent: privateParent,
            bindingOwner: bindingOwner,
            deviceRebind: store.authorizedDeviceRebind
        )
        self.worktrees = worktrees
        let coordinator = NativeLocalWorkerRunCoordinator(store: store, worktrees: worktrees)
        self.coordinator = coordinator
        runtime = NativeLocalWorkerRuntimeOwner(
            coordinator: coordinator,
            supervisor: NativeRuntimeProcessSupervisor(locator: BundledNativeRuntimeExecutableLocator(), localNetworkProbe: .init())
        )
    }

    func prepareAndStart(
        taskID: UUID,
        selection: ProjectSelectionContext,
        model: NativeModelRunConfigurationSnapshot,
        eventSink: @escaping NativeLocalWorkerRuntimeOwner.EventSink,
        completionSink: @escaping NativeLocalWorkerRuntimeOwner.CompletionSink,
        contextRejected: @escaping @Sendable () async -> Void
    ) async throws {
        let preparation = try await runtime.prepare(
            taskID: taskID,
            revalidatedSelection: selection,
            model: model,
            liveProof: model.liveContextProof
        )
        try await runtime.start(preparation, eventSink: eventSink, completionSink: completionSink,
                                contextRejected: contextRejected)
    }

    func pauseAndDrain(taskID: UUID) async -> Bool {
        await runtime.pauseAndDrain(taskID: taskID)
    }

    func cancelAndDrain(taskID: UUID) async -> Bool {
        await runtime.cancelAndDrain(taskID: taskID)
    }
}
