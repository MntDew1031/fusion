import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeClaudeCommandTransportOwnershipTests: XCTestCase {
    func testUnstartedReaderCannotConfirmRegistryUntilFutureIOAdmissionCloses() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let process = try f.process("exit 0")
        let transport = try NativeClaudeWorkspaceTransport(process: process, admission: f.admission)
        let owner = try NativeSubscriptionCommandOwnership(lease: f.lease, publicationFence: f.fence)
        owner.closeRegistrationAfterHandlerJoin()
        try await wait { process.settlementObservation == .confirmed }
        transport.observeCommandVendorAfterIOJoin(owner)
        XCTAssertFalse(owner.settled, "Unstarted reading is not a permanently closed I/O domain")
        let drained = await transport.cancelAndDrain()
        XCTAssertTrue(drained)
        XCTAssertThrowsError(try transport.startReading())
        transport.observeCommandVendorAfterIOJoin(owner)
        try await wait { owner.settled }
    }

    func testLateOriginalProcessExitAfterJoinedIORetiresDroppedRegistry() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let gate = ObservationGate()
        let process = try f.process("exit 0", gate: gate)
        let transport = try NativeClaudeWorkspaceTransport(process: process, admission: f.admission)
        var owner: NativeSubscriptionCommandOwnership? = try .init(lease: f.lease, publicationFence: f.fence)
        weak var originalOwner = owner
        try transport.startReading()
        owner?.closeRegistrationAfterHandlerJoin()
        let drained = await transport.cancelAndDrain()
        XCTAssertFalse(drained)
        transport.observeCommandVendorAfterIOJoin(try XCTUnwrap(owner))
        owner = nil
        XCTAssertNotNil(originalOwner)
        f.assertLocked()
        gate.release()
        try await wait { originalOwner == nil }
        XCTAssertEqual(process.settlementObservation, .confirmed)
        // The still-owned process/fixture retains its exact original lease.
        f.assertLocked()
        let retried = await transport.cancelAndDrain()
        XCTAssertTrue(retried)
    }

    func testUnrelatedProcessCannotConfirmOriginalLeaseRegistry() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let foreign = try Fixture()
        defer { foreign.remove() }
        let process = try foreign.process("exit 0")
        let transport = try NativeClaudeWorkspaceTransport(process: process, admission: f.admission)
        let owner = try NativeSubscriptionCommandOwnership(lease: f.lease, publicationFence: f.fence)
        owner.closeRegistrationAfterHandlerJoin()
        let drained = await transport.cancelAndDrain()
        XCTAssertTrue(drained)
        transport.observeCommandVendorAfterIOJoin(owner)
        XCTAssertFalse(owner.settled)
        f.assertLocked()
        // No native work or original vendor was launched for this synthetic
        // registry. Explicitly retire after proving the mismatched observation.
        owner.vendorDrained(true)
        XCTAssertTrue(owner.settled)
    }

    func testDroppingUnstartedCommandRunDrainsWithoutOrphaningOriginalLease() async throws {
        var f: Fixture? = try Fixture()
        let root = try XCTUnwrap(f).root
        defer { try? FileManager.default.removeItem(at: root) }
        weak var originalLease = f?.lease
        var process: NativeClaudeAccountProcess? = try XCTUnwrap(f).process("sleep 30")
        weak var originalProcess = process
        var run: NativeClaudeWorkspaceRun? = try makeRun(try XCTUnwrap(f), process: XCTUnwrap(process))
        XCTAssertNotNil(run)
        f?.assertLocked()
        run = nil; process = nil; f = nil
        try await wait { originalProcess == nil && originalLease == nil }
        let contender = Darwin.open(root.appendingPathComponent("account.lock").path, O_RDWR | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(contender, 0)
        defer { Darwin.close(contender) }
        XCTAssertEqual(flock(contender, LOCK_EX | LOCK_NB), 0)
        _ = flock(contender, LOCK_UN)
    }

    func testCommandRunRejectsMissingOrForeignLeaseBeforeCreatingRegistry() async throws {
        let f = try Fixture(), foreign = try Fixture()
        defer { f.remove(); foreign.remove() }
        let process = try f.process("sleep 30")
        XCTAssertThrowsError(try makeRun(f, process: process, lease: nil))
        XCTAssertThrowsError(try makeRun(f, process: process, lease: foreign.lease))
        f.assertLocked(); foreign.assertLocked()
        let drained = await process.drain()
        XCTAssertTrue(drained)
    }

    private func makeRun(_ f: Fixture, process: NativeClaudeAccountProcess) throws -> NativeClaudeWorkspaceRun {
        try makeRun(f, process: process, lease: f.lease)
    }
    private func makeRun(_ f: Fixture, process: NativeClaudeAccountProcess, lease: NativeClaudeStateLease?) throws -> NativeClaudeWorkspaceRun {
        let request = try NativeRuntimeGenerateRequest(prompt: "Fixture", provider: .init(kind: .claude,
            providerId: "claude", modelId: "default", baseUrl: ""), timeout: .seconds(10), subscriptionConnectionID: UUID().uuidString)
        let workspace = try NativeWorkspaceRunBinding(configuration: f.configuration) { _, _ in
            XCTFail("Unstarted run reached a native handler")
            return .init(success: false, output: "Unavailable")
        }
        return try .init(process: process, lease: lease, request: request,
            binding: .init(requestID: request.requestID, subscriptionConnectionID: request.subscriptionConnectionID!,
                           workspace: workspace, isCurrent: { true }), workspaceCapability: .reviewedCommands) { _ in
            XCTFail("Unstarted run emitted an event")
        }
    }
    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(predicate())
    }
}

private final class Fixture {
    let root = URL(fileURLWithPath: "/private/tmp/FusionClaudeCommandOwnership-" + UUID().uuidString)
    let lease: NativeClaudeStateLease
    let configuration: NativeWorkspaceConfiguration
    let fence: NativeWorkspacePublicationFence
    let admission: NativeSubscriptionCancellationAdmission
    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let descriptor = Darwin.open(root.appendingPathComponent("account.lock").path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw NativeRuntimeError.launchFailed }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(descriptor); throw NativeRuntimeError.busy }
        lease = NativeClaudeStateLease(descriptor)
        configuration = try .init(grantID: UUID().uuidString.lowercased(), tools: NativeSubscriptionToolCatalog.readNames + ["runCommand"])
        fence = .init(configuration: configuration)
        admission = .init(fence: fence, deadline: .now.advanced(by: .seconds(10)))
    }
    func process(_ script: String, gate: ObservationGate? = nil) throws -> NativeClaudeAccountProcess {
        try .init(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], directory: root, lifetime: lease,
            waitForExit: { pid, info in
                if let gate, !gate.isReleased { info.pointee.si_pid = 0; return 0 }
                return waitid(P_PID, id_t(pid), info, WEXITED | WNOHANG | WNOWAIT)
            })
    }
    func assertLocked(file: StaticString = #filePath, line: UInt = #line) {
        let contender = Darwin.open(root.appendingPathComponent("account.lock").path, O_RDWR | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(contender, 0, file: file, line: line)
        defer { Darwin.close(contender) }
        XCTAssertEqual(flock(contender, LOCK_EX | LOCK_NB), -1, file: file, line: line)
        XCTAssertEqual(errno, EWOULDBLOCK, file: file, line: line)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}
private final class ObservationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    var isReleased: Bool { lock.withLock { released } }
    func release() { lock.withLock { released = true } }
}
