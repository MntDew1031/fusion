import Foundation

struct ChatContextRemainingPresentation: Equatable {
    enum Pressure: Equatable { case normal, warning, critical }

    let percentLeft: Int
    let pressure: Pressure

    var label: String { "About \(percentLeft)% of the context is left" }
    var fractionUsed: Double { Double(100 - percentLeft) / 100 }

    init?(accounting: NativeChatContextAccounting?, selectedProvider: NativeLocalProviderKind,
          selectedProviderID: String?, selectedModelID: String?,
          selectedManualLimit: Int?, selectedAdvertisedLimit: Int?) {
        guard !selectedProvider.isSubscription, let accounting,
              accounting.dispatch.providerID == selectedProviderID,
              accounting.dispatch.modelID == selectedModelID,
              let policy = accounting.capacityPolicy,
              policy.capacity.source != .fallback,
              let estimatedInput = accounting.measurements?.estimatedInputTokens else { return nil }
        let selectedLimit: Int? = switch policy.capacity.provenance {
        case .manual: selectedManualLimit
        case .advertised: selectedAdvertisedLimit
        case .fallback: nil
        }
        guard policy.capacity.limit == selectedLimit else { return nil }
        let limit = policy.capacity.limit
        let used = min(limit, estimatedInput + policy.outputReserve + policy.framingReserve)
        percentLeft = 100 - (used * 100 + limit - 1) / limit
        pressure = used * 100 >= limit * 95 ? .critical
            : used * 100 >= limit * 80 ? .warning : .normal
    }
}

struct ChatCompactionMarker: Equatable, Identifiable {
    let id: UUID
    let throughMessageID: UUID
    let summary: String

    init(_ checkpoint: NativeChatContextCheckpoint) {
        id = checkpoint.id
        throughMessageID = checkpoint.throughMessageID
        summary = checkpoint.summary
    }

    init(_ checkpoint: NativeChatFolderRollingCheckpoint) {
        id = checkpoint.id
        throughMessageID = checkpoint.throughMessageID
        summary = checkpoint.summary
    }
}

struct ChatCodexContextUsagePresentation: Equatable {
    let label: String

    init?(group: NativeSubscriptionDispatchGroup?, threadID: UUID?, selectionGeneration: UInt64,
          selectedModelID: String?, selectedConnectionID: String?) {
        guard let group, group.threadID == threadID,
              group.selectionGeneration == selectionGeneration,
              let selectedModelID, let selectedConnectionID,
              let row = group.rows.last(where: { $0.identity.purpose == .conversation }),
              row.identity.provider == .codex,
              row.identity.selectedModel == NativeSubscriptionEvidenceToken(selectedModelID),
              row.identity.connectionSHA256 == NativeSubscriptionEvidenceToken(
                  "fusion.subscription.connection.v1\0" + selectedConnectionID).utf8SHA256,
              !row.metadataInconsistent,
              let usage = row.codexContextUsage else { return nil }
        label = "Last Codex turn · \(usage.lastTotalTokens.formatted()) / \(usage.modelContextWindow.formatted()) tokens"
    }
}

struct ChatRuntimeContextPresentation: Equatable {
    struct Progress: Equatable {
        let displayText: String
        let accessibilityLabel: String
    }

    struct Accounting: Equatable {
        let displayText: String
        let accessibilityLabel: String
    }

    let progress: Progress?
    let accounting: Accounting?

    init(
        isRunning: Bool,
        contextProgress: NativeRuntimeContextProgress?,
        accounting: NativeRuntimeContextAccountingSnapshot?
    ) {
        progress = Self.progress(isRunning: isRunning, contextProgress: contextProgress)
        self.accounting = Self.accounting(accounting)
    }

    private static func progress(
        isRunning: Bool,
        contextProgress: NativeRuntimeContextProgress?
    ) -> Progress? {
        guard isRunning, let contextProgress, contextProgress.phase == .summarizing else { return nil }
        let cycles = groupedDecimal(contextProgress.coveredCycles)
        let request = groupedDecimal(contextProgress.summaryRequests)
        return Progress(
            displayText: "Managing context…",
            accessibilityLabel: "Managing context. Summarizing \(cycles) earlier completed steps. This is summary request \(request)."
        )
    }

    private static func accounting(
        _ snapshot: NativeRuntimeContextAccountingSnapshot?
    ) -> Accounting? {
        guard let snapshot,
              !snapshot.charges.isEmpty || snapshot.finalReceipt == .unknown ||
                snapshot.finalReceipt == .cleanupUnconfirmed else { return nil }

        let reservation: String
        if snapshot.charges.isEmpty {
            reservation = "No budget reservation observed"
        } else {
            let input = snapshot.charges.reduce(0) { $0 + $1.reservedInputTokens }
            let output = snapshot.charges.reduce(0) { $0 + $1.reservedOutputTokens }
            reservation = "Budget reservation: \(groupedDecimal(input)) input + \(groupedDecimal(output)) output tokens"
        }

        let reported = reportedUsage(snapshot.charges)
        let receipt = receiptLabel(snapshot.finalReceipt)
        let components = ["Context summaries", reservation, reported, receipt].compactMap { $0 }
        let displayText = components.joined(separator: " · ")
        return Accounting(
            displayText: displayText,
            accessibilityLabel: components.joined(separator: ". ") + "."
        )
    }

    private static func reportedUsage(_ charges: [NativeRuntimeContextCharge]) -> String {
        guard !charges.isEmpty else { return "Actual reported tokens unavailable" }
        let input = reportedTotal(charges, keyPath: \.inputTokens)
        let output = reportedTotal(charges, keyPath: \.outputTokens)
        let total = reportedTotal(charges, keyPath: \.totalTokens)
        guard input != nil || output != nil || total != nil else { return "Actual reported tokens unavailable" }
        return "Actual reported tokens: \(reportedField(input, label: "input")), \(reportedField(output, label: "output")), \(reportedField(total, label: "total"))"
    }

    private static func reportedTotal(
        _ charges: [NativeRuntimeContextCharge],
        keyPath: KeyPath<NativeRuntimeTokenUsage, UInt64?>
    ) -> UInt64? {
        var sum: UInt64 = 0
        for charge in charges {
            guard let value = charge.reported?[keyPath: keyPath] else { return nil }
            sum += value
        }
        return sum
    }

    private static func reportedField(_ value: UInt64?, label: String) -> String {
        value.map { "\(groupedDecimal($0)) \(label)" } ?? "\(label) unavailable"
    }

    private static func receiptLabel(_ receipt: NativeRuntimeContextFinalReceipt) -> String? {
        switch receipt {
        case .notRequested: nil
        case .pending: "Summary usage pending"
        case .unknown: "Usage may be incomplete"
        case .confirmed: nil
        case .cleanupUnconfirmed: "Context processing stopped before cleanup was confirmed"
        }
    }

    private static func groupedDecimal<T: BinaryInteger>(_ value: T) -> String {
        let digits = String(value)
        guard digits.count > 3 else { return digits }
        var groups: [Substring] = []
        var end = digits.endIndex
        while end > digits.startIndex {
            let start = digits.index(end, offsetBy: -3, limitedBy: digits.startIndex) ?? digits.startIndex
            groups.append(digits[start..<end])
            end = start
        }
        return groups.reversed().joined(separator: ",")
    }
}
