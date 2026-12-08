import Foundation

/// A workspace owner must synchronously revoke all future launches/publications,
/// including when cancellation precedes its first async run step. Drain must wait
/// for its exact owned process, reader and native work; unknown cleanup is false.
protocol NativeCodexAccountWorkspaceOwning: Sendable {
    func cancelAdmission()
    func cancelAndDrain() async -> Bool
    func finishAndDrain() async -> Bool
    var cleanupState: NativeRuntimeCleanupState { get async }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState
    func finishAndDrainState() async -> NativeRuntimeCleanupState
}
extension NativeCodexAccountWorkspaceOwning {
    func finishAndDrain() async -> Bool { await cancelAndDrain() }
    // Legacy/injected owners cannot manufacture typed proof from a Boolean.
    // Production owners must project their original physical receipt explicitly.
    var cleanupState: NativeRuntimeCleanupState { get async { .ownershipUnknown } }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState {
        cancelAdmission(); _ = await cancelAndDrain(); return .ownershipUnknown
    }
    func finishAndDrainState() async -> NativeRuntimeCleanupState {
        _ = await finishAndDrain(); return .ownershipUnknown
    }
}

/// Injection point for end-to-end account stream tests. The production factory
/// has one implementation and forwards the complete original native binding.
struct NativeCodexAccountWorkspaceOperation: Sendable {
    let child: any NativeCodexAccountWorkspaceOwning
    let run: @Sendable (NativeCodexAccountLaunch, String, String?, String, Duration) async throws -> String
    var runWithDispatchEvidence: (@Sendable (NativeCodexAccountLaunch, String, String?, String, Duration, NativeSubscriptionDispatchRecord?) async throws -> String)? = nil
    var runWithAttachments: (@Sendable (NativeCodexAccountLaunch, String, String?, String, Duration,
        NativeSubscriptionDispatchRecord?, NativeSubscriptionAttachmentAdmission.CodexInput) async throws -> String)? = nil

    func run(_ launch: NativeCodexAccountLaunch, _ model: String, _ effort: String?, _ prompt: String,
             _ remaining: Duration, dispatchEvidence: NativeSubscriptionDispatchRecord?,
             input: NativeSubscriptionAttachmentAdmission.CodexInput? = nil) async throws -> String {
        if let input {
            guard let runWithAttachments else { throw NativeCodexTransportError.capabilityNotAdmitted }
            return try await runWithAttachments(launch, model, effort, prompt, remaining, dispatchEvidence, input)
        }
        if let runWithDispatchEvidence { return try await runWithDispatchEvidence(launch, model, effort, prompt, remaining, dispatchEvidence) }
        return try await run(launch, model, effort, prompt, remaining)
    }
    static func production(binding: NativeSubscriptionRunBinding,
        workspaceCapability: NativeSubscriptionWorkspaceCapability = .reads,
        onAccepted: @escaping @Sendable () throws -> Void,
        onDelta: @escaping @Sendable (String) throws -> Void) throws -> Self {
        let client = try NativeCodexWorkspaceClient.accountOwned(binding: binding, onAccepted: onAccepted, onDelta: onDelta, workspaceCapability: workspaceCapability)
        return .init(child: client, run: { launch, model, reasoningEffort, prompt, remaining in
            try await client.runBorrowed(launch: launch, model: model, reasoningEffort: reasoningEffort, prompt: prompt, remaining: remaining).text
        }, runWithDispatchEvidence: { launch, model, reasoningEffort, prompt, remaining, evidence in
            try await client.runBorrowed(launch: launch, model: model, reasoningEffort: reasoningEffort, prompt: prompt,
                                         remaining: remaining, dispatchEvidence: evidence).text
        }, runWithAttachments: { launch, model, reasoningEffort, prompt, remaining, evidence, input in
            try await client.runBorrowed(launch: launch, model: model, reasoningEffort: reasoningEffort, prompt: prompt,
                                         remaining: remaining, dispatchEvidence: evidence, input: input).text
        })
    }
}

enum NativeCodexWorkspaceDeliveryTaskRole: Hashable, Sendable { case producer, cancellation }

/// Delivery admission and resource settlement are separate. Original child and
/// producer handles remain retained until an outside observer confirms joins.
final class NativeCodexWorkspaceEventDelivery: @unchecked Sendable {
    private enum Phase { case open, failed(Error), completed }
    private let lock = NSLock()
    private var phase: Phase = .open
    private var cancelled = false
    private var accepted = false
    private var textBytes = 0
    private var candidate: String?
    private var child: (any NativeCodexAccountWorkspaceOwning)?
    private var producer: Task<Void, Never>?
    private var childInstalled = false
    private var producerInstalled = false
    private let continuation: AsyncThrowingStream<NativeCodexTextEvent, Error>.Continuation
    let cancellations: AsyncStream<Void>
    private let cancellationSignal: AsyncStream<Void>.Continuation

    init(_ continuation: AsyncThrowingStream<NativeCodexTextEvent, Error>.Continuation) {
        self.continuation = continuation
        let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        cancellations = signal.stream; cancellationSignal = signal.continuation
    }
    func install(child: any NativeCodexAccountWorkspaceOwning) {
        let stopped = lock.withLock {
            precondition(!childInstalled)
            childInstalled = true; self.child = child
            if case .open = phase { return false }; return true
        }
        if stopped { child.cancelAdmission() }
    }
    func install(producer: Task<Void, Never>) {
        let stopped = lock.withLock {
            precondition(!producerInstalled)
            producerInstalled = true; self.producer = producer
            if case .open = phase { return false }; return true
        }
        if stopped { producer.cancel() }
    }
    var error: Error? {
        lock.withLock { if case .failed(let error) = phase { return error }; return nil }
    }
    var isCancelled: Bool { lock.withLock { cancelled } }
    func check() throws {
        try lock.withLock {
            if case .failed(let error) = phase { throw error }
            guard case .open = phase else { throw NativeCodexTransportError.cancelled }
        }
    }
    func emit(_ event: NativeCodexTextEvent) throws {
        try lock.withLock {
            if case .failed(let error) = phase { throw error }
            guard case .open = phase else { throw NativeCodexTransportError.cancelled }
            switch event {
            case .accepted:
                guard !accepted else { throw NativeCodexTransportError.unexpectedResponse }
                accepted = true
            case .delta(let value):
                guard accepted, !value.isEmpty, value.utf8.count <= 16_384 - textBytes else { throw NativeCodexTransportError.outputLimit }
                textBytes += value.utf8.count
            case .completed:
                // Only the outside post-join claim may publish completion.
                throw NativeCodexTransportError.unexpectedResponse
            }
            switch continuation.yield(event) {
            case .enqueued: break
            case .dropped: throw NativeCodexTransportError.outputLimit
            case .terminated: throw NativeCodexTransportError.cancelled
            @unknown default: throw NativeCodexTransportError.cancelled
            }
        }
    }
    func recordCandidate(_ text: String) throws {
        try lock.withLock {
            if case .failed(let error) = phase { throw error }
            guard case .open = phase, candidate == nil, accepted,
                  text.utf8.count <= 16_384 else { throw NativeCodexTransportError.unexpectedResponse }
            candidate = text
        }
    }
    func fail(_ error: Error) { _ = seal(error, cancelled: false) }
    @discardableResult func cancel() -> Bool { seal(NativeCodexTransportError.cancelled, cancelled: true) }
    private func seal(_ error: Error, cancelled: Bool) -> Bool {
        let owned = lock.withLock { () -> ((any NativeCodexAccountWorkspaceOwning)?, Task<Void, Never>?)? in
            if case .completed = phase { return nil }
            if case .failed = phase {
                guard cancelled, !self.cancelled else { return nil }
                self.cancelled = true
            } else {
                phase = .failed(error); self.cancelled = cancelled
            }
            return (child, producer)
        }
        guard let owned else { return false }
        owned.0?.cancelAdmission(); owned.1?.cancel()
        cancellationSignal.yield(())
        // A recoverable failure may still resume the account. Keep its controller
        // available for a later explicit cancellation during that preparation.
        if cancelled { cancellationSignal.finish() }
        // Recoverable producer failures are published only after outside joins
        // and account recovery. Explicit cancellation may terminalize earlier;
        // neither terminal signal releases the retained resource handles.
        if cancelled { continuation.finish(throwing: self.error ?? error) }
        return true
    }
    func finishUnstarted(_ error: Error) {
        fail(error); cancellationSignal.finish()
        continuation.finish(throwing: error)
    }
    func finishCancellationSignal() { cancellationSignal.finish() }
    /// Called only after original producer/controller and downstream joins. No
    /// owner callback runs under this lock; actor identity is checked by caller.
    func claimTerminalAfterJoins() throws {
        let terminalError: Error? = try lock.withLock {
            guard !cancelled else { throw NativeCodexTransportError.cancelled }
            if case .failed(let error) = phase { phase = .completed; return error }
            guard case .open = phase, let candidate else { throw NativeCodexTransportError.unexpectedResponse }
            switch continuation.yield(.completed(candidate)) {
            case .enqueued: phase = .completed
            case .dropped: throw NativeCodexTransportError.outputLimit
            case .terminated: throw NativeCodexTransportError.cancelled
            @unknown default: throw NativeCodexTransportError.cancelled
            }
            return nil
        }
        if let terminalError { continuation.finish(throwing: terminalError) }
        else { continuation.finish() }
    }
    func releaseAfterOwnedJoins() {
        lock.withLock { child = nil; producer = nil }
    }
}

/// One reservation on the existing account owner. It conveys no project grant,
/// exposes no credentials and never creates or copies a state directory.
final class NativeCodexAccountWorkspaceLease: Sendable {
    private let owner: NativeCodexAccountClient
    let id: UUID
    fileprivate init(owner: NativeCodexAccountClient, id: UUID) {
        self.owner = owner; self.id = id
    }
    func run<Result: Sendable>(child: any NativeCodexAccountWorkspaceOwning,
        operation: @escaping @Sendable (NativeCodexAccountLaunch) async throws -> Result) async throws -> Result {
        // Ownership transfers only after reservation and cancellation admission.
        // A rejected child remains the caller's responsibility and gets no launch.
        try await owner.runWorkspace(id: id, child: child, operation: operation)
    }
    func runForDelivery<Result: Sendable>(child: any NativeCodexAccountWorkspaceOwning,
        operation: @escaping @Sendable (NativeCodexAccountLaunch) async throws -> Result) async throws -> Result {
        try await owner.runWorkspace(id: id, child: child, deferCompletion: true, operation: operation)
    }
    /// Returning an unused reservation also consumes it. Abandonment is safe:
    /// the account remains retired until this explicit return or disconnect.
    func release() async throws { try await owner.releaseWorkspace(id: id) }
    func cancel() async { await owner.disconnectWorkspace(id: id) }

    static func issue(owner: NativeCodexAccountClient, id: UUID) -> Self {
        Self(owner: owner, id: id)
    }
}

/// Factory seam for lifecycle tests. Production always constructs a new pinned
/// account transport; it receives the original launch and the same lock object.
protocol NativeCodexAccountTransporting: AnyObject, Sendable {
    func textEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration,
        admission: NativeCodexAccountTextAdmission, dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error>
    func prepare(launch: NativeCodexAccountLaunch) async throws
    func events() async -> AsyncStream<NativeCodexAccountEvent>
    func request(_ request: NativeCodexProtocol.Request, timeout: Duration) async throws -> Data
    func textEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration, admission: NativeCodexAccountTextAdmission) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error>
    func cancelAndDrain() async -> Bool
    var cleanupState: NativeRuntimeCleanupState { get async }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState
}
extension NativeCodexAccountTransporting {
    func textEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration,
        admission: NativeCodexAccountTextAdmission, dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        guard admission.input == nil else { throw NativeCodexTransportError.capabilityNotAdmitted }
        return try await textEvents(model: model, reasoningEffort: reasoningEffort, transcript: transcript, timeout: timeout, admission: admission)
    }
    func textEvents(model: String, transcript: String, timeout: Duration, admission: NativeCodexAccountTextAdmission) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        try await textEvents(model: model, reasoningEffort: nil, transcript: transcript, timeout: timeout, admission: admission)
    }

    var cleanupState: NativeRuntimeCleanupState { get async { .ownershipUnknown } }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState {
        _ = await cancelAndDrain(); return .ownershipUnknown
    }
}

actor NativeCodexOwnedAccountTransport: NativeCodexAccountTransporting {
    private let client = NativeCodexAppServerClient(allowAccountOperations: true, allowTextOperations: true)
    func prepare(launch: NativeCodexAccountLaunch) async throws {
        try Task.checkCancellation()
        guard launch.chatGPTCredential == nil else { throw NativeCodexTransportError.invalidRequest }
        guard launch.lease.isHeld else { throw NativeCodexTransportError.cancelled }
        try launch.recheckExecutable()
        try await client.start(executable: URL(fileURLWithPath: "/usr/bin/sandbox-exec"),
            arguments: launch.arguments, directory: launch.directory, version: launch.version,
            environment: launch.environment, lifetime: launch.lease, vendorProgram: launch.program)
        try Task.checkCancellation()
        _ = try await client.request(.initialize)
    }
    func events() async -> AsyncStream<NativeCodexAccountEvent> { await client.accountEvents() }
    func request(_ request: NativeCodexProtocol.Request, timeout: Duration) async throws -> Data {
        try await client.request(request, timeout: timeout)
    }
    func textEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration, admission: NativeCodexAccountTextAdmission) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        try await client.textEvents(model: model, reasoningEffort: reasoningEffort, transcript: transcript, timeout: timeout,
                                    accountAdmission: admission, transportIdentity: ObjectIdentifier(self))
    }
    func textEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration,
        admission: NativeCodexAccountTextAdmission, dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        try await client.textEvents(model: model, reasoningEffort: reasoningEffort, transcript: transcript, timeout: timeout,
                                    accountAdmission: admission, transportIdentity: ObjectIdentifier(self), dispatchEvidence: dispatchEvidence)
    }
    var cleanupState: NativeRuntimeCleanupState {
        get async {
            let physical = await client.cleanupState
            if physical == .ownershipUnknown { return .ownershipUnknown }
            // The physical connection receipt alone does not include a text
            // owner still retained by this exact app-server client.
            let stopped = await client.isStopped
            return physical == .settled && stopped ? .settled : .pending
        }
    }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState {
        await client.cancel()
        return await cleanupState
    }
    func cancelAndDrain() async -> Bool { await cancelAndDrainState() == .settled }
}
