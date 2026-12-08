import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeGitRecoveryOperationTests: XCTestCase {
    typealias O = NativeGitRecoveryOperation

    func testConcurrentResultCallsShareOneInventoryAndReleaseDescriptors() async throws {
        let h = try Harness(); defer { h.remove() }
        let opens = Counter()
        let operation = O(rootURL: h.storage, request: .inspect, budget: h.budget,
            hooksForTesting: .init(storageCheckpoint: { if $0 == .opened { opens.increment() } }))
        async let first = operation.result()
        async let second = operation.result()
        let results = await (first, second)
        XCTAssertEqual(results.0, results.1)
        guard case .inventory(let inventory) = results.0 else { return XCTFail("Expected inventory") }
        XCTAssertTrue(inventory.entries.isEmpty)
        XCTAssertEqual(opens.value, 1)
        XCTAssertTrue(operation.isSettled)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 0)
    }

    func testCancellationBeforeStartDoesNotCreateStorage() async throws {
        let h = try Harness(); defer { h.remove() }
        let operation = O(rootURL: h.storage, request: .inspect, budget: h.budget)
        operation.cancel()
        let outcome = await operation.result()
        XCTAssertEqual(outcome, .failed(.cancelled, requiresInspection: false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.storage.path))
        XCTAssertTrue(operation.isSettled)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 0)
    }

    func testExpiredDeadlineDoesNotCreateStorage() async throws {
        let h = try Harness(); defer { h.remove() }
        let operation = O(rootURL: h.storage, request: .inspect, budget: h.budget,
                          deadline: .now.advanced(by: .seconds(-1)))
        let outcome = await operation.result()
        XCTAssertEqual(outcome, .failed(.timedOut, requiresInspection: false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.storage.path))
        XCTAssertTrue(operation.isSettled)
    }

    func testCancelledCallerCannotReleaseBlockedWorkerOrWriterLock() async throws {
        let h = try Harness(); defer { h.remove() }
        let entered = expectation(description: "Worker owns writer lock")
        let release = DispatchSemaphore(value: 0)
        let operation = O(rootURL: h.storage, request: .inspect, budget: h.budget,
            hooksForTesting: .init(storageCheckpoint: { boundary in
                if boundary == .opened { entered.fulfill(); release.wait() }
            }))
        let caller = Task { await operation.result() }
        await fulfillment(of: [entered], timeout: 3)
        caller.cancel()
        // A bounded drain is allowed to fail, but must leave the real owner live.
        let drained = await operation.drain()
        XCTAssertFalse(drained)
        XCTAssertFalse(operation.isSettled)
        XCTAssertGreaterThan(h.budget.snapshot().count(.fileDescriptor), 0)
        let contender = NativeGitIndexRecoveryStore(rootURL: h.storage, budget: h.budget)
        XCTAssertThrowsError(try contender.inspect {}) {
            XCTAssertEqual($0 as? NativeGitIndexRecoveryStore.Failure, .busy)
        }
        contender.closeAfterDrain()
        release.signal()
        let outcome = await caller.value
        XCTAssertEqual(outcome, .failed(.cancelled, requiresInspection: false))
        let finalDrain = await operation.drain()
        XCTAssertTrue(finalDrain)
        XCTAssertTrue(operation.isSettled)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 0)
        let reopened = NativeGitIndexRecoveryStore(rootURL: h.storage, budget: h.budget)
        _ = try reopened.inspect {}
        reopened.closeAfterDrain()
    }

    func testBusyInventoryReturnsTypedFailureAndReleasesOwnDescriptors() async throws {
        let h = try Harness(); defer { h.remove() }
        let holder = NativeGitIndexRecoveryStore(rootURL: h.storage, budget: h.budget)
        _ = try holder.inspect {}
        let count = h.budget.snapshot().count(.fileDescriptor)
        let operation = O(rootURL: h.storage, request: .inspect, budget: h.budget)
        let outcome = await operation.result()
        XCTAssertEqual(outcome, .failed(.busy, requiresInspection: false))
        XCTAssertTrue(operation.isSettled)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), count)
        holder.closeAfterDrain()
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 0)
    }

    func testRealTerminalRemovalAndRepeatedResultNeverReplayMaintenance() async throws {
        let h = try Harness(); defer { h.remove() }
        let snapshot = try h.seedTerminal()
        let entry = try XCTUnwrap(snapshot.entries.first)
        let opens = Counter()
        let operation = O(rootURL: h.storage, request: .remove(snapshot, entry), budget: h.budget,
            hooksForTesting: .init(storageCheckpoint: { if $0 == .opened { opens.increment() } }))
        let outcome = await operation.result()
        XCTAssertEqual(outcome, .removed)
        let repeated = await operation.result()
        XCTAssertEqual(repeated, .removed)
        XCTAssertEqual(opens.value, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.storage.appendingPathComponent(String(decoding: entry.name, as: UTF8.self)).path))
        XCTAssertTrue(operation.isSettled)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 0)
    }

    func testInterruptionAfterPublicationRequiresInspectionAndCanResumeWithFreshOwner() async throws {
        let h = try Harness(); defer { h.remove() }
        let snapshot = try h.seedTerminal(), entry = try XCTUnwrap(snapshot.entries.first)
        let entered = expectation(description: "Published cleanup manifest")
        let release = DispatchSemaphore(value: 0)
        let operation = O(rootURL: h.storage, request: .remove(snapshot, entry), budget: h.budget,
            hooksForTesting: .init(storageCheckpoint: { boundary in
                if boundary == .manifestSynced { entered.fulfill(); release.wait() }
            }))
        let caller = Task { await operation.result() }
        await fulfillment(of: [entered], timeout: 3)
        operation.cancel()
        XCTAssertFalse(operation.isSettled)
        release.signal()
        let outcome = await caller.value
        XCTAssertEqual(outcome, .failed(.cancelled, requiresInspection: true))
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 0)
        let id = try XCTUnwrap(entry.graph?.intent.operationID)
        let manifest = h.storage.appendingPathComponent(".retention/" + id.uuidString.lowercased() + ".bin")
        let digest = NativeGitIndexJournalCodec.digest(try Data(contentsOf: manifest))
        let resumed = O(rootURL: h.storage, request: .resume(operationID: id, manifestSHA256: digest), budget: h.budget)
        let result = await resumed.result()
        XCTAssertEqual(result, .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifest.path))
        XCTAssertTrue(resumed.isSettled)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 0)
    }

    func testPreparationRemovalReportsCorrectOutcomeAndPreservesBackup() async throws {
        enum Stop: Error { case injected }
        let h = try Harness(); defer { h.remove() }
        let terminal = try h.seedTerminal(), entry = try XCTUnwrap(terminal.entries.first)
        let stopped = NativeGitIndexRecoveryStore(rootURL: h.storage, budget: h.budget) {
            if $0 == .pendingSynced { throw Stop.injected }
        }
        XCTAssertThrowsError(try stopped.removeTerminal(entry, rootIdentity: terminal.rootIdentity) {})
        stopped.closeAfterDrain()
        let scanner = NativeGitIndexRecoveryStore(rootURL: h.storage, budget: h.budget)
        let snapshot = try scanner.inspect {}; scanner.closeAfterDrain()
        let preparation = try XCTUnwrap(snapshot.preparations.first)
        let operation = O(rootURL: h.storage, request: .removePreparation(snapshot, preparation), budget: h.budget)
        let outcome = await operation.result()
        XCTAssertEqual(outcome, .preparationRemoved)
        let repeated = await operation.result()
        XCTAssertEqual(repeated, .preparationRemoved)
        let after = NativeGitIndexRecoveryStore(rootURL: h.storage, budget: h.budget)
        let remaining = try after.inspect {}; after.closeAfterDrain()
        XCTAssertTrue(remaining.preparations.isEmpty)
        XCTAssertEqual(remaining.entries.first, entry)
        XCTAssertTrue(operation.isSettled)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 0)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    private struct Harness {
        let base: URL, storage: URL
        let budget = ProjectResourceBudget()
        init() throws {
            base = URL(fileURLWithPath: "/private/tmp/fusion-recovery-owner-" + UUID().uuidString)
            storage = base.appendingPathComponent("recovery")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        }
        func seedTerminal() throws -> NativeGitIndexRecoverySnapshot {
            let git = base.appendingPathComponent(".git")
            try FileManager.default.createDirectory(at: git, withIntermediateDirectories: false)
            let rootFD = open(base.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            let gitFD = open(git.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            defer { if rootFD >= 0 { close(rootFD) }; if gitFD >= 0 { close(gitFD) } }
            var bytes = Data([68, 73, 82, 67, 0, 0, 0, 2, 0, 0, 0, 0])
            bytes.append(Data(Insecure.SHA1.hash(data: bytes)))
            let intent = NativeGitIndexJournalRecord.Intent(operationID: UUID(), generation: UUID(), profileID: UUID(), projectID: UUID(),
                rootIdentity: try ProjectDescriptorIdentity.read(rootFD).fileIdentity.bytes,
                gitIdentity: try ProjectDescriptorIdentity.read(gitFD).fileIdentity.bytes,
                action: .unstage, rawPath: Data("file.txt".utf8), capturedHead: nil, original: nil,
                candidate: .init(byteCount: bytes.count, sha256: NativeGitIndexJournalCodec.digest(bytes)), plannedBlob: nil)
            let journal = try NativeGitIndexJournal(intent: intent, rootURL: storage, budget: budget)
            defer { journal.closeAfterDrain() }
            try journal.allocate(original: nil, candidate: bytes) {}
            try journal.recordAbortedBeforePreparation {}
            journal.closeAfterDrain()
            let store = NativeGitIndexRecoveryStore(rootURL: storage, budget: budget)
            defer { store.closeAfterDrain() }
            return try store.inspect {}
        }
        func remove() { try? FileManager.default.removeItem(at: base) }
    }
}
