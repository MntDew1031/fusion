import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeModelUsageStoreTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!
    private let january = Date(timeIntervalSince1970: 1_767_312_000) // 2026-01-02 UTC

    func testDefaultOffPersistsOnlyAccountingMetadataAndDistinguishesEstimates() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let owner = LocalProfileID()
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner, now: { self.january }, timeZone: utc)
        await store.load()
        XCTAssertTrue(store.isLoaded)
        XCTAssertEqual(store.status, .off)
        XCTAssertNil(store.policy.requestLimit)
        XCTAssertNil(store.policy.inputTokenLimit)
        let first = try store.reserve(modelID: "test-model", route: "local", estimatedInputTokens: 20)
        XCTAssertEqual(store.currentMonth.inputLabel, "Estimated input tokens")
        await store.settle(first, reportedInputTokens: 12)
        XCTAssertEqual(store.currentMonth.inputLabel, "Reported input tokens")
        let second = try store.reserve(modelID: "second", route: "api", estimatedInputTokens: 8)
        await store.settle(second, reportedInputTokens: nil)
        XCTAssertEqual(store.currentMonth.requests, 2)
        XCTAssertEqual(store.currentMonth.reportedInputTokens, 12)
        XCTAssertEqual(store.currentMonth.estimatedInputTokens, 8)
        XCTAssertEqual(store.currentMonth.inputLabel, "Input tokens (reported + estimated)")
        let restored = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner, now: { self.january }, timeZone: utc)
        await restored.load()
        XCTAssertEqual(restored.currentMonth, store.currentMonth)
        let directory = fixture.root.appendingPathComponent("model-usage")
        let file = directory.appendingPathComponent("usage.json")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["version", "ownerID", "revision", "policy", "months", "days", "replayEntries"])
        let savedMonths = try XCTUnwrap(object["months"] as? [[String: Any]])
        let rows = try XCTUnwrap(savedMonths.first?["rows"] as? [[String: Any]])
        XCTAssertEqual(Set(try XCTUnwrap(rows.first).keys), ["modelID", "route", "requests", "reportedInputTokens", "estimatedInputTokens", "reportedRequests", "estimatedRequests"])
        XCTAssertEqual(try mode(directory), 0o700)
        XCTAssertEqual(try mode(file), 0o600)
    }

    func testRequestAndInputThresholdsAndProjectedAdmission() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID())
        await store.load()
        try await store.setPolicy(.init(requestLimit: 5, inputTokenLimit: 100))
        for _ in 0..<4 {
            let ticket = try store.reserve(modelID: "model", route: "local", estimatedInputTokens: 20)
            await store.settle(ticket, reportedInputTokens: nil)
        }
        XCTAssertEqual(store.status, .nearLimit)
        XCTAssertThrowsError(try store.reserve(modelID: "model", route: "local", estimatedInputTokens: 21)) {
            XCTAssertEqual($0 as? NativeModelUsageError, .limitReached)
        }
        let last = try store.reserve(modelID: "model", route: "local", estimatedInputTokens: 20)
        XCTAssertEqual(store.status, .blocked)
        XCTAssertThrowsError(try store.reserve(modelID: "model", route: "local", estimatedInputTokens: 1))
        await store.settle(last, reportedInputTokens: 10)
        XCTAssertEqual(store.currentMonth.inputTokens, 90)
        XCTAssertEqual(store.status, .blocked, "The request cap still applies after input reconciliation")
        try await store.setPolicy(.init(inputTokenLimit: 100))
        XCTAssertEqual(store.status, .nearLimit)
        try await store.setPolicy(.init())
        XCTAssertEqual(store.status, .off)
    }

    func testExactEightyAndHundredPercentInputBoundaries() {
        var month = NativeModelUsageMonth(month: "2026-01", rows: [
            NativeModelUsageRow(modelID: "model", route: "api", requests: 1,
                                estimatedInputTokens: 79, estimatedRequests: 1),
        ])
        let policy = NativeModelUsagePolicy(inputTokenLimit: 100)
        XCTAssertEqual(month.status(for: policy), .normal)
        XCTAssertEqual(month.limitWarnings(for: policy), [])
        month.rows[0].estimatedInputTokens = 80
        XCTAssertEqual(month.status(for: policy), .nearLimit)
        XCTAssertEqual(month.limitWarnings(for: policy), ["80% of this month’s input-token limit used"])
        month.rows[0].estimatedInputTokens = 99
        XCTAssertEqual(month.status(for: policy), .nearLimit)
        month.rows[0].estimatedInputTokens = 100
        XCTAssertEqual(month.status(for: policy), .blocked)
        XCTAssertEqual(month.limitWarnings(for: policy), ["Monthly input-token limit reached (100 of 100)."])
        XCTAssertEqual(month.status(for: .init()), .off)
        XCTAssertEqual(month.limitWarnings(for: .init()), [])
        var requests = NativeModelUsageRow(modelID: "fixture", route: "local")
        requests.requests = 4
        requests.estimatedRequests = 4
        let requestMonth = NativeModelUsageMonth(month: month.month, rows: [requests])
        XCTAssertEqual(requestMonth.limitWarnings(for: .init(requestLimit: 5)),
            ["80% of this month’s request limit used"])
        XCTAssertEqual(month.rows[0].routeDisplayName, "API")
        XCTAssertEqual(month.rows[0].inputLabel, "Estimated input tokens")
    }

    func testEarlyFailureRollsBackAndSettlementIsIdempotent() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID())
        await store.load()
        try await store.setPolicy(.init(requestLimit: 1))
        let failed = try store.reserve(modelID: "model", route: "local", estimatedInputTokens: 100)
        await store.cancel(failed)
        await store.cancel(failed)
        await store.settle(failed, reportedInputTokens: 500)
        XCTAssertEqual(store.currentMonth.requests, 0)
        XCTAssertEqual(store.currentMonth.inputTokens, 0)
        let accepted = try store.reserve(modelID: "model", route: "local", estimatedInputTokens: 100)
        await store.settle(accepted, reportedInputTokens: 7)
        await store.settle(accepted, reportedInputTokens: 99)
        await store.cancel(accepted)
        XCTAssertEqual(store.currentMonth.requests, 1)
        XCTAssertEqual(store.currentMonth.inputTokens, 7)
    }

    func testConcurrentAdmissionsCannotExceedSingleRemainingRequest() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID())
        await store.load()
        try await store.setPolicy(.init(requestLimit: 1))
        let attempts = (0..<16).map { _ in
            Task { @MainActor in try? store.reserve(modelID: "model", route: "local", estimatedInputTokens: 10) }
        }
        var accepted: [NativeModelUsageStore.Reservation] = []
        for attempt in attempts { if let ticket = await attempt.value { accepted.append(ticket) } }
        XCTAssertEqual(accepted.count, 1)
        XCTAssertEqual(store.currentMonth.requests, 1)
        await store.settle(try XCTUnwrap(accepted.first), reportedInputTokens: nil)
    }

    func testLocalCalendarRolloverResetsAdmissionAndSettlesOriginalMonth() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let zone = try XCTUnwrap(TimeZone(identifier: "America/Phoenix"))
        var clock = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-01T06:59:59Z"))
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID(), now: { clock }, timeZone: zone)
        await store.load()
        try await store.setPolicy(.init(requestLimit: 1))
        let old = try store.reserve(modelID: "model", route: "claude", estimatedInputTokens: 30)
        XCTAssertEqual(store.currentMonth.month, "2026-12")
        XCTAssertEqual(store.status, .blocked)
        clock = clock.addingTimeInterval(1)
        store.refreshCalendar()
        XCTAssertEqual(store.currentMonth.month, "2027-01")
        XCTAssertEqual(store.currentMonth.requests, 0)
        XCTAssertEqual(store.status, .normal)
        let new = try store.reserve(modelID: "model", route: "claude", estimatedInputTokens: 40)
        await store.settle(old, reportedInputTokens: 12)
        XCTAssertEqual(store.currentMonth.inputTokens, 40)
        XCTAssertEqual(store.months.first(where: { $0.month == "2026-12" })?.reportedInputTokens, 12)
        XCTAssertEqual(store.previousMonth.month, "2026-12")
        XCTAssertEqual(store.previousMonth.reportedInputTokens, 12)
        await store.settle(new, reportedInputTokens: 0)
        XCTAssertEqual(store.currentMonth.reportedRequests, 1)
        XCTAssertEqual(store.currentMonth.inputTokens, 0)
    }

    func testForeignReservationAndInvalidReportsCannotMutateTotals() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let first = NativeModelUsageStore(rootURL: fixture.root.appendingPathComponent("one"), ownerID: LocalProfileID())
        let second = NativeModelUsageStore(rootURL: fixture.root.appendingPathComponent("two"), ownerID: LocalProfileID())
        await first.load(); await second.load()
        let ticket = try first.reserve(modelID: "model", route: "api", estimatedInputTokens: 15)
        await second.settle(ticket, reportedInputTokens: 100)
        await second.cancel(ticket)
        XCTAssertEqual(second.currentMonth.requests, 0)
        await first.settle(ticket, reportedInputTokens: -1)
        await first.settle(ticket, reportedInputTokens: 100)
        XCTAssertEqual(first.currentMonth.estimatedInputTokens, 15)
        XCTAssertEqual(first.currentMonth.reportedInputTokens, 0)
    }

    func testAuthenticatedSummaryCountsSettleWithoutReadmissionOrDoubleCounting() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID())
        await store.load()
        try await store.setPolicy(.init(requestLimit: 1, inputTokenLimit: 20))
        try store.checkAdmission(estimatedInputTokens: 20)
        XCTAssertEqual(store.currentMonth.requests, 0)
        let ticket = try store.reserve(modelID: "model", route: "local", estimatedInputTokens: 20)
        XCTAssertThrowsError(try store.checkAdmission())
        await store.settle(ticket, reportedInputTokens: 12, additionalReportedInputTokens: 30, additionalReportedRequests: 2)
        XCTAssertEqual(store.currentMonth.requests, 3)
        XCTAssertEqual(store.currentMonth.reportedRequests, 3)
        XCTAssertEqual(store.currentMonth.inputTokens, 42)
        XCTAssertEqual(store.currentMonth.estimatedInputTokens, 0)
        XCTAssertEqual(store.status, .blocked)
        await store.settle(ticket, reportedInputTokens: 12, additionalReportedInputTokens: 30, additionalReportedRequests: 2)
        XCTAssertEqual(store.currentMonth.requests, 3)
        XCTAssertEqual(store.currentMonth.inputTokens, 42)
    }

    func testUnreportedSummaryRequestsRemainEstimatedWithoutInventedInput() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID())
        await store.load()
        let ticket = try store.reserve(modelID: "model", route: "local", estimatedInputTokens: 20)
        await store.settle(ticket, reportedInputTokens: 12, additionalEstimatedRequests: 1)
        XCTAssertEqual(store.currentMonth.requests, 2)
        XCTAssertEqual(store.currentMonth.reportedRequests, 1)
        XCTAssertEqual(store.currentMonth.estimatedRequests, 1)
        XCTAssertEqual(store.currentMonth.inputTokens, 12)
        XCTAssertEqual(store.currentMonth.inputLabel, "Input tokens (reported + estimated)")
    }

    func testInvalidPolicyIdentifiersAndPreloadAdmissionAreRejected() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID())
        XCTAssertThrowsError(try store.reserve(modelID: "model", route: "local", estimatedInputTokens: 10))
        await store.load()
        for invalid in [NativeModelUsagePolicy(requestLimit: 0), .init(inputTokenLimit: -1)] {
            do { try await store.setPolicy(invalid); XCTFail("Invalid limit accepted") }
            catch { XCTAssertEqual(error as? NativeModelUsageError, .invalid) }
        }
        XCTAssertThrowsError(try store.reserve(modelID: "model", route: "https://secret.invalid", estimatedInputTokens: 10))
        XCTAssertThrowsError(try store.reserve(modelID: "line\nbreak", route: "api", estimatedInputTokens: 10))
        XCTAssertThrowsError(try store.reserve(modelID: "model", route: "api", estimatedInputTokens: -1))
        XCTAssertEqual(store.currentMonth.requests, 0)
    }

    func testIndependentStoreCannotOverwriteCommittedCounts() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let owner = LocalProfileID()
        let first = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner)
        let stale = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner)
        await first.load(); await stale.load()
        let ticket = try first.reserve(modelID: "model", route: "api", estimatedInputTokens: 25)
        await first.settle(ticket, reportedInputTokens: 13)
        let staleTicket = try stale.reserve(modelID: "stale", route: "api", estimatedInputTokens: 90)
        await stale.settle(staleTicket, reportedInputTokens: nil)
        XCTAssertNotNil(stale.errorMessage)
        XCTAssertThrowsError(try stale.reserve(modelID: "stale", route: "api", estimatedInputTokens: 90))
        await stale.load()
        XCTAssertNil(stale.errorMessage)
        XCTAssertEqual(stale.currentMonth, first.currentMonth)
    }

    func testUnsafeOrForeignRecordsFailClosedWithoutChangingBytes() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let owner = LocalProfileID()
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner)
        await store.load()
        let ticket = try store.reserve(modelID: "model", route: "local", estimatedInputTokens: 10)
        await store.settle(ticket, reportedInputTokens: nil)
        let file = fixture.root.appendingPathComponent("model-usage/usage.json")
        let original = try Data(contentsOf: file)
        let foreign = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID())
        await foreign.load()
        XCTAssertFalse(foreign.isLoaded)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(chmod(file.path, 0o644), 0)
        await store.load()
        XCTAssertFalse(store.isLoaded)
        XCTAssertThrowsError(try store.reserve(modelID: "model", route: "local", estimatedInputTokens: 10))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testWriteFailurePreservesDiskAndStopsFutureAdmissions() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID())
        await store.load()
        let ticket = try store.reserve(modelID: "model", route: "local", estimatedInputTokens: 20)
        await store.flush()
        let file = fixture.root.appendingPathComponent("model-usage/usage.json")
        let original = try Data(contentsOf: file)
        XCTAssertEqual(chmod(file.path, 0o644), 0)
        await store.settle(ticket, reportedInputTokens: 12)
        XCTAssertNotNil(store.errorMessage)
        XCTAssertEqual(store.currentMonth.reportedInputTokens, 12)
        XCTAssertThrowsError(try store.checkAdmission())
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testSymlinkAndMissingCoordinationRefuseWithoutRepair() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let owner = LocalProfileID()
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner)
        await store.load()
        try await store.setPolicy(.init(requestLimit: 5))
        let directory = fixture.root.appendingPathComponent("model-usage")
        let file = directory.appendingPathComponent("usage.json")
        let original = try Data(contentsOf: file)
        let lock = directory.appendingPathComponent(".usage.lock")
        try FileManager.default.removeItem(at: lock)
        await store.load()
        XCTAssertFalse(store.isLoaded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lock.path))
        XCTAssertEqual(try Data(contentsOf: file), original)

        let otherRoot = fixture.root.appendingPathComponent("other")
        let other = NativeModelUsageStore(rootURL: otherRoot, ownerID: owner)
        await other.load()
        try await other.setPolicy(.init(requestLimit: 5))
        let otherFile = otherRoot.appendingPathComponent("model-usage/usage.json")
        try FileManager.default.removeItem(at: otherFile)
        try FileManager.default.createSymbolicLink(at: otherFile, withDestinationURL: file)
        await other.load()
        XCTAssertFalse(other.isLoaded)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    private func mode(_ url: URL) throws -> mode_t {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw NativeModelUsageError.unavailable }
        return info.st_mode & 0o7777
    }
}
