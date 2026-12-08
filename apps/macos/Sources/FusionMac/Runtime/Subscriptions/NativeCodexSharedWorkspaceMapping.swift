import Foundation

/// Account-owned per-run mapping. The enclosing account must enroll this object
/// before preflight, seal it on cancellation, and retain all startup/delivery and
/// settlement roots. This component does not admit a run or release ownership.
/// It captures an original process; there is deliberately no "current process"
/// resolver through which an old request could acquire a successor's authority.
final class NativeCodexSharedWorkspaceMapping: @unchecked Sendable {
    private let original: NativeSubscriptionRunBinding
    private let process: NativeCodexMultiplexedProcessIO
    private let lease: NativeCodexStateLease
    private let admission: NativeCodexPreparedNativeAdmission
    private let budget: NativeSubscriptionRunBudget
    private let lock = NSLock()
    private var sealed = false

    init(original: NativeSubscriptionRunBinding, accountGeneration: UUID,
         process: NativeCodexMultiplexedProcessIO, lease: NativeCodexStateLease,
         admission: NativeCodexPreparedNativeAdmission,
         budget: NativeSubscriptionRunBudget) throws {
        guard UUID(uuidString: original.subscriptionConnectionID) == accountGeneration,
              !original.requestID.isEmpty, original.requestID.utf8.count <= 128,
              process.acceptsWorkspaceLease(lease) else {
            throw NativeSubscriptionToolError.invalidIdentity
        }
        try admission.check()
        try budget.check()
        self.original = original; self.process = process; self.lease = lease
        self.admission = admission; self.budget = budget
    }

    /// Revocation is synchronous and applies only to the captured run. The
    /// enclosing account also cancels/joins its original transport/native work.
    func seal() {
        lock.withLock { sealed = true }
        original.workspace.publicationFence.revoke()
        budget.cancel()
    }

    private func check() throws {
        guard !lock.withLock({ sealed }), process.acceptsWorkspaceLease(lease),
              original.workspace.publicationFence.authorize(
                grantID: original.workspace.configuration.grantId) else {
            throw NativeSubscriptionToolError.stale
        }
        try admission.check()
        try budget.check()
        try Task.checkCancellation()
    }

    private func isCurrent() async -> Bool {
        do {
            try check()
            guard await original.isCurrent() else { return false }
            // Stop, original admission cancellation, or grant revocation may
            // have happened while the original store checked currentness.
            try check()
            return true
        } catch { return false }
    }

    func workspace(capability: NativeSubscriptionReadCapability) async throws
        -> NativeCodexMultiplexedTransport.Workspace {
        guard capability.provider == .codex else { throw NativeSubscriptionToolError.invalidIdentity }
        guard await isCurrent() else { throw NativeSubscriptionToolError.stale }
        let connection = process.transport.connectionID
        try check()
        let binding = NativeSubscriptionRunBinding(requestID: original.requestID,
            subscriptionConnectionID: connection.uuidString,
            workspace: original.workspace, browser: original.browser, isCurrent: { [self] in await isCurrent() })
        return .init(binding: binding, capability: capability, runBudget: budget, lease: lease)
    }
}
