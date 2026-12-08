import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeLanguageServiceLeaseProcessTests: XCTestCase {
    typealias Owner = NativeLanguageServiceLeaseProcess

    func testCancelBeforeStartClaimsAndClosesWithoutLaunch() async throws {
        let f = try LeaseProcessFixture(); defer { f.finish() }
        let owner = f.owner()
        owner.cancel()
        try await settled(owner)
        let counts = await f.lease.counts
        XCTAssertEqual(counts.claims, 1); XCTAssertEqual(counts.closes, 1)
        XCTAssertNil(owner.snapshot.connection)
        XCTAssertEqual(owner.snapshot.failure, .cancelled)
    }

    func testLateClaimIsJoinedAfterCancelledDrainTimesOut() async throws {
        let f = try LeaseProcessFixture(); defer { f.finish() }
        let gate = LeaseProcessGate()
        await f.lease.holdClaim(gate)
        let cache = try NativeLanguageServiceCache(budget: ProjectResourceBudget())
        let owner = f.owner(limits: .init(drainTimeout: .milliseconds(100)), resource: cache)
        owner.start()
        try await until { await f.lease.counts.claims == 1 }
        let drained = await owner.drain()
        XCTAssertFalse(drained); XCTAssertFalse(owner.isSettled)
        let before = await f.lease.counts
        XCTAssertEqual(before.closes, 0)
        XCTAssertTrue(owner.snapshot.ownsResource)
        XCTAssertGreaterThanOrEqual(cache.descriptor, 0)
        await gate.release()
        try await settled(owner)
        let after = await f.lease.counts
        XCTAssertEqual(after.closes, 1)
        XCTAssertNil(owner.snapshot.connection)
        XCTAssertEqual(cache.cleanupDisposition, .removed)
        XCTAssertEqual(cache.descriptor, -1)
    }

    func testFailedClaimNeverClosesAnotherClaimantsLease() async throws {
        let f = try LeaseProcessFixture(); defer { f.finish() }
        try await f.lease.claim()
        let cache = try NativeLanguageServiceCache(budget: ProjectResourceBudget())
        let owner = f.owner(resource: cache); owner.start()
        try await settled(owner)
        XCTAssertEqual(owner.snapshot.failure, .leaseNotOwned)
        XCTAssertEqual(cache.cleanupDisposition, .removed)
        XCTAssertEqual(cache.descriptor, -1)
        let counts = await f.lease.counts
        XCTAssertEqual(counts.closes, 0)
        XCTAssertGreaterThanOrEqual(fcntl(f.lease.descriptor, F_GETFD), 0)
        await f.lease.closeAfterDrain()
    }

    func testRevokedLeaseAndInvalidPreparationFailBeforeLaunching() async throws {
        for revoked in [true, false] {
            let f = try LeaseProcessFixture(); defer { f.finish() }
            if revoked { await f.lease.revoke() }
            let owner = f.owner(rejectPreparation: !revoked)
            owner.start(); try await settled(owner)
            XCTAssertNil(owner.snapshot.connection)
            XCTAssertEqual(owner.snapshot.failure, revoked ? .accessRevoked : .launchFailed)
            let counts = await f.lease.counts
            XCTAssertEqual(counts.closes, 1)
        }
    }

    func testSpawnFailureClosesLeaseExactlyOnce() async throws {
        let f = try LeaseProcessFixture(); defer { f.finish() }
        let owner = f.owner(missingExecutable: true)
        owner.start(); owner.start()
        try await settled(owner)
        XCTAssertEqual(owner.snapshot.failure, .launchFailed)
        owner.cancel()
        let counts = await f.lease.counts
        XCTAssertEqual(counts.claims, 1); XCTAssertEqual(counts.closes, 1)
    }

    func testWrongCWDContentFailsInitializationAndSettlesLease() async throws {
        let f = try LeaseProcessFixture(); defer { f.finish() }
        try Data("wrong\n".utf8).write(to: f.root.appendingPathComponent("sentinel.txt"))
        let owner = f.owner(); owner.start()
        try await settled(owner)
        XCTAssertEqual(owner.snapshot.failure, .connectionFailed)
        XCTAssertEqual(owner.snapshot.connection?.transport.exitCode, 2)
        let counts = await f.lease.counts
        XCTAssertEqual(counts.closes, 1)
    }

    func testRevokedAuthorityBlocksSubmissionAndCancelsExactHelper() async throws {
        let f = try LeaseProcessFixture(); defer { f.finish() }
        let owner = f.owner(); owner.start(); try await ready(owner)
        await f.lease.revoke()
        do { _ = try await owner.submit(.init(method: .diagnostics, documentID: UUID(), revision: 1)); XCTFail("Revoked read admitted") }
        catch { XCTAssertEqual(error as? Owner.Failure, .accessRevoked) }
        try await settled(owner)
        XCTAssertEqual(owner.snapshot.failure, .accessRevoked)
        XCTAssertEqual(owner.snapshot.connection?.transport.cleanup, .settled)
    }

    func testCleanupWaitsForPublicLeaseValidationAlreadyInFlight() async throws {
        let f = try LeaseProcessFixture(); defer { f.finish() }
        let owner = f.owner(limits: .init(drainTimeout: .milliseconds(100)))
        owner.start(); try await ready(owner)
        let gate = LeaseProcessGate()
        await f.lease.holdNextValidation(gate)
        let request = Task { try await owner.submit(.init(method: .diagnostics, documentID: UUID(), revision: 1)) }
        try await until { await gate.hasWaiter }
        XCTAssertEqual(owner.snapshot.activeLeaseChecks, 1)
        let drained = await owner.drain()
        XCTAssertFalse(drained)
        let before = await f.lease.counts
        XCTAssertEqual(before.closes, 0)
        XCTAssertGreaterThanOrEqual(fcntl(f.lease.descriptor, F_GETFD), 0)
        await gate.release()
        do { _ = try await request.value; XCTFail("Retired request admitted after late validation") } catch {}
        try await settled(owner)
        XCTAssertEqual(owner.snapshot.activeLeaseChecks, 0)
        let after = await f.lease.counts
        XCTAssertEqual(after.closes, 1)
    }

    func testPhysicalLeaseReleaseIsPartOfSettlement() async throws {
        let f = try LeaseProcessFixture(); defer { f.finish() }
        let owner = f.owner(limits: .init(drainTimeout: .milliseconds(100)))
        owner.start(); try await ready(owner)
        let gate = LeaseProcessGate()
        await f.lease.holdClose(gate)
        owner.cancel()
        try await until { await gate.hasWaiter }
        XCTAssertEqual(owner.snapshot.connection?.transport.cleanup, .settled)
        XCTAssertEqual(owner.snapshot.phase, .releasingLease)
        XCTAssertTrue(owner.snapshot.ownsLease)
        let drained = await owner.drain()
        XCTAssertFalse(drained)
        await gate.release()
        try await settled(owner)
        XCTAssertFalse(owner.snapshot.ownsLease)
    }

    func testDroppedCallerKeepsActiveOwnerUntilCancellationAndDrain() async throws {
        let f = try LeaseProcessFixture(); defer { f.finish() }
        var owner: Owner? = f.owner()
        owner!.start(); try await ready(owner!)
        weak var retained = owner
        f.forgetOwners(); owner = nil
        XCTAssertNotNil(retained)
        retained?.cancel()
        try await until { retained == nil }
        let counts = await f.lease.counts
        XCTAssertEqual(counts.closes, 1)
        try FileManager.default.removeItem(at: f.root)
    }

    func testOwnedCacheSurvivesSessionAndIsRemovedAfterPhysicalDrain() async throws {
        let f = try LeaseProcessFixture(); defer { f.finish() }
        let budget = ProjectResourceBudget()
        let cache = try NativeLanguageServiceCache(budget: budget)
        let marker = cache.root.appendingPathComponent("generated/module.pcm")
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: false)
        try Data("generated module".utf8).write(to: marker)
        let owner = f.owner(resource: cache)
        owner.start(); try await ready(owner)
        XCTAssertTrue(owner.snapshot.ownsResource)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        owner.cancel(); try await settled(owner)
        XCTAssertEqual(owner.snapshot.resourceDisposition, .removed)
        XCTAssertFalse(owner.snapshot.ownsResource)
        XCTAssertEqual(cache.descriptor, -1)
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.root.path))
    }

    func testResourceCleanupIsJoinedBeforeLeaseReleaseEvenAfterDrainTimeout() async throws {
        let f = try LeaseProcessFixture(); defer { f.finish() }
        let gate = LeaseProcessGate(), resource = LeaseProcessResource()
        resource.gate = gate
        let owner = f.owner(limits: .init(drainTimeout: .milliseconds(100)), resource: resource)
        owner.start(); try await ready(owner)
        owner.cancel()
        try await until { await gate.hasWaiter }
        XCTAssertEqual(owner.snapshot.connection?.transport.cleanup, .settled)
        XCTAssertEqual(owner.snapshot.phase, .releasingResource)
        XCTAssertTrue(owner.snapshot.ownsLease && owner.snapshot.ownsResource)
        let drained = await owner.drain()
        XCTAssertFalse(drained)
        let before = await f.lease.counts
        XCTAssertEqual(before.closes, 0)
        await gate.release(); try await settled(owner)
        XCTAssertEqual(owner.snapshot.resourceDisposition, .removed)
        XCTAssertEqual(resource.finishCount, 1)
    }

    func testFailedResourceClaimCannotCleanAnotherOwnersResource() async throws {
        let f = try LeaseProcessFixture(); defer { f.finish() }
        let resource = LeaseProcessResource()
        try resource.claim()
        let owner = f.owner(resource: resource)
        owner.start(); try await settled(owner)
        XCTAssertEqual(owner.snapshot.failure, .resourceUnavailable)
        XCTAssertNil(owner.snapshot.connection)
        XCTAssertEqual(resource.finishCount, 0)
        let counts = await f.lease.counts
        XCTAssertEqual(counts.closes, 1)
    }

    func testRetainedCacheIsReportedWithoutClaimingItsFilesWereRemoved() async throws {
        let f = try LeaseProcessFixture(); defer { f.finish() }
        let cache = try NativeLanguageServiceCache(budget: ProjectResourceBudget())
        let outside = f.root.appendingPathComponent("sentinel.txt")
        try FileManager.default.createSymbolicLink(at: cache.root.appendingPathComponent("unexpected"), withDestinationURL: outside)
        let owner = f.owner(resource: cache)
        owner.start(); try await ready(owner)
        owner.cancel(); try await settled(owner)
        XCTAssertEqual(owner.snapshot.resourceDisposition, .retained)
        XCTAssertFalse(owner.snapshot.ownsResource)
        XCTAssertEqual(cache.descriptor, -1)
        XCTAssertEqual(try Data(contentsOf: outside), Data("authorized fixture\n".utf8))
        try FileManager.default.removeItem(at: cache.root)
    }

    func testChangedActiveCacheStopsNewRequestsAndPreservesReplacement() async throws {
        let f = try LeaseProcessFixture(); defer { f.finish() }
        let cache = try NativeLanguageServiceCache(budget: ProjectResourceBudget())
        let owner = f.owner(resource: cache)
        owner.start(); try await ready(owner)
        let moved = cache.root.appendingPathExtension("moved")
        try FileManager.default.moveItem(at: cache.root, to: moved)
        try FileManager.default.createDirectory(at: cache.root, withIntermediateDirectories: false)
        do { _ = try await owner.submit(.init(method: .diagnostics, documentID: UUID(), revision: 1)); XCTFail("Changed cache admitted") }
        catch { XCTAssertEqual(error as? Owner.Failure, .resourceUnavailable) }
        try await settled(owner)
        XCTAssertEqual(owner.snapshot.resourceDisposition, .retained)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.root.path))
        try FileManager.default.removeItem(at: cache.root); try FileManager.default.removeItem(at: moved)
    }

    private func until(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw LeaseProcessFixture.Failure.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    private func ready(_ owner: Owner) async throws {
        try await until { owner.snapshot.phase == .ready || owner.isSettled }
        XCTAssertEqual(owner.snapshot.phase, .ready)
        guard owner.snapshot.phase == .ready else { throw LeaseProcessFixture.Failure.setup }
    }
    private func settled(_ owner: Owner) async throws {
        try await until { owner.isSettled }
        XCTAssertEqual(owner.snapshot.phase, .settled)
        XCTAssertFalse(owner.snapshot.ownsLease)
        if let connection = owner.snapshot.connection {
            XCTAssertEqual(connection.phase, .settled)
            XCTAssertEqual(connection.transport.cleanup, .settled)
            XCTAssertTrue(connection.transport.stdinClosed && connection.transport.readersClosed)
        }
    }
}

private actor LeaseProcessGate {
    private var released = false
    private var continuations: [CheckedContinuation<Void, Never>] = []
    var hasWaiter: Bool { !continuations.isEmpty }
    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuations.append($0) }
    }
    func release() { released = true; let values = continuations; continuations.removeAll(); values.forEach { $0.resume() } }
}
private actor LeaseProcessLease: ProjectLanguageServiceReadLease {
    struct Counts: Sendable { let claims: Int; let closes: Int }
    nonisolated let selection: ProjectSelectionContext
    nonisolated let descriptor: Int32
    private var claimed = false, revoked = false, closed = false
    private var claims = 0, closes = 0
    private var claimGate: LeaseProcessGate?, validationGate: LeaseProcessGate?, closeGate: LeaseProcessGate?
    init(root: URL) throws {
        descriptor = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw LeaseProcessFixture.Failure.setup }
        selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1,
            rootIdentity: try ProjectDescriptorIdentity.read(descriptor).fileIdentity,
            displayName: "Fixture", persistence: .sessionOnly)
    }
    deinit { if !closed { Darwin.close(descriptor) } }
    var counts: Counts { .init(claims: claims, closes: closes) }
    func holdClaim(_ gate: LeaseProcessGate) { claimGate = gate }
    func holdNextValidation(_ gate: LeaseProcessGate) { validationGate = gate }
    func holdClose(_ gate: LeaseProcessGate) { closeGate = gate }
    func revoke() { revoked = true }
    func claim() async throws {
        claims += 1
        if let claimGate { await claimGate.wait() }
        guard !claimed, !closed else { throw ProjectAccessError.staleSelection }
        claimed = true
    }
    func validate() async throws {
        let gate = validationGate; validationGate = nil
        if let gate { await gate.wait() }
        guard claimed, !closed, !revoked else { throw ProjectAccessError.staleSelection }
        _ = try ProjectDescriptorIdentity.read(descriptor)
    }
    func closeAfterDrain() async {
        if let closeGate { await closeGate.wait() }
        guard !closed else { return }
        closed = true; closes += 1
        Darwin.close(descriptor)
    }
}
private final class LeaseProcessFixture {
    enum Failure: Error { case setup, timeout }
    let root: URL
    let lease: LeaseProcessLease
    private var owners: [NativeLanguageServiceLeaseProcess] = []
    private var forgotten = false
    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/fusion-lease-process-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("authorized fixture\n".utf8).write(to: root.appendingPathComponent("sentinel.txt"))
        lease = try LeaseProcessLease(root: root)
    }
    func owner(limits: NativeLanguageServiceLeaseProcess.Limits = .init(), rejectPreparation: Bool = false,
               missingExecutable: Bool = false, resource: (any NativeLanguageServiceLaunchResource)? = nil) -> NativeLanguageServiceLeaseProcess {
        let peer = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/language_service_lease_peer.py")
        let launch = NativeLanguageServiceLeaseProcess.Launch(
            executable: missingExecutable ? root.appendingPathComponent("absent") : URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: [peer.path, "normal"], environment: ["HOME": root.path, "TMPDIR": root.path, "LANG": "C"],
            retainedContext: root, validate: { if rejectPreparation { throw Failure.setup } }, resource: resource)
        let owner = NativeLanguageServiceLeaseProcess(lease: lease, launch: launch, limits: limits)
        owners.append(owner); return owner
    }
    func forgetOwners() { owners.removeAll(); forgotten = true }
    func finish() {
        for owner in owners where !owner.isSettled { owner.cancel() }
        if !forgotten, owners.allSatisfy(\.isSettled) { try? FileManager.default.removeItem(at: root) }
    }
}

private final class LeaseProcessResource: NativeLanguageServiceLaunchResource, @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false, finishes = 0
    var gate: LeaseProcessGate?
    var finishCount: Int { lock.withLock { finishes } }
    func claim() throws {
        try lock.withLock {
            guard !claimed else { throw LeaseProcessFixture.Failure.setup }
            claimed = true
        }
    }
    func revalidate() throws {}
    func finishAfterDrain() async -> NativeLanguageServiceResourceDisposition {
        if let gate { await gate.wait() }
        lock.withLock { finishes += 1 }
        return .removed
    }
}
