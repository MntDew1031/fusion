import Foundation

/// Receipt status is separate from both reported token fields and physical child
/// cleanup. Even a confirmed receipt can contain unknown provider usage.
enum NativeRuntimeContextFinalReceipt: Equatable, Sendable {
    case notRequested
    case pending
    case unknown
    case confirmed
    case cleanupUnconfirmed
}

struct NativeRuntimeContextAccountingSnapshot: Equatable, Sendable {
    let requestID: String
    let policy: NativeRuntimeContextPolicy?
    let progress: NativeRuntimeContextProgress?
    let charges: [NativeRuntimeContextCharge]
    let finalReceipt: NativeRuntimeContextFinalReceipt
    let isFrozen: Bool
    var expectedCriticalReceipts: Int? = nil
    var requestWitness: NativeRuntimeRequestWitness? = nil
    var subscriptionDispatch: NativeSubscriptionDispatchSnapshot? = nil
    var estimatedInputTokens: Int? = nil
    var ollamaContext: NativeOllamaContextReadback? = nil

    var hasConfirmedSettlement: Bool { finalReceipt == .confirmed }
}

/// Owned by one prepared request, independently of its cancellable event stream.
/// The caller must authenticate and admit exact-request events before recording.
/// No callbacks or publication are performed while holding this lock.
final class NativeRuntimeContextAccounting: @unchecked Sendable {
    let requestID: String
    let policy: NativeRuntimeContextPolicy?
    private let lock = NSLock()
    private var progress: NativeRuntimeContextProgress?
    private var charges: [NativeRuntimeContextCharge] = []
    private var estimatedInputTokens: Int?
    private var ollamaContext: NativeOllamaContextReadback?
    private var finalReceipt: NativeRuntimeContextFinalReceipt
    private var isFrozen = false
    private let expectedCriticalReceipts: Int?
    private var requestWitness: NativeRuntimeRequestWitness?

    init(requestID: String, policy: NativeRuntimeContextPolicy?,
         criticalStateExpectation: NativeRuntimeCriticalStateExpectation? = nil) {
        self.requestID = requestID
        self.policy = policy
        expectedCriticalReceipts = criticalStateExpectation?.receiptCount
        finalReceipt = policy == nil ? .notRequested : .pending
    }

    var snapshot: NativeRuntimeContextAccountingSnapshot {
        lock.withLock {
            .init(requestID: requestID, policy: policy, progress: progress,
                  charges: charges, finalReceipt: finalReceipt, isFrozen: isFrozen,
                  expectedCriticalReceipts: expectedCriticalReceipts, requestWitness: requestWitness,
                  estimatedInputTokens: estimatedInputTokens, ollamaContext: ollamaContext)
        }
    }

    func record(witness: NativeRuntimeRequestWitness) throws {
        try lock.withLock {
            guard !isFrozen, finalReceipt == .pending,
                  expectedCriticalReceipts == witness.receiptCount,
                  witness.invocation == (requestWitness?.invocation ?? 0) + 1 else {
                throw NativeRuntimeError.malformedResponse
            }
            requestWitness = witness
        }
    }

    func record(progress next: NativeRuntimeContextProgress) throws {
        try lock.withLock {
            guard let policy, !isFrozen, finalReceipt == .pending,
                  next.coveredCycles >= (progress?.coveredCycles ?? 0),
                  next.summaryRequests <= NativeRuntimeContextSettlement.maximumCharges else {
                throw NativeRuntimeError.malformedResponse
            }
            switch next.phase {
            case .summarizing:
                guard next.summaryRequests == (progress?.summaryRequests ?? 0) + 1 else {
                    throw NativeRuntimeError.malformedResponse
                }
                // Runtime reserves before emitting summarizing. Retain this known
                // reservation even if Stop prevents delivery of its final report.
                let charge = try NativeRuntimeContextCharge(reservedInputTokens: policy.capacityTokens,
                    reservedOutputTokens: Self.summaryOutputReserve(policy))
                charges.append(charge)
            case .ready:
                guard let previous = progress, previous.phase == .summarizing,
                      next.summaryRequests == previous.summaryRequests,
                      next.coveredCycles == previous.coveredCycles else {
                    throw NativeRuntimeError.malformedResponse
                }
            }
            progress = next
        }
    }

    func record(settlement: NativeRuntimeContextSettlement) throws {
        try lock.withLock {
            guard let policy, !isFrozen, finalReceipt == .pending,
                  settlement.charges.count >= (progress?.summaryRequests ?? 0),
                  settlement.charges.count <= NativeRuntimeContextSettlement.maximumCharges,
                  settlement.charges.allSatisfy({
                      $0.reservedInputTokens == policy.capacityTokens &&
                      $0.reservedOutputTokens == Self.summaryOutputReserve(policy)
                  }) else { throw NativeRuntimeError.malformedResponse }
            // A receipt may know additional reservations that were not delivered
            // as progress. Do not infer missing reports or totalTokens as zero.
            charges = settlement.charges
            if let estimate = settlement.estimatedInputTokens { estimatedInputTokens = estimate }
            finalReceipt = settlement.cleanupConfirmed ? .confirmed : .cleanupUnconfirmed
        }
    }

    func record(ollamaContext next: NativeOllamaContextReadback) throws {
        try lock.withLock {
            guard !isFrozen, ollamaContext == nil else { throw NativeRuntimeError.malformedResponse }
            ollamaContext = next
        }
    }

    /// Called after the original request's cancellation/admission seal, or on
    /// terminal retirement. Late receipts cannot mutate a replacement's view.
    func freeze() {
        lock.withLock {
            guard !isFrozen else { return }
            isFrozen = true
            if finalReceipt == .pending { finalReceipt = .unknown }
        }
    }

    private static func summaryOutputReserve(_ policy: NativeRuntimeContextPolicy) -> Int {
        min(policy.outputReserveTokens, 1_024, max(64, policy.capacityTokens / 8))
    }
}
