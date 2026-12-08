import Foundation
import FusionCore
import Observation

/// Deliberately contains no transcript, tool output, path, command, review
/// payload, response snapshot, or reusable authority.
struct NativeAgentRunHistoryRow: Identifiable, Equatable, Sendable {
    enum Route: String, CaseIterable, Codable, Sendable {
        case local, remote, unknown
        var label: String {
            switch self { case .local: "Local"; case .remote: "Remote"; case .unknown: "Route not recorded" }
        }
    }
    struct Tool: Equatable, Sendable {
        let sequence: Int
        let name: String
        let outcome: NativeChatToolOutcomeStatus?
        let delivery: NativeChatToolDelivery
        let review: NativeChatToolReviewDisposition?
    }
    var id: String { (threadID?.uuidString ?? "side") + ":" + executionID }
    let threadID: UUID?
    var isSideChat: Bool { threadID == nil }
    let executionID: String
    let modelID: String
    let providerKind: String
    let route: Route
    let startedAtMilliseconds: Int64
    let completedAtMilliseconds: Int64?
    let status: NativeChatExecutionStatus
    let failureCode: NativeChatExecutionFailureCode?
    let tokenUsage: NativeChatTokenUsage?
    let tools: [Tool]

    init(threadID: UUID, execution: NativeChatExecutionRecord, tools: [NativeChatToolRecord], route: Route = .unknown) {
        self.threadID = threadID; executionID = execution.executionID
        modelID = execution.modelID; providerKind = execution.providerKind
        self.route = route
        startedAtMilliseconds = execution.startedAtMilliseconds
        completedAtMilliseconds = execution.completedAtMilliseconds
        status = execution.status; failureCode = execution.failureCode; tokenUsage = execution.tokenUsage
        self.tools = tools.filter { $0.executionID == execution.executionID }.sorted { $0.sequence < $1.sequence }.map {
            Tool(sequence: $0.sequence, name: $0.toolName, outcome: $0.outcome?.status,
                 delivery: $0.delivery, review: $0.review?.disposition)
        }
    }

    init(executionID: String, sideReceipt: NativeSideChatRunHistoryReceipt) {
        threadID = nil
        self.executionID = executionID
        modelID = sideReceipt.modelID
        providerKind = ""
        route = sideReceipt.route
        startedAtMilliseconds = sideReceipt.startedAtMilliseconds
        completedAtMilliseconds = sideReceipt.completedAtMilliseconds
        status = sideReceipt.status
        failureCode = nil
        tokenUsage = sideReceipt.tokenUsage
        tools = []
    }

    static func project(_ thread: NativeChatThreadRecord, routes: [String: NativeMainChatRouteReceipt]) -> [Self] {
        let grouped = Dictionary(grouping: thread.toolHistory?.records ?? [], by: \.executionID)
        return thread.executions.map { execution in
            let key = thread.id.uuidString + ":" + execution.executionID
            let locality = routes[key].flatMap { $0.startedAtMilliseconds == execution.startedAtMilliseconds ? $0.route : nil }
            return Self(threadID: thread.id, execution: execution,
                        tools: grouped[execution.executionID] ?? [], route: locality ?? .unknown)
        }
    }

    func matches(query: String, threadID: UUID?, modelID: String?, route: Route?, status: NativeChatExecutionStatus?) -> Bool {
        if let threadID, self.threadID != threadID { return false }
        if let modelID, self.modelID != modelID { return false }
        if let route, self.route != route { return false }
        if let status, self.status != status { return false }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || [(self.threadID?.uuidString ?? "Side Chat"), executionID, self.modelID, providerKind, self.status.rawValue]
            .contains { $0.localizedCaseInsensitiveContains(term) }
    }
}

extension NativeChatLibraryService {
    /// Revision-pinned paging is the same admitted read path as the transcript.
    /// Map each page immediately; never retain its message or tool body data.
    func executionHistory() async throws -> [NativeAgentRunHistoryRow] {
        guard state == .ready else { throw NativeChatLibraryServiceError.notReady }
        let sourceGeneration = generation, lifecycle = archiveHistoryReadRevision
        let ledgerRevision = agentRunHistory?.revision
        let snapshot = try? await agentRunHistory?.snapshot()
        let routes = snapshot?.mainRoutes ?? [:]
        let ids = threads.map(\.id)
        var rows: [String: NativeAgentRunHistoryRow] = [:]
        for id in ids {
            var cursor: NativeChatLogicalHistoryPageCursor?
            repeat {
                try Task.checkCancellation()
                guard sourceGeneration == generation, lifecycle == archiveHistoryReadRevision else {
                    throw NativeChatLibraryServiceError.staleSelection
                }
                let projected: [NativeAgentRunHistoryRow]
                if usesFolderStorage {
                    let page = try await readOnlyArchivePage(threadID: id, before: cursor)
                    projected = NativeAgentRunHistoryRow.project(page.chunk, routes: routes)
                    cursor = page.earlier
                } else {
                    projected = thread(id: id).map { NativeAgentRunHistoryRow.project($0, routes: routes) } ?? []
                    cursor = nil
                }
                for row in projected where rows[row.id] == nil { rows[row.id] = row }
                guard rows.count <= 20_000 else { throw NativeAgentRunHistoryError.limit }
            } while cursor != nil
        }
        guard sourceGeneration == generation, lifecycle == archiveHistoryReadRevision,
              ledgerRevision == agentRunHistory?.revision else {
            throw NativeChatLibraryServiceError.staleSelection
        }
        for (identity, receipt) in snapshot?.sideRuns ?? [:] {
            let row = NativeAgentRunHistoryRow(executionID: identity, sideReceipt: receipt)
            rows[row.id] = row
        }
        return rows.values.sorted {
            $0.startedAtMilliseconds == $1.startedAtMilliseconds ? $0.id < $1.id :
                $0.startedAtMilliseconds > $1.startedAtMilliseconds
        }
    }
}

enum NativeAgentRunHistoryError: Error, LocalizedError {
    case invalidPreferences, limit, stale
    var errorDescription: String? {
        switch self {
        case .invalidPreferences: "Execution-history preferences could not be read or saved. Existing records were preserved."
        case .limit: "Execution history reached its display or removal limit. Existing records were preserved."
        case .stale: "This run changed after the confirmation opened. Refresh execution history and try again."
        }
    }
}

/// Only identity exclusions are saved, scoped to the owning local profile.
/// Removing a row never changes the chat's canonical execution/tool receipts.
@MainActor
final class NativeAgentRunHistoryExclusions {
    private let defaults: UserDefaults
    let key: String
    init(ownerID: LocalProfileID, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        key = "fusion.agentRunHistory.excluded.v1." + ownerID.rawValue.uuidString
    }
    func load() throws -> Set<String> {
        guard let value = defaults.object(forKey: key) else { return [] }
        guard let ids = value as? [String], ids.count <= 10_000,
              ids.allSatisfy(Self.validID), Set(ids).count == ids.count else {
            throw NativeAgentRunHistoryError.invalidPreferences
        }
        return Set(ids)
    }
    func removeFromHistory(_ id: String) throws {
        guard Self.validID(id) else { throw NativeAgentRunHistoryError.invalidPreferences }
        var ids = try load()
        guard ids.contains(id) || ids.count < 10_000 else { throw NativeAgentRunHistoryError.limit }
        ids.insert(id)
        defaults.set(ids.sorted(), forKey: key)
        guard try load() == ids else { throw NativeAgentRunHistoryError.invalidPreferences }
    }
    private static func validID(_ value: String) -> Bool {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "side" || UUID(uuidString: String(parts[0])) != nil,
              (1...64).contains(parts[1].utf8.count) else { return false }
        return parts[1].utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }
    }
}

@MainActor @Observable
final class NativeAgentRunHistoryStore {
    struct RemovalConfirmation: Identifiable {
        let id = UUID()
        let row: NativeAgentRunHistoryRow
        fileprivate let generation: UInt64
        fileprivate let storeID: UUID
    }
    @ObservationIgnored private let storeID = UUID()
    private(set) var rows: [NativeAgentRunHistoryRow] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private var sourceGeneration: UInt64?
    var hasCurrentSnapshot: Bool {
        !isLoading && errorMessage == nil && library.state == .ready && sourceGeneration == library.generation
    }
    private var loadID = UUID()
    @ObservationIgnored private let library: NativeChatLibraryService
    @ObservationIgnored private let exclusions: NativeAgentRunHistoryExclusions
    init(library: NativeChatLibraryService, defaults: UserDefaults = .standard) {
        self.library = library
        exclusions = NativeAgentRunHistoryExclusions(ownerID: library.ownerID, defaults: defaults)
    }
    func reload() async {
        let id = UUID(); loadID = id; isLoading = true; errorMessage = nil
        defer { if loadID == id { isLoading = false } }
        let generation = library.generation
        do {
            let result = try await library.executionHistory()
            try Task.checkCancellation()
            guard loadID == id, library.generation == generation else { return }
            let hidden = try exclusions.load()
            rows = result.filter { !hidden.contains($0.id) }; sourceGeneration = generation
            errorMessage = library.agentRunHistory?.errorMessage
        } catch is CancellationError { return }
        catch {
            guard loadID == id else { return }
            errorMessage = (error as? NativeAgentRunHistoryError)?.localizedDescription
                ?? "Execution history changed or could not be read. Refresh to try again."
        }
    }
    func confirmRemoval(_ row: NativeAgentRunHistoryRow) -> RemovalConfirmation? {
        guard !isLoading, library.state == .ready, let generation = sourceGeneration,
              generation == library.generation, row.status != .running, rows.contains(row) else { return nil }
        return RemovalConfirmation(row: row, generation: generation, storeID: storeID)
    }
    func remove(_ confirmation: RemovalConfirmation) {
        let row = confirmation.row
        do {
            guard confirmation.storeID == storeID, confirmation.generation == sourceGeneration,
                  !isLoading, library.state == .ready, library.generation == sourceGeneration,
                  row.status != .running, rows.contains(row) else { throw NativeAgentRunHistoryError.stale }
            try exclusions.removeFromHistory(row.id)
            rows.removeAll { $0.id == row.id }; errorMessage = nil
        } catch { errorMessage = error.localizedDescription }
    }
}
