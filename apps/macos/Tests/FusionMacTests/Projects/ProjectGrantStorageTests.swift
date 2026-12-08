import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class ProjectGrantStorageTests: XCTestCase {
    func testAbsentLoadAndRemoveLeaveNoMetadataPath() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("storage"), budget = ProjectResourceBudget()
        XCTAssertFalse(root.path.hasPrefix("/var/"), "Test fixture must use the real no-follow path, not macOS /var alias")
        let store = ProjectGrantStorage(rootURL: root, budget: budget)
        let loaded = try await store.load(), removed = try await store.remove(record())
        XCTAssertNil(loaded); XCTAssertFalse(removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testExactRecordCASAndFirstProfileConflictPreserveNewerChoices() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("storage"), budget = ProjectResourceBudget()
        let one = ProjectGrantStorage(rootURL: root, budget: budget), two = ProjectGrantStorage(rootURL: root, budget: budget)
        let first = try record()
        let inserted = try await one.replace(first, expecting: nil)
        XCTAssertTrue(inserted)
        let updated = try record(id: first.id, owner: first.ownerID, revision: 2)
        let replaced = try await two.replace(updated, expecting: first)
        XCTAssertTrue(replaced)
        let stale = try await one.replace(updated, expecting: first), oldRemove = try await one.remove(first)
        XCTAssertFalse(stale); XCTAssertFalse(oldRemove)
        do { _ = try await two.replace(record(), expecting: nil); XCTFail("Different first profile replaced owner") }
        catch { XCTAssertEqual(error as? ProjectError, .profileConflict) }
        let document = try await one.load()
        XCTAssertEqual(document?.grants, [updated]); XCTAssertEqual(document?.revision, 2)
        let removed = try await one.remove(updated), empty = try await one.load()
        XCTAssertTrue(removed); XCTAssertEqual(empty?.profileID, first.ownerID); XCTAssertEqual(empty?.grants, [])
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testIndependentActorsSerializeDistinctGrantsWithoutLostUpdates() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("storage"), budget = ProjectResourceBudget(), owner = LocalProfileID()
        let records = try (0..<12).map { _ in try record(owner: owner) }
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for record in records {
                group.addTask { try await ProjectGrantStorage(rootURL: root, budget: budget).replace(record, expecting: nil) }
            }
            for try await result in group { XCTAssertTrue(result) }
        }
        let loaded = try await ProjectGrantStorage(rootURL: root, budget: budget).load()
        XCTAssertEqual(Set(loaded?.grants.map(\.id) ?? []), Set(records.map(\.id)))
        XCTAssertEqual(loaded?.revision, 12); XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testCorruptNewerDuplicateKeyAndOversizeBytesAreNeverOverwritten() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("storage"), budget = ProjectResourceBudget()
        let store = ProjectGrantStorage(rootURL: root, budget: budget), original = try record()
        _ = try await store.replace(original, expecting: nil)
        let file = root.appendingPathComponent("grants.json")
        let valid = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        let inputs = [Data("broken".utf8), Data(valid.replacingOccurrences(of: "\"schemaVersion\":3", with: "\"schemaVersion\":4").utf8),
                      Data(valid.replacingOccurrences(of: "\"schemaVersion\":3", with: "\"schemaVersion\":3,\"schemaVersion\":4").utf8),
                      Data(repeating: 32, count: ProjectLimits.maximumDocumentBytes + 1)]
        for input in inputs {
            try input.write(to: file)
            do { _ = try await store.replace(record(owner: original.ownerID), expecting: nil); XCTFail("Invalid metadata overwritten") }
            catch {}
            XCTAssertEqual(try Data(contentsOf: file), input)
        }
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testSymlinkHardlinkAndInsecureModeRefuseMutation() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("storage"), budget = ProjectResourceBudget()
        let store = ProjectGrantStorage(rootURL: root, budget: budget), original = try record()
        _ = try await store.replace(original, expecting: nil)
        let file = root.appendingPathComponent("grants.json"), saved = root.appendingPathComponent("saved.json")
        try FileManager.default.moveItem(at: file, to: saved)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: saved)
        do { _ = try await store.load(); XCTFail("Symlink accepted") } catch {}
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(link(saved.path, file.path), 0)
        do { _ = try await store.load(); XCTFail("Hardlink accepted") } catch {}
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: saved, to: file)
        XCTAssertEqual(chmod(file.path, 0o644), 0)
        do { _ = try await store.load(); XCTFail("Broad mode accepted") } catch {}
        XCTAssertEqual(chmod(file.path, 0o600), 0)
        let loaded = try await store.load()
        XCTAssertEqual(loaded?.grants, [original]); XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testAtomicCheckpointFailuresLeaveOldOrNewCompleteDocumentAndNoTemporaryFiles() async throws {
        for checkpoint in [ProjectGrantStorageCheckpoint.temporarySynced, .renamed, .directorySynced] {
            let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
            let root = fixture.root.appendingPathComponent("storage"), budget = ProjectResourceBudget()
            let normal = ProjectGrantStorage(rootURL: root, budget: budget), first = try record()
            _ = try await normal.replace(first, expecting: nil)
            let unrelated = root.appendingPathComponent("unrelated"), sentinel = Data("preserve".utf8)
            try sentinel.write(to: unrelated)
            let failing = ProjectGrantStorage(rootURL: root, budget: budget) { reached in
                if reached == checkpoint { throw ProjectGrantStorageError.unavailable }
            }
            let newer = try record(id: first.id, owner: first.ownerID, revision: 2)
            do { _ = try await failing.replace(newer, expecting: first); XCTFail("Checkpoint did not interrupt") } catch {}
            let loaded = try await normal.load()
            XCTAssertEqual(loaded?.grants, [checkpoint == .temporarySynced ? first : newer])
            XCTAssertEqual(try Data(contentsOf: unrelated), sentinel)
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasSuffix(".tmp") })
            XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
        }
    }

    func testDescriptorCapacityFailsBeforeOpenAndCanRecover() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let budget = ProjectResourceBudget(), held = try budget.reserve([.init(.fileDescriptor, 96)])
        let store = ProjectGrantStorage(rootURL: fixture.root.appendingPathComponent("storage"), budget: budget)
        do { _ = try await store.load(); XCTFail("Descriptor limit bypassed") }
        catch { XCTAssertEqual(error as? ProjectResourceBudget.Failure, .capacity(.fileDescriptor, .process)) }
        held.release()
        let loaded = try await store.load()
        XCTAssertNil(loaded); XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testExistingDocumentWithoutCoordinationLockIsPreservedRatherThanRepaired() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("storage"), budget = ProjectResourceBudget()
        let store = ProjectGrantStorage(rootURL: root, budget: budget), first = try record()
        _ = try await store.replace(first, expecting: nil)
        let document = root.appendingPathComponent("grants.json"), lock = root.appendingPathComponent(".grants.lock")
        let prior = try Data(contentsOf: document)
        try FileManager.default.removeItem(at: lock)
        do { _ = try await store.replace(record(owner: first.ownerID), expecting: nil); XCTFail("Missing lock was silently recreated") }
        catch { XCTAssertEqual(error as? ProjectGrantStorageError, .unsafeMetadata) }
        XCTAssertEqual(try Data(contentsOf: document), prior)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lock.path))
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testFirstWriterAppearingAfterInitialLockMissIsSerializedNotMisclassified() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("storage"), budget = ProjectResourceBudget()
        let missedLock = expectation(description: "second writer observed missing coordination"), resume = DispatchSemaphore(value: 0)
        let delayed = ProjectGrantStorage(rootURL: root, budget: budget) { checkpoint in
            if checkpoint == .coordinationMissing {
                missedLock.fulfill()
                guard resume.wait(timeout: .now() + 3) == .success else { throw ProjectGrantStorageError.lockTimeout }
            }
        }
        let loserRecord = try record(), winnerRecord = try record()
        let delayedWrite = Task { try await delayed.replace(loserRecord, expecting: nil) }
        defer { resume.signal() }
        await fulfillment(of: [missedLock], timeout: 2)
        let winner = ProjectGrantStorage(rootURL: root, budget: budget)
        _ = try await winner.replace(winnerRecord, expecting: nil)
        resume.signal()
        do { _ = try await delayedWrite.value; XCTFail("Second profile replaced winner") }
        catch { XCTAssertEqual(error as? ProjectError, .profileConflict) }
        let loaded = try await winner.load()
        XCTAssertEqual(loaded?.grants, [winnerRecord])
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testTwoIsolatedProcessesCannotOverwriteFirstProfile() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let first = try worker(fixture: fixture.root, slot: "one", test: "testFirstProfileProcessWorker")
        let second = try worker(fixture: fixture.root, slot: "two", test: "testFirstProfileProcessWorker")
        defer { if first.isRunning { first.terminate() }; if second.isRunning { second.terminate() } }
        try await waitUntil { FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("ready-one").path) &&
            FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("ready-two").path) }
        try Data([1]).write(to: fixture.root.appendingPathComponent("go"))
        try await waitUntil { !first.isRunning && !second.isRunning }
        XCTAssertEqual(first.terminationStatus, 0); XCTAssertEqual(second.terminationStatus, 0)
        let results = try ["one", "two"].map { try String(contentsOf: fixture.root.appendingPathComponent("result-\($0)"), encoding: .utf8) }
        XCTAssertEqual(results.filter { $0 == "won" }.count, 1)
        XCTAssertEqual(results.filter { $0 == "profileConflict" }.count, 1)
        let document = try await ProjectGrantStorage(rootURL: fixture.root.appendingPathComponent("storage"), budget: ProjectResourceBudget()).load()
        XCTAssertEqual(document?.grants.count, 1); XCTAssertEqual(document?.revision, 1)
    }

    func testFirstProfileProcessWorker() async throws {
        guard let directory = ProcessInfo.processInfo.environment["FUSION_PROJECT_CAS_FIXTURE"],
              let slot = ProcessInfo.processInfo.environment["FUSION_PROJECT_CAS_SLOT"] else { return }
        let root = URL(fileURLWithPath: directory), store = ProjectGrantStorage(rootURL: root.appendingPathComponent("storage"), budget: ProjectResourceBudget())
        let absent = try await store.load()
        XCTAssertNil(absent)
        try Data([1]).write(to: root.appendingPathComponent("ready-\(slot)"))
        try await waitUntil { FileManager.default.fileExists(atPath: root.appendingPathComponent("go").path) }
        let result: String
        do { result = try await store.replace(record(), expecting: nil) ? "won" : "unexpectedCAS" }
        catch ProjectError.profileConflict { result = "profileConflict" }
        try Data(result.utf8).write(to: root.appendingPathComponent("result-\(slot)"))
    }

    func testForcedProcessExitLeavesOldOrNewCompleteMetadata() async throws {
        for checkpoint in ["temporarySynced", "renamed", "directorySynced"] {
            let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
            let store = ProjectGrantStorage(rootURL: fixture.root.appendingPathComponent("storage"), budget: ProjectResourceBudget())
            let first = try record()
            _ = try await store.replace(first, expecting: nil)
            let sentinel = fixture.root.appendingPathComponent("unrelated")
            try Data("unchanged".utf8).write(to: sentinel)
            let process = try worker(fixture: fixture.root, slot: checkpoint, test: "testCrashProcessWorker")
            defer { if process.isRunning { process.terminate() } }
            try await waitUntil { !process.isRunning }
            XCTAssertEqual(process.terminationStatus, 73)
            let loaded = try await store.load()
            XCTAssertEqual(loaded?.grants.first?.revision, checkpoint == "temporarySynced" ? 1 : 2)
            XCTAssertEqual(loaded?.grants.first?.id, first.id)
            XCTAssertEqual(try Data(contentsOf: sentinel), Data("unchanged".utf8))
        }
    }

    func testCrashProcessWorker() async throws {
        guard let directory = ProcessInfo.processInfo.environment["FUSION_PROJECT_CAS_FIXTURE"],
              let slot = ProcessInfo.processInfo.environment["FUSION_PROJECT_CAS_SLOT"] else { return }
        let root = URL(fileURLWithPath: directory).appendingPathComponent("storage"), budget = ProjectResourceBudget()
        let plain = ProjectGrantStorage(rootURL: root, budget: budget), document = try await plain.load()
        let prior = try XCTUnwrap(document?.grants.first)
        let next = try record(id: prior.id, owner: prior.ownerID, revision: 2)
        let crashing = ProjectGrantStorage(rootURL: root, budget: budget) { checkpoint in
            let name: String
            switch checkpoint {
            case .coordinationMissing: name = "coordinationMissing"
            case .temporarySynced: name = "temporarySynced"
            case .renamed: name = "renamed"
            case .directorySynced: name = "directorySynced"
            }
            if name == slot { Darwin._exit(73) }
        }
        _ = try await crashing.replace(next, expecting: prior)
        XCTFail("Crash checkpoint was not reached")
    }

    private func worker(fixture: URL, slot: String, test: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["xctest", "-XCTest", "FusionMacTests.ProjectGrantStorageTests/\(test)", Bundle(for: Self.self).bundleURL.path]
        var environment = ProcessInfo.processInfo.environment
        environment["FUSION_PROJECT_CAS_FIXTURE"] = fixture.path; environment["FUSION_PROJECT_CAS_SLOT"] = slot
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while !condition() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw ProjectGrantStorageError.lockTimeout }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func record(id: ProjectGrantID = ProjectGrantID(), owner: LocalProfileID = LocalProfileID(), revision: UInt64 = 1) throws -> ProjectGrantRecord {
        try ProjectGrantRecord(id: id, ownerID: owner, revision: revision, bookmark: Data([1, 2, 3]), displayName: "fixture",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000.123456), updatedAt: Date(timeIntervalSince1970: 1_700_000_000.123456))
    }
}
