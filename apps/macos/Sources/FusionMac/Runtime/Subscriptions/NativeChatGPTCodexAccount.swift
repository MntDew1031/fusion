import Foundation

struct NativeChatGPTAccountUnavailableError: Error {
    static let message = "The ChatGPT connection is unavailable. Saved account state is retained; no other connection will be used."
    let diagnosticCategory: NativeChatGPTConnectionDiagnostic.Category
    init(diagnosticCategory: NativeChatGPTConnectionDiagnostic.Category = .unavailable) {
        self.diagnosticCategory = diagnosticCategory
    }
}

/// Retires only this runtime. OAuth sign-out belongs to the separate account owner.
actor NativeChatGPTCodexAccount: NativeCodexAccountConnecting {
    struct Authorization: Sendable {
        let callback: @Sendable () throws -> NativeChatGPTLoopbackCallback
        let didAuthorize: @Sendable () async throws -> Void
    }
    typealias Launch = @Sendable (UUID, NativeChatGPTLaunchCredential, [URL]) throws -> NativeCodexAccountLaunch
    typealias Workspace = @Sendable (NativeSubscriptionRunBinding, @escaping @Sendable () throws -> Void,
        @escaping @Sendable (String) throws -> Void) throws -> NativeCodexAccountWorkspaceOperation
    typealias Text = @Sendable (@escaping @Sendable () throws -> Void,
        @escaping @Sendable (String) throws -> Void) throws -> NativeCodexAccountWorkspaceOperation
    nonisolated let supportsWorkspaceReads = true
    nonisolated let supportsWorkspaceMutations = true
    nonisolated let supportsWorkspaceCommands = true
    private let session: NativeChatGPTAccountSession
    private let checkOwnership: @Sendable () throws -> Void
    private let makeLaunch: Launch
    private let makeWorkspace: Workspace
    private let makeText: Text
    private let stream: AsyncStream<NativeCodexAccountEvent>
    private let continuation: AsyncStream<NativeCodexAccountEvent>.Continuation
    private var closed = false
    private var prepared = false
    private var operation: Operation?
    private var authorization: Authorization?
    private var callback: NativeChatGPTLoopbackCallback?
    private var listenerConstructionUnknown = false
    private var loginID: String?
    private var authentication: Task<Void, Never>?
    private let retireOwner: @Sendable () async -> NativeRuntimeCleanupState
    private var retirement: Task<NativeRuntimeCleanupState, Never>?
    private var retirementResult: NativeRuntimeCleanupState?

    private final class Operation: @unchecked Sendable {
        let id = UUID()
        let delivery: NativeCodexWorkspaceEventDelivery
        var child: (any NativeCodexAccountWorkspaceOwning)?
        var producer: Task<Void, Never>?
        var observer: Task<NativeRuntimeCleanupState, Never>?
        var admissionID: UUID?
        var launch: NativeCodexAccountLaunch?
        var result: NativeRuntimeCleanupState = .pending
        init(_ delivery: NativeCodexWorkspaceEventDelivery) { self.delivery = delivery }
    }

    init(session: NativeChatGPTAccountSession, checkOwnership: @escaping @Sendable () throws -> Void,
         authorization: Authorization? = nil,
         retireOwner: @escaping @Sendable () async -> NativeRuntimeCleanupState,
         makeLaunch: @escaping Launch, makeWorkspace: @escaping Workspace = { binding, accepted, delta in
             try .production(binding: binding, workspaceCapability: .reviewedCommands, onAccepted: accepted, onDelta: delta)
         }, makeText: @escaping Text = { accepted, delta in NativeChatGPTTextChild.operation(accepted: accepted, delta: delta) }) {
        self.session = session; self.checkOwnership = checkOwnership; self.makeLaunch = makeLaunch
        self.makeWorkspace = makeWorkspace; self.makeText = makeText
        self.authorization = authorization; self.retireOwner = retireOwner
        let pair = AsyncStream<NativeCodexAccountEvent>.makeStream(bufferingPolicy: .bufferingOldest(16))
        stream = pair.stream; continuation = pair.continuation
    }

    func prepare() async throws {
        try checkOwnership()
        guard !closed, operation == nil else { throw NativeCodexTransportError.busy }
        let openingState = await session.state
        if authorization == nil || openingState != .signedOut { try await session.refresh() }
        try checkOwnership(); try Task.checkCancellation()
        guard !closed else { throw NativeCodexTransportError.cancelled }
        let state = await session.state
        guard state == .ready || (state == .signedOut && authorization != nil) else { throw NativeCodexTransportError.notStarted }
        prepared = true
    }
    func events() -> AsyncStream<NativeCodexAccountEvent> { stream }
    func readAccount() async throws -> NativeCodexAccountSummary? {
        try checkOwnership()
        guard prepared, !closed else { throw NativeCodexTransportError.notStarted }
        return await session.state == .ready ? .init(plan: nil) : nil
    }
    func login() async throws -> NativeCodexLoginChallenge {
        try checkOwnership(); try Task.checkCancellation()
        guard prepared, !closed, authentication == nil, let authorization else { throw NativeCodexTransportError.capabilityNotAdmitted }
        self.authorization = nil
        let callback: NativeChatGPTLoopbackCallback
        do { callback = try authorization.callback() }
        catch {
            if error as? NativeChatGPTLoopbackError == .cleanupIncomplete { listenerConstructionUnknown = true }
            throw error
        }
        let id = UUID().uuidString
        self.callback = callback; loginID = id
        let url = try await session.begin(callback.authorizationAttempt)
        try checkOwnership()
        guard !closed, !Task.isCancelled, loginID == id else { throw NativeCodexTransportError.cancelled }
        let data = try JSONSerialization.data(withJSONObject: ["type": "chatgpt", "loginId": id, "authUrl": url.absoluteString])
        let challenge = try NativeCodexLoginChallenge(data: data)
        authentication = Task { [self] in
            do {
                let response = try await callback.waitForCallback()
                try Task.checkCancellation(); try checkOwnership()
                guard !closed, loginID == id else { throw NativeCodexTransportError.cancelled }
                _ = try await session.complete(callback: response)
                try Task.checkCancellation(); try checkOwnership()
                guard !closed, loginID == id else { throw NativeCodexTransportError.cancelled }
                try await authorization.didAuthorize()
                try Task.checkCancellation(); try checkOwnership()
                guard !closed, loginID == id else { throw NativeCodexTransportError.cancelled }
                continuation.yield(.loginCompleted(id: id, success: true))
            } catch {
                if !closed, loginID == id { continuation.yield(.loginCompleted(id: id, success: false)) }
            }
        }
        return challenge
    }
    func cancelLogin(id: String) async {
        guard loginID == id else { return }
        loginID = nil; authentication?.cancel()
        _ = await callback?.cancelAndDrain()
        await authentication?.value
    }
    func markLoginTimedOut(id: String) async {
        guard !closed, loginID == id, authentication != nil else { return }
        await session.markAuthorizationTimedOut()
    }
    func models() async throws -> [NativeCodexModel] {
        do {
            try checkOwnership()
            guard prepared, !closed, operation == nil else { throw NativeCodexTransportError.busy }
            try await session.refresh()
            let values = try await session.models()
            try checkOwnership(); try Task.checkCancellation()
            guard !closed else { throw NativeCodexTransportError.cancelled }
            return values
        } catch { throw await accountFailure(error) }
    }
    private func accountFailure(_ error: Error) async -> Error {
        guard !closed, !(error is CancellationError) else { return error }
        if error as? NativeCodexTransportError == .signedOut ||
            error as? NativeChatGPTCatalogFailure == .httpStatus(401) {
            await session.authenticationRejected()
            return NativeChatGPTAccountUnavailableError(diagnosticCategory: .authorizationRejected)
        }
        switch await session.state {
        case .authorizationRequired, .refreshUncertain, .cleanupIncomplete:
            return NativeChatGPTAccountUnavailableError(diagnosticCategory: NativeChatGPTConnectionDiagnostic.category(for: error))
        default: return error
        }
    }

    func preparedTextEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration,
                            admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun {
        try begin(model: model, reasoningEffort: reasoningEffort, transcript: transcript, binding: nil, timeout: timeout, admission: admission)
    }
    func preparedWorkspaceEvents(model: String, reasoningEffort: String?, transcript: String, binding: NativeSubscriptionRunBinding,
                                 timeout: Duration, admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun {
        try begin(model: model, reasoningEffort: reasoningEffort, transcript: transcript, binding: binding, timeout: timeout, admission: admission)
    }
    func preparedTextEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration,
        admission: NativeCodexPreparedNativeAdmission, dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> NativeCodexPreparedAccountRun {
        try begin(model: model, reasoningEffort: reasoningEffort, transcript: transcript, binding: nil,
                  timeout: timeout, admission: admission, dispatchEvidence: dispatchEvidence)
    }
    func preparedWorkspaceEvents(model: String, reasoningEffort: String?, transcript: String, binding: NativeSubscriptionRunBinding,
        timeout: Duration, admission: NativeCodexPreparedNativeAdmission, dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> NativeCodexPreparedAccountRun {
        try begin(model: model, reasoningEffort: reasoningEffort, transcript: transcript, binding: binding,
                  timeout: timeout, admission: admission, dispatchEvidence: dispatchEvidence)
    }
    private func begin(model: String, reasoningEffort: String?, transcript: String, binding: NativeSubscriptionRunBinding?,
                       timeout: Duration, admission: NativeCodexPreparedNativeAdmission,
                       dispatchEvidence: NativeSubscriptionDispatchRecord? = nil) throws -> NativeCodexPreparedAccountRun {
        try checkOwnership(); try admission.check(); try Task.checkCancellation()
        guard prepared, !closed, operation == nil else { throw NativeCodexTransportError.busy }
        guard reasoningEffort.map(NativeModelReasoningEffort.isValid) ?? true, !transcript.isEmpty, transcript.utf8.count <= 128 * 1024,
              timeout >= .seconds(1), timeout <= .seconds(120) else { throw NativeCodexTransportError.invalidRequest }
        let pair = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(4096))
        let owned = Operation(NativeCodexWorkspaceEventDelivery(pair.continuation))
        operation = owned
        admission.install(.operation) { owned.delivery.cancel() }
        pair.continuation.onTermination = { reason in if case .cancelled = reason { owned.delivery.cancel() } }
        let producer = Task { [self] in
            do {
                try await produce(owned, model: model, reasoningEffort: reasoningEffort, transcript: transcript,
                                  binding: binding, timeout: timeout, dispatchEvidence: dispatchEvidence, input: admission.input)
            }
            catch { owned.delivery.fail(await accountFailure(error)) }
        }
        owned.producer = producer; owned.delivery.install(producer: producer)
        let observer = Task { [self] in
            await producer.value
            return await finish(owned, binding: binding)
        }
        owned.observer = observer
        return .init(events: pair.stream, waitForSettlement: { await observer.value })
    }
    private func produce(_ owned: Operation, model: String, reasoningEffort: String?, transcript: String,
                         binding: NativeSubscriptionRunBinding?, timeout: Duration,
                         dispatchEvidence: NativeSubscriptionDispatchRecord?,
                         input: NativeSubscriptionAttachmentAdmission.CodexInput?) async throws {
        try check(owned)
        if let binding { guard await binding.isCurrent() else { throw NativeCodexTransportError.cancelled } }
        try await session.refresh()
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        let admission = try await session.prepareRun(modelID: model, reasoningEffort: reasoningEffort, minimumValidity: seconds + 10)
        owned.admissionID = admission.id
        if input?.hasImages == true, !admission.model.supportsImageInput {
            throw NativeSubscriptionAttachmentAdmission.imageModelError(provider: .codex)
        }
        try check(owned)
        let credential = try await session.consumeLaunchCredential(admission)
        try check(owned)
        let launch = try makeLaunch(owned.id, credential, [])
        owned.launch = launch
        try check(owned)
        let work: NativeCodexAccountWorkspaceOperation
        if let binding {
            work = try makeWorkspace(binding, { try owned.delivery.emit(.accepted) }, { try owned.delivery.emit(.delta($0)) })
        } else { work = try makeText({ try owned.delivery.emit(.accepted) }, { try owned.delivery.emit(.delta($0)) }) }
        owned.child = work.child; owned.delivery.install(child: work.child)
        try check(owned)
        let result = try await work.run(launch, admission.model.id, admission.reasoningEffort, transcript, timeout,
                                        dispatchEvidence: dispatchEvidence, input: input)
        try check(owned)
        if let binding { guard await binding.isCurrent() else { throw NativeCodexTransportError.cancelled } }
        try owned.delivery.recordCandidate(result)
    }
    private func check(_ owned: Operation) throws {
        try checkOwnership(); try Task.checkCancellation(); try owned.delivery.check()
        guard operation === owned, !closed else { throw NativeCodexTransportError.cancelled }
    }
    private func finish(_ owned: Operation, binding: NativeSubscriptionRunBinding?) async -> NativeRuntimeCleanupState {
        var result = await owned.child?.finishAndDrainState() ?? .settled
        if result == .settled { result = owned.launch?.lease.releaseAfterOwnedDrain() ?? .settled }
        if let id = owned.admissionID { await session.settle(id, confirmed: result == .settled) }
        guard result == .settled else {
            owned.result = result
            closed = true; continuation.finish()
            owned.delivery.finishUnstarted(NativeCodexTransportError.cancelled)
            return result
        }
        do {
            try checkOwnership()
            guard !closed, operation === owned else { throw NativeCodexTransportError.cancelled }
            if let binding { guard await binding.isCurrent() else { throw NativeCodexTransportError.cancelled } }
            try checkOwnership()
            guard !closed, operation === owned else { throw NativeCodexTransportError.cancelled }
        } catch { owned.delivery.fail(error) }
        owned.delivery.finishCancellationSignal()
        if let binding, !binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId) {
            owned.delivery.fail(NativeCodexTransportError.cancelled)
        }
        do { try owned.delivery.claimTerminalAfterJoins() }
        catch { owned.delivery.finishUnstarted(error) }
        owned.delivery.releaseAfterOwnedJoins()
        owned.result = .settled
        if operation === owned { operation = nil }
        return .settled
    }
    var cleanupState: NativeRuntimeCleanupState { listenerConstructionUnknown ? .ownershipUnknown : retirementResult ?? (retirement == nil ? operation?.result ?? .settled : .pending) }
    func disconnect() async -> Bool { await disconnectState() == .settled }
    func disconnectState() async -> NativeRuntimeCleanupState {
        if let retirement { return await retirement.value }
        closed = true; prepared = false; continuation.finish()
        loginID = nil; authentication?.cancel()
        let owned = operation, authentication = authentication, callback = callback, retireOwner = retireOwner
        let constructionUnknown = listenerConstructionUnknown
        owned?.delivery.cancel()
        let task = Task { () -> NativeRuntimeCleanupState in
            let listenerState = await callback?.cancelAndDrain() ?? .settled
            await authentication?.value
            let runState = await owned?.observer?.value ?? .settled
            guard !constructionUnknown, listenerState == .settled, runState == .settled else { return .ownershipUnknown }
            return await retireOwner()
        }
        retirement = task
        let result = await task.value; retirementResult = result
        return result
    }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { await disconnectState() }
}

private final class NativeChatGPTTextChild: NativeCodexAccountWorkspaceOwning, @unchecked Sendable {
    private let client = NativeCodexAppServerClient(allowTextOperations: true)
    private let cancellation = NativeRuntimeCancellationToken()
    static func operation(accepted: @escaping @Sendable () throws -> Void, delta: @escaping @Sendable (String) throws -> Void) -> NativeCodexAccountWorkspaceOperation {
        let child = NativeChatGPTTextChild()
        return .init(child: child, run: { launch, model, effort, prompt, timeout in
            try await child.run(launch, model: model, effort: effort, prompt: prompt, timeout: timeout, accepted: accepted, delta: delta)
        }, runWithDispatchEvidence: { launch, model, effort, prompt, timeout, evidence in
            try await child.run(launch, model: model, effort: effort, prompt: prompt, timeout: timeout,
                                accepted: accepted, delta: delta, dispatchEvidence: evidence)
        }, runWithAttachments: { launch, model, effort, prompt, timeout, evidence, input in
            try await child.run(launch, model: model, effort: effort, prompt: prompt, timeout: timeout,
                                accepted: accepted, delta: delta, dispatchEvidence: evidence, input: input)
        })
    }
    func cancelAdmission() { cancellation.cancel(); client.cancelAdmission() }
    var cleanupState: NativeRuntimeCleanupState { get async { await client.cleanupState } }
    func cancelAndDrain() async -> Bool { await cancelAndDrainState() == .settled }
    func finishAndDrain() async -> Bool { await finishAndDrainState() == .settled }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState {
        cancellation.cancel(); await client.cancel(); return await client.cleanupState
    }
    func finishAndDrainState() async -> NativeRuntimeCleanupState { await cancelAndDrainState() }
    private func run(_ launch: NativeCodexAccountLaunch, model: String, effort: String?, prompt: String, timeout: Duration,
                     accepted: @escaping @Sendable () throws -> Void, delta: @escaping @Sendable (String) throws -> Void,
                     dispatchEvidence: NativeSubscriptionDispatchRecord? = nil,
                     input: NativeSubscriptionAttachmentAdmission.CodexInput? = nil) async throws -> String {
        let client = client, cancellation = cancellation
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                guard !cancellation.isCancelled else { throw NativeCodexTransportError.cancelled }
                try launch.recheckExecutable()
                try await client.start(executable: URL(fileURLWithPath: "/usr/bin/sandbox-exec"), arguments: launch.arguments,
                    directory: launch.directory, version: launch.version,
                    environment: launch.environment, lifetime: launch.lease, chatGPTCredential: launch.chatGPTCredential,
                    vendorProgram: launch.program)
                try Task.checkCancellation()
                guard !cancellation.isCancelled else { throw NativeCodexTransportError.cancelled }
                _ = try await client.request(.initialize)
                let events = try await client.textEvents(model: model, reasoningEffort: effort, transcript: prompt,
                    timeout: timeout, dispatchEvidence: dispatchEvidence, input: input)
                var answer: String?
                for try await event in events {
                    try Task.checkCancellation()
                    guard !cancellation.isCancelled else { throw NativeCodexTransportError.cancelled }
                    switch event {
                    case .accepted: try accepted()
                    case .delta(let text): try delta(text)
                    case .completed(let text): answer = text
                    }
                }
                guard let answer else { throw NativeCodexTransportError.unexpectedResponse }
                return answer
            } catch { await client.cancel(); throw error }
        } onCancel: { cancellation.cancel(); client.cancelAdmission() }
    }
}
