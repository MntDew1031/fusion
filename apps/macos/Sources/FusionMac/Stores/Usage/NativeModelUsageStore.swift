import CryptoKit
import Foundation
import FusionCore
import Observation

@MainActor @Observable final class NativeModelUsageStore {
    struct Reservation: Equatable, Sendable {
        fileprivate let id: UUID
        fileprivate let storeID: UUID
    }

    private struct Pending {
        let month: String
        let day: String
        let digest: String?
        let modelID: String
        let route: String
        let providerKind: NativeLocalProviderKind?
        let estimate: Int
    }

    private var record: NativeModelUsageRecord
    private var successfulNamedReplies: [NativeNamedModelReplyRoute: Date] = [:]
    private var monthKey: String
    private var dayKey: String
    private(set) var isLoaded = false
    private(set) var errorMessage: String?
    @ObservationIgnored private let persistence: NativeModelUsagePersistence
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let timeZone: TimeZone
    @ObservationIgnored private let namedConnections: Bool
    @ObservationIgnored private let storeID = UUID()
    @ObservationIgnored private var reservations: [UUID: Pending] = [:]
    @ObservationIgnored private var writeTail: Task<Void, Never>?
    @ObservationIgnored private var isLoading = false

    init(rootURL: URL, ownerID: LocalProfileID, now: @escaping () -> Date = Date.init,
         timeZone: TimeZone = .autoupdatingCurrent, namedConnections: Bool = false) {
        record = NativeModelUsageRecord(ownerID: ownerID)
        self.now = now
        self.timeZone = timeZone
        self.namedConnections = namedConnections
        monthKey = NativeModelUsageMonth.key(for: now(), timeZone: timeZone)
        dayKey = NativeModelUsageMonth.dayKey(for: now(), timeZone: timeZone)
        persistence = NativeModelUsagePersistence(rootURL: rootURL, ownerID: ownerID,
            namedConnections: namedConnections)
    }

    var policy: NativeModelUsagePolicy { record.policy }

    /// A completed reply is session evidence only. Reservation counters also
    /// include failed calls, so they cannot establish that a route worked.
    func noteSuccessfulReply(provider: NativeLocalModelProvider) {
        guard let route = provider.namedReplyRoute, provider.providerId == route.connectionID.uuidString.lowercased()
        else { return }
        successfulNamedReplies[route] = now()
    }

    func lastSuccessfulReply(for connection: NativeNamedModelConnection) -> Date? {
        guard connection.isEnabled else { return nil }
        return successfulNamedReplies[NativeNamedModelReplyRoute(connection)]
    }
    var currentMonth: NativeModelUsageMonth {
        _ = monthKey // Keep the existing calendar-change notification observable.
        let key = NativeModelUsageMonth.key(for: now(), timeZone: timeZone)
        return record.months.first { $0.month == key } ?? NativeModelUsageMonth(month: key)
    }
    var months: [NativeModelUsageMonth] { record.months.sorted { $0.month > $1.month } }
    var currentDay: NativeModelUsageMonth {
        _ = dayKey
        let key = NativeModelUsageMonth.dayKey(for: now(), timeZone: timeZone)
        return record.days.first { $0.month == key } ?? NativeModelUsageMonth(month: key)
    }
    private var dailyPolicy: NativeModelUsagePolicy {
        .init(requestLimit: policy.dailyRequestLimit, inputTokenLimit: policy.dailyInputTokenLimit)
    }
    var currentLimitError: NativeModelUsageError? {
        if currentDay.status(for: dailyPolicy) == .blocked { return .dailyLimitReached }
        if currentMonth.status(for: policy) == .blocked { return .limitReached }
        return nil
    }
    var status: NativeModelUsageStatus {
        let statuses = [currentMonth.status(for: policy), currentDay.status(for: dailyPolicy)]
        if statuses.contains(.blocked) { return .blocked }
        if statuses.contains(.nearLimit) { return .nearLimit }
        return statuses.contains(.normal) ? .normal : .off
    }

    /// Uses the same projected request and input limits as dispatch admission.
    func admissionNotice(estimatedInputTokens: Int) -> String? {
        guard isLoaded, errorMessage == nil else { return errorMessage }
        guard (0...NativeModelUsageRecord.maximumCount).contains(estimatedInputTokens) else {
            return NativeModelUsageError.invalid.localizedDescription
        }
        let tokens = max(1, estimatedInputTokens)
        let limits = [("daily request", currentDay.requests + 1, policy.dailyRequestLimit),
                      ("daily input-token", currentDay.inputTokens + tokens, policy.dailyInputTokenLimit),
                      ("monthly request", currentMonth.requests + 1, policy.requestLimit),
                      ("monthly input-token", currentMonth.inputTokens + tokens, policy.inputTokenLimit)]
        if let exceeded = limits.first(where: { _, projected, limit in limit.map { projected > $0 } ?? false }),
           let limit = exceeded.2 {
            return "This request would exceed the \(exceeded.0) limit (\(exceeded.1.formatted()) of \(limit.formatted())), using estimated input."
        }
        return limits.compactMap { name, projected, limit -> String? in
            guard let limit, Double(projected) / Double(limit) >= 0.8 else { return nil }
            if projected > limit { return "This request would exceed the \(name) limit (\(projected.formatted()) of \(limit.formatted()), using estimated input." }
            return "This request would use \(projected * 100 / limit)% of the \(name) limit, using estimated input."
        }.first
    }
    var previousMonth: NativeModelUsageMonth {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let previous = calendar.date(byAdding: .month, value: -1, to: now())!
        let key = NativeModelUsageMonth.key(for: previous, timeZone: timeZone)
        return record.months.first { $0.month == key } ?? NativeModelUsageMonth(month: key)
    }

    func load() async {
        // Reload cannot discard reservations belonging to live model calls.
        guard reservations.isEmpty, !isLoading else { return }
        isLoading = true
        isLoaded = false
        defer { isLoading = false }
        await flush()
        do {
            record = try await persistence.load()
            errorMessage = nil
            isLoaded = true
            refreshCalendar()
        } catch {
            isLoaded = false
            errorMessage = NativeModelUsageError.unavailable.localizedDescription
        }
    }

    func refreshCalendar() {
        monthKey = NativeModelUsageMonth.key(for: now(), timeZone: timeZone)
        dayKey = NativeModelUsageMonth.dayKey(for: now(), timeZone: timeZone)
    }

    func setPolicy(_ policy: NativeModelUsagePolicy) async throws {
        try requireAvailable()
        guard policy.isValid else { throw NativeModelUsageError.invalid }
        guard record.policy != policy else { return }
        var updated = record
        updated.policy = policy
        try publish(updated)
        await flush()
        guard errorMessage == nil else { throw NativeModelUsageError.unavailable }
    }

    /// The durable estimate and replay receipt are committed before the caller dispatches.
    func reserve(modelID: String, route: String, estimatedInputTokens: Int,
                 requestID: String? = nil, createdAt: Date? = nil,
                 providerKind: NativeLocalProviderKind? = nil) throws -> Reservation {
        try checkAdmission(estimatedInputTokens: estimatedInputTokens)
        guard NativeModelUsageRecord.validIdentifier(modelID), NativeModelUsageRecord.validIdentifier(route, route: true),
              (0...NativeModelUsageRecord.maximumCount).contains(estimatedInputTokens) else {
            throw NativeModelUsageError.invalid
        }
        guard reservations.count < 512 else { throw NativeModelUsageError.capacity }
        var updated = record
        prune(&updated)
        var digest: String?
        if let requestID {
            guard NativeModelUsageRecord.validIdentifier(requestID), let createdAt,
                  createdAt.timeIntervalSince1970.isFinite, createdAt.timeIntervalSince1970 >= 0,
                  createdAt <= now(), now().timeIntervalSince(createdAt) <= NativeModelUsageRecord.replayWindow else {
                throw NativeModelUsageError.expired
            }
            let hash = SHA256.hash(data: Data(requestID.utf8)).map { String(format: "%02x", $0) }.joined()
            guard !updated.replayEntries.contains(where: { $0.digest == hash }) else { throw NativeModelUsageError.duplicate }
            guard updated.replayEntries.count < 16_384 else { throw NativeModelUsageError.capacity }
            updated.replayEntries.append(.init(digest: hash,
                createdAtMilliseconds: Int64(createdAt.timeIntervalSince1970 * 1_000)))
            digest = hash
        } else if createdAt != nil { throw NativeModelUsageError.invalid }
        let estimate = max(1, estimatedInputTokens)
        let day = NativeModelUsageMonth.dayKey(for: now(), timeZone: timeZone)
        try Self.addReservation(&updated.months, key: monthKey, modelID: modelID, route: route,
                                estimate: estimate, namedConnections: namedConnections)
        try Self.addReservation(&updated.days, key: day, modelID: modelID, route: route,
                                estimate: estimate, namedConnections: namedConnections)
        updated.months.sort { $0.month < $1.month }
        if updated.months.count > 24 { updated.months.removeFirst() }
        try publish(updated)
        let reservation = Reservation(id: UUID(), storeID: storeID)
        reservations[reservation.id] = Pending(month: monthKey, day: day, digest: digest,
                                               modelID: modelID, route: route, providerKind: providerKind,
                                               estimate: estimate)
        let retained = Set(updated.months.map(\.month))
        reservations = reservations.filter { retained.contains($0.value.month) }
        return reservation
    }

    private static func addReservation(_ periods: inout [NativeModelUsageMonth], key: String,
                                       modelID: String, route: String, estimate: Int, namedConnections: Bool) throws {
        if !periods.contains(where: { $0.month == key }) { periods.append(.init(month: key)) }
        let period = periods.firstIndex { $0.month == key }!
        let row: Int
        if let existing = periods[period].rows.firstIndex(where: {
            matches($0, modelID: modelID, route: route, namedConnections: namedConnections)
        }) {
            row = existing
        } else {
            guard namedConnections || periods[period].rows.count < 128 else { throw NativeModelUsageError.capacity }
            row = periods[period].rows.count
            periods[period].rows.append(.init(modelID: modelID, route: route))
        }
        periods[period].rows[row].requests += 1
        periods[period].rows[row].estimatedRequests += 1
        periods[period].rows[row].estimatedInputTokens += estimate
    }

    func checkAdmission(estimatedInputTokens: Int = 0) throws {
        try requireAvailable()
        refreshCalendar()
        guard (0...NativeModelUsageRecord.maximumCount).contains(estimatedInputTokens) else {
            throw NativeModelUsageError.invalid
        }
        guard policy.dailyRequestLimit.map({ currentDay.requests + 1 <= $0 }) ?? true,
              policy.dailyInputTokenLimit.map({ currentDay.inputTokens + max(1, estimatedInputTokens) <= $0 }) ?? true else {
            throw NativeModelUsageError.dailyLimitReached
        }
        guard policy.requestLimit.map({ currentMonth.requests + 1 <= $0 }) ?? true,
              policy.inputTokenLimit.map({ currentMonth.inputTokens + max(1, estimatedInputTokens) <= $0 }) ?? true else {
            throw NativeModelUsageError.limitReached
        }
    }

    /// A missing/invalid provider count retains the explicitly labelled fallback estimate.
    func settle(_ reservation: Reservation, reportedInputTokens: Int?,
                additionalReportedInputTokens: Int = 0, additionalReportedRequests: Int = 0,
                additionalEstimatedInputTokens: Int = 0, additionalEstimatedRequests: Int = 0,
                reportedOutputTokens: Int? = nil, reportedTotalTokens: Int? = nil,
                reportedCostMicros: Int? = nil, outputReportingRequests: Int? = nil,
                totalReportingRequests: Int? = nil, costReportingRequests: Int? = nil) async {
        guard reservation.storeID == storeID, let pending = reservations.removeValue(forKey: reservation.id) else { return }
        let reported = reportedInputTokens.flatMap { (0...NativeModelUsageRecord.maximumCount).contains($0) ? $0 : nil }
        let validAdditional = (0...NativeModelUsageRecord.maximumCount).contains(additionalReportedInputTokens) &&
            (0...NativeModelUsageRecord.maximumCount).contains(additionalReportedRequests) &&
            (additionalReportedRequests > 0 || additionalReportedInputTokens == 0)
        let validEstimated = (0...NativeModelUsageRecord.maximumCount).contains(additionalEstimatedInputTokens) &&
            (0...NativeModelUsageRecord.maximumCount).contains(additionalEstimatedRequests) &&
            (additionalEstimatedRequests > 0 || additionalEstimatedInputTokens == 0)
        let count = 1 + (validAdditional ? additionalReportedRequests : 0) + (validEstimated ? additionalEstimatedRequests : 0)
        let outputCount = outputReportingRequests ?? count
        let totalCount = totalReportingRequests ?? count
        let costCount = costReportingRequests ?? count
        let output = reportedOutputTokens.flatMap { (0...NativeModelUsageRecord.maximumCount).contains($0) && (1...count).contains(outputCount) ? $0 : nil }
        let total = reportedTotalTokens.flatMap { (0...NativeModelUsageRecord.maximumCount).contains($0) && (1...count).contains(totalCount) ? $0 : nil }
        let namedCost = namedConnections && NativeModelUsageRecord.isConnectionRoute(pending.route) &&
            pending.providerKind == .openrouter
        let cost = reportedCostMicros.flatMap {
            (pending.route == "openrouter" || namedCost) &&
                (0...NativeModelUsageRecord.maximumCount).contains($0) && (1...count).contains(costCount) ? $0 : nil
        }
        guard reported != nil || output != nil || total != nil || cost != nil || (validAdditional && additionalReportedRequests > 0) ||
              (validEstimated && additionalEstimatedRequests > 0) else { await flush(); return }
        change(pending) { row in
            if let reported {
                row.estimatedInputTokens -= pending.estimate
                row.estimatedRequests -= 1
                row.reportedInputTokens += reported
                row.reportedRequests += 1
            }
            if validAdditional {
                row.requests += additionalReportedRequests
                row.reportedRequests += additionalReportedRequests
                row.reportedInputTokens += additionalReportedInputTokens
            }
            if validEstimated {
                row.requests += additionalEstimatedRequests
                row.estimatedRequests += additionalEstimatedRequests
                row.estimatedInputTokens += additionalEstimatedInputTokens
            }
            if let output {
                row.reportedOutputTokens = (row.reportedOutputTokens ?? 0) + output
                row.outputReportingRequests = (row.outputReportingRequests ?? 0) + outputCount
            }
            if let total {
                row.reportedTotalTokens = (row.reportedTotalTokens ?? 0) + total
                row.totalReportingRequests = (row.totalReportingRequests ?? 0) + totalCount
            }
            if let cost {
                row.reportedCostMicros = (row.reportedCostMicros ?? 0) + cost
                row.costReportingRequests = (row.costReportingRequests ?? 0) + costCount
                if namedCost { row.reportedCostProvider = .openrouter }
            }
        }
        await flush()
    }

    func cancel(_ reservation: Reservation) async {
        guard reservation.storeID == storeID, let pending = reservations.removeValue(forKey: reservation.id) else { return }
        change(pending, removeReplay: true) { row in
            row.requests -= 1
            row.estimatedRequests -= 1
            row.estimatedInputTokens -= pending.estimate
        }
        await flush()
    }

    func flush() async { await writeTail?.value }

    private func change(_ pending: Pending, removeReplay: Bool = false, update: (inout NativeModelUsageRow) -> Void) {
        var updated = record
        Self.changePeriod(&updated.months, key: pending.month, pending: pending,
                          namedConnections: namedConnections, update: update)
        Self.changePeriod(&updated.days, key: pending.day, pending: pending,
                          namedConnections: namedConnections, update: update)
        if removeReplay, let digest = pending.digest { updated.replayEntries.removeAll { $0.digest == digest } }
        do { try publish(updated) }
        catch { errorMessage = NativeModelUsageError.unavailable.localizedDescription }
    }

    private static func changePeriod(_ periods: inout [NativeModelUsageMonth], key: String,
                                     pending: Pending, namedConnections: Bool, update: (inout NativeModelUsageRow) -> Void) {
        guard let period = periods.firstIndex(where: { $0.month == key }),
              let row = periods[period].rows.firstIndex(where: {
                  matches($0, modelID: pending.modelID, route: pending.route, namedConnections: namedConnections)
              }) else { return }
        update(&periods[period].rows[row])
        periods[period].rows.removeAll { $0.requests == 0 }
    }

    private static func matches(_ row: NativeModelUsageRow, modelID: String, route: String,
                                namedConnections: Bool) -> Bool {
        row.route == route && (namedConnections ? row.modelID.utf8.elementsEqual(modelID.utf8) : row.modelID == modelID)
    }

    private func prune(_ updated: inout NativeModelUsageRecord) {
        let retained = Set(reservations.values.compactMap(\.digest))
        let cutoff = (now().timeIntervalSince1970 - NativeModelUsageRecord.replayWindow) * 1_000
        updated.replayEntries.removeAll { Double($0.createdAtMilliseconds) + 1 < cutoff && !retained.contains($0.digest) }
        let liveDays = Set(reservations.values.map(\.day))
        let recentDays = Set(updated.days.sorted { $0.month > $1.month }.prefix(32).map(\.month))
        updated.days.removeAll { !recentDays.contains($0.month) && !liveDays.contains($0.month) }
    }

    private func requireAvailable() throws {
        guard isLoaded, errorMessage == nil else { throw NativeModelUsageError.unavailable }
    }

    private func publish(_ updated: NativeModelUsageRecord) throws {
        var next = updated
        next.version = namedConnections ? 3 : 2
        prune(&next)
        guard next.isValid, record.revision < UInt64.max else { throw NativeModelUsageError.capacity }
        let previousRevision = record.revision
        next.revision = previousRevision + 1
        record = next
        let previous = writeTail
        let persistence = persistence
        writeTail = Task { [weak self] in
            await previous?.value
            guard let self, self.errorMessage == nil else { return }
            do { try await persistence.write(next, expecting: previousRevision) }
            catch {
                self.errorMessage = (error as? NativeModelUsageError)?.localizedDescription
                    ?? NativeModelUsageError.unavailable.localizedDescription
            }
        }
    }
}
