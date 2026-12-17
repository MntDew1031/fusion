import SwiftUI

struct ChatContextStatusPresentation: Equatable {
    struct DetailRow: Equatable, Identifiable {
        let label: String
        let value: String

        var id: String { label }
    }

    static let maximumModelPresentationBytes = 64

    let displayText: String
    let accessibilityLabel: String
    let detailMessage: String?
    private(set) var details: [DetailRow]

    init?(accounting: NativeChatContextAccounting?,
          runtime: NativeRuntimeContextAccountingSnapshot? = nil,
          subscriptionDispatch: NativeSubscriptionDispatchGroup? = nil) {
        if let group = subscriptionDispatch {
            let base = Self(accounting: accounting, runtime: runtime)
            displayText = "Last request · Subscription request evidence"
            accessibilityLabel = displayText
            detailMessage = base?.detailMessage
                ?? "Native request metadata and local child writes. Backend receipt and applied reasoning are not established."
            details = base?.details ?? []
            details += Self.subscriptionDetails(group)
            return
        }
        guard let accounting else {
            guard let runtime, runtime.expectedCriticalReceipts != nil else { return nil }
            displayText = "Last request · Tool-state verification"
            accessibilityLabel = "Tool-state verification for the last request"
            detailMessage = "This records local request handling, not a successful answer or backend ingestion."
            details = Self.witnessDetails(runtime)
            return
        }

        let model = Self.boundedModel(accounting.dispatch.modelID)
        switch accounting.unplanned {
        case .some(.subscriptionProvider), .some(.plannerRefused):
            return nil
        case .some(.projectionMismatch):
            displayText = "Last request · Model \(model) · Input context not accounted"
            accessibilityLabel = "Last request. Originating model \(model). Input context was not accounted for this request."
            detailMessage = "Fusion used the existing conversation projection without planner accounting."
            details = Self.policyDetails(accounting.capacityPolicy) + [
                DetailRow(label: "Input accounting", value: "Unavailable for this request")
            ]
        case .none:
            guard let measurements = accounting.measurements,
                  let budget = accounting.budget else { return nil }
            let estimate = Self.groupedDecimal(measurements.estimatedInputTokens)
            let effectiveBudget = Self.groupedDecimal(budget.maximumEstimatedInputTokens)
            displayText = "Last request · Model \(model) · ~\(estimate) / \(effectiveBudget) input tokens"
            accessibilityLabel = "Last request. Originating model \(model). Estimated input \(estimate) tokens of an effective \(effectiveBudget) token budget."
            detailMessage = accounting.subscriptionReceiptCount == nil
                ? "Input tokens are estimated from planned text. Output and framing reserves are planning headroom, not a tokenizer or schema guarantee."
                : "Input tokens are estimated from planned text within Fusion's application envelope. The provider context window and internal prompt handling are unknown."
            details = Self.policyDetails(accounting.capacityPolicy) + [
                DetailRow(
                    label: "Conversation messages",
                    value: "\(Self.groupedDecimal(accounting.retainedSourceMessageCount)) kept · \(Self.groupedDecimal(accounting.omittedSourceMessageCount)) omitted"
                ),
                DetailRow(label: "Checkpoint", value: accounting.usedCheckpoint ? "Included" : "Not used")
            ] + (accounting.retrievedContextCount > 0 ? [
                DetailRow(
                    label: "Retrieved context items",
                    value: Self.groupedDecimal(accounting.retrievedContextCount)
                )
            ] : []) + (accounting.sourceRecallUnavailable ? [
                DetailRow(label: "Original source recall", value: "Unavailable for this request")
            ] : [])
        }
        if let receipts = accounting.subscriptionReceiptCount {
            details += [
                DetailRow(label: "Budget source", value: "Fusion application envelope"),
                DetailRow(label: "Provider context window", value: "Unknown"),
                DetailRow(label: "Subscription context", value: "Native transcript verified; backend handling not established"),
                DetailRow(label: "Critical tool states", value: "\(receipts) native receipts preserved"),
                DetailRow(label: "Summary preparation", value: "\(accounting.subscriptionSummaryAdmissions) native preparations attempted")
            ]
        }
        if let runtime, runtime.requestID == accounting.dispatch.requestID {
            details += Self.witnessDetails(runtime)
        }
    }

    private static func subscriptionDetails(_ group: NativeSubscriptionDispatchGroup) -> [DetailRow] {
        var rows = [DetailRow(label: "Backend-applied reasoning", value: "Unknown")]
        if group.summaryAdmissions > 0 {
            rows.append(.init(label: "Summary native preparation attempts", value: String(group.summaryAdmissions)))
            let observed = group.rows.filter { $0.identity.purpose == .archiveSummary }.count
            if observed < group.summaryAdmissions {
                rows.append(.init(label: "Summary dispatch evidence unavailable", value: "\(group.summaryAdmissions - observed) preparation attempt(s) have no recorded prepared handle"))
            }
        }
        if group.rows.isEmpty { rows.append(.init(label: "Subscription dispatch evidence", value: "Unavailable; no recorded prepared handle")) }
        for (index, snapshot) in group.rows.enumerated() {
            let name = snapshot.identity.purpose == .archiveSummary ? "Summary \(index + 1)" : "Conversation"
            func row(_ label: String, _ value: String) -> DetailRow { .init(label: name + " · " + label, value: value) }
            rows += [
                row("Native request", NativeSubscriptionEvidenceToken(snapshot.identity.requestID).label),
                row("Preparation", "Native prepared handle created"),
                row("Captured connection fingerprint", snapshot.identity.connectionSHA256 ?? "Not provided"),
                row("Selected model", snapshot.identity.selectedModel.label),
                row("Requested reasoning", snapshot.identity.requestedEffort.label),
                row("Serialized model", snapshot.metadataInconsistent ? "Evidence inconsistent" : (snapshot.serializedModel?.label ?? "Unavailable")),
                row("Serialized reasoning", snapshot.metadataInconsistent ? "Evidence inconsistent" : (snapshot.serializedEffort?.label ?? "Unavailable")),
                row("Input child write", snapshot.inputWrite.label)
            ]
            if snapshot.claudeIgnoredMetadataCount > 0 {
                rows.append(row("Ignored Claude metadata (bounded)", String(snapshot.claudeIgnoredMetadataCount)))
            }
            if snapshot.identity.provider == .codex { rows.append(row("Model child write", snapshot.modelWrite.label)) }
        }
        return rows
    }

    private static func witnessDetails(_ runtime: NativeRuntimeContextAccountingSnapshot) -> [DetailRow] {
        guard let expected = runtime.expectedCriticalReceipts else { return [] }
        let evidence: String
        if let witness = runtime.requestWitness {
            evidence = "\(expected) receipts preserved exactly once · request \(witness.invocation)"
        } else {
            evidence = "\(expected) receipts planned · transport evidence unavailable"
        }
        return [
            DetailRow(label: "Critical tool states", value: evidence),
            DetailRow(label: "Request evidence", value: runtime.requestWitness == nil
                ? "No HTTP response witnessed; sending is uncertain" : "HTTP transport responded"),
            DetailRow(label: "Backend receipt", value: "Not established")
        ]
    }

    private static func policyDetails(
        _ policy: NativeChatContextBudgetPolicy.Resolution?
    ) -> [DetailRow] {
        guard let policy else { return [] }
        return [
            DetailRow(label: "Model capacity", value: "\(groupedDecimal(policy.capacity.limit)) tokens"),
            DetailRow(label: "Capacity source", value: provenanceLabel(policy.capacity.provenance)),
            DetailRow(label: "Context verification", value: policy.capacity.source == .liveProven ? "Verified for this route" : "Not verified"),
            DetailRow(label: "Planning input budget", value: "\(groupedDecimal(policy.budget.maximumEstimatedInputTokens)) estimated tokens"),
            DetailRow(label: "Output reserve", value: "\(groupedDecimal(policy.outputReserve)) tokens"),
            DetailRow(label: "Framing reserve", value: "\(groupedDecimal(policy.framingReserve)) tokens"),
            DetailRow(
                label: "Model input allowance",
                value: "\(groupedDecimal(policy.modelInputAllowance)) estimated tokens"
            )
        ]
    }

    private static func provenanceLabel(_ provenance: NativeModelContextCapacityProvenance) -> String {
        switch provenance {
        case .manual: "Manual setting"
        case .advertised: "Reported by provider"
        case .fallback: "Fusion fallback"
        }
    }

    private static func groupedDecimal(_ value: Int) -> String {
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

    private static func boundedModel(_ value: String) -> String {
        guard value.utf8.count > maximumModelPresentationBytes else { return value }
        let ellipsis = "…"
        let availableBytes = maximumModelPresentationBytes - ellipsis.utf8.count
        let prefixBudget = availableBytes * 2 / 3
        let suffixBudget = availableBytes - prefixBudget

        var prefix: [Character] = [], prefixBytes = 0
        for character in value {
            let bytes = String(character).utf8.count
            guard prefixBytes + bytes <= prefixBudget else { break }
            prefix.append(character)
            prefixBytes += bytes
        }

        var reversedSuffix: [Character] = [], suffixBytes = 0
        for character in value.reversed() {
            let bytes = String(character).utf8.count
            guard suffixBytes + bytes <= suffixBudget else { break }
            reversedSuffix.append(character)
            suffixBytes += bytes
        }
        return String(prefix) + ellipsis + String(reversedSuffix.reversed())
    }
}

struct ChatContextStatusView: View {
    let presentation: ChatContextStatusPresentation?
    let memoryUnavailable: Bool
    var verifyContextCapacity: (() -> Void)? = nil
    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var showsDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let presentation {
                Button {
                    showsDetails.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "gauge")
                            .accessibilityHidden(true)
                        Text(presentation.displayText)
                            .monospacedDigit()
                            .contentTransition(reduceMotion ? .identity : .numericText())
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: presentation.displayText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.down")
                            .imageScale(.small)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(Spectrum.secondary)
                .accessibilityLabel(presentation.accessibilityLabel)
                .accessibilityHint("Shows context details for the last request")
                .accessibilityIdentifier("chat.contextStatus")
                .popover(isPresented: $showsDetails, arrowEdge: .bottom) {
                    detailsPopover(presentation)
                }
            }

            if memoryUnavailable {
                Label("Saved context memory is unavailable", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(Spectrum.secondary)
                    .help("Chat can continue, but saved context checkpoints are unavailable.")
                    .accessibilityLabel("Saved context memory is unavailable. Chat can continue, but saved context checkpoints are unavailable.")
                    .accessibilityIdentifier("chat.contextMemoryUnavailable")
            }
        }
    }

    private func detailsPopover(_ presentation: ChatContextStatusPresentation) -> some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Last request context")
                    .font(.headline)

                if let message = presentation.detailMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(Spectrum.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !presentation.details.isEmpty {
                    Divider()
                    Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
                        ForEach(presentation.details) { detail in
                            GridRow {
                                Text(detail.label)
                                    .foregroundStyle(Spectrum.secondary)
                                Text(detail.value)
                                    .monospacedDigit()
                                    .contentTransition(reduceMotion ? .identity : .numericText())
                                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: detail.value)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .font(.caption)
                }
                if let verifyContextCapacity {
                    Button("Verify Context Capacity…") {
                        showsDetails = false
                        verifyContextCapacity()
                    }
                    .help("Open Models settings to verify chat context capacity with synthetic text. Verification can occupy the node for several minutes.")
                }
            }
            .padding(16)
        }
        .frame(width: 360)
        .frame(maxHeight: 480)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.contextStatusDetails")
    }
}
