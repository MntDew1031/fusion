import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeModelUsage73MTests: XCTestCase {
    func testDailyLimitRejectsSecondRequestAndResetsAtLocalMidnight() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let zone = try XCTUnwrap(TimeZone(identifier: "America/Phoenix"))
        var clock = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-03T06:59:59Z"))
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID(), now: { clock }, timeZone: zone)
        await store.load()
        let policy = try JSONDecoder().decode(NativeModelUsagePolicy.self,
            from: Data(#"{"requestLimit":10,"dailyRequestLimit":1}"#.utf8))
        try await store.setPolicy(policy)
        let ticket = try store.reserve(modelID: "fixture", route: "ollama", estimatedInputTokens: 12)
        await store.settle(ticket, reportedInputTokens: 8)
        XCTAssertThrowsError(try store.checkAdmission(estimatedInputTokens: 1))
        clock = clock.addingTimeInterval(1)
        XCTAssertNoThrow(try store.checkAdmission(estimatedInputTokens: 1))
        XCTAssertEqual(store.currentMonth.requests, 1)
    }

    func testDailyInputLimitUsesProjectedEstimateBeforeDispatch() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID())
        await store.load()
        let policy = try JSONDecoder().decode(NativeModelUsagePolicy.self,
            from: Data(#"{"dailyInputTokenLimit":20}"#.utf8))
        try await store.setPolicy(policy)
        let ticket = try store.reserve(modelID: "fixture", route: "ollama", estimatedInputTokens: 10)
        await store.settle(ticket, reportedInputTokens: 8)
        XCTAssertThrowsError(try store.checkAdmission(estimatedInputTokens: 13))
        XCTAssertNoThrow(try store.checkAdmission(estimatedInputTokens: 12))
        XCTAssertEqual(store.currentMonth.requests, 1)
    }

    func testSameRequestCannotBeAdmittedAgainAfterSettlementAndReopen() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let owner = LocalProfileID()
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner)
        await store.load()
        let request = try NativeRuntimeGenerateRequest(prompt: "Synthetic usage fixture", provider: .developerDefault)
        let admission = try NativeModelUsageAdmission(store: store, request: request)
        await store.settle(admission.reservation, reportedInputTokens: 7)
        let reopened = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner)
        await reopened.load()
        XCTAssertThrowsError(try NativeModelUsageAdmission(store: reopened, request: request))
        XCTAssertEqual(reopened.currentMonth.requests, 1)
        XCTAssertEqual(reopened.currentMonth.reportedInputTokens, 7)
        await reopened.flush()
    }

    func testUnsettledDurableRequestCannotBeReadmittedAfterCrashBoundary() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let owner = LocalProfileID()
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner)
        await store.load()
        let request = try NativeRuntimeGenerateRequest(prompt: "Synthetic crash fixture", provider: .developerDefault)
        let admission = try NativeModelUsageAdmission(store: store, request: request)
        await store.flush()
        let reopened = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner)
        await reopened.load()
        XCTAssertThrowsError(try NativeModelUsageAdmission(store: reopened, request: request))
        XCTAssertEqual(reopened.currentMonth.requests, 1)
        XCTAssertEqual(reopened.currentMonth.estimatedInputTokens, request.estimatedUsageInputTokens)
        await store.settle(admission.reservation, reportedInputTokens: nil)
        await reopened.flush()
    }

    func testProviderKindIsPreservedInUsageGrouping() throws {
        let ollama = try NativeRuntimeGenerateRequest(prompt: "Synthetic provider fixture", provider: .developerDefault)
        XCTAssertEqual(ollama.usageRoute, "ollama")
        let openai = NativeLocalModelProvider(kind: .openai, providerId: "openai", modelId: "fixture", baseUrl: "https://api.openai.com/v1")
        let openrouter = NativeLocalModelProvider(kind: .openrouter, providerId: "openrouter", modelId: "fixture", baseUrl: "https://openrouter.ai/api/v1")
        XCTAssertEqual(try NativeRuntimeGenerateRequest(prompt: "Synthetic provider fixture", provider: openai).usageRoute, "openai")
        XCTAssertEqual(try NativeRuntimeGenerateRequest(prompt: "Synthetic provider fixture", provider: openrouter).usageRoute, "openrouter")
    }

    func testStrictV1MigrationPreservesMonthlyCountsWithoutInventingDailyHistory() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let owner = LocalProfileID()
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner)
        await store.load()
        try await store.setPolicy(.init(requestLimit: 100))
        let ticket = try store.reserve(modelID: "legacy", route: "api", estimatedInputTokens: 20)
        await store.settle(ticket, reportedInputTokens: 13)
        let file = fixture.root.appendingPathComponent("model-usage/usage.json")
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        legacy["version"] = 1
        legacy.removeValue(forKey: "days"); legacy.removeValue(forKey: "replayEntries")
        let bytes = try JSONSerialization.data(withJSONObject: legacy, options: .sortedKeys)
        try bytes.write(to: file)
        let migrated = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner)
        await migrated.load()
        XCTAssertTrue(migrated.isLoaded)
        XCTAssertEqual(try Data(contentsOf: file), bytes, "Loading alone must not rewrite v1")
        XCTAssertEqual(migrated.currentMonth, store.currentMonth)
        XCTAssertEqual(migrated.currentDay.requests, 0, "A monthly aggregate cannot reconstruct daily history")
        try await migrated.setPolicy(.init(requestLimit: 100, dailyRequestLimit: 5))
        let restored = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner)
        await restored.load()
        XCTAssertEqual(restored.currentMonth.requests, 1)
        XCTAssertEqual(restored.currentMonth.inputTokens, 13)
        XCTAssertEqual(restored.policy.dailyRequestLimit, 5)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(saved["version"] as? Int, 2)
        var invalid = legacy
        invalid["days"] = []
        try JSONSerialization.data(withJSONObject: invalid).write(to: file)
        await restored.load()
        XCTAssertFalse(restored.isLoaded, "v1 must reject v2 fields instead of silently changing interpretation")
    }

    func testReportedZeroOutputAndOpenRouterCreditsStayDistinctFromUnknown() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let owner = LocalProfileID()
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner)
        await store.load()
        let first = try store.reserve(modelID: "fixture", route: "openrouter", estimatedInputTokens: 20)
        await store.settle(first, reportedInputTokens: 9, reportedOutputTokens: 0,
                           reportedTotalTokens: 9, reportedCostMicros: 1234)
        await store.settle(first, reportedInputTokens: 100, reportedOutputTokens: 100,
                           reportedTotalTokens: 200, reportedCostMicros: 5000)
        let unknown = try store.reserve(modelID: "fixture", route: "openrouter", estimatedInputTokens: 11)
        await store.settle(unknown, reportedInputTokens: nil)
        let row = try XCTUnwrap(store.currentMonth.rows.first)
        XCTAssertEqual(row.reportedOutputTokens, 0)
        XCTAssertEqual(row.outputReportingRequests, 1)
        XCTAssertEqual(row.reportedTotalTokens, 9)
        XCTAssertEqual(row.totalReportingRequests, 1)
        XCTAssertEqual(row.reportedCostMicros, 1234)
        XCTAssertEqual(row.costReportingRequests, 1)
        XCTAssertEqual(row.requests, 2)
        XCTAssertEqual(row.estimatedInputTokens, 11)
        let unsupported = try store.reserve(modelID: "fixture", route: "claude", estimatedInputTokens: 8)
        await store.settle(unsupported, reportedInputTokens: nil, reportedCostMicros: 12)
        XCTAssertNil(store.currentMonth.rows.first(where: { $0.route == "claude" })?.reportedCostMicros)
        let restored = NativeModelUsageStore(rootURL: fixture.root, ownerID: owner)
        await restored.load()
        XCTAssertEqual(restored.currentMonth, store.currentMonth)
        XCTAssertEqual(restored.currentDay.rows.first(where: { $0.route == "openrouter" }), row)
    }

    func testExpiryPrunesOnlyReplayReceiptsAndRefusesOldCapturedRequests() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        var clock = Date(timeIntervalSince1970: 1_767_312_000)
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID(), now: { clock })
        await store.load()
        let oldTime = clock
        let old = try store.reserve(modelID: "fixture", route: "ollama", estimatedInputTokens: 20,
                                    requestID: "old", createdAt: oldTime)
        await store.settle(old, reportedInputTokens: 9)
        clock = clock.addingTimeInterval(24 * 60 * 60 + 1)
        let fresh = try store.reserve(modelID: "fixture", route: "ollama", estimatedInputTokens: 10,
                                      requestID: "fresh", createdAt: clock)
        await store.settle(fresh, reportedInputTokens: 7)
        XCTAssertThrowsError(try store.reserve(modelID: "fixture", route: "ollama", estimatedInputTokens: 20,
                                               requestID: "old", createdAt: oldTime)) {
            XCTAssertEqual($0 as? NativeModelUsageError, .expired)
        }
        XCTAssertThrowsError(try store.reserve(modelID: "fixture", route: "ollama", estimatedInputTokens: 20,
                                               requestID: "future", createdAt: clock.addingTimeInterval(1)))
        XCTAssertEqual(store.currentMonth.requests, 2)
        XCTAssertEqual(store.currentMonth.inputTokens, 16)
        let file = fixture.root.appendingPathComponent("model-usage/usage.json")
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual((saved["replayEntries"] as? [[String: Any]])?.count, 1)
    }

    func testCancelledUnsentIdentityCanBeReadmittedButCompletedReplayCannot() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID())
        await store.load()
        let request = try NativeRuntimeGenerateRequest(prompt: "Synthetic retry fixture", provider: .developerDefault)
        let abandoned = try NativeModelUsageAdmission(store: store, request: request)
        await store.cancel(abandoned.reservation)
        await store.cancel(abandoned.reservation)
        let retried = try NativeModelUsageAdmission(store: store, request: request)
        await store.settle(retried.reservation, reportedInputTokens: 8)
        await store.cancel(retried.reservation)
        XCTAssertThrowsError(try NativeModelUsageAdmission(store: store, request: request))
        let fresh = try NativeRuntimeGenerateRequest(prompt: request.prompt, provider: .developerDefault)
        let freshAdmission = try NativeModelUsageAdmission(store: store, request: fresh)
        await store.settle(freshAdmission.reservation, reportedInputTokens: 7)
        XCTAssertEqual(store.currentMonth.requests, 2, "A fresh dispatched retry is another model request")
        XCTAssertEqual(store.currentMonth.inputTokens, 15)
    }

    func testProjectedWarningPrecedesLimitAndDoesNotReserve() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID())
        await store.load()
        try await store.setPolicy(.init(dailyInputTokenLimit: 100))
        XCTAssertNil(store.admissionNotice(estimatedInputTokens: 79))
        XCTAssertTrue(try XCTUnwrap(store.admissionNotice(estimatedInputTokens: 80)).contains("80%"))
        XCTAssertTrue(try XCTUnwrap(store.admissionNotice(estimatedInputTokens: 101)).contains("exceed"))
        XCTAssertEqual(store.currentDay.requests, 0)
        XCTAssertThrowsError(try store.checkAdmission(estimatedInputTokens: 101))
        XCTAssertNoThrow(try store.checkAdmission(estimatedInputTokens: 100))
    }

    func testPartialSummaryReportsRetainOnlyKnownAmountsAndCountUnknownInputRequest() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID())
        await store.load()
        let ticket = try store.reserve(modelID: "fixture", route: "openrouter", estimatedInputTokens: 20)
        let partial = try NativeRuntimeTokenUsage(outputTokens: 3, totalTokens: 4, reportedCostMicros: 500)
        let charge = try NativeRuntimeContextCharge(reservedInputTokens: 1000, reservedOutputTokens: 64,
                                                    reported: partial)
        let unstarted = try NativeRuntimeContextCharge(reservedInputTokens: 1000, reservedOutputTokens: 64)
        await NativeChatPaneStore.settleUsage(store, ticket, with: nil, charges: [charge, unstarted])
        let row = try XCTUnwrap(store.currentMonth.rows.first)
        XCTAssertEqual(row.requests, 2, "A partial output receipt counts; a bare unstarted reservation does not")
        XCTAssertEqual(row.estimatedRequests, 2)
        XCTAssertEqual(row.estimatedInputTokens, 20, "No invented input figure for the unreported summary")
        XCTAssertEqual(row.reportedOutputTokens, 3)
        XCTAssertEqual(row.outputReportingRequests, 1)
        XCTAssertEqual(row.reportedTotalTokens, 4)
        XCTAssertEqual(row.totalReportingRequests, 1)
        XCTAssertEqual(row.reportedCostMicros, 500)
        XCTAssertEqual(row.costReportingRequests, 1)
        XCTAssertEqual(store.currentMonth.reportedCostMicros, 500)
    }

    func testCombinedSummaryReportsAreNotAddedTwiceAndBlockingNoticeTakesPriority() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let store = NativeModelUsageStore(rootURL: fixture.root, ownerID: LocalProfileID())
        await store.load()
        let ticket = try store.reserve(modelID: "fixture", route: "openrouter", estimatedInputTokens: 20)
        let summary = try NativeRuntimeTokenUsage(inputTokens: 5, outputTokens: 3, totalTokens: 8, reportedCostMicros: 500)
        let combined = try NativeRuntimeTokenUsage(inputTokens: 12, outputTokens: 7, totalTokens: 19, reportedCostMicros: 1200)
        let charge = try NativeRuntimeContextCharge(reservedInputTokens: 1000, reservedOutputTokens: 64, reported: summary)
        await NativeChatPaneStore.settleUsage(store, ticket, with: combined, charges: [charge])
        let row = try XCTUnwrap(store.currentMonth.rows.first)
        XCTAssertEqual(row.requests, 2)
        XCTAssertEqual(row.reportedInputTokens, 12)
        XCTAssertEqual(row.reportedOutputTokens, 7)
        XCTAssertEqual(row.outputReportingRequests, 2)
        XCTAssertEqual(row.reportedTotalTokens, 19)
        XCTAssertEqual(row.reportedCostMicros, 1200)
        XCTAssertEqual(row.costReportingRequests, 2)
        try await store.setPolicy(.init(inputTokenLimit: 20, dailyRequestLimit: 3))
        XCTAssertTrue(try XCTUnwrap(store.admissionNotice(estimatedInputTokens: 10)).contains("exceed the monthly"))
    }

    private struct CrashSeed: Codable {
        let owner: LocalProfileID
        let createdAt: Date
        let requestID: String
    }

    func testKilledWriterAndRelaunchedReaderPreserveCountsAndRefuseReplay() async throws {
        let fixture = try ProjectDirectoryFixture(parentPath: "/private/tmp")
        defer { try? fixture.remove() }
        let seed = CrashSeed(owner: LocalProfileID(), createdAt: Date(), requestID: UUID().uuidString.lowercased())
        try JSONEncoder().encode(seed).write(to: fixture.root.appendingPathComponent("usage-crash-seed.json"))
        let writerStatus = try await usageChild("writer", root: fixture.root)
        XCTAssertEqual(writerStatus & 0x7f, SIGKILL)
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("usage-crash.hit")), Data("durable".utf8))
        let file = fixture.root.appendingPathComponent("model-usage/usage.json")
        let committed = try Data(contentsOf: file)
        let readerStatus = try await usageChild("reader", root: fixture.root)
        XCTAssertEqual(readerStatus, 0)
        XCTAssertEqual(try Data(contentsOf: file), committed, "Reopening and refusing a replay cannot rewrite counts")
        let receipt = try String(contentsOf: fixture.root.appendingPathComponent("usage-reopen.receipt"), encoding: .utf8)
        XCTAssertEqual(receipt, "requests=1;estimated=21;reported=0;replay=refused")
        print("73M usage proof: self-killed owned writer, fresh reader process, byte-exact usage.json, " + receipt)
    }

    private func usageChild(_ role: String, root: URL) async throws -> Int32 {
        let output = root.appendingPathComponent("usage-\(role).log")
        XCTAssertTrue(FileManager.default.createFile(atPath: output.path, contents: nil))
        let log = try FileHandle(forWritingTo: output)
        defer { try? log.close() }
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var executable = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&executable, &size) == 0 else { throw POSIXError(.ENOENT) }
        let path = executable.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return try await runArchiveEvidenceChild(executable: path,
            arguments: ["-XCTest", "NativeModelUsage73MTests/testUsageCrashWorker", Bundle(for: Self.self).bundleURL.path],
            environment: ["PATH": "/usr/bin:/bin", "FUSION_USAGE_CRASH_ROLE": role, "FUSION_USAGE_CRASH_ROOT": root.path],
            log: log, timeout: 25)
    }

    func testUsageCrashWorker() async throws {
        guard let role = ProcessInfo.processInfo.environment["FUSION_USAGE_CRASH_ROLE"],
              let path = ProcessInfo.processInfo.environment["FUSION_USAGE_CRASH_ROOT"] else { return }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        guard root.deletingLastPathComponent().path == "/private/tmp",
              root.lastPathComponent.hasPrefix("fusion-project-fixture-"), ["writer", "reader"].contains(role) else {
            throw NativeModelUsageError.invalid
        }
        let seed = try JSONDecoder().decode(CrashSeed.self, from: Data(contentsOf: root.appendingPathComponent("usage-crash-seed.json")))
        let store = NativeModelUsageStore(rootURL: root, ownerID: seed.owner)
        await store.load()
        XCTAssertTrue(store.isLoaded)
        if role == "writer" {
            _ = try store.reserve(modelID: "crash-fixture", route: "ollama", estimatedInputTokens: 21,
                                  requestID: seed.requestID, createdAt: seed.createdAt)
            await store.flush()
            guard store.errorMessage == nil else { throw NativeModelUsageError.unavailable }
            try Data("durable".utf8).write(to: root.appendingPathComponent("usage-crash.hit"), options: .atomic)
            _ = Darwin.kill(Darwin.getpid(), SIGKILL)
            Darwin._exit(2)
        }
        XCTAssertThrowsError(try store.reserve(modelID: "crash-fixture", route: "ollama", estimatedInputTokens: 21,
                                               requestID: seed.requestID, createdAt: seed.createdAt)) {
            XCTAssertEqual($0 as? NativeModelUsageError, .duplicate)
        }
        XCTAssertEqual(store.currentMonth.requests, 1)
        XCTAssertEqual(store.currentMonth.estimatedInputTokens, 21)
        XCTAssertEqual(store.currentMonth.reportedInputTokens, 0)
        let receipt = "requests=\(store.currentMonth.requests);estimated=\(store.currentMonth.estimatedInputTokens);reported=\(store.currentMonth.reportedInputTokens);replay=refused"
        try Data(receipt.utf8).write(to: root.appendingPathComponent("usage-reopen.receipt"), options: .atomic)
    }

}
