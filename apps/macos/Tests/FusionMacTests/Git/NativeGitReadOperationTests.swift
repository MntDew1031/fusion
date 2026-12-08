import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeGitReadOperationTests: XCTestCase {
    func testRealUnbornThenStagedUnstagedAndByteNamesUseSameOwnedPipeline() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try await fixture.initialize()
        try Data("first\n".utf8).write(to: fixture.git.repo.appendingPathComponent("tracked.txt"))
        let first = try fixture.operation()
        guard case .ready(let unborn) = await first.result() else { return XCTFail("Expected actual unborn status") }
        XCTAssertEqual(unborn.status.head, .unborn)
        XCTAssertEqual(unborn.status.entries.map(\.path.bytes), [Data("tracked.txt".utf8)])
        XCTAssertEqual(unborn.operationID, first.operationID)
        XCTAssertEqual(unborn.generation, first.generation)
        XCTAssertEqual(unborn.selection, first.selection)
        XCTAssertTrue(first.isSettled)
        try await fixture.gitCommand(["add", "tracked.txt"])
        try Data("changed\n".utf8).write(to: fixture.git.repo.appendingPathComponent("tracked.txt"))
        try Data("raw\n".utf8).write(to: fixture.git.repo.appendingPathComponent("line\nbreak.txt"))
        let index = try Data(contentsOf: fixture.git.repo.appendingPathComponent(".git/index"))
        let second = try fixture.operation()
        guard case .ready(let actual) = await second.result() else { return XCTFail("Expected actual mixed status") }
        let tracked = try XCTUnwrap(actual.status.entries.first { $0.path.bytes == Data("tracked.txt".utf8) })
        XCTAssertEqual(tracked.indexStatus, Character("A").asciiValue)
        XCTAssertEqual(tracked.worktreeStatus, Character("M").asciiValue)
        XCTAssertTrue(actual.status.entries.contains { $0.path.bytes == Data("line\nbreak.txt".utf8) })
        XCTAssertEqual(try Data(contentsOf: fixture.git.repo.appendingPathComponent(".git/index")), index)
        XCTAssertTrue(second.isSettled)
    }

    func testStagedRenameLeavesOtherChangesVisibleOnRealGitStatus() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.initialize()
        let name = fixture.git.repo.appendingPathComponent("old.txt")
        try Data("Tracked rename.\n".utf8).write(to: name)
        try await fixture.gitCommand(["add", "--", "old.txt"])
        try await fixture.gitCommand(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                                      "commit", "-m", "Baseline"])
        try await fixture.gitCommand(["mv", "--", "old.txt", "new.txt"])
        try Data("Unrelated fixture.\n".utf8).write(to: fixture.git.repo.appendingPathComponent("untracked.txt"))
        let operation = try fixture.operation()
        guard case .ready(let receipt) = await operation.result() else {
            return XCTFail("A rename must not hide the repository status")
        }
        let entry = try XCTUnwrap(receipt.status.entries.first { $0.kind == .renamed })
        XCTAssertEqual(entry.path.bytes, Data("new.txt".utf8))
        XCTAssertEqual(entry.originalPath?.bytes, Data("old.txt".utf8))
        XCTAssertTrue(receipt.status.entries.contains { $0.kind == .untracked && $0.path.bytes == Data("untracked.txt".utf8) })
    }

    func testCancelledBeforeStartClaimsOnlyForCloseAndConcurrentResultsJoin() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let lease = try fixture.lease()
        let operation = fixture.operation(lease: lease)
        operation.cancel()
        async let first = operation.result()
        async let second = operation.result()
        for outcome in await [first, second] { assertFailure(outcome, .cancelled) }
        let counts = await lease.counts()
        XCTAssertEqual(counts.claim, 1); XCTAssertEqual(counts.validate, 0); XCTAssertEqual(counts.close, 1)
        XCTAssertTrue(operation.isSettled)
    }

    func testFailedClaimDoesNotCloseAnotherClaimantsLease() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let lease = try fixture.lease(); try await lease.claim()
        let operation = fixture.operation(lease: lease)
        assertFailure(await operation.result(), .leaseNotOwned)
        XCTAssertTrue(operation.isSettled)
        let counts = await lease.counts(); XCTAssertEqual(counts.close, 0)
        XCTAssertGreaterThanOrEqual(fcntl(lease.descriptor, F_GETFD), 0)
        await lease.closeAfterDrain()
    }

    func testRevocationAfterClaimStopsBeforeRepositoryWork() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let lease = try fixture.lease(); await lease.revoke()
        let operation = fixture.operation(lease: lease)
        assertFailure(await operation.result(), .accessRevoked)
        let counts = await lease.counts(); XCTAssertEqual(counts.close, 1)
        XCTAssertTrue(operation.isSettled)
    }

    func testExpiredOriginalDeadlineStillClosesClaimedLease() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let lease = try fixture.lease()
        let operation = fixture.operation(lease: lease, deadline: .now.advanced(by: .seconds(-1)))
        assertFailure(await operation.result(), .timedOut)
        let counts = await lease.counts(); XCTAssertEqual(counts.claim, 1); XCTAssertEqual(counts.close, 1)
    }

    func testRealIndexBytesAreValidatedAndMalformedIndexNeverReachesStatus() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try await fixture.initialize()
        try Data("not an index".utf8).write(to: fixture.git.repo.appendingPathComponent(".git/index"))
        let phases = Phases()
        let operation = try fixture.operation(hooks: .init(checkpoint: { phases.append($0) }))
        assertFailure(await operation.result(), .unsupportedRepository)
        XCTAssertFalse(phases.values.contains(.status))
        XCTAssertTrue(operation.isSettled)
    }

    func testLinkedWorktreeGitfileStopsBeforeGitConfigurationOrStatus() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try await fixture.initialize()
        try FileManager.default.removeItem(at: fixture.git.repo.appendingPathComponent(".git"))
        try Data("gitdir: /outside-the-project/shared-metadata\n".utf8)
            .write(to: fixture.git.repo.appendingPathComponent(".git"))
        let phases = Phases()
        let operation = try fixture.operation(hooks: .init(checkpoint: { phases.append($0) }))

        assertFailure(await operation.result(), .linkedWorktreeGitfile)
        XCTAssertTrue(phases.values.contains(.controls))
        XCTAssertFalse(phases.values.contains(.configuration))
        XCTAssertFalse(phases.values.contains(.status))
        XCTAssertTrue(operation.isSettled)
    }

    func testChangedControlsBeforePublicationNeverReturnClean() async throws {
        for name in ["HEAD", "config", "index"] {
            let fixture = try Fixture(); defer { fixture.remove() }
            try await fixture.initialize()
            let target = fixture.git.repo.appendingPathComponent(".git/" + name)
            let operation = try fixture.operation(hooks: .init(checkpoint: { phase in
                if phase == .validating { try! Data("changed-control".utf8).write(to: target) }
            }))
            assertFailure(await operation.result(), .repositoryChanged)
            XCTAssertTrue(operation.isSettled)
        }
    }

    func testCancellationInBetweenProcessPhaseRetainsLeaseUntilWorkerReturns() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try await fixture.initialize()
        let entered = expectation(description: "between phases")
        let gate = DispatchSemaphore(value: 0); defer { gate.signal() }
        let lease = try fixture.lease()
        let operation = fixture.operation(lease: lease, hooks: .init(checkpoint: { phase in
            if phase == .controls {
                entered.fulfill()
                if gate.wait(timeout: .now() + 5) != .success { XCTFail("Gate expired") }
            }
        }))
        let run = Task { await operation.result() }
        await fulfillment(of: [entered], timeout: 4)
        operation.cancel()
        XCTAssertFalse(operation.isSettled)
        let before = await lease.counts(); XCTAssertEqual(before.close, 0)
        gate.signal()
        assertFailure(await run.value, .cancelled)
        XCTAssertTrue(operation.isSettled)
    }

    func testRootRenameBetweenPhasesCannotRedirectGitToReplacement() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try await fixture.initialize()
        let moved = fixture.git.root.appendingPathComponent("moved")
        let operation = try fixture.operation(hooks: .init(checkpoint: { phase in
            if phase == .configuration {
                try! FileManager.default.moveItem(at: fixture.git.repo, to: moved)
                try! FileManager.default.createDirectory(at: fixture.git.repo, withIntermediateDirectories: false)
            }
        }))
        assertFailure(await operation.result(), .repositoryChanged)
        XCTAssertTrue(operation.isSettled)
    }

    func testActualReadFailureSettlesPhysicallyWithoutBecomingReady() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try await fixture.initialize()
        let operation = try fixture.operation(hooks: .init(process: .init(readBytes: { stream, fd, buffer, count in
            if stream == .stdout { errno = EIO; return -1 }
            return Darwin.read(fd, buffer, count)
        })))
        assertFailure(await operation.result(), .commandFailed)
        XCTAssertTrue(operation.isSettled)
    }

    func testHeldActualEOFReturnsIncompleteAndLaterDrainClosesOriginalLease() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try await fixture.initialize()
        let writer = HeldWriter(); defer { writer.close() }
        let lease = try fixture.lease()
        let operation = fixture.operation(lease: lease, deadline: .now.advanced(by: .seconds(2)),
            hooks: .init(process: .init(observeWriterBeforeSpawn: { stream, fd in
                if stream == .stdout { writer.adopt(dup(fd)) }
            })))
        guard case .cleanupIncomplete = await operation.result() else { return XCTFail("Held writer must retain owner") }
        XCTAssertFalse(operation.isSettled)
        let before = await lease.counts(); XCTAssertEqual(before.close, 0)
        let attempted = ContinuousClock.now
        let stillHeld = await operation.drain()
        XCTAssertFalse(stillHeld)
        XCTAssertLessThan(attempted.duration(to: .now), .seconds(1), "Transport already exhausted its cleanup wait")
        writer.close()
        let end = ContinuousClock.now.advanced(by: .seconds(3))
        while !operation.isSettled && ContinuousClock.now < end {
            _ = await operation.drain()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(operation.isSettled)
        let after = await lease.counts(); XCTAssertEqual(after.close, 1)
        guard case .cleanupIncomplete = await operation.result() else { return XCTFail("Failed result must remain failed") }
    }

    func testUnknownScratchFileIsRetainedAndOnlyPhysicalCleanupRetries() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try await fixture.initialize()
        let blocker = ScratchBlocker()
        let phases = Phases()
        let operation = try fixture.operation(hooks: .init(checkpoint: { phases.append($0) }, scratchCreated: { root in
            blocker.create(root.appendingPathComponent("home/retain-me"))
        }))
        guard case .cleanupIncomplete(.cleanupFailed) = await operation.result() else {
            return XCTFail("Unknown scratch bytes must not be deleted")
        }
        XCTAssertFalse(operation.isSettled)
        XCTAssertEqual(try blocker.bytes(), Data("retained".utf8))
        let executions = phases.values.filter { $0 == .status }.count
        try blocker.remove()
        let drained = await operation.drain()
        XCTAssertTrue(drained)
        XCTAssertTrue(operation.isSettled)
        XCTAssertEqual(phases.values.filter { $0 == .status }.count, executions)
        guard case .cleanupIncomplete = await operation.result() else { return XCTFail("No success after cleanup retry") }
    }

    func testConfigExecutionFeatureIsUnsupportedBeforeStatusAndNoMarkerRuns() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try await fixture.initialize()
        try await fixture.gitCommand(["config", "filter.fixture.clean", "touch NEVER-RUN"])
        let phases = Phases()
        let operation = try fixture.operation(hooks: .init(checkpoint: { phases.append($0) }))
        assertFailure(await operation.result(), .unsupportedRepository)
        XCTAssertFalse(phases.values.contains(.status))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.git.repo.appendingPathComponent("NEVER-RUN").path))
    }

    func testIndexCaptureRetainsExactBytesFromFingerprintReadAndDefaultCaptureDoesNotCollect() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let repo = fixture.git.repo
        for path in [".git", ".git/objects", ".git/refs"] {
            try FileManager.default.createDirectory(at: repo.appendingPathComponent(path), withIntermediateDirectories: false)
        }
        try Data("[core]\nrepositoryformatversion=0\n".utf8).write(to: repo.appendingPathComponent(".git/config"))
        try Data("ref: refs/heads/main\n".utf8).write(to: repo.appendingPathComponent(".git/HEAD"))
        let original = Data((0..<140_000).map { UInt8($0 % 251) })
        try original.write(to: repo.appendingPathComponent(".git/index"))
        let fd = open(repo.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC); defer { Darwin.close(fd) }
        let identity = try ProjectDescriptorIdentity.read(fd).fileIdentity
        let budget = ProjectResourceBudget()
        let captured = try NativeGitRepositoryControls.captureIncludingIndex(root: fd, expectedRoot: identity, budget: budget, check: {})
        XCTAssertEqual(captured.indexBytes, original)
        let without = try NativeGitRepositoryControls.captureIncludingIndex(root: fd, expectedRoot: identity, budget: budget, collectIndex: false, check: {})
        XCTAssertNil(without.indexBytes)
        XCTAssertEqual(captured.controls, without.controls)
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testSharedContentCapacityFailsWithoutLaunchingOrReleasingForeignReservation() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let lease = try fixture.lease()
        let budget = ProjectResourceBudget()
        let prior = try budget.reserve([.init(.activeContentRead)], windowID: lease.selection.windowID)
        defer { prior.release() }
        let operation = NativeGitReadOperation(lease: lease, budget: budget)
        assertFailure(await operation.result(), .unavailable)
        XCTAssertTrue(operation.isSettled)
        XCTAssertEqual(budget.snapshot().count(.activeContentRead), 1)
        let counts = await lease.counts(); XCTAssertEqual(counts.close, 1)
    }

    func testConcurrentResultAndDrainWaitForActualLeaseClosure() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let gate = CloseGate()
        let lease = try fixture.lease(); await lease.setCloseGate(gate)
        let operation = fixture.operation(lease: lease)
        operation.cancel()
        let first = Task { await operation.result() }
        let second = Task { await operation.result() }
        let drain = Task { await operation.drain() }
        let end = ContinuousClock.now.advanced(by: .seconds(2))
        while !gate.entered && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(gate.entered)
        XCTAssertFalse(operation.isSettled)
        XCTAssertGreaterThanOrEqual(fcntl(lease.descriptor, F_GETFD), 0)
        gate.release()
        assertFailure(await first.value, .cancelled)
        assertFailure(await second.value, .cancelled)
        let drained = await drain.value; XCTAssertTrue(drained)
        let counts = await lease.counts(); XCTAssertEqual(counts.close, 1)
    }

    private func assertFailure(_ outcome: NativeGitReadOperation.Outcome, _ expected: NativeGitReadOperation.Failure,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard case .failed(let actual) = outcome else { return XCTFail("Expected failed \(expected), got \(outcome)", file: file, line: line) }
        XCTAssertEqual(actual, expected, file: file, line: line)
    }
    private final class Fixture: @unchecked Sendable {
        let git: GitSandboxFixture
        var tool: NativeGitToolLocator.Tool?
        var operations: [NativeGitReadOperation] = []
        init() throws { git = try GitSandboxFixture() }
        func initialize() async throws {
            tool = try await git.locate()
            try await gitCommand(["init", "--initial-branch=main"])
        }
        func gitCommand(_ arguments: [String]) async throws {
            let result = try await git.run(try XCTUnwrap(tool).executable, ["-C", git.repo.path] + arguments)
            guard result.exitCode == 0 else { throw CocoaError(.fileReadUnknown) }
        }
        func lease() throws -> Lease { try Lease(root: git.repo) }
        func operation(hooks: NativeGitReadOperation.TestHooks = .init()) throws -> NativeGitReadOperation {
            operation(lease: try lease(), hooks: hooks)
        }
        func operation(lease: Lease, deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(15)),
                       hooks: NativeGitReadOperation.TestHooks = .init()) -> NativeGitReadOperation {
            let operation = NativeGitReadOperation(lease: lease, deadline: deadline, budget: ProjectResourceBudget(), hooksForTesting: hooks)
            operations.append(operation); return operation
        }
        func remove() { if operations.allSatisfy(\.isSettled) { git.removeIfSettled() } }
    }
    private actor Lease: ProjectRepositoryReadLease {
        nonisolated let selection: ProjectSelectionContext
        nonisolated let descriptor: Int32
        private var claimed = false, closed = false, revoked = false
        private var claims = 0, validations = 0, closes = 0
        private var closeGate: CloseGate?
        init(root: URL) throws {
            descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard descriptor >= 3 else { throw CocoaError(.fileReadUnknown) }
            selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
                grantID: ProjectGrantID(), grantRevision: 1,
                rootIdentity: try ProjectDescriptorIdentity.read(descriptor).fileIdentity,
                displayName: "Disposable", persistence: .sessionOnly)
        }
        func claim() throws { claims += 1; guard !claimed, !closed else { throw ProjectAccessError.staleSelection }; claimed = true }
        func validate() throws {
            validations += 1
            guard claimed, !closed, !revoked else { throw ProjectAccessError.staleSelection }
        }
        func revoke() { revoked = true }
        func setCloseGate(_ gate: CloseGate) { closeGate = gate }
        func closeAfterDrain() async {
            if !closed {
                closed = true
                if let closeGate { await closeGate.wait() }
                closes += 1; Darwin.close(descriptor)
            }
        }
        func counts() -> (claim: Int, validate: Int, close: Int) { (claims, validations, closes) }
        deinit { if !closed { Darwin.close(descriptor) } }
    }
    private final class Phases: @unchecked Sendable {
        let lock = NSLock(); private var storage: [NativeGitReadOperation.Phase] = []
        func append(_ phase: NativeGitReadOperation.Phase) { lock.withLock { storage.append(phase) } }
        var values: [NativeGitReadOperation.Phase] { lock.withLock { storage } }
    }
    private final class CloseGate: @unchecked Sendable {
        let lock = NSLock(); private var continuation: CheckedContinuation<Void, Never>?
        private var released = false, waiting = false
        var entered: Bool { lock.withLock { waiting } }
        func wait() async {
            await withCheckedContinuation { value in
                lock.withLock { waiting = true; if released { value.resume() } else { continuation = value } }
            }
        }
        func release() { lock.withLock { released = true; continuation?.resume(); continuation = nil } }
    }
    private final class ScratchBlocker: @unchecked Sendable {
        let lock = NSLock(); private var target: URL?
        func create(_ value: URL) { lock.withLock { target = value; try! Data("retained".utf8).write(to: value) } }
        func bytes() throws -> Data { try lock.withLock { try Data(contentsOf: XCTUnwrap(target)) } }
        func remove() throws { try lock.withLock { try FileManager.default.removeItem(at: XCTUnwrap(target)) } }
    }
    private final class HeldWriter: @unchecked Sendable {
        let lock = NSLock(); private var fd: Int32 = -1
        func adopt(_ value: Int32) { lock.withLock { precondition(fd == -1); fd = value } }
        func close() { lock.withLock { if fd >= 0 { Darwin.close(fd); fd = -1 } } }
    }
}
