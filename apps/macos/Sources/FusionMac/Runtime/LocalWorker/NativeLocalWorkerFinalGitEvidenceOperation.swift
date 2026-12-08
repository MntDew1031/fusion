import Foundation

/// Owns one final fixed-Git observation for an already-retained Local Worker
/// checkout. Tool discovery, scratch state, the evidence process and cleanup
/// remain with this one actor: callers receive only receipt-grade evidence and
/// must retain this owner when a native child is not yet settled.
actor NativeLocalWorkerFinalGitEvidenceOperation {
    private let checkout: NativeLocalWorkerPrivateCheckout
    private let deadline: ContinuousClock.Instant
    private var cancelled = false
    private var locator: NativeGitToolLocator.Operation?
    private var evidence: NativeLocalWorkerGitEvidence?
    private var scratch: NativeLocalWorkerGitScratch?
    private var sharedResult: Task<NativeLocalWorkerGitEvidence.Outcome, Never>?

    init(
        checkout: NativeLocalWorkerPrivateCheckout,
        deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(45))
    ) {
        self.checkout = checkout
        self.deadline = deadline
    }

    func result() async -> NativeLocalWorkerGitEvidence.Outcome {
        if Task.isCancelled { await cancel() }
        let shared: Task<NativeLocalWorkerGitEvidence.Outcome, Never>
        if let sharedResult {
            shared = sharedResult
        } else {
            let created = Task { [self] in await run() }
            sharedResult = created
            shared = created
        }
        return await withTaskCancellationHandler(operation: {
            await shared.value
        }, onCancel: {
            Task { await self.cancel() }
        })
    }

    /// Revokes only the fixed discovery/evidence children retained by this
    /// operation. It never identifies or touches a checkout by task pathname.
    func cancel() async {
        cancelled = true
        locator?.cancel()
        await evidence?.cancel()
    }

    /// A false result leaves the original discovery/evidence owner and its
    /// exact scratch tree retained. No caller may replace it with a new Git
    /// observer while it remains unresolved.
    func drain() async -> Bool {
        await cancel()
        _ = await result()
        let locatorSettled = locator?.isSettled ?? true
        let evidenceSettled = await evidence?.drain() ?? true
        guard locatorSettled, evidenceSettled else { return false }
        do {
            try removeScratchIfOwned()
            return true
        } catch {
            return false
        }
    }

    private func run() async -> NativeLocalWorkerGitEvidence.Outcome {
        do {
            try check()
            try checkout.validate()
            let createdScratch = try NativeLocalWorkerGitScratch()
            scratch = createdScratch
            try check()

            let discovery = try NativeGitToolLocator.Operation(
                scratch: createdScratch.locator,
                cwdDescriptor: createdScratch.locatorDescriptor,
                lifetime: self,
                deadline: deadline
            )
            locator = discovery
            let tool: NativeGitToolLocator.Tool
            switch await discovery.result() {
            case .ready(let value):
                guard discovery.isSettled else {
                    return .cleanupIncomplete(.cleanupIncomplete)
                }
                tool = value
                locator = nil
            case .failed:
                locator = nil
                try removeScratchIfOwned()
                return .failed(.gitExecutionFailed)
            case .cleanupIncomplete:
                return .cleanupIncomplete(.cleanupIncomplete)
            }

            try check()
            try checkout.validate()
            let sandbox = try NativeLocalWorkerGitSandbox.prepare(
                tool: tool,
                checkout: checkout,
                scratch: createdScratch.home
            )
            let operation = NativeLocalWorkerGitEvidence(sandbox: sandbox, deadline: deadline)
            evidence = operation
            let outcome = await operation.result()
            switch outcome {
            case .captured, .failed:
                evidence = nil
                try removeScratchIfOwned()
                return outcome
            case .cleanupIncomplete:
                return outcome
            }
        } catch let failure as NativeLocalWorkerGitEvidence.Failure {
            return await finishFailure(failure)
        } catch {
            return await finishFailure(.checkoutUnavailable)
        }
    }

    private func finishFailure(
        _ failure: NativeLocalWorkerGitEvidence.Failure
    ) async -> NativeLocalWorkerGitEvidence.Outcome {
        if locator?.isSettled == false {
            return .cleanupIncomplete(.cleanupIncomplete)
        }
        if let evidence, !(await evidence.drain()) {
            return .cleanupIncomplete(.cleanupIncomplete)
        }
        evidence = nil
        locator = nil
        do {
            try removeScratchIfOwned()
            return .failed(failure)
        } catch {
            return .cleanupIncomplete(.cleanupIncomplete)
        }
    }

    private func check() throws {
        if cancelled || Task.isCancelled {
            throw NativeLocalWorkerGitEvidence.Failure.cancelled
        }
        if ContinuousClock.now >= deadline {
            throw NativeLocalWorkerGitEvidence.Failure.timedOut
        }
    }

    private func removeScratchIfOwned() throws {
        guard let scratch else { return }
        try scratch.remove()
        self.scratch = nil
    }
}
