import Foundation
import FusionCore

struct NativeModelUsagePolicy: Codable, Equatable, Sendable {
    var requestLimit: Int?
    var inputTokenLimit: Int?
    var dailyRequestLimit: Int?
    var dailyInputTokenLimit: Int?

    init(requestLimit: Int? = nil, inputTokenLimit: Int? = nil,
         dailyRequestLimit: Int? = nil, dailyInputTokenLimit: Int? = nil) {
        self.requestLimit = requestLimit
        self.inputTokenLimit = inputTokenLimit
        self.dailyRequestLimit = dailyRequestLimit
        self.dailyInputTokenLimit = dailyInputTokenLimit
    }

    var isValid: Bool {
        [requestLimit, inputTokenLimit, dailyRequestLimit, dailyInputTokenLimit].allSatisfy { $0 == nil || (1...NativeModelUsageRecord.maximumCount).contains($0!) }
    }
}

enum NativeModelUsageStatus: Equatable, Sendable {
    case off, normal, nearLimit, blocked
}

struct NativeModelUsageRow: Codable, Equatable, Sendable, Identifiable {
    let modelID: String
    let route: String
    var requests = 0
    var reportedInputTokens = 0
    var estimatedInputTokens = 0
    var reportedRequests = 0
    var estimatedRequests = 0
    var reportedOutputTokens: Int? = nil
    var outputReportingRequests: Int? = nil
    var reportedTotalTokens: Int? = nil
    var totalReportingRequests: Int? = nil
    var reportedCostMicros: Int? = nil
    var costReportingRequests: Int? = nil
    var reportedCostProvider: NativeLocalProviderKind? = nil
    var id: String { route + ":" + modelID }
    var inputTokens: Int { reportedInputTokens + estimatedInputTokens }
    var inputLabel: String {
        if estimatedRequests == 0 { return "Reported input tokens" }
        if reportedRequests == 0 { return "Estimated input tokens" }
        return "Input tokens (reported + estimated)"
    }
    var routeDisplayName: String {
        switch route {
        case "local": "Local model (legacy aggregate)"
        case "api": "API"
        case "ollama": "Ollama"
        case "llamacpp": "llama.cpp"
        case "litellm": "LiteLLM"
        case "custom": "Custom endpoint"
        case "openai": "OpenAI"
        case "openrouter": "OpenRouter"
        case "codex": "Codex"
        case "claude": "Claude"
        default: route.capitalized
        }
    }
}

struct NativeModelUsageMonth: Codable, Equatable, Sendable, Identifiable {
    let month: String
    var rows: [NativeModelUsageRow] = []
    var id: String { month }
    var requests: Int { rows.reduce(0) { $0 + $1.requests } }
    var reportedInputTokens: Int { rows.reduce(0) { $0 + $1.reportedInputTokens } }
    var estimatedInputTokens: Int { rows.reduce(0) { $0 + $1.estimatedInputTokens } }
    var inputTokens: Int { reportedInputTokens + estimatedInputTokens }
    var reportedOutputTokens: Int? { sumReported(\.reportedOutputTokens) }
    var reportedTotalTokens: Int? { sumReported(\.reportedTotalTokens) }
    var reportedCostMicros: Int? { sumReported(\.reportedCostMicros) }
    var outputReportingRequests: Int { rows.reduce(0) { $0 + ($1.outputReportingRequests ?? 0) } }
    var totalReportingRequests: Int { rows.reduce(0) { $0 + ($1.totalReportingRequests ?? 0) } }
    var costReportingRequests: Int { rows.reduce(0) { $0 + ($1.costReportingRequests ?? 0) } }
    private func sumReported(_ field: KeyPath<NativeModelUsageRow, Int?>) -> Int? {
        let values = rows.compactMap { $0[keyPath: field] }
        return values.isEmpty ? nil : values.reduce(0, +)
    }
    var reportedRequests: Int { rows.reduce(0) { $0 + $1.reportedRequests } }
    var estimatedRequests: Int { rows.reduce(0) { $0 + $1.estimatedRequests } }
    var inputLabel: String {
        if estimatedRequests == 0 { return "Reported input tokens" }
        if reportedRequests == 0 { return "Estimated input tokens" }
        return "Input tokens (reported + estimated)"
    }

    func status(for policy: NativeModelUsagePolicy) -> NativeModelUsageStatus {
        let ratios = [(requests, policy.requestLimit), (inputTokens, policy.inputTokenLimit)]
            .compactMap { count, limit in limit.map { Double(count) / Double($0) } }
        guard let highest = ratios.max() else { return .off }
        if highest >= 1 { return .blocked }
        return highest >= 0.8 ? .nearLimit : .normal
    }

    func limitWarnings(for policy: NativeModelUsagePolicy) -> [String] {
        [("request", requests, policy.requestLimit), ("input-token", inputTokens, policy.inputTokenLimit)]
            .compactMap { label, count, limit in
                guard let limit, Double(count) / Double(limit) >= 0.8 else { return nil }
                return count >= limit
                    ? "Monthly \(label) limit reached (\(count.formatted()) of \(limit.formatted()))."
                    : "\(count * 100 / limit)% of this month’s \(label) limit used"
            }
    }

    static func dayKey(for date: Date, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    static func key(for date: Date, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", parts.year!, parts.month!)
    }
}

enum NativeModelUsageError: Error, Equatable, LocalizedError {
    case unavailable, invalid, limitReached, dailyLimitReached, capacity, changed, duplicate, expired
    var errorDescription: String? {
        switch self {
        case .unavailable: "Model usage is unavailable. Reload usage settings before sending."
        case .invalid: "Model usage or limits are invalid and were left unchanged."
        case .limitReached: "Monthly limit reached. Open Usage to change the limit."
        case .dailyLimitReached: "Daily limit reached. Open Usage to change the limit."
        case .capacity: "Model usage has reached its local tracking capacity."
        case .changed: "Model usage changed in another Fusion process. Reload usage settings before sending."
        case .duplicate: "This request was already counted. Start a new request to retry."
        case .expired: "This prepared request has expired. Start a new request to retry."
        }
    }
}

struct NativeModelUsageReplayEntry: Codable, Equatable, Sendable {
    let digest: String
    let createdAtMilliseconds: Int64
}

struct NativeModelUsageRecord: Codable, Equatable, Sendable {
    static let maximumCount = 1_000_000_000_000
    static let replayWindow: TimeInterval = 24 * 60 * 60
    var version = 2
    let ownerID: LocalProfileID
    var revision: UInt64 = 0
    var policy = NativeModelUsagePolicy()
    var months: [NativeModelUsageMonth] = []
    var days: [NativeModelUsageMonth] = []
    var replayEntries: [NativeModelUsageReplayEntry] = []

    init(ownerID: LocalProfileID) { self.ownerID = ownerID }

    private enum CodingKeys: String, CodingKey { case version, ownerID, revision, policy, months, days, replayEntries }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        ownerID = try values.decode(LocalProfileID.self, forKey: .ownerID)
        revision = try values.decode(UInt64.self, forKey: .revision)
        policy = try values.decode(NativeModelUsagePolicy.self, forKey: .policy)
        months = try values.decode([NativeModelUsageMonth].self, forKey: .months)
        days = try values.decodeIfPresent([NativeModelUsageMonth].self, forKey: .days) ?? []
        replayEntries = try values.decodeIfPresent([NativeModelUsageReplayEntry].self, forKey: .replayEntries) ?? []
    }

    static func validIdentifier(_ value: String, route: Bool = false) -> Bool {
        guard !value.isEmpty, value.utf8.count <= (route ? 64 : 256),
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return false }
        return !route || value.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }

    static func isConnectionRoute(_ value: String) -> Bool {
        UUID(uuidString: value)?.uuidString.lowercased() == value
    }

    var isValid: Bool {
        guard (1...3).contains(version), policy.isValid, months.count <= 24, days.count <= 544,
              replayEntries.count <= 16_384,
              Set(months.map(\.month)).count == months.count,
              Set(days.map(\.month)).count == days.count,
              Set(replayEntries.map(\.digest)).count == replayEntries.count,
              replayEntries.allSatisfy({
                  $0.digest.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil &&
                  (0...253_402_300_799_999).contains($0.createdAtMilliseconds)
              }) else { return false }
        return months.allSatisfy { validPeriod($0, daily: false) } && days.allSatisfy { validPeriod($0, daily: true) }
    }

    private func validPeriod(_ period: NativeModelUsageMonth, daily: Bool) -> Bool {
        let pattern = daily ? #"^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$"# : #"^\d{4}-(0[1-9]|1[0-2])$"#
        guard period.month.range(of: pattern, options: .regularExpression) != nil else { return false }
        if version < 3 {
            guard period.rows.count <= 128, Set(period.rows.map(\.id)).count == period.rows.count else { return false }
        } else {
            guard Set(period.rows.map { Data($0.id.utf8) }).count == period.rows.count else { return false }
        }
        return period.rows.allSatisfy { row in
            let namedCost = version == 3 && Self.isConnectionRoute(row.route) &&
                row.reportedCostProvider == .openrouter && row.reportedCostMicros != nil
            return Self.validIdentifier(row.modelID) && Self.validIdentifier(row.route, route: true) &&
            [row.requests, row.reportedInputTokens, row.estimatedInputTokens, row.reportedRequests, row.estimatedRequests]
                .allSatisfy { (0...Self.maximumCount).contains($0) } &&
            row.requests == row.reportedRequests + row.estimatedRequests &&
            validReport(row.reportedOutputTokens, row.outputReportingRequests, requests: row.requests) &&
            validReport(row.reportedTotalTokens, row.totalReportingRequests, requests: row.requests) &&
            validReport(row.reportedCostMicros, row.costReportingRequests, requests: row.requests) &&
            (row.reportedCostProvider == nil || namedCost) &&
            (row.reportedCostMicros == nil || row.route == "openrouter" || namedCost)
        }
    }

    private func validReport(_ tokens: Int?, _ reports: Int?, requests: Int) -> Bool {
        guard let tokens else { return reports == nil }
        guard let reports else { return false }
        return (0...Self.maximumCount).contains(tokens) && reports > 0 && reports <= requests
    }
}
