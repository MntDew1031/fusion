import Darwin
import Foundation
import FusionCore
import Observation

/// Locality uses the admitted connection snapshot. No endpoint or account
/// identity is added to the history record.
extension NativeAgentRunHistoryRow.Route {
    static func recorded(for provider: NativeLocalModelProvider) -> Self {
        if provider.kind.isSubscription { return .remote }
        guard let canonical = try? NativeModelEndpoint.canonicalBaseURL(provider.baseUrl, kind: provider.kind,
                  allowTailscaleName: provider.networkRoute?.path == .tailscale),
              let rawHost = URLComponents(string: canonical)?.host else { return .unknown }
        if provider.kind.publicAPIEndpoint != nil { return .remote }
        if provider.networkRoute != nil { return .local }
        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || host.hasPrefix("127.") {
            return .local
        }
        // A raw CGNAT address or a .local name does not establish a verified
        // route into the user's own network.
        guard !NativeAwayRouting.isTailscaleAddress(host, allowIPv6: true),
              !NativeAwayRouting.isLocalDNSHost(host) else { return .remote }
        return NativeAwayRouting.isHomeAddress(canonical) ? .local : .remote
    }
}

enum NativeAgentRunLedgerError: Error, LocalizedError, Equatable, Sendable {
    case unavailable, invalid, capacity, duplicate, stale

    var errorDescription: String? {
        switch self {
        case .unavailable, .invalid, .stale:
            "Fusion could not verify local execution history. Existing records were preserved."
        case .capacity:
            "Fusion reached its local execution-history storage limit."
        case .duplicate:
            "This execution was already recorded. Fusion did not send it again."
        }
    }
}

struct NativeSideChatRunHistoryReceipt: Codable, Equatable, Sendable {
    let modelID: String
    let route: NativeAgentRunHistoryRow.Route
    let startedAtMilliseconds: Int64
    var completedAtMilliseconds: Int64?
    var status: NativeChatExecutionStatus
    var tokenUsage: NativeChatTokenUsage?

    var isValid: Bool {
        guard NativeModelEndpoint.validModelID(modelID), startedAtMilliseconds >= 0 else { return false }
        switch status {
        case .running, .interrupted:
            return completedAtMilliseconds == nil && tokenUsage == nil
        case .complete, .cancelled, .error:
            return completedAtMilliseconds.map { $0 >= startedAtMilliseconds } == true
        }
    }
}

struct NativeMainChatRouteReceipt: Codable, Equatable, Sendable {
    let startedAtMilliseconds: Int64
    let route: NativeAgentRunHistoryRow.Route
}

struct NativeAgentRunLedgerDocument: Codable, Equatable, Sendable {
    var version = 1
    let ownerID: LocalProfileID
    var revision: UInt64 = 0
    var mainRoutes: [String: NativeMainChatRouteReceipt] = [:]
    var sideRuns: [String: NativeSideChatRunHistoryReceipt] = [:]

    static func validRequestID(_ id: String) -> Bool {
        (1...64).contains(id.utf8.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func validMainID(_ id: String) -> Bool {
        let parts = id.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, UUID(uuidString: String(parts[0]))?.uuidString == String(parts[0]) else { return false }
        return validRequestID(String(parts[1]))
    }

    var isValid: Bool {
        version == 1 && mainRoutes.count <= 100_000 && sideRuns.count <= 20_000 &&
            mainRoutes.allSatisfy { Self.validMainID($0.key) && $0.value.startedAtMilliseconds >= 0 } &&
            sideRuns.allSatisfy { Self.validRequestID($0.key) && $0.value.isValid }
    }
}

/// Metadata ledger for one open chat profile. The app opens it only after
/// chats-v2 has acquired its profile session lock. Startup can then settle
/// orphaned running rows as interrupted without observing provider state.
@MainActor @Observable final class NativeAgentRunHistoryLedger {
    struct SideTicket: Sendable {
        fileprivate let storeID: UUID
        fileprivate let requestID: String
    }

    private(set) var revision: UInt64 = 0
    private(set) var errorMessage: String?
    @ObservationIgnored private let authority = UUID()
    @ObservationIgnored private let disk: NativeAgentRunHistoryDisk

    init(rootURL: URL, ownerID: LocalProfileID) {
        disk = NativeAgentRunHistoryDisk(rootURL: rootURL, ownerID: ownerID)
    }

    func load() async throws {
        do {
            try await disk.load()
            errorMessage = nil
        } catch {
            errorMessage = NativeAgentRunLedgerError.unavailable.localizedDescription
            throw NativeAgentRunLedgerError.unavailable
        }
    }

    func snapshot() async throws -> NativeAgentRunLedgerDocument {
        try await disk.snapshot()
    }

    func recordMain(threadID: UUID, execution: NativeChatExecutionRecord,
                    route: NativeAgentRunHistoryRow.Route) async throws {
        let key = threadID.uuidString + ":" + execution.executionID
        try await mutate { document in
            let record = NativeMainChatRouteReceipt(startedAtMilliseconds: execution.startedAtMilliseconds, route: route)
            if let prior = document.mainRoutes[key] {
                // Retrying the same internal mutation is harmless; this is
                // never an admission grant for a second model invocation.
                guard prior == record else { throw NativeAgentRunLedgerError.duplicate }
                return
            }
            document.mainRoutes[key] = record
        }
    }

    func beginSideChat(requestID: String, provider: NativeLocalModelProvider) async throws -> SideTicket {
        let start = try NativeChatMessageRecord.milliseconds(Date())
        let record = NativeSideChatRunHistoryReceipt(modelID: provider.modelId,
            route: .recorded(for: provider), startedAtMilliseconds: start, status: .running)
        try await mutate { document in
            guard document.sideRuns[requestID] == nil else { throw NativeAgentRunLedgerError.duplicate }
            document.sideRuns[requestID] = record
        }
        return SideTicket(storeID: authority, requestID: requestID)
    }

    func finishSideChat(_ ticket: SideTicket, status: NativeChatExecutionStatus,
                        usage: NativeRuntimeTokenUsage? = nil, reportedModelID: String? = nil) async throws {
        guard ticket.storeID == authority, [.complete, .cancelled, .error].contains(status) else {
            throw NativeAgentRunLedgerError.stale
        }
        let ended = try NativeChatMessageRecord.milliseconds(Date())
        let requestID = ticket.requestID
        try await mutate { document in
            guard let existing = document.sideRuns[requestID], existing.status == .running else {
                throw NativeAgentRunLedgerError.stale
            }
            let actualModel = status == .complete && existing.modelID == "openrouter/auto"
                ? reportedModelID.flatMap { NativeProviderAutomaticModel.validReportedID($0) ? $0 : nil } : nil
            document.sideRuns[requestID] = NativeSideChatRunHistoryReceipt(modelID: actualModel ?? existing.modelID,
                route: existing.route, startedAtMilliseconds: existing.startedAtMilliseconds,
                completedAtMilliseconds: max(existing.startedAtMilliseconds, ended), status: status, tokenUsage: usage?.historyTokens)
        }
    }

    private func mutate(_ change: @Sendable (inout NativeAgentRunLedgerDocument) throws -> Void) async throws {
        do {
            try await disk.mutate(change)
            revision &+= 1
            errorMessage = nil
        } catch let error as NativeAgentRunLedgerError {
            if error != .duplicate && error != .stale { errorMessage = error.localizedDescription }
            throw error
        } catch {
            errorMessage = NativeAgentRunLedgerError.unavailable.localizedDescription
            throw NativeAgentRunLedgerError.unavailable
        }
    }
}

extension NativeRuntimeTokenUsage {
    var historyTokens: NativeChatTokenUsage? {
        try? NativeChatTokenUsage(inputTokens: inputTokens, outputTokens: outputTokens, totalTokens: totalTokens)
    }
}

private actor NativeAgentRunHistoryDisk {
    private typealias IO = NativeChatFolderIO
    private static let directoryName = "agent-run-history"
    private static let fileName = "runs.json"
    private static let lockName = ".history.lock"
    private static let maximumBytes = 24 * 1_024 * 1_024

    let rootURL: URL
    let ownerID: LocalProfileID
    private var opened: NativeAgentRunLedgerDocument?

    init(rootURL: URL, ownerID: LocalProfileID) {
        self.rootURL = rootURL
        self.ownerID = ownerID
    }

    func load() throws {
        guard opened == nil else { return }
        opened = try coordinated { directory in
            let original = try read(directory)
            var document = original
            for (id, receipt) in original.sideRuns where receipt.status == .running {
                var interrupted = receipt
                interrupted.status = .interrupted
                document.sideRuns[id] = interrupted
            }
            // The end time was lost with the process. Never invent it.
            if document == original { return original }
            return try publish(document, in: directory)
        }
    }

    func snapshot() throws -> NativeAgentRunLedgerDocument {
        guard let opened else { throw NativeAgentRunLedgerError.unavailable }
        return opened
    }

    func mutate(_ change: @Sendable (inout NativeAgentRunLedgerDocument) throws -> Void) throws {
        guard let opened else { throw NativeAgentRunLedgerError.unavailable }
        self.opened = try coordinated { directory in
            let current = try read(directory)
            guard current.revision == opened.revision else { throw NativeAgentRunLedgerError.stale }
            var changed = current
            try change(&changed)
            if changed == current { return current }
            return try publish(changed, in: directory)
        }
    }

    private func publish(_ value: NativeAgentRunLedgerDocument, in directory: Int32) throws -> NativeAgentRunLedgerDocument {
        guard value.mainRoutes.count <= 100_000, value.sideRuns.count <= 20_000,
              value.revision < UInt64.max else { throw NativeAgentRunLedgerError.capacity }
        guard value.isValid else { throw NativeAgentRunLedgerError.invalid }
        var changed = value
        changed.revision += 1
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(changed)
        guard data.count <= Self.maximumBytes else { throw NativeAgentRunLedgerError.capacity }
        try IO.atomic(directory, name: Self.fileName, data: data)
        return changed
    }

    private func coordinated<T>(_ body: (Int32) throws -> T) throws -> T {
        let parent = try IO.parent(rootURL)
        defer { Darwin.close(parent) }
        let directory = try IO.directory(parent, Self.directoryName, create: true)
        defer { Darwin.close(directory) }
        var info = stat()
        let fileExists = fstatat(directory, Self.fileName, &info, AT_SYMLINK_NOFOLLOW) == 0
        guard fileExists || errno == ENOENT else { throw IO.fail() }
        let lock = try IO.file(directory, Self.lockName, create: !fileExists)
        defer { Darwin.close(lock) }
        try IO.lock(lock)
        defer { _ = flock(lock, LOCK_UN) }
        try IO.matches(lock, directory, Self.lockName)
        try validateLocation(directory)
        let result = try body(directory)
        try IO.matches(lock, directory, Self.lockName)
        try validateLocation(directory)
        return result
    }

    private func validateLocation(_ directory: Int32) throws {
        let currentParent = try IO.parent(rootURL, create: false)
        defer { Darwin.close(currentParent) }
        try IO.matches(directory, currentParent, Self.directoryName)
    }

    private func read(_ directory: Int32) throws -> NativeAgentRunLedgerDocument {
        var info = stat()
        if fstatat(directory, Self.fileName, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return NativeAgentRunLedgerDocument(ownerID: ownerID) }
            throw IO.fail()
        }
        let fd = try IO.file(directory, Self.fileName)
        defer { Darwin.close(fd) }
        let size = try IO.info(fd).st_size
        guard size <= Self.maximumBytes else { throw NativeAgentRunLedgerError.capacity }
        let data = try IO.read(fd, offset: 0, count: Int(size))
        try StrictLocalJSONDocument.validate(data)
        let requiredSideKeys: Set<String> = ["modelID", "route", "startedAtMilliseconds", "status"]
        let allowedSideKeys = requiredSideKeys.union(["completedAtMilliseconds", "tokenUsage"])
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(root.keys) == ["version", "ownerID", "revision", "mainRoutes", "sideRuns"],
              let main = root["mainRoutes"] as? [String: [String: Any]],
              main.values.allSatisfy({ Set($0.keys) == ["startedAtMilliseconds", "route"] }),
              let side = root["sideRuns"] as? [String: [String: Any]],
              side.values.allSatisfy({
                  let keys = Set($0.keys)
                  return requiredSideKeys.isSubset(of: keys) && keys.isSubset(of: allowedSideKeys) &&
                      !$0.values.contains { $0 is NSNull }
              }) else { throw NativeAgentRunLedgerError.invalid }
        let document = try JSONDecoder().decode(NativeAgentRunLedgerDocument.self, from: data)
        guard document.ownerID == ownerID, document.isValid else { throw NativeAgentRunLedgerError.invalid }
        return document
    }
}
