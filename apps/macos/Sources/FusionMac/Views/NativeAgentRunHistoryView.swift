import FusionCore
import SwiftUI

struct NativeAgentRunHistoryView: View {
    @Environment(\.dismiss) private var dismiss
    let library: NativeChatLibraryService
    let threadID: UUID?
    @State private var store: NativeAgentRunHistoryStore
    @State private var query = ""
    @State private var chatFilter: String
    @State private var modelFilter = ""
    @State private var routeFilter = ""
    @State private var statusFilter = ""
    @State private var removal: NativeAgentRunHistoryStore.RemovalConfirmation?

    private struct ReloadKey: Equatable {
        let generation: UInt64
        let ledger: UInt64?
    }

    init(library: NativeChatLibraryService, threadID: UUID? = nil, defaults: UserDefaults = .standard) {
        self.library = library
        self.threadID = threadID
        _store = State(initialValue: NativeAgentRunHistoryStore(library: library, defaults: defaults))
        _chatFilter = State(initialValue: threadID?.uuidString ?? "")
    }

    private var filtered: [NativeAgentRunHistoryRow] {
        store.rows.filter { row in
            (chatFilter != "side" || row.isSideChat) &&
            row.matches(query: "", threadID: UUID(uuidString: chatFilter),
                modelID: modelFilter.isEmpty ? nil : modelFilter,
                route: NativeAgentRunHistoryRow.Route(rawValue: routeFilter),
                status: NativeChatExecutionStatus(rawValue: statusFilter)) &&
            (row.matches(query: query, threadID: nil, modelID: nil, route: nil, status: nil) ||
             row.threadID.map(chatTitle)?.localizedCaseInsensitiveContains(query.trimmingCharacters(in: .whitespacesAndNewlines)) == true)
        }
    }

    private var perThreadTotals: String? {
        guard store.hasCurrentSnapshot, let id = UUID(uuidString: chatFilter),
              let thread = library.thread(id: id) else { return nil }
        let messageCount: Int
        if library.usesFolderStorage {
            guard let savedCount = library.folderMessageCount(threadID: id) else { return nil }
            messageCount = savedCount
        } else { messageCount = thread.messages.count }
        let rows = filtered
        let tools = rows.flatMap(\.tools)
        let completed = tools.filter { $0.outcome == .completed }.count
        let waiting = rows.filter { $0.status == .running }.flatMap(\.tools)
            .filter { $0.review == .awaitingDecision }.count
        return "\(messageCount) messages · \(tools.count) tool \(tools.count == 1 ? "call" : "calls") · \(completed) completed · \(waiting) waiting"
    }

    private var chatFilterIDs: [String] {
        var ids = Set(store.rows.compactMap { $0.threadID?.uuidString })
        if let threadID, library.thread(id: threadID) != nil { ids.insert(threadID.uuidString) }
        return ids.sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Execution history").font(.title2.bold())
                Spacer()
                Button("Refresh") { Task { await store.reload() } }.disabled(store.isLoading)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("Saved run receipts only. Side Chat records keep timing, model, route, tokens and outcome without conversation text.")
                .font(.callout).foregroundStyle(.secondary)
            TextField("Search chat, model, provider or run ID", text: $query)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("agentRunHistory.search")
            HStack {
                Picker("Chat", selection: $chatFilter) {
                    Text("All chats").tag("")
                    if store.rows.contains(where: \.isSideChat) { Text("Side Chat").tag("side") }
                    ForEach(chatFilterIDs, id: \.self) { id in
                        Text("\(UUID(uuidString: id).map(chatTitle) ?? "Chat") · \(id.prefix(8))").tag(id)
                    }
                }
                Picker("Model", selection: $modelFilter) {
                    Text("All models").tag("")
                    ForEach(Array(Set(store.rows.map(\.modelID))).sorted(), id: \.self) { Text($0).tag($0) }
                }
                Picker("Route", selection: $routeFilter) {
                    Text("All routes").tag("")
                    ForEach(NativeAgentRunHistoryRow.Route.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
                }
                Picker("Outcome", selection: $statusFilter) {
                    Text("All outcomes").tag("")
                    ForEach(["running", "complete", "cancelled", "interrupted", "error"], id: \.self) { Text($0.capitalized).tag($0) }
                }
            }
            Text("Older runs and runs whose route could not be saved appear under Route not recorded.")
                .font(.caption).foregroundStyle(.secondary)
            if let error = store.errorMessage {
                Text(error).foregroundStyle(.red).accessibilityIdentifier("agentRunHistory.error")
            }
            if store.isLoading { ProgressView("Reading saved receipts…") }
            if let totals = perThreadTotals {
                Text(totals).font(.callout.weight(.medium))
                    .accessibilityIdentifier("agentRunHistory.totals")
                Text("Message count covers this chat. Tool totals match the filters.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            List(filtered) { row in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(row.modelID).font(.headline)
                        Text(row.status.rawValue.capitalized).foregroundStyle(.secondary)
                        Spacer()
                        Button("Remove from execution history…", role: .destructive) { removal = store.confirmRemoval(row) }
                            .disabled(row.status == .running || store.isLoading)
                    }
                    if let threadID = row.threadID {
                        Text("\(chatTitle(threadID)) · \(row.providerKind) · \(row.route.label)")
                            .font(.caption).textSelection(.enabled)
                        Text("Chat ID: \(threadID.uuidString)").font(.caption2).foregroundStyle(.secondary)
                    } else {
                        Text("Side Chat · \(row.route.label)").font(.caption)
                    }
                    Text("Started \(date(row.startedAtMilliseconds)) · Ended \(row.completedAtMilliseconds.map(date) ?? "not recorded")")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(tokens(row.tokenUsage)).font(.caption)
                    if let failure = row.failureCode { Text("Failure: \(failure.rawValue)").font(.caption) }
                    if row.tools.isEmpty {
                        if !row.isSideChat {
                            Text("No saved tool or approval receipts").font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        DisclosureGroup("\(row.tools.count) saved tool receipts") {
                            ForEach(Array(row.tools.enumerated()), id: \.offset) { _, tool in
                                Text("\(tool.name) · \(tool.outcome?.rawValue ?? "outcome not recorded") · \(tool.delivery.rawValue) · \(review(tool.review))")
                                    .font(.caption)
                            }
                        }
                    }
                }.padding(.vertical, 6)
            }
            .overlay { if filtered.isEmpty && !store.isLoading { Text("No matching saved runs").foregroundStyle(.secondary) } }
            .accessibilityIdentifier("agentRunHistory.rows")
            Text("Removing a run from this view preserves its chat and saved receipts. Removal applies to this local profile.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20).frame(minWidth: 800, minHeight: 520)
        .task(id: ReloadKey(generation: library.generation, ledger: library.agentRunHistory?.revision)) {
            await store.reload()
        }
        .onChange(of: threadID) { _, next in
            chatFilter = next?.uuidString ?? ""
        }
        .alert("Remove from execution history?", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        )) {
            Button("Cancel", role: .cancel) { removal = nil }
            Button("Remove from execution history", role: .destructive) {
                if let confirmation = removal { store.remove(confirmation) }
                removal = nil
            }
        } message: { Text("The chat and its saved execution, tool and approval receipts are preserved.") }
    }

    // A title already visible in the chat list is presentation only. It is not
    // copied into run metadata, receipts, exclusions or the usage ledger.
    private func chatTitle(_ id: UUID) -> String { library.thread(id: id)?.title ?? "Chat" }

    private func date(_ milliseconds: Int64) -> String {
        Date(timeIntervalSince1970: Double(milliseconds) / 1_000).formatted(date: .abbreviated, time: .standard)
    }
    private func tokens(_ usage: NativeChatTokenUsage?) -> String {
        guard let usage else { return "Reported tokens: not recorded" }
        return "Reported tokens · input \(usage.inputTokens.map(String.init) ?? "unknown") · output \(usage.outputTokens.map(String.init) ?? "unknown") · total \(usage.totalTokens.map(String.init) ?? "unknown")"
    }
    private func review(_ disposition: NativeChatToolReviewDisposition?) -> String {
        switch disposition {
        case .none: "no saved approval receipt"
        case .awaitingDecision: "approval was requested"
        case .acceptedForThisAttempt: "approved for that attempt"
        case .declined: "approval declined"
        case .interrupted: "approval interrupted"
        case .cancelled: "approval cancelled"
        }
    }
}
