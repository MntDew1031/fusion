import Foundation

/// Keeps the original account lease alive independently of the chat/account
/// owners. A returned command receipt is not proof that its processes or editor
/// hold settled. This registry accepts only opaque native access handles.
final class NativeSubscriptionCommandOwnership: @unchecked Sendable {
    enum AccountLease: Sendable {
        case codex(NativeCodexStateLease)
        case claude(NativeClaudeStateLease)

        var isHeld: Bool {
            switch self {
            case .codex(let lease): return lease.isHeld
            case .claude(let lease): return lease.isHeld
            }
        }
        var provider: NativeSubscriptionReadCapability.Provider {
            switch self {
            case .codex: return .codex
            case .claude: return .claude
            }
        }
    }

    /// Which settlement discharges this registry's vendor obligation. A shared
    /// transport run is discharged only by its own typed run receipt; the legacy
    /// process-scoped path is unchanged.
    enum VendorObligation: Sendable {
        case processScoped
        case sharedRun(NativeCodexRunNativeAdmission)

        var isShared: Bool { if case .sharedRun = self { return true }; return false }
    }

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
    private let lock = NSLock()
    private let lease: AccountLease
    let obligation: VendorObligation
    var provider: NativeSubscriptionReadCapability.Provider { lease.provider }
    let publicationFence: NativeWorkspacePublicationFence
    private var calls: [UUID: Call] = [:]
    private var handles: [ObjectIdentifier: Handle] = [:]
    private var registrationClosed = false
    private var vendorCleanupState: NativeRuntimeCleanupState = .pending
    private var observingVendor = false
    private var invalidRegistration = false
    private var missingSettlement = false
    private var cancelled = false
    private var retained: NativeSubscriptionCommandOwnership?

    convenience init(lease: NativeCodexStateLease, publicationFence: NativeWorkspacePublicationFence,
                     obligation: VendorObligation = .processScoped) throws {
        try self.init(lease: .codex(lease), publicationFence: publicationFence, obligation: obligation)
    }

    convenience init(lease: NativeClaudeStateLease, publicationFence: NativeWorkspacePublicationFence) throws {
        try self.init(lease: .claude(lease), publicationFence: publicationFence)
    }

    init(lease: AccountLease, publicationFence: NativeWorkspacePublicationFence,
         obligation: VendorObligation = .processScoped) throws {
        guard lease.isHeld else { throw NativeSubscriptionToolError.stale }
        // A shared-run obligation belongs to one Codex transport account.
        guard !obligation.isShared || lease.provider == .codex else {
            throw NativeSubscriptionToolError.unsupported
        }
        self.obligation = obligation
        self.lease = lease
        self.publicationFence = publicationFence
        // Installed before vendor/native execution can begin. Retirement requires
        // both domains to confirm, even if every surrounding owner is destroyed.
        retained = self
    }

    func beginCall(_ call: NativeWorkspaceToolCall, token: UUID) throws {
        refreshNativeObservations()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let arguments = try encoder.encode(call.arguments)
        try lock.withLock {
            guard !cancelled, !registrationClosed, !invalidRegistration, !missingSettlement,
                  lease.isHeld, calls[token] == nil, calls.count < NativeWorkspaceToolLimits.maximumCalls,
                  call.toolName == "runCommand", call.grantID == publicationFence.grantID,
                  calls.values.allSatisfy({ $0.joined }),
                  handles.values.allSatisfy({ $0.state == .confirmed }) else {
                throw NativeSubscriptionToolError.invalidPhase
            }
            calls[token] = Call(value: call, argumentBytes: arguments)
        }
    }

    func beganExecution(token: UUID) throws {
        try lock.withLock {
            guard var call = calls[token], !call.joined, !call.executed,
                  !cancelled, !registrationClosed, !invalidRegistration,
                  call.probe.map({ handles[$0]?.state == .confirmed }) ?? true else {
                throw NativeSubscriptionToolError.invalidPhase
            }
            call.executed = true; calls[token] = call
        }
    }

    /// Registration never throws or drops an owned native handle on cancellation.
    /// It retains a mismatched handle too, but never cancels unrelated authority.
    func register(_ value: NativeAgentCommandAccessSettlement, token: UUID, readOnlyProbe: Bool = false) {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let arguments = try? encoder.encode(value.call.arguments)
        let id = ObjectIdentifier(value), observed = value.state
        let action = lock.withLock { () -> (observe: Bool, cancel: Bool) in
            let call = calls[token]
            let matches = call.map {
                $0.value.callID == value.call.callID && $0.value.grantID == value.call.grantID &&
                $0.value.toolName == value.call.toolName && $0.argumentBytes == arguments &&
                value.publicationFence === publicationFence
            } ?? false
            let validPhase = readOnlyProbe ? (call?.executed == false && call?.probe == nil) : call?.executed == true
            if registrationClosed || call?.joined != false || !validPhase || !matches || handles[id] != nil {
                invalidRegistration = true
            }
            if var call {
                if readOnlyProbe { call.probe = id } else { call.handles.insert(id) }
                calls[token] = call
            }
            guard handles[id] == nil else { return (false, cancelled && matches) }
            handles[id] = Handle(value: value, matchesCall: matches, state: observed)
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

    /// Called synchronously after the native handler returns, including errors
    /// later in projection/publication. No registration can escape this join.
    func handlerJoined(token: UUID) {
        lock.withLock {
            guard var call = calls[token], !call.joined else { invalidRegistration = true; return }
            call.joined = true
            if call.executed && (call.handles.count != 1 || !call.handles.allSatisfy({ handles[$0]?.matchesCall == true })) {
                missingSettlement = true
            }
            calls[token] = call
        }
        evaluateRetirement()
    }

    func validateResult(token: UUID) throws -> Bool {
        refreshNativeObservations()
        return try lock.withLock {
            guard let call = calls[token], call.joined, !invalidRegistration, !missingSettlement,
                  call.handles.allSatisfy({ handles[$0]?.state == .confirmed }),
                  call.probe.map({ handles[$0]?.state == .confirmed }) ?? true else {
                throw NativeSubscriptionToolError.invalidResult
            }
            return call.executed
        }
    }

    /// A bounded drain inspects native observations; it never wraps a
    /// non-cancellable wait in a task group and then blocks while that group exits.
    var nativeConfirmed: Bool {
        refreshNativeObservations()
        return lock.withLock {
            !invalidRegistration && !missingSettlement &&
            calls.values.allSatisfy({ $0.joined }) &&
            handles.values.allSatisfy({ $0.state == .confirmed })
        }
    }
    var settled: Bool {
        cleanupState == .settled
    }
    /// This registry can release its original lease only after exact native and
    /// vendor proof. Any lost native handle or explicit vendor uncertainty is
    /// quarantined permanently for this registry's lifetime.
    var cleanupState: NativeRuntimeCleanupState {
        refreshNativeObservations()
        return retireIfSettled()
    }

    func cancelNative() {
        let values = lock.withLock { cancelled = true; return handles.values.filter(\.matchesCall).map(\.value) }
        values.forEach { $0.cancel() }
    }

    func closeRegistrationAfterHandlerJoin() {
        lock.withLock {
            guard calls.values.allSatisfy({ $0.joined }) else { return }
            registrationClosed = true
        }
        evaluateRetirement()
    }

    /// True once no further call may be registered. Sampling `nativeConfirmed`
    /// while this is false observes an open registry, not settlement.
    var registrationBarrierClosed: Bool { lock.withLock { registrationClosed } }

    /// Compatibility entry point for Boolean-only vendor paths. A false value
    /// supplies no proof; true is the same typed settled observation.
    func vendorDrained(_ confirmed: Bool) {
        observeVendorCleanup(confirmed ? .settled : .pending)
    }

    /// Only the exact owned transport/child completion path calls this. Vendor
    /// uncertainty is terminal evidence: a later optimistic observation cannot
    /// replace it with settlement.
    ///
    /// A shared-run obligation is refused here without ever setting settled: a
    /// per-run drain is not this registry's proof. The incorrect call is recorded
    /// as an invalid registration rather than silently ignored, so the mistake is
    /// visible instead of becoming an optimistic success. Legacy signatures and
    /// process-scoped behaviour are unchanged.
    func observeVendorCleanup(_ value: NativeRuntimeCleanupState) {
        lock.withLock {
            guard !obligation.isShared else {
                if value != .pending { invalidRegistration = true }
                return
            }
            switch value {
            case .ownershipUnknown:
                vendorCleanupState = .ownershipUnknown
            case .settled:
                guard vendorCleanupState != .ownershipUnknown else { return }
                vendorCleanupState = .settled
            case .pending:
                break
            }
        }
        evaluateRetirement()
    }

    /// The only discharge for a shared-run obligation. The receipt must name this
    /// registry's own admission, so a sibling run's receipt proves nothing here.
    /// It is accepted once; a repeat is inert rather than an error.
    @discardableResult
    func observeSharedRunSettlement(_ receipt: NativeCodexMultiplexedRunReceipt) -> Bool {
        let accepted = lock.withLock { () -> Bool in
            guard case .sharedRun(let admission) = obligation,
                  receipt.admissionIdentity === admission else { return false }
            guard vendorCleanupState != .ownershipUnknown else { return false }
            guard vendorCleanupState != .settled else { return true }
            vendorCleanupState = .settled
            return true
        }
        if accepted { evaluateRetirement() }
        return accepted
    }

    /// Installed by the original owner only after its transport reader joined
    /// (or before a transport exists). A timeout stays observable after owners
    /// disappear; lost waitpid ownership remains quarantined permanently.
    func observeVendorProcessAfterReaderJoin(_ process: NativeCodexChildProcess) {
        guard provider == .codex, !obligation.isShared else { return }
        let start = lock.withLock {
            guard !observingVendor, vendorCleanupState == .pending else { return false }
            observingVendor = true; return true
        }
        guard start else { return }
        Task { [self, process] in
            while true {
                switch process.exitObservation {
                case .exited, .signalled: vendorDrained(true); return
                case .ownershipUnknown: observeVendorCleanup(.ownershipUnknown); return
                case .running: try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }

    /// The Claude transport must permanently close future I/O admission and join
    /// its original reader and writer before installing this late observer.
    func observeVendorProcessAfterReaderJoin(_ process: NativeClaudeAccountProcess) {
        guard case .claude(let originalLease) = lease, !obligation.isShared,
              process.retainsLease(originalLease) else { return }
        let start = lock.withLock {
            guard !observingVendor, vendorCleanupState == .pending else { return false }
            observingVendor = true; return true
        }
        guard start else { return }
        Task { [self, process] in
            while true {
                switch process.settlementObservation {
                case .confirmed: vendorDrained(true); return
                case .ownershipUnknown: observeVendorCleanup(.ownershipUnknown); return
                case .pending: try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }

    private func observeSettlement(id: ObjectIdentifier, state: NativeAgentCommandSettlementState) {
        lock.withLock {
            guard var handle = handles[id], handle.state == .pending else { return }
            handle.state = state; handles[id] = handle
        }
        evaluateRetirement()
    }
    private var cleanupStateLocked: NativeRuntimeCleanupState {
        if invalidRegistration || missingSettlement ||
            handles.values.contains(where: { $0.state == .lost }) ||
            vendorCleanupState == .ownershipUnknown {
            return .ownershipUnknown
        }
        if registrationClosed && vendorCleanupState == .settled &&
            calls.values.allSatisfy({ $0.joined }) &&
            handles.values.allSatisfy({ $0.state == .confirmed }) {
            return .settled
        }
        return .pending
    }
    private func refreshNativeObservations() {
        // The async observer drives retirement, but must not be a scheduling
        // prerequisite for recognizing an already-confirmed native handle.
        let pending = lock.withLock { handles.filter { $0.value.state == .pending }.map { ($0.key, $0.value.value) } }
        let observations = pending.map { ($0.0, $0.1.state) }
        lock.withLock {
            for (id, state) in observations {
                guard var handle = handles[id], handle.state == .pending else { continue }
                handle.state = state; handles[id] = handle
            }
        }
    }
    private func evaluateRetirement() {
        refreshNativeObservations()
        _ = retireIfSettled()
    }
    private func retireIfSettled() -> NativeRuntimeCleanupState {
        // Release the self-retention outside the mutex. The original lease stays
        // associated for this registry's entire lifetime, including later calls.
        let result: (NativeRuntimeCleanupState, NativeSubscriptionCommandOwnership?) = lock.withLock {
            let result = cleanupStateLocked
            guard result == .settled else { return (result, nil) }
            let previous = retained; retained = nil; return (result, previous)
        }
        withExtendedLifetime(result.1) {}
        return result.0
    }
}
