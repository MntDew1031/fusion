import Foundation

extension NativeRuntimeGenerateRequest {
    var estimatedUsageInputTokens: Int {
        let text = NativeChatContextMeasurements(contents: [prompt] + history.map(\.content)).estimatedInputTokens
        let (images, textBytes) = attachments.reduce(into: (0, 0)) { totals, item in
            if item.mediaType.hasPrefix("image/") { totals.0 += 1 } else { totals.1 += item.bytes.count }
        }
        // Subscription context capacity is unknown; do not invent framing headroom there.
        let framing = contextPolicy.flatMap { policy in
            try? NativeChatContextBudgetPolicy.resolve(
                NativeModelContextCapacity(limit: policy.capacityTokens, provenance: policy.capacityProvenance),
                purpose: .conversation).framingReserve
        } ?? 0
        return text + NativeComposerContextPreview.attachmentTokens(imageCount: images, textBytes: textBytes) + framing
    }

    var usageRoute: String {
        if !provider.kind.isSubscription, NativeModelUsageRecord.isConnectionRoute(provider.providerId) {
            return provider.providerId
        }
        return provider.kind.rawValue
    }

}

final class NativeModelUsageAdmission: Sendable {
    let store: NativeModelUsageStore
    let reservation: NativeModelUsageStore.Reservation

    @MainActor init(store: NativeModelUsageStore, request: NativeRuntimeGenerateRequest) throws {
        self.store = store
        reservation = try store.reserve(modelID: request.provider.modelId, route: request.usageRoute,
            estimatedInputTokens: request.estimatedUsageInputTokens, requestID: request.requestID,
            createdAt: request.usageCreatedAt, providerKind: request.provider.kind)
    }

    deinit {
        let store = store, reservation = reservation
        // An unpublished invocation releases its reservation without a model call.
        Task { await store.cancel(reservation) }
    }
}

extension NativeChatPaneStore {
    func reserveModelUsage(for request: NativeRuntimeGenerateRequest) throws -> NativeModelUsageAdmission? {
        try modelUsage.map { try NativeModelUsageAdmission(store: $0, request: request) }
    }

    func meteredEvents(_ request: NativeRuntimeGenerateRequest, admission: NativeModelUsageAdmission? = nil,
                       start: @escaping () throws -> AsyncThrowingStream<NativeRuntimeEvent, Error>)
        -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        let admitted: NativeModelUsageAdmission
        do {
            guard let reserved = try admission ?? reserveModelUsage(for: request) else {
                try requireProjectSendAccess()
                return try start()
            }
            admitted = reserved
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        return AsyncThrowingStream { continuation in
            let task = Task { @MainActor in
                let modelUsage = admitted.store, reservation = admitted.reservation
                await modelUsage.flush()
                guard modelUsage.errorMessage == nil, !Task.isCancelled else {
                    await modelUsage.cancel(reservation)
                    continuation.finish(throwing: Task.isCancelled ? CancellationError() : NativeModelUsageError.unavailable)
                    return
                }
                var accepted = false
                var settled = false
                var charges: [NativeRuntimeContextCharge] = []
                do {
                    try requireProjectSendAccess()
                    for try await event in try start() {
                        switch event {
                        case .accepted:
                            accepted = true
                        case .contextSettled(let settlement):
                            charges = settlement.charges
                        case .completed(_, _, let usage), .fileProposal(_, _, let usage, _):
                            if !settled {
                                modelUsage.noteSuccessfulReply(provider: request.provider)
                                await Self.settleUsage(modelUsage, reservation, with: usage, charges: charges)
                                settled = true
                            }
                        default: break
                        }
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
                guard !settled else { return }
                if accepted {
                    await Self.settleUsage(modelUsage, reservation, with: nil, charges: charges)
                } else {
                    await modelUsage.cancel(reservation)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func settleUsage(_ store: NativeModelUsageStore, _ reservation: NativeModelUsageStore.Reservation,
                                    with usage: NativeRuntimeTokenUsage?, charges: [NativeRuntimeContextCharge]) async {
        let reported = charges.compactMap { $0.reported?.inputTokens.map(Int.init) }
        let total = reported.reduce(0, +)
        // A bare reservation was never invoked. Partial reports still prove a call happened.
        let estimatedCharges = charges.filter {
            $0.reported?.inputTokens == nil && ($0.reported != nil || $0.estimatedInputTokens != nil)
        }
        let estimates = estimatedCharges.compactMap(\.estimatedInputTokens)
        // The final report includes all summary calls when every input count is available.
        let mainInput = usage?.inputTokens.map(Int.init).flatMap { $0 >= total ? $0 - total : nil }
        let outputReports = charges.compactMap { $0.reported?.outputTokens.map(Int.init) }
        let totalReports = charges.compactMap { $0.reported?.totalTokens.map(Int.init) }
        let costReports = charges.compactMap { $0.reported?.reportedCostMicros.map(Int.init) }
        await store.settle(reservation, reportedInputTokens: mainInput, additionalReportedInputTokens: total,
            additionalReportedRequests: reported.count, additionalEstimatedInputTokens: estimates.reduce(0, +),
            additionalEstimatedRequests: estimatedCharges.count,
            reportedOutputTokens: usage?.outputTokens.map(Int.init) ?? (outputReports.isEmpty ? nil : outputReports.reduce(0, +)),
            reportedTotalTokens: usage?.totalTokens.map(Int.init) ?? (totalReports.isEmpty ? nil : totalReports.reduce(0, +)),
            reportedCostMicros: usage?.reportedCostMicros.map(Int.init) ?? (costReports.isEmpty ? nil : costReports.reduce(0, +)),
            outputReportingRequests: usage?.outputTokens == nil ? outputReports.count : nil,
            totalReportingRequests: usage?.totalTokens == nil ? totalReports.count : nil,
            costReportingRequests: usage?.reportedCostMicros == nil ? costReports.count : nil)
    }
}
