import SwiftUI

struct NativeUsageSettingsView: View {
    let store: NativeModelUsageStore
    @Environment(NativeModelConnectionStore.self) private var connections: NativeModelConnectionStore?
    @State private var requestLimit = ""
    @State private var inputLimit = ""
    @State private var dailyRequestLimit = ""
    @State private var dailyInputLimit = ""
    @State private var saving = false
    @State private var failure: String?

    var body: some View {
        Form {
            Section("Usage limits") {
                Text("Daily limits reset at local midnight; monthly limits reset on the first day of the month. Leave a limit blank to turn it off.")
                    .foregroundStyle(.secondary)
                TextField("Monthly requests", text: $requestLimit)
                    .accessibilityIdentifier("usage.requestLimit")
                    .settingsAnchor(.monthlyRequests)
                TextField("Monthly input tokens (estimated when unavailable)", text: $inputLimit)
                    .accessibilityIdentifier("usage.inputLimit")
                    .settingsAnchor(.monthlyTokens)
                TextField("Daily requests", text: $dailyRequestLimit)
                    .accessibilityIdentifier("usage.dailyRequestLimit")
                    .settingsAnchor(.dailyRequests)
                TextField("Daily input tokens (estimated when unavailable)", text: $dailyInputLimit)
                    .accessibilityIdentifier("usage.dailyInputLimit")
                    .settingsAnchor(.dailyTokens)
                Button("Save limits") {
                    guard let policy else { return }
                    saving = true
                    Task {
                        defer { saving = false }
                        do { try await store.setPolicy(policy); failure = nil }
                        catch { failure = error.localizedDescription }
                    }
                }
                .disabled(saving || policy == nil || policy == store.policy || store.errorMessage != nil)
                .accessibilityIdentifier("usage.saveLimits")
                if policy == nil { Text("Enter positive whole numbers or leave the fields blank.") }
                if let error = failure ?? store.errorMessage {
                    Text(error)
                    Button("Reload Usage") { Task { await store.load() } }
                }
            }
            .disabled(!store.isLoaded && store.errorMessage == nil)

            Section {
                Text("Input totals include estimates when a provider does not report usage. Output and total tokens include only reported values. Unfinished requests can retain estimates after an interruption.")
                Text("Daily tracking begins with this version; earlier monthly totals remain available. OpenRouter credits are shown only when reported, and are not a subscription bill or a dollar estimate.")
            }
            .foregroundStyle(.secondary)
            monthSection(store.currentDay, "Today")
            monthSection(store.currentMonth, "This month")
            monthSection(store.previousMonth, "Previous month")
        }
        .formStyle(.grouped)
        .accessibilityIdentifier("settings.usage")
        .onChange(of: store.policy, initial: true) { _, policy in
            requestLimit = policy.requestLimit.map(String.init) ?? ""
            inputLimit = policy.inputTokenLimit.map(String.init) ?? ""
            dailyRequestLimit = policy.dailyRequestLimit.map(String.init) ?? ""
            dailyInputLimit = policy.dailyInputTokenLimit.map(String.init) ?? ""
        }
        .onAppear { store.refreshCalendar() }
    }

    private var policy: NativeModelUsagePolicy? {
        let request = requestLimit.trimmingCharacters(in: .whitespaces)
        let input = inputLimit.trimmingCharacters(in: .whitespaces)
        let dailyRequest = dailyRequestLimit.trimmingCharacters(in: .whitespaces)
        let dailyInput = dailyInputLimit.trimmingCharacters(in: .whitespaces)
        let result = NativeModelUsagePolicy(requestLimit: Int(request), inputTokenLimit: Int(input),
            dailyRequestLimit: Int(dailyRequest), dailyInputTokenLimit: Int(dailyInput))
        guard (request.isEmpty || result.requestLimit != nil), (input.isEmpty || result.inputTokenLimit != nil),
              (dailyRequest.isEmpty || result.dailyRequestLimit != nil),
              (dailyInput.isEmpty || result.dailyInputTokenLimit != nil), result.isValid else { return nil }
        return result
    }

    private func reportLabel(_ name: String, tokens: Int?, reports: Int?, requests: Int) -> String {
        guard let tokens else { return "\(name): unavailable" }
        return "\(name): \(tokens.formatted()) reported · \(reports ?? 0) of \(requests) requests"
    }

    private func monthSection(_ month: NativeModelUsageMonth, _ title: String) -> some View {
        Section("\(title) · \(month.month)") {
            LabeledContent("Requests", value: month.requests.formatted())
            LabeledContent(month.inputLabel, value: month.inputTokens.formatted())
            Text(reportLabel("Output tokens", tokens: month.reportedOutputTokens,
                             reports: month.outputReportingRequests, requests: month.requests))
            Text(reportLabel("Total tokens", tokens: month.reportedTotalTokens,
                             reports: month.totalReportingRequests, requests: month.requests))
            if let cost = month.reportedCostMicros {
                Text("Reported OpenRouter credits: \((Double(cost) / 1_000_000).formatted(.number.precision(.fractionLength(0...6)))) · \(month.costReportingRequests) requests reported")
            }
            ForEach(month.rows.sorted { ($0.route, $0.modelID) < ($1.route, $1.modelID) }) { row in
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(row.modelID) · \(displayName(for: row))")
                    Text("\(row.requests.formatted()) requests · \(row.inputTokens.formatted()) \(row.inputLabel.lowercased())")
                        .foregroundStyle(.secondary)
                    Text(reportLabel("Output tokens", tokens: row.reportedOutputTokens,
                                     reports: row.outputReportingRequests, requests: row.requests))
                        .foregroundStyle(.secondary)
                    Text(reportLabel("Total tokens", tokens: row.reportedTotalTokens,
                                     reports: row.totalReportingRequests, requests: row.requests))
                        .foregroundStyle(.secondary)
                    if let micros = row.reportedCostMicros {
                        Text("Reported OpenRouter credits: \((Double(micros) / 1_000_000).formatted(.number.precision(.fractionLength(0...6)))) · \(row.costReportingRequests ?? 0) of \(row.requests) requests")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Cost unavailable · no reported charge")
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func displayName(for row: NativeModelUsageRow) -> String {
        guard let id = UUID(uuidString: row.route) else { return row.routeDisplayName }
        return connections?.named?.connection(id)?.name ?? "Removed connection"
    }
}

struct NativeModelLimitNotice: View {
    let chat: NativeChatPaneStore
    var estimatedInputTokens: Int? = nil
    @AppStorage(NativeSettingsTab.storageKey) private var settingsTab = NativeSettingsTab.models
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let usage = chat.modelUsage {
            let projected = estimatedInputTokens.flatMap { usage.admissionNotice(estimatedInputTokens: $0) }
            let warnings = projected.map { [$0] } ?? usage.currentMonth.limitWarnings(for: usage.policy)
            let dailyBlocked = usage.currentLimitError == .dailyLimitReached ||
                chat.errorMessage == NativeModelUsageError.dailyLimitReached.localizedDescription
            let blocked = chat.modelUsageLimitReached || dailyBlocked ||
                chat.errorMessage == NativeModelUsageError.limitReached.localizedDescription
            if blocked || !warnings.isEmpty {
                HStack {
                    NativeDismissibleNoticeStrip(identity: "modelLimit:\(dailyBlocked):\(blocked):\(warnings.joined(separator: "|"))") {
                        Text(blocked ? (dailyBlocked ? "Daily limit reached" : "Monthly limit reached")
                            : warnings.joined(separator: " · "))
                    }
                    if blocked {
                        Button("Open Usage") {
                            settingsTab = .usage
                            openWindow(id: FusionSettingsView.windowID)
                        }
                        .buttonStyle(.link)
                        .help(dailyBlocked ? "Daily limit reached. Open Usage in Settings." : "Monthly limit reached. Open Usage in Settings.")
                        .accessibilityHint(dailyBlocked ? "Daily limit reached." : "Monthly limit reached.")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("chat.monthlyLimitNotice")
            }
        }
    }
}
