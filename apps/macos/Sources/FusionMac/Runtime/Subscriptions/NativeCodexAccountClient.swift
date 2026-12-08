import Foundation
import CoreFoundation

/// Fixed categories only: never retain or display the vendor's raw OAuth error.
enum NativeCodexLoginFailure: Equatable, Sendable {
    case tokenExchangeTransport, tokenExchangeRejected
    static func classify(_ value: String?) -> Self? {
        guard let value, value.utf8.count <= 16_384 else { return nil }
        let text = value.lowercased()
        if text.contains("error sending request") && text.contains("https://auth.openai.com/oauth/token") {
            return .tokenExchangeTransport
        }
        if text.contains("token exchange failed"), tokenHTTPStatus(in: text) != nil || text.contains("invalid_grant") {
            return .tokenExchangeRejected
        }
        return nil
    }
    static func tokenHTTPStatus(in text: String) -> Int? {
        guard text.utf8.count <= 16_384,
              let expression = try? NSRegularExpression(pattern: #"(?i)(?:status(?: code)?|HTTP(?:/[0-9.]+)?|token exchange failed:)[^0-9]{0,32}([45][0-9]{2})\b"#),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return Int(text[range])
    }
    var message: String {
        switch self {
        case .tokenExchangeTransport:
            "Codex could not securely reach the sign-in token service. Check your connection, then start a fresh sign-in."
        case .tokenExchangeRejected:
            "The sign-in token exchange was rejected. Start a fresh sign-in instead of reloading the previous callback."
        }
    }
}

enum NativeCodexAccountEvent: Equatable, Sendable {
    case loginCompleted(id: String, success: Bool, failure: NativeCodexLoginFailure? = nil)
    case accountChanged
    /// A pinned app-server acknowledges one ephemeral API-key handoff with no OAuth identity.
    /// This notification never makes the account ready or reaches the managed account stream.
    static func isEphemeralLoginCompletion(_ frame: Data) -> Bool {
        guard let outer = (try? JSONSerialization.jsonObject(with: frame)) as? [String: Any],
              outer["method"] as? String == "account/login/completed",
              let params = outer["params"] as? [String: Any],
              Set(params.keys).isSubset(of: ["loginId", "success", "error", "onboardingEntrypoint"]),
              params["loginId"] is NSNull, params["error"] is NSNull,
              params["onboardingEntrypoint"] == nil || params["onboardingEntrypoint"] is NSNull,
              let success = params["success"] as? NSNumber,
              CFGetTypeID(success) == CFBooleanGetTypeID() else { return false }
        return success.boolValue
    }

    static func decode(method: String, frame: Data) throws -> Self? {
        guard method.hasPrefix("account/") else { return nil }
        guard let outer = try JSONSerialization.jsonObject(with: frame) as? [String: Any],
              let params = outer["params"] as? [String: Any] else { throw NativeCodexTransportError.malformedFrame }
        if method == "account/updated" { return .accountChanged }
        guard method == "account/login/completed", let id = params["loginId"] as? String,
              UUID(uuidString: id) != nil, let rawSuccess = params["success"] as? NSNumber,
              CFGetTypeID(rawSuccess) == CFBooleanGetTypeID() else {
            throw NativeCodexTransportError.malformedFrame
        }
        guard params["error"] == nil || params["error"] is NSNull || params["error"] is String else {
            throw NativeCodexTransportError.malformedFrame
        }
        let failure = rawSuccess.boolValue ? nil : NativeCodexLoginFailure.classify(params["error"] as? String)
        return .loginCompleted(id: id, success: rawSuccess.boolValue, failure: failure)
    }
}

struct NativeCodexLoginChallenge: Sendable {
    let id: String
    let url: URL
    init(data: Data, acceptsAdditiveFields: Bool = false) throws {
        guard data.count <= 16_384,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              NativeCodexProtocol.allowsExtraKeys(Set(object.keys), known: ["type", "loginId", "authUrl"],
                  accepting: acceptsAdditiveFields, path: "account.login"),
              object["type"] as? String == "chatgpt",
              let id = object["loginId"] as? String, UUID(uuidString: id) != nil,
              let text = object["authUrl"] as? String, let url = Self.validatedURL(text) else {
            throw NativeCodexTransportError.malformedFrame
        }
        self.id = id; self.url = url
    }
    static func validatedURL(_ value: String) -> URL? {
        guard value.utf8.count <= 8192, !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let c = URLComponents(string: value), c.scheme == "https",
              ["auth.openai.com", "chatgpt.com"].contains(c.host ?? ""),
              c.user == nil, c.password == nil, c.port == nil || c.port == 443,
              c.fragment == nil, !c.path.contains("\\"), let url = c.url else { return nil }
        return url
    }
}

struct NativeCodexAccountSummary: Equatable, Sendable {
    /// Nil only when a separately verified connection does not report a plan.
    let plan: String?
    static func parse(_ data: Data) throws -> Self? {
        guard data.count <= 16_384, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NativeCodexTransportError.malformedFrame
        }
        guard let account = object["account"] as? [String: Any] else {
            if object["account"] == nil || object["account"] is NSNull { return nil }
            throw NativeCodexTransportError.malformedFrame
        }
        guard account["type"] as? String == "chatgpt", let plan = account["planType"] as? String,
              !plan.isEmpty, plan.utf8.count <= 64,
              plan.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "_" }) else {
            throw NativeCodexTransportError.malformedFrame
        }
        // Email/account IDs are intentionally not retained or shown.
        return Self(plan: plan)
    }
}

protocol NativeCodexAccountConnecting: Sendable {
    func preparedTextEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration,
        admission: NativeCodexPreparedNativeAdmission, dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> NativeCodexPreparedAccountRun
    func preparedWorkspaceEvents(model: String, reasoningEffort: String?, transcript: String, binding: NativeSubscriptionRunBinding,
        timeout: Duration, admission: NativeCodexPreparedNativeAdmission, dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> NativeCodexPreparedAccountRun
    var supportsWorkspaceReads: Bool { get }
    var supportsWorkspaceMutations: Bool { get }
    var supportsWorkspaceCommands: Bool { get }
    func prepare() async throws
    func events() async -> AsyncStream<NativeCodexAccountEvent>
    func readAccount() async throws -> NativeCodexAccountSummary?
    func login() async throws -> NativeCodexLoginChallenge
    func cancelLogin(id: String) async
    func markLoginTimedOut(id: String) async
    func models() async throws -> [NativeCodexModel]
    func textEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error>
    func workspaceReadEvents(model: String, reasoningEffort: String?, transcript: String, binding: NativeSubscriptionRunBinding,
        timeout: Duration) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error>
    func preparedTextEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration, admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun
    func preparedWorkspaceEvents(model: String, reasoningEffort: String?, transcript: String, binding: NativeSubscriptionRunBinding,
        timeout: Duration, admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun
    @discardableResult func disconnect() async -> Bool
    var cleanupState: NativeRuntimeCleanupState { get async }
    func disconnectState() async -> NativeRuntimeCleanupState
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState
}
extension NativeCodexAccountConnecting {
    func preparedTextEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration,
        admission: NativeCodexPreparedNativeAdmission, dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> NativeCodexPreparedAccountRun {
        try await preparedTextEvents(model: model, reasoningEffort: reasoningEffort, transcript: transcript,
                                     timeout: timeout, admission: admission)
    }
    func preparedWorkspaceEvents(model: String, reasoningEffort: String?, transcript: String, binding: NativeSubscriptionRunBinding,
        timeout: Duration, admission: NativeCodexPreparedNativeAdmission, dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> NativeCodexPreparedAccountRun {
        try await preparedWorkspaceEvents(model: model, reasoningEffort: reasoningEffort, transcript: transcript,
                                          binding: binding, timeout: timeout, admission: admission)
    }
    func markLoginTimedOut(id: String) async {}
    func textEvents(model: String, transcript: String, timeout: Duration) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        try await textEvents(model: model, reasoningEffort: nil, transcript: transcript, timeout: timeout)
    }
    func workspaceReadEvents(model: String, transcript: String, binding: NativeSubscriptionRunBinding,
        timeout: Duration) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        try await workspaceReadEvents(model: model, reasoningEffort: nil, transcript: transcript, binding: binding, timeout: timeout)
    }
    func preparedTextEvents(model: String, transcript: String, timeout: Duration, admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun {
        try await preparedTextEvents(model: model, reasoningEffort: nil, transcript: transcript, timeout: timeout, admission: admission)
    }
    func preparedWorkspaceEvents(model: String, transcript: String, binding: NativeSubscriptionRunBinding,
        timeout: Duration, admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun {
        try await preparedWorkspaceEvents(model: model, reasoningEffort: nil, transcript: transcript, binding: binding, timeout: timeout, admission: admission)
    }

    func preparedTextEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration, admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun {
        throw NativeCodexTransportError.capabilityNotAdmitted
    }
    func preparedWorkspaceEvents(model: String, reasoningEffort: String?, transcript: String, binding: NativeSubscriptionRunBinding,
        timeout: Duration, admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun {
        throw NativeCodexTransportError.capabilityNotAdmitted
    }
    var cleanupState: NativeRuntimeCleanupState { get async { .ownershipUnknown } }
    func disconnectState() async -> NativeRuntimeCleanupState {
        _ = await disconnect(); return .ownershipUnknown
    }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { .ownershipUnknown }
    var supportsWorkspaceReads: Bool { false }
    var supportsWorkspaceMutations: Bool { false }
    var supportsWorkspaceCommands: Bool { false }
    func textEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        throw NativeCodexTransportError.capabilityNotAdmitted
    }
    func workspaceReadEvents(model: String, reasoningEffort: String?, transcript: String, binding: NativeSubscriptionRunBinding,
        timeout: Duration) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        throw NativeCodexTransportError.capabilityNotAdmitted
    }
}

actor NativeCodexAccountClient: NativeCodexAccountConnecting {
    typealias TransportFactory = @Sendable () -> any NativeCodexAccountTransporting
    typealias WorkspaceFactory = @Sendable (NativeSubscriptionRunBinding, @escaping @Sendable () throws -> Void,
        @escaping @Sendable (String) throws -> Void) throws -> NativeCodexAccountWorkspaceOperation
    nonisolated let supportsWorkspaceReads = true
    nonisolated let supportsWorkspaceMutations: Bool
    nonisolated let supportsWorkspaceCommands: Bool
    private enum Phase { case idle, starting, ready, retiring, reserved(UUID), workspace(UUID), closed, failed }
    private struct Slot: Sendable {
        let id: UUID
        let transport: any NativeCodexAccountTransporting
        let preparation: Task<Void, Error>
        let preparationController: Task<Void, Never>
        let preparationSignal: AsyncStream<Void>.Continuation
    }
    private struct DrainAttempt: Sendable { let id = UUID(); let task: Task<NativeRuntimeCleanupState, Never> }
    private let launch: NativeCodexAccountLaunch
    private let makeTransport: TransportFactory
    private let makeWorkspace: WorkspaceFactory
    private let stream: AsyncStream<NativeCodexAccountEvent>
    private let continuation: AsyncStream<NativeCodexAccountEvent>.Continuation
    private var phase: Phase = .idle
    private var slot: Slot?
    private var listener: Task<Void, Never>?
    private var accountDrain: DrainAttempt?
    private var requestActive = false
    private var loginID: String?
    private var loginStarting = false
    private var earlyLoginCompletions = Set<String>()
    /// Mutable operation fields are accessed only on this account actor. Task
    /// closures retain the immutable admission and their exact captured roots.
    private final class TextOperation: @unchecked Sendable {
        let admission: NativeCodexAccountTextAdmission
        let slot: Slot
        let continuation: AsyncThrowingStream<NativeCodexTextEvent, Error>.Continuation
        var activation: Task<AsyncThrowingStream<NativeCodexTextEvent, Error>, Error>?
        var forwarder: Task<Void, Never>?
        var controller: Task<Void, Never>?
        var join: Task<Void, Never>?
        var candidate: String?
        var upstreamEnded = false
        var rootsJoined = false
        var preparedSettled = false
        var error: NativeCodexTransportError?
        init(slot: Slot, continuation: AsyncThrowingStream<NativeCodexTextEvent, Error>.Continuation,
             input: NativeSubscriptionAttachmentAdmission.CodexInput?) {
            self.slot = slot
            admission = NativeCodexAccountTextAdmission(slotID: slot.id,
                transportIdentity: ObjectIdentifier(slot.transport), input: input)
            self.continuation = continuation
        }
    }
    private var textOperation: TextOperation?
    private let textTaskDidReturnBody: @Sendable (NativeCodexAccountTextTaskRole) async -> Void
    private final class WorkspaceDeliveryOperation: @unchecked Sendable {
        let id: UUID
        let delivery: NativeCodexWorkspaceEventDelivery
        let child: any NativeCodexAccountWorkspaceOwning
        let binding: NativeSubscriptionRunBinding
        var producer: Task<Void, Never>?
        var controller: Task<Void, Never>?
        var observer: Task<Void, Never>?
        var childDrain: DrainAttempt?
        var resumedSlot: Slot?
        var resumedListener: Task<Void, Never>?
        var resumedDrain: DrainAttempt?
        var rootsJoined = false
        var preparedSettled = false
        init(id: UUID, delivery: NativeCodexWorkspaceEventDelivery, child: any NativeCodexAccountWorkspaceOwning,
             binding: NativeSubscriptionRunBinding) {
            self.id = id; self.delivery = delivery; self.child = child; self.binding = binding
        }
    }
    private var workspaceDelivery: WorkspaceDeliveryOperation?
    private let workspaceTaskDidReturnBody: @Sendable (NativeCodexWorkspaceDeliveryTaskRole) async -> Void
    private var workspaceChild: (any NativeCodexAccountWorkspaceOwning)?
    private var workspaceRunID: UUID?
    private var activeWorkspaceLeaseID: UUID?
    private var workspaceTask: Task<Void, Never>?
    private var cancelWorkspace: (@Sendable () -> Void)?
    private var workspaceDrain: DrainAttempt?
    private var workspaceCancellationController: Task<Void, Never>?
    private var workspaceCancellationSignal: AsyncStream<Void>.Continuation?
    private(set) var cleanupIncomplete = false
    private(set) var cleanupState: NativeRuntimeCleanupState = .pending
    private var disconnectAttempt: DrainAttempt?
    // Proof loss keeps the exact account/lease and its resources alive, including
    // after the last store reference is dropped. A successor cannot repair it.
    private var quarantine: NativeCodexAccountClient?
    @discardableResult private func recordPhysicalState(_ state: NativeRuntimeCleanupState) -> NativeRuntimeCleanupState {
        if state == .ownershipUnknown { cleanupState = .ownershipUnknown; quarantine = self }
        return cleanupState == .ownershipUnknown ? .ownershipUnknown : state
    }
    var isDisconnected: Bool { if case .closed = phase { return true }; return false }

    init(launch: NativeCodexAccountLaunch,
         transportFactory: @escaping TransportFactory = { NativeCodexOwnedAccountTransport() },
         workspaceCapability: NativeSubscriptionWorkspaceCapability = .reads,
         workspaceFactory: WorkspaceFactory? = nil,
         textTaskDidReturnBody: @escaping @Sendable (NativeCodexAccountTextTaskRole) async -> Void = { _ in },
         workspaceTaskDidReturnBody: @escaping @Sendable (NativeCodexWorkspaceDeliveryTaskRole) async -> Void = { _ in }) {
        self.textTaskDidReturnBody = textTaskDidReturnBody
        self.workspaceTaskDidReturnBody = workspaceTaskDidReturnBody
        self.launch = launch; makeTransport = transportFactory
        supportsWorkspaceMutations = workspaceCapability.allowsReviewedMutations
        supportsWorkspaceCommands = workspaceCapability.allowsReviewedCommands
        makeWorkspace = workspaceFactory ?? { binding, accepted, delta in
            try NativeCodexAccountWorkspaceOperation.production(binding: binding,
                workspaceCapability: workspaceCapability, onAccepted: accepted, onDelta: delta)
        }
        let pair = AsyncStream<NativeCodexAccountEvent>.makeStream(bufferingPolicy: .bufferingOldest(16))
        stream = pair.stream; continuation = pair.continuation
    }
    deinit {
        continuation.finish(); listener?.cancel()
        textOperation?.admission.cancel(); textOperation?.activation?.cancel(); textOperation?.forwarder?.cancel()
        slot?.preparation.cancel(); workspaceChild?.cancelAdmission(); cancelWorkspace?()
        workspaceDelivery?.delivery.cancel(); workspaceDelivery?.producer?.cancel()
        // Each child retains the original state lock until its drain completes.
        if let slot { Task { _ = try? await slot.preparation.value; _ = await slot.transport.cancelAndDrain() } }
        if let child = workspaceChild { Task { _ = await child.cancelAndDrain() } }
    }

    func prepare() async throws {
        guard case .idle = phase else { throw NativeCodexTransportError.busy }
        try await startAccount()
    }
    private func startAccount(workspaceID: UUID? = nil) async throws {
        guard slot == nil, workspaceChild == nil, textOperation == nil, !cleanupIncomplete else { throw NativeCodexTransportError.busy }
        guard launch.lease.isHeld else { throw NativeCodexTransportError.cancelled }
        try Task.checkCancellation()
        phase = .starting
        let transport = makeTransport(), id = UUID(), launch = launch
        let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let preparation = Task { try await transport.prepare(launch: launch) }
        let controller = Task { [weak self] in
            for await _ in signal.stream {
                await self?.beginPreparationCancellation(id: id)
                break
            }
        }
        slot = Slot(id: id, transport: transport, preparation: preparation,
                    preparationController: controller, preparationSignal: signal.continuation)
        listener = Task { [weak self] in
            for await event in await transport.events() { await self?.received(event, id: id) }
            await self?.ended(id: id)
        }
        if let workspaceID, let operation = workspaceDelivery, operation.id == workspaceID {
            operation.resumedSlot = slot; operation.resumedListener = listener
        }
        do {
            try await withTaskCancellationHandler { try await preparation.value }
                onCancel: { preparation.cancel(); signal.continuation.yield(()); signal.continuation.finish() }
            signal.continuation.finish()
            await controller.value
            guard slot?.id == id, case .starting = phase else { throw NativeCodexTransportError.cancelled }
            try Task.checkCancellation()
            // A resumed account remains private until the exact outside caller
            // claims completion. No successor request can enter this interval.
            phase = workspaceID == nil ? .ready : .retiring
        } catch {
            signal.continuation.finish(); controller.cancel()
            if case .starting = phase { phase = .failed; continuation.finish() }
            _ = await drainAccount()
            throw error
        }
    }
    private func beginPreparationCancellation(id: UUID) {
        guard slot?.id == id else { return }
        phase = .closed; continuation.finish()
        _ = startAccountDrain()
    }
    func events() async -> AsyncStream<NativeCodexAccountEvent> { stream }
    private func received(_ event: NativeCodexAccountEvent, id: UUID) {
        guard slot?.id == id, case .ready = phase else { return }
        if case .loginCompleted(let id, _, _) = event {
            if loginID == id { loginID = nil }
            else if loginStarting {
                guard earlyLoginCompletions.count < 16 else {
                    if let operation = textOperation { failText(operation, error: NativeCodexTransportError.outputLimit) }
                    else {
                        phase = .failed; continuation.finish()
                        Task { _ = await self.drainAccount() }
                    }
                    return
                }
                earlyLoginCompletions.insert(id)
            }
        }
        if case .dropped = continuation.yield(event) {
            // A stalled observer cannot silently lose account lifecycle changes.
            if let operation = textOperation { failText(operation, error: NativeCodexTransportError.outputLimit) }
            else {
                phase = .failed; continuation.finish()
                Task { _ = await self.drainAccount() }
            }
        }
    }
    private func ended(id: UUID) {
        guard slot?.id == id else { return }
        switch phase {
        case .starting, .ready:
            if let operation = workspaceDelivery, operation.resumedSlot?.id == id {
                operation.delivery.fail(NativeCodexTransportError.childExited)
                beginWorkspaceDeliveryCancellation(operation, closeAccount: true)
                return
            }
            // Seal the exact activation before a delayed transport call can start.
            if let operation = textOperation { failText(operation, error: NativeCodexTransportError.childExited) }
            else {
                phase = .failed; continuation.finish()
                Task { _ = await self.drainAccount() }
            }
        case .retiring:
            // The resumed slot is live but intentionally not public until the
            // outside completion claim. Its failure must still reject that claim.
            guard activeWorkspaceLeaseID != nil else { return }
            if let operation = workspaceDelivery, operation.resumedSlot?.id == id {
                operation.delivery.fail(NativeCodexTransportError.childExited)
                beginWorkspaceDeliveryCancellation(operation, closeAccount: true)
            } else {
                phase = .failed; continuation.finish(); _ = startAccountDrain()
            }
        default: break // retirement/disconnect deliberately finishes the old stream
        }
    }
    private func request(_ request: NativeCodexProtocol.Request, timeout: Duration = .seconds(10)) async throws -> Data {
        guard case .ready = phase, let slot else { throw NativeCodexTransportError.notStarted }
        guard !requestActive, textOperation == nil else { throw NativeCodexTransportError.busy }
        requestActive = true
        defer { requestActive = false }
        let result = try await slot.transport.request(request, timeout: timeout)
        guard self.slot?.id == slot.id, case .ready = phase else { throw NativeCodexTransportError.cancelled }
        return result
    }
    func readAccount() async throws -> NativeCodexAccountSummary? {
        try NativeCodexAccountSummary.parse(await request(.accountRead))
    }
    func login() async throws -> NativeCodexLoginChallenge {
        guard loginID == nil, !loginStarting else { throw NativeCodexTransportError.busy }
        loginStarting = true
        defer { loginStarting = false; earlyLoginCompletions.removeAll() }
        let challenge = try NativeCodexLoginChallenge(data: await request(.loginChatGPT),
                                                      acceptsAdditiveFields: launch.program != nil)
        loginID = earlyLoginCompletions.contains(challenge.id) ? nil : challenge.id
        return challenge
    }
    func cancelLogin(id: String) async {
        guard loginID == id else { return }
        if (try? await request(.cancelLogin(loginID: id), timeout: .seconds(2))) != nil { loginID = nil }
    }
    func models() async throws -> [NativeCodexModel] {
        guard case .ready = phase, let slot else { throw NativeCodexTransportError.notStarted }
        guard !requestActive, textOperation == nil else { throw NativeCodexTransportError.busy }
        requestActive = true
        defer { requestActive = false }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        return try await NativeCodexModel.loadCatalog { cursor in
            try await self.modelPage(cursor: cursor, slotID: slot.id, deadline: deadline)
        }
    }
    private func modelPage(cursor: String?, slotID: UUID, deadline: ContinuousClock.Instant) async throws -> Data {
        try Task.checkCancellation()
        guard case .ready = phase, let slot, slot.id == slotID else { throw NativeCodexTransportError.cancelled }
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { throw NativeCodexTransportError.timedOut }
        let result = try await slot.transport.request(.models(cursor: cursor), timeout: remaining)
        guard self.slot?.id == slotID, case .ready = phase else { throw NativeCodexTransportError.cancelled }
        guard ContinuousClock.now < deadline else { throw NativeCodexTransportError.timedOut }
        return result
    }
    func textEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        try await beginTextEvents(model: model, reasoningEffort: reasoningEffort, transcript: transcript, timeout: timeout).0
    }
    func preparedTextEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration, admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun {
        try await preparedTextEvents(model: model, reasoningEffort: reasoningEffort, transcript: transcript,
                                     timeout: timeout, admission: admission, dispatchEvidence: nil)
    }
    func preparedTextEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration,
        admission: NativeCodexPreparedNativeAdmission, dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> NativeCodexPreparedAccountRun {
        let activation = Task {
            try admission.check()
            return try await beginTextEvents(model: model, reasoningEffort: reasoningEffort, transcript: transcript, timeout: timeout, preparedAdmission: admission, dispatchEvidence: dispatchEvidence)
        }
        admission.install(.activation) { activation.cancel() }
        let (events, operation) = try await activation.value
        let joined = operation.join
        return NativeCodexPreparedAccountRun(events: events, waitForSettlement: { [self, operation, joined] in
            await joined?.value
            return await preparedTextState(operation)
        })
    }
    private func preparedTextState(_ operation: TextOperation) -> NativeRuntimeCleanupState {
        if operation.preparedSettled { return .settled }
        return cleanupState == .ownershipUnknown ? .ownershipUnknown : .pending
    }
    private func beginTextEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration,
        preparedAdmission: NativeCodexPreparedNativeAdmission? = nil, dispatchEvidence: NativeSubscriptionDispatchRecord? = nil) async throws
        -> (AsyncThrowingStream<NativeCodexTextEvent, Error>, TextOperation) {
        guard case .ready = phase, let slot else { throw NativeCodexTransportError.notStarted }
        guard !requestActive, textOperation == nil, loginID == nil, !loginStarting else { throw NativeCodexTransportError.busy }
        guard reasoningEffort.map(NativeModelReasoningEffort.isValid) ?? true,
              timeout >= .seconds(1), timeout <= .seconds(120),
              transcript.utf8.count <= 128 * 1024 else { throw NativeCodexTransportError.invalidRequest }
        try Task.checkCancellation()
        let pair = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(4096))
        let operation = TextOperation(slot: slot, continuation: pair.continuation, input: preparedAdmission?.input)
        let hook = textTaskDidReturnBody
        textOperation = operation
        let admission = operation.admission
        preparedAdmission?.install(.operation) { admission.cancel() }
        operation.continuation.onTermination = { reason in
            if case .cancelled = reason { admission.cancel() }
        }
        // All three roots are installed before this reservation turn suspends.
        let activation = Task { [self] in
            do {
                let upstream = try await activateText(operation, model: model, reasoningEffort: reasoningEffort, transcript: transcript, timeout: timeout, dispatchEvidence: dispatchEvidence)
                await hook(.activation)
                return upstream
            } catch {
                failText(operation, error: error)
                await hook(.activation)
                throw admission.failure ?? (error as? NativeCodexTransportError ?? .cancelled)
            }
        }
        operation.activation = activation
        let forwarder = Task { [self] in
            do {
                let upstream = try await activation.value
                for try await event in upstream { try forwardText(event, operation: operation) }
                guard textCurrent(operation), admission.isOpen else { throw admission.failure ?? .cancelled }
                operation.upstreamEnded = true
            } catch { failText(operation, error: error) }
            await hook(.forwarder)
        }
        operation.forwarder = forwarder
        let controller = Task { [self] in
            for await signal in admission.signals {
                switch signal {
                case .cancelled: failText(operation, error: NativeCodexTransportError.cancelled, userCancelled: true)
                case .failed(let error): failText(operation, error: error)
                }
                break
            }
            await hook(.controller)
        }
        operation.controller = controller
        operation.join = Task { [self] in
            _ = await activation.result
            await forwarder.value
            admission.finishController()
            await controller.value
            await textRootsJoined(operation)
        }
        return try await withTaskCancellationHandler {
            _ = try await activation.value
            guard self.slot?.id == slot.id, case .ready = phase,
                  admission.isOpen || admission.isPublished else {
                throw admission.failure ?? NativeCodexTransportError.cancelled
            }
            return (pair.stream, operation)
        } onCancel: { admission.cancel() }
    }
    private func activateText(_ operation: TextOperation, model: String, reasoningEffort: String?, transcript: String,
                              timeout: Duration, dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        guard textCurrent(operation), operation.admission.isOpen else { throw NativeCodexTransportError.cancelled }
        let upstream = try await operation.slot.transport.textEvents(model: model, reasoningEffort: reasoningEffort, transcript: transcript,
            timeout: timeout, admission: operation.admission, dispatchEvidence: dispatchEvidence)
        guard textCurrent(operation), operation.admission.isOpen else {
            throw operation.admission.failure ?? NativeCodexTransportError.cancelled
        }
        guard operation.admission.hasNativeAttachment else { throw NativeCodexTransportError.capabilityNotAdmitted }
        return upstream
    }
    private func textCurrent(_ operation: TextOperation) -> Bool {
        guard case .ready = phase else { return false }
        return textOperation === operation && slot?.id == operation.slot.id
    }
    private func forwardText(_ event: NativeCodexTextEvent, operation: TextOperation) throws {
        guard textCurrent(operation), operation.admission.isOpen else {
            throw operation.admission.failure ?? NativeCodexTransportError.cancelled
        }
        switch event {
        case .completed(let text): operation.candidate = text
        default:
            if case .dropped = operation.continuation.yield(event) { throw NativeCodexTransportError.outputLimit }
        }
    }
    /// Only initiates the captured drain. Included roots never await the observer
    /// or a releasing account drain that requires their own return.
    private func failText(_ operation: TextOperation, error: Error, userCancelled: Bool = false) {
        guard textOperation === operation else { return }
        let proposedFailure = error as? NativeCodexTransportError ?? .cancelled
        if userCancelled { operation.admission.cancel() }
        else { operation.admission.fail(proposedFailure) }
        // Seal before reading: a nonisolated cancellation may win concurrently
        // with this reporter. Always publish the latch's first cause.
        let failure = operation.admission.failure ?? operation.error ?? proposedFailure
        operation.error = failure
        // The first shared cause decides the state, regardless of which root
        // reports it first after suspension.
        if case .ready = phase { phase = operation.admission.isCancelled ? .closed : .failed }
        continuation.finish()
        operation.activation?.cancel(); operation.forwarder?.cancel()
        operation.continuation.finish(throwing: failure)
        _ = startAccountDrain()
    }
    private func textRootsJoined(_ operation: TextOperation) async {
        guard textOperation === operation else { return }
        operation.rootsJoined = true
        if textCurrent(operation), operation.error == nil, operation.upstreamEnded,
           operation.admission.claimPublication() {
            guard operation.admission.releaseNativeAfterJoins() else { cleanupIncomplete = true; return }
            operation.preparedSettled = true
            textOperation = nil
            if let text = operation.candidate { operation.continuation.yield(.completed(text)) }
            operation.continuation.finish()
            return
        }
        // Cancellation can win after the controller has finished. The observer
        // still owns that exact account and initiates its failure/drain here.
        failText(operation, error: operation.admission.failure ?? operation.error ?? NativeCodexTransportError.cancelled)
        _ = await finishFailedText(operation)
    }
    private func finishFailedText(_ operation: TextOperation) async -> Bool {
        guard textOperation === operation, operation.rootsJoined else { return false }
        let drain = startAccountDrain()
        let state = recordPhysicalState(await drain?.task.value ?? (slot == nil ? .settled : .pending))
        let stopped = state == .settled
        guard textOperation === operation else { return textOperation == nil }
        if !stopped {
            // A completed pending attempt is not a permanent cleanup result.
            // Keep the original slot/operation, allowing a later explicit drain
            // to retry that same transport rather than allocating a successor.
            if state == .pending, let drain, accountDrain?.id == drain.id { accountDrain = nil }
            cleanupIncomplete = true
            return false
        }
        guard stopped, operation.admission.nativeRootsReturnedAfterActivation,
              operation.admission.releaseNativeAfterJoins() else { cleanupIncomplete = true; return false }
        textOperation = nil
        let accountStopped = await drainAccount()
        // Stream-consumer cancellation has no external disconnect caller. The
        // outside observer releases its original launch only after the same
        // complete ownership predicate used by explicit disconnect.
        if operation.admission.isCancelled, accountStopped, textOperation == nil,
           slot == nil, workspaceChild == nil {
            launch.lease.releaseAfterOwnedDrain()
        }
        return accountStopped
    }

    func workspaceReadEvents(model: String, reasoningEffort: String?, transcript: String, binding: NativeSubscriptionRunBinding,
        timeout: Duration) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        try await beginWorkspaceEvents(model: model, reasoningEffort: reasoningEffort, transcript: transcript, binding: binding, timeout: timeout).0
    }
    func preparedWorkspaceEvents(model: String, reasoningEffort: String?, transcript: String, binding: NativeSubscriptionRunBinding,
        timeout: Duration, admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun {
        try await preparedWorkspaceEvents(model: model, reasoningEffort: reasoningEffort, transcript: transcript,
                                          binding: binding, timeout: timeout, admission: admission, dispatchEvidence: nil)
    }
    func preparedWorkspaceEvents(model: String, reasoningEffort: String?, transcript: String, binding: NativeSubscriptionRunBinding,
        timeout: Duration, admission: NativeCodexPreparedNativeAdmission, dispatchEvidence: NativeSubscriptionDispatchRecord?) async throws -> NativeCodexPreparedAccountRun {
        let activation = Task {
            try admission.check()
            return try await beginWorkspaceEvents(model: model, reasoningEffort: reasoningEffort, transcript: transcript, binding: binding,
                timeout: timeout, preparedAdmission: admission, dispatchEvidence: dispatchEvidence)
        }
        admission.install(.activation) { activation.cancel() }
        let (events, operation) = try await activation.value
        let joined = operation.observer
        return NativeCodexPreparedAccountRun(events: events, waitForSettlement: { [self, operation, joined] in
            await joined?.value
            return await preparedWorkspaceState(operation)
        })
    }
    private func preparedWorkspaceState(_ operation: WorkspaceDeliveryOperation) -> NativeRuntimeCleanupState {
        if operation.preparedSettled { return .settled }
        return cleanupState == .ownershipUnknown ? .ownershipUnknown : .pending
    }
    private func beginWorkspaceEvents(model: String, reasoningEffort: String?, transcript: String, binding: NativeSubscriptionRunBinding,
        timeout: Duration, preparedAdmission: NativeCodexPreparedNativeAdmission? = nil, dispatchEvidence: NativeSubscriptionDispatchRecord? = nil) async throws -> (AsyncThrowingStream<NativeCodexTextEvent, Error>, WorkspaceDeliveryOperation) {
        guard reasoningEffort.map(NativeModelReasoningEffort.isValid) ?? true,
              timeout >= .seconds(1), timeout <= .seconds(120), !transcript.isEmpty,
              transcript.utf8.count <= 128 * 1024 else { throw NativeCodexTransportError.invalidRequest }
        try Task.checkCancellation()
        guard await binding.isCurrent() else { throw NativeCodexTransportError.cancelled }
        let lease = try await acquireWorkspaceLease()
        let pair = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(4096))
        let delivery = NativeCodexWorkspaceEventDelivery(pair.continuation)
        let workspace: NativeCodexAccountWorkspaceOperation
        do {
            try Task.checkCancellation()
            workspace = try makeWorkspace(binding, { try delivery.emit(.accepted) }, { try delivery.emit(.delta($0)) })
        } catch {
            delivery.finishUnstarted(error)
            try await lease.release()
            throw error
        }
        let operation = WorkspaceDeliveryOperation(id: lease.id, delivery: delivery, child: workspace.child, binding: binding)
        workspaceDelivery = operation
        preparedAdmission?.install(.operation) { delivery.cancel() }
        delivery.install(child: workspace.child)
        pair.continuation.onTermination = { reason in
            if case .cancelled = reason { delivery.cancel() }
        }
        let hook = workspaceTaskDidReturnBody
        let controller = Task { [self] in
            for await _ in delivery.cancellations {
                beginWorkspaceDeliveryCancellation(operation)
                if delivery.isCancelled { break }
            }
            await hook(.cancellation)
        }
        operation.controller = controller
        let producer = Task {
            do {
                let text = try await lease.runForDelivery(child: workspace.child) { launch in
                    try await workspace.run(launch, model, reasoningEffort, transcript, timeout,
                                            dispatchEvidence: dispatchEvidence, input: preparedAdmission?.input)
                }
                try Task.checkCancellation()
                guard await binding.isCurrent() else { throw NativeCodexTransportError.cancelled }
                try delivery.recordCandidate(text)
            } catch { delivery.fail(error) }
            await hook(.producer)
        }
        operation.producer = producer
        delivery.install(producer: producer)
        operation.observer = Task { [self] in
            await producer.value
            await workspaceDeliveryProducerJoined(operation)
        }
        // Installation is synchronous. Cancellation which already won while the
        // caller was acquiring its reservation still stops these exact roots.
        if Task.isCancelled { delivery.cancel() }
        return (pair.stream, operation)
    }

    /// This controller path never joins producer/observer: producer may be
    /// suspended inside runWorkspace or a lower drain entered from there.
    private func beginWorkspaceDeliveryCancellation(_ operation: WorkspaceDeliveryOperation, closeAccount: Bool = false) {
        guard workspaceDelivery === operation else { return }
        // A delayed failure signal may run after recovery preparation begins.
        // Only explicit cancellation or a caller-classified fatal boundary closes
        // the account; transient actor phase is not the recovery decision.
        let closesAccount = closeAccount || operation.delivery.isCancelled
        if closesAccount {
            operation.delivery.cancel()
            phase = .closed; continuation.finish()
        }
        operation.child.cancelAdmission(); operation.producer?.cancel()
        _ = startDeliveryChildDrain(operation)
        if closesAccount { _ = startDeliveryAccountDrain(operation) }
    }
    private func startDeliveryChildDrain(_ operation: WorkspaceDeliveryOperation) -> DrainAttempt {
        if let attempt = operation.childDrain { return attempt }
        if workspaceRunID == operation.id, let attempt = startWorkspaceDrain() {
            operation.childDrain = attempt
            return attempt
        }
        let child = operation.child
        child.cancelAdmission()
        let attempt = DrainAttempt(task: Task { await child.cancelAndDrainState() })
        operation.childDrain = attempt
        return attempt
    }
    private func startDeliveryAccountDrain(_ operation: WorkspaceDeliveryOperation) -> DrainAttempt? {
        if let attempt = operation.resumedDrain { return attempt }
        guard let original = operation.resumedSlot else { return nil }
        let attempt: DrainAttempt
        if slot?.id == original.id, let current = startAccountDrain() { attempt = current }
        else { attempt = Self.makeAccountDrain(slot: original, listener: operation.resumedListener) }
        operation.resumedDrain = attempt
        return attempt
    }
    private func workspaceDeliveryProducerJoined(_ operation: WorkspaceDeliveryOperation) async {
        guard workspaceDelivery === operation else { return }
        if !operation.delivery.isCancelled, case .retiring = phase {
            do {
                // runForDelivery already joined the exact workspace receipt;
                // retain its original task rather than infer cleanup from text.
                guard let attempt = operation.childDrain, recordPhysicalState(await attempt.task.value) == .settled else {
                    throw NativeCodexTransportError.childExited
                }
                try await completeWorkspace(id: operation.id, delivery: operation)
                return
            } catch { operation.delivery.fail(error) }
        }
        beginWorkspaceDeliveryCancellation(operation, closeAccount: true)
        operation.delivery.finishCancellationSignal()
        await operation.controller?.value
        operation.rootsJoined = true
        _ = await finishFailedWorkspaceDelivery(operation)
    }
    /// Lower retirement only; safe for the outside observer to await. Explicit
    /// disconnect joins the observer separately before calling this for retry.
    private func finishFailedWorkspaceDelivery(_ operation: WorkspaceDeliveryOperation) async -> Bool {
        guard workspaceDelivery === operation else { return workspaceDelivery == nil }
        guard operation.rootsJoined else { return false }
        let childAttempt = startDeliveryChildDrain(operation)
        let accountAttempt = startDeliveryAccountDrain(operation)
        let childState = recordPhysicalState(await childAttempt.task.value)
        let accountState = recordPhysicalState(await accountAttempt?.task.value ?? (operation.resumedSlot == nil ? .settled : .pending))
        let childStopped = childState == .settled, accountStopped = accountState == .settled
        guard workspaceDelivery === operation else { return workspaceDelivery == nil }
        if childState == .pending, operation.childDrain?.id == childAttempt.id {
            operation.childDrain = nil
            if workspaceDrain?.id == childAttempt.id { workspaceDrain = nil }
        }
        if accountState == .pending, let accountAttempt, operation.resumedDrain?.id == accountAttempt.id {
            operation.resumedDrain = nil
            if accountDrain?.id == accountAttempt.id { accountDrain = nil }
        }
        guard childStopped, accountStopped else { cleanupIncomplete = true; return false }
        if workspaceRunID == operation.id {
            workspaceChild = nil; workspaceRunID = nil; workspaceTask = nil; cancelWorkspace = nil; workspaceDrain = nil
            workspaceCancellationSignal = nil; workspaceCancellationController = nil
        }
        if let original = operation.resumedSlot, slot?.id == original.id {
            slot = nil; listener = nil; accountDrain = nil
        }
        operation.delivery.releaseAfterOwnedJoins()
        workspaceDelivery = nil
        if activeWorkspaceLeaseID == operation.id { activeWorkspaceLeaseID = nil }
        cleanupIncomplete = false
        // This operation has closed the account. No other slot or reservation
        // can replace its original resources before the exact predicate holds.
        if slot == nil, workspaceChild == nil, textOperation == nil {
            launch.lease.releaseAfterOwnedDrain()
        }
        return true
    }

    /// Retire the exact account listener/process before granting one workspace
    /// launch. Ordinary account/text operations remain closed until it returns.
    func acquireWorkspaceLease() async throws -> NativeCodexAccountWorkspaceLease {
        guard case .ready = phase, !requestActive, textOperation == nil, workspaceDelivery == nil, loginID == nil, !loginStarting else { throw NativeCodexTransportError.busy }
        try Task.checkCancellation()
        phase = .retiring
        let stopped = await drainAccount()
        guard case .retiring = phase else { throw NativeCodexTransportError.cancelled }
        guard stopped else { phase = .failed; continuation.finish(); throw NativeCodexTransportError.childExited }
        if Task.isCancelled { phase = .closed; continuation.finish(); throw NativeCodexTransportError.cancelled }
        let id = UUID(); phase = .reserved(id); activeWorkspaceLeaseID = id
        return .issue(owner: self, id: id)
    }
    func releaseWorkspace(id: UUID) async throws {
        guard case .reserved(let expected) = phase, expected == id else { throw NativeCodexTransportError.cancelled }
        phase = .retiring
        try await completeWorkspace(id: id)
    }
    func runWorkspace<Result: Sendable>(id: UUID, child: any NativeCodexAccountWorkspaceOwning,
        deferCompletion: Bool = false,
        operation: @escaping @Sendable (NativeCodexAccountLaunch) async throws -> Result) async throws -> Result {
        guard case .reserved(let expected) = phase, expected == id else { throw NativeCodexTransportError.cancelled }
        if Task.isCancelled { phase = .closed; continuation.finish(); throw NativeCodexTransportError.cancelled }
        if deferCompletion {
            guard workspaceDelivery?.id == id else { throw NativeCodexTransportError.cancelled }
        }
        phase = .workspace(id); workspaceChild = child; workspaceRunID = id
        let launch = launch
        let task = Task { try Task.checkCancellation(); return try await operation(launch) }
        cancelWorkspace = { task.cancel() }
        workspaceTask = Task { _ = await task.result }
        // Delivery's preinstalled controller owns its cancellation. A direct
        // caller performs final disconnect after its lower workspace task joins.
        let delivery = workspaceDelivery?.id == id ? workspaceDelivery?.delivery : nil
        let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        if delivery == nil {
            workspaceCancellationSignal = signal.continuation
            workspaceCancellationController = Task { [weak self] in
                for await _ in signal.stream {
                    await self?.beginDirectWorkspaceCancellation(id: id)
                    break
                }
            }
        }
        let result = await withTaskCancellationHandler { await task.result } onCancel: {
            child.cancelAdmission(); task.cancel()
            if let delivery { delivery.cancel() }
            else { signal.continuation.yield(()); signal.continuation.finish() }
        }
        let successful: Bool
        if case .success = result { successful = true } else { successful = false }
        let stopped = await drainWorkspace(graceful: successful)
        if delivery == nil, Task.isCancelled {
            _ = await disconnect()
            throw NativeCodexTransportError.cancelled
        }
        guard case .workspace(let expected) = phase, expected == id else { throw NativeCodexTransportError.cancelled }
        guard stopped else { phase = .failed; continuation.finish(); throw NativeCodexTransportError.childExited }
        if Task.isCancelled {
            phase = .closed; continuation.finish()
            if delivery == nil { _ = await disconnect() }
            throw NativeCodexTransportError.cancelled
        }
        phase = .retiring
        if !deferCompletion {
            do { try await completeWorkspace(id: id) }
            catch {
                if Task.isCancelled { _ = await disconnect() }
                throw error
            }
        }
        return try result.get()
    }
    private func beginDirectWorkspaceCancellation(id: UUID) {
        guard workspaceRunID == id, workspaceDelivery == nil else { return }
        phase = .closed; continuation.finish()
        _ = startWorkspaceDrain()
    }
    private func completeWorkspace(id: UUID, delivery operation: WorkspaceDeliveryOperation? = nil) async throws {
        guard activeWorkspaceLeaseID == id, case .retiring = phase else { throw NativeCodexTransportError.cancelled }
        if let operation {
            guard workspaceDelivery === operation, operation.id == id else { throw NativeCodexTransportError.cancelled }
            guard !operation.delivery.isCancelled else { throw NativeCodexTransportError.cancelled }
        }
        try await resumeAccount(workspaceID: id)
        guard activeWorkspaceLeaseID == id, case .retiring = phase else { throw NativeCodexTransportError.cancelled }
        let resumedID = slot?.id
        if let operation {
            guard workspaceDelivery === operation, operation.resumedSlot?.id == resumedID else { throw NativeCodexTransportError.cancelled }
            // Keep the controller live across currentness suspension. After its
            // return only synchronous identity/fence/terminal claims remain.
            let current = await operation.binding.isCurrent()
            guard workspaceDelivery === operation, activeWorkspaceLeaseID == id,
                  case .retiring = phase, slot?.id == resumedID else { throw NativeCodexTransportError.cancelled }
            if !current { operation.delivery.fail(NativeCodexTransportError.cancelled) }
            operation.delivery.finishCancellationSignal()
            await operation.controller?.value
            operation.rootsJoined = true
            guard workspaceDelivery === operation, activeWorkspaceLeaseID == id,
                  case .retiring = phase, slot?.id == resumedID else { throw NativeCodexTransportError.cancelled }
            if !operation.binding.workspace.publicationFence.authorize(grantID: operation.binding.workspace.configuration.grantId) {
                operation.delivery.fail(NativeCodexTransportError.cancelled)
            }
            try operation.delivery.claimTerminalAfterJoins()
            operation.delivery.releaseAfterOwnedJoins()
            operation.preparedSettled = true
            workspaceDelivery = nil
        } else { try Task.checkCancellation() }
        // No suspension or callback between exact successful claim and admission.
        phase = .ready; activeWorkspaceLeaseID = nil
    }
    private func resumeAccount(workspaceID: UUID) async throws {
        do { try await startAccount(workspaceID: workspaceID) }
        catch {
            if case .retiring = phase { phase = .closed; continuation.finish() }
            throw error
        }
    }
    /// Captures original connection/listener without releasing either slot or
    /// launch lease. Safe to initiate from an included text/controller root.
    private func startAccountDrain() -> DrainAttempt? {
        guard let slot else { return nil }
        if let accountDrain { return accountDrain }
        let drain = Self.makeAccountDrain(slot: slot, listener: listener)
        accountDrain = drain
        if let operation = workspaceDelivery, operation.resumedSlot?.id == slot.id {
            operation.resumedDrain = drain
        }
        return drain
    }
    private nonisolated static func makeAccountDrain(slot: Slot, listener: Task<Void, Never>?) -> DrainAttempt {
        slot.preparation.cancel(); slot.preparationSignal.finish(); slot.preparationController.cancel()
        // A preparation may return only after its transport is physically closed.
        // Start that exact downstream operation before joining preparation roots.
        let downstream = Task { await slot.transport.cancelAndDrainState() }
        return DrainAttempt(task: Task {
            _ = await slot.preparation.result
            await slot.preparationController.value
            let stopped = await downstream.value
            listener?.cancel(); await listener?.value
            return stopped
        })
    }
    private func drainAccount() async -> Bool {
        guard let slot, let drain = startAccountDrain() else { return textOperation == nil }
        let state = recordPhysicalState(await drain.task.value)
        let stopped = state == .settled
        guard self.slot?.id == slot.id, accountDrain?.id == drain.id else { return stopped && textOperation == nil }
        // Native drain alone cannot clear an account whose wrapper roots remain.
        guard textOperation == nil else { cleanupIncomplete = true; return false }
        if state != .ownershipUnknown { accountDrain = nil }
        cleanupIncomplete = !stopped
        if stopped { listener = nil; self.slot = nil }
        return stopped
    }
    private func startWorkspaceDrain(graceful: Bool = false) -> DrainAttempt? {
        guard let child = workspaceChild, let id = workspaceRunID else { return nil }
        if !graceful { child.cancelAdmission(); cancelWorkspace?() }
        if let workspaceDrain { return workspaceDrain }
        let task = workspaceTask, controller = workspaceCancellationController
        workspaceCancellationSignal?.finish()
        if !graceful { controller?.cancel() }
        let drain = DrainAttempt(task: Task {
            let stopped = graceful ? await child.finishAndDrainState() : await child.cancelAndDrainState()
            await task?.value
            await controller?.value
            return stopped
        })
        workspaceDrain = drain
        if let operation = workspaceDelivery, operation.id == id { operation.childDrain = drain }
        return drain
    }
    private func drainWorkspace(graceful: Bool = false) async -> Bool {
        guard let id = workspaceRunID, let drain = startWorkspaceDrain(graceful: graceful) else { return true }
        let state = recordPhysicalState(await drain.task.value)
        let stopped = state == .settled
        guard workspaceRunID == id, workspaceDrain?.id == drain.id else { return stopped }
        if state != .ownershipUnknown { workspaceDrain = nil }
        cleanupIncomplete = !stopped
        if stopped { workspaceChild = nil; workspaceRunID = nil; workspaceTask = nil; cancelWorkspace = nil; workspaceDrain = nil
            workspaceCancellationSignal = nil; workspaceCancellationController = nil }
        return stopped
    }
    @discardableResult func disconnect() async -> Bool { await disconnectState() == .settled }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState {
        _ = beginDisconnect()
        return cleanupState
    }
    func disconnectState() async -> NativeRuntimeCleanupState {
        let attempt = beginDisconnect()
        let state = await attempt.task.value
        return finishDisconnectAttempt(attempt.id, state: state)
    }
    private func beginDisconnect() -> DrainAttempt {
        if let disconnectAttempt { return disconnectAttempt }
        // Seal admission before scheduling the outside observer. This account
        // cannot acquire a successor slot while the retained attempt is queued.
        phase = .closed; continuation.finish()
        workspaceDelivery?.delivery.cancel()
        workspaceChild?.cancelAdmission(); cancelWorkspace?()
        textOperation?.admission.cancel()
        let attempt = DrainAttempt(task: Task { [self] in
            let stopped = await performDisconnect()
            return recordPhysicalState(stopped ? .settled : .pending)
        })
        disconnectAttempt = attempt
        Task { [self] in
            let state = await attempt.task.value
            _ = finishDisconnectAttempt(attempt.id, state: state)
        }
        return attempt
    }
    private func finishDisconnectAttempt(_ id: UUID, state: NativeRuntimeCleanupState) -> NativeRuntimeCleanupState {
        let state = recordPhysicalState(state)
        guard disconnectAttempt?.id == id else { return cleanupState }
        cleanupState = state
        // Only a completed pending attempt retries original retained resources.
        if state == .pending { disconnectAttempt = nil }
        return state
    }
    private func performDisconnect() async -> Bool {
        let originalDelivery = workspaceDelivery
        phase = .closed; if originalDelivery == nil { activeWorkspaceLeaseID = nil }; continuation.finish()
        if let originalDelivery { beginWorkspaceDeliveryCancellation(originalDelivery, closeAccount: true) }
        workspaceChild?.cancelAdmission(); cancelWorkspace?(); slot?.preparation.cancel()
        let originalText = textOperation
        originalText?.admission.cancel()
        if let originalText { failText(originalText, error: NativeCodexTransportError.cancelled, userCancelled: true) }
        await originalText?.join?.value
        if let originalText, textOperation === originalText { _ = await finishFailedText(originalText) }
        await originalDelivery?.observer?.value
        let deliveryStopped: Bool
        if let originalDelivery { deliveryStopped = await finishFailedWorkspaceDelivery(originalDelivery) }
        else { deliveryStopped = true }
        if !deliveryStopped { return false }
        let accountStopped = await drainAccount()
        let workspaceStopped = await drainWorkspace()
        let stopped = cleanupState != .ownershipUnknown && deliveryStopped && accountStopped && workspaceStopped && workspaceDelivery == nil && textOperation == nil && slot == nil && workspaceChild == nil
        if stopped { launch.lease.releaseAfterOwnedDrain() }
        return stopped
    }
    func disconnectWorkspace(id: UUID) async {
        guard activeWorkspaceLeaseID == id else { return }
        _ = await disconnect()
    }
}
