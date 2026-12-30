import Foundation

/// Retains exact native command settlement independently of local runtime
/// publication and process cleanup. This registry owns no process or tool
/// settlement itself; it only observes opaque handles minted by the native host.
final class NativeLocalCommandOwnership: @unchecked Sendable {
    private struct Call {
        let value: NativeWorkspaceToolCall
        let argumentBytes: Data
        var joined = false
        var executed = false
        var handles = Set<ObjectIdentifier>()
        var probe: ObjectIdentifier?
    }

    private struct Handle {
        let value: NativeAgentCommandAccessSettlement
        let matchesCall: Bool
        var state: NativeAgentCommandSettlementState
    }

    let publicationFence: NativeWorkspacePublicationFence
    private let lock = NSLock()
    private var calls: [UUID: Call] = [:]
    private var handles: [ObjectIdentifier: Handle] = [:]
    private var registrationClosed = false
    private var invalidRegistration = false
    private var missingSettlement = false
    private var cancelled = false
    private var retained: NativeLocalCommandOwnership?

    init(publicationFence: NativeWorkspacePublicationFence) {
        self.publicationFence = publicationFence
    }

    func beginCall(_ call: NativeWorkspaceToolCall, token: UUID) throws {
        refreshNativeObservations()
        let arguments = try Self.canonicalArguments(call)
        try lock.withLock {
            guard !cancelled else { throw NativeRuntimeError.cancelled }
            guard !registrationClosed, !invalidRegistration, !missingSettlement,
                  calls[token] == nil,
                  calls.count < NativeWorkspaceToolLimits.maximumCalls,
                  call.toolName == "runCommand",
                  call.grantID == publicationFence.grantID,
                  calls.values.allSatisfy(\.joined),
                  handles.values.allSatisfy({ $0.state == .confirmed }) else {
                throw NativeRuntimeError.unsafeCapabilities
            }
            calls[token] = Call(value: call, argumentBytes: arguments)
            // An admitted handler/command can outlive every surrounding owner.
            // Unknown evidence deliberately retains this quarantine forever.
            retained = self
        }
    }

    func beganExecution(token: UUID) throws {
        try lock.withLock {
            guard var call = calls[token] else {
                invalidRegistration = true
                if !calls.isEmpty { retained = self }
                throw NativeRuntimeError.unsafeCapabilities
            }
            guard !call.joined, !call.executed, !registrationClosed,
                  !invalidRegistration, !missingSettlement,
                  call.probe.map({ handles[$0]?.state == .confirmed }) ?? true else {
                invalidRegistration = true
                retained = self
                throw NativeRuntimeError.unsafeCapabilities
            }
            guard !cancelled else { throw NativeRuntimeError.cancelled }
            call.executed = true
            calls[token] = call
        }
    }

    /// The supervisor retains this immutable admission fact after a run is
    /// retired. A late command result must be validated from native ownership,
    /// not from a transient UI/execution-status callback that Stop can revoke.
    func didBeginExecution(token: UUID) -> Bool {
        lock.withLock { calls[token]?.executed == true }
    }

    /// Always retains a newly observed native handle. Invalid or foreign
    /// registrations cannot prove this run settled, but dropping their opaque
    /// ownership would be less safe. Only exact original authority is cancelled.
    func register(_ value: NativeAgentCommandAccessSettlement, token: UUID, readOnlyProbe: Bool = false) {
        let arguments = try? Self.canonicalArguments(value.call)
        let id = ObjectIdentifier(value)
        let observed = value.state
        let action = lock.withLock { () -> (observe: Bool, cancel: Bool) in
            let call = calls[token]
            let matches = call.map {
                $0.value.callID == value.call.callID &&
                $0.value.grantID == value.call.grantID &&
                $0.value.toolName == value.call.toolName &&
                $0.argumentBytes == arguments &&
                value.publicationFence === publicationFence
            } ?? false

            let validPhase = readOnlyProbe ? (call?.executed == false && call?.probe == nil) : call?.executed == true
            if registrationClosed || call?.joined != false || !validPhase || !matches || handles[id] != nil {
                invalidRegistration = true
            }
            if !calls.isEmpty { retained = self }
            if var call {
                if readOnlyProbe { call.probe = id } else { call.handles.insert(id) }
                calls[token] = call
            }
            guard handles[id] == nil else {
                return (false, cancelled && matches)
            }
            handles[id] = Handle(
                value: value,
                matchesCall: matches,
                state: observed
            )
            return (observed == .pending, cancelled && matches)
        }

        if action.cancel { value.cancel() }
        if action.observe {
            Task { [self, value] in
                _ = await value.waitForSettlement()
                observeSettlement(id: id, state: value.state)
            }
        }
        evaluateRetirement()
    }

    /// Closes registration for one handler only after its async body returned.
    /// An executed call requires exactly one matching native settlement handle.
    func handlerJoined(token: UUID) {
        lock.withLock {
            guard var call = calls[token], !call.joined else {
                invalidRegistration = true
                if !calls.isEmpty { retained = self }
                return
            }
            call.joined = true
            if call.executed &&
                (call.handles.count != 1 ||
                    !call.handles.allSatisfy({ handles[$0]?.matchesCall == true })) {
                missingSettlement = true
            }
            calls[token] = call
        }
        evaluateRetirement()
    }

    func cancelNative() {
        let values = lock.withLock {
            cancelled = true
            return handles.values.filter(\.matchesCall).map(\.value)
        }
        values.forEach { $0.cancel() }
        evaluateRetirement()
    }

    /// No handler may register after this point. Calling early leaves admission
    /// open; the actual handler join must close it on a later call.
    func closeRegistrationAfterHandlerJoin() {
        lock.withLock {
            guard calls.values.allSatisfy(\.joined) else { return }
            registrationClosed = true
        }
        evaluateRetirement()
    }

    var state: NativeRuntimeCleanupState {
        refreshNativeObservations()
        return retireIfSettled()
    }

    private static func canonicalArguments(
        _ call: NativeWorkspaceToolCall
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(call.arguments)
    }

    private func observeSettlement(
        id: ObjectIdentifier,
        state: NativeAgentCommandSettlementState
    ) {
        lock.withLock {
            guard var handle = handles[id], handle.state == .pending else { return }
            handle.state = state
            handles[id] = handle
        }
        evaluateRetirement()
    }

    private func refreshNativeObservations() {
        let pending = lock.withLock {
            handles.compactMap { id, handle in
                handle.state == .pending ? (id, handle.value) : nil
            }
        }
        let observations = pending.map { ($0.0, $0.1.state) }
        lock.withLock {
            for (id, state) in observations {
                guard var handle = handles[id], handle.state == .pending else { continue }
                handle.state = state
                handles[id] = handle
            }
        }
    }

    private func evaluateRetirement() {
        refreshNativeObservations()
        _ = retireIfSettled()
    }

    private func retireIfSettled() -> NativeRuntimeCleanupState {
        var previous: NativeLocalCommandOwnership? = nil
        let result: NativeRuntimeCleanupState = lock.withLock {
            let result = stateLocked
            if result == .settled {
                previous = retained
                retained = nil
            }
            return result
        }
        withExtendedLifetime(previous) {}
        return result
    }

    private var stateLocked: NativeRuntimeCleanupState {
        if invalidRegistration || missingSettlement ||
            handles.values.contains(where: { $0.state == .lost }) {
            return .ownershipUnknown
        }
        if registrationClosed && calls.values.allSatisfy(\.joined) &&
            handles.values.allSatisfy({ $0.state == .confirmed }) {
            return .settled
        }
        return .pending
    }
}
