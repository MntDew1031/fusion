import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeSubscriptionRunDirectoryTests: XCTestCase {
    private func fixture() throws -> (URL, URL) {
        let base = URL(fileURLWithPath: "/private/tmp/fusion-run-cleanup-" + UUID().uuidString)
        let run = base.appendingPathComponent(UUID().uuidString.lowercased())
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        return (base, run)
    }
    private let executable = URL(fileURLWithPath: "/bin/sleep")

    func testSettledLeaseDeletesWholeDisposableTreeAndIsIdempotent() throws {
        let (_, run) = try fixture()
        let owner = try NativeSubscriptionRunDirectory(root: run, executable: executable)
        let home = run.appendingPathComponent("home/.codex/sessions")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data("synthetic transcript".utf8).write(to: home.appendingPathComponent("fixture.jsonl"))
        let fd = open(run.appendingPathComponent(".fusion-lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        let lease = NativeCodexStateLease(fd, runDirectory: owner)
        XCTAssertEqual(lease.releaseAfterOwnedDrain(), .settled)
        XCTAssertEqual(lease.releaseAfterOwnedDrain(), .settled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.path))
    }
    func testReplacedRootIsRetainedAndReportsUnknown() throws {
        let (_, run) = try fixture()
        let owner = try NativeSubscriptionRunDirectory(root: run, executable: executable)
        try FileManager.default.moveItem(at: run, to: run.appendingPathExtension("old"))
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(owner.removeAfterOwnedDrain(), .ownershipUnknown)
        XCTAssertTrue(FileManager.default.fileExists(atPath: run.path))
    }
    func testCleanupUnlinksSymlinkWithoutReadingOrRemovingTarget() throws {
        let (base, run) = try fixture()
        let owner = try NativeSubscriptionRunDirectory(root: run, executable: executable)
        let target = base.appendingPathComponent("outside")
        try Data("synthetic outside".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: run.appendingPathComponent("link"), withDestinationURL: target)
        XCTAssertEqual(owner.removeAfterOwnedDrain(), .settled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
    }
    func testSweepRefusesStillOwnedRun() throws {
        let (base, run) = try fixture()
        let owner = try NativeSubscriptionRunDirectory(root: run, executable: executable)
        XCTAssertThrowsError(try NativeSubscriptionRunDirectory.sweep(runsRoot: base, executable: executable))
        XCTAssertTrue(FileManager.default.fileExists(atPath: run.path))
        XCTAssertEqual(owner.removeAfterOwnedDrain(), .settled)
    }
    func testSweepNeverSignalsMismatchedChildIdentity() throws {
        let (base, run) = try fixture()
        let owner = try NativeSubscriptionRunDirectory(root: run, executable: executable)
        let child = try launchChild()
        try owner.recordChildLaunch(pid: child.processIdentifier)
        try rewriteRecord(run, changeChildStart: true)
        XCTAssertThrowsError(try NativeSubscriptionRunDirectory.sweep(runsRoot: base, executable: executable))
        XCTAssertTrue(child.isRunning)
        child.terminate(); child.waitUntilExit()
        XCTAssertEqual(owner.removeAfterOwnedDrain(), .settled)
    }
    func testSweepTerminatesExactOrphanThenRemovesTree() throws {
        let (base, run) = try fixture()
        let owner = try NativeSubscriptionRunDirectory(root: run, executable: executable)
        let child = try launchChild()
        try owner.recordChildLaunch(pid: child.processIdentifier)
        try owner.persistChild(pid: child.processIdentifier, executable: executable)
        try rewriteRecord(run, changeChildStart: false)
        let summary = try NativeSubscriptionRunDirectory.sweep(runsRoot: base, executable: executable)
        child.waitUntilExit()
        XCTAssertEqual(summary.directories, 1)
        XCTAssertGreaterThan(summary.bytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.path))
    }
    func testProvisionalRecordOnlyRecoversAfterExpectedVendorExec() throws {
        let (base, run) = try fixture()
        let owner = try NativeSubscriptionRunDirectory(root: run, executable: executable)
        let child = try launchChild()
        try owner.recordChildLaunch(pid: child.processIdentifier)
        try rewriteRecord(run, changeChildStart: false)
        let url = run.appendingPathComponent(NativeSubscriptionRunDirectory.recordName)
        var record = try JSONDecoder().decode(NativeSubscriptionRunDirectory.Record.self, from: Data(contentsOf: url))
        let original = try XCTUnwrap(record.child)
        record.child = .init(pid: original.pid, seconds: original.seconds, microseconds: original.microseconds,
            executable: "/usr/bin/sandbox-exec")
        try JSONEncoder().encode(record).write(to: url)
        XCTAssertEqual(try NativeSubscriptionRunDirectory.sweep(runsRoot: base, executable: executable).directories, 1)
        child.waitUntilExit()
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.path))
    }
    func testLiveUnexpectedExecutableIsNeverSignalled() throws {
        let (base, run) = try fixture()
        let expected = URL(fileURLWithPath: "/usr/bin/false")
        let owner = try NativeSubscriptionRunDirectory(root: run, executable: expected)
        let child = try launchChild()
        try owner.recordChildLaunch(pid: child.processIdentifier)
        try rewriteRecord(run, changeChildStart: false)
        XCTAssertThrowsError(try NativeSubscriptionRunDirectory.sweep(runsRoot: base, executable: expected))
        XCTAssertTrue(child.isRunning)
        child.terminate(); child.waitUntilExit()
        XCTAssertEqual(owner.removeAfterOwnedDrain(), .settled)
    }
    func testOwnerRefusesExistingContentWithoutDeletingIt() throws {
        let (_, run) = try fixture()
        let marker = run.appendingPathComponent("keep")
        try Data("synthetic marker".utf8).write(to: marker)
        XCTAssertThrowsError(try NativeSubscriptionRunDirectory(root: run, executable: executable))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }
    func testMalformedLeaseRetainsRun() throws {
        let (base, run) = try fixture()
        let owner = try NativeSubscriptionRunDirectory(root: run, executable: executable)
        try Data("invalid".utf8).write(to: run.appendingPathComponent(NativeSubscriptionRunDirectory.recordName))
        XCTAssertThrowsError(try NativeSubscriptionRunDirectory.sweep(runsRoot: base, executable: executable))
        XCTAssertTrue(FileManager.default.fileExists(atPath: run.path))
        XCTAssertEqual(owner.removeAfterOwnedDrain(), .settled)
    }
    private func launchChild() throws -> Process {
        let process = Process()
        process.executableURL = executable; process.arguments = ["30"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        addTeardownBlock { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        return process
    }
    private func rewriteRecord(_ root: URL, changeChildStart: Bool) throws {
        let url = root.appendingPathComponent(NativeSubscriptionRunDirectory.recordName)
        let value = try JSONDecoder().decode(NativeSubscriptionRunDirectory.Record.self, from: Data(contentsOf: url))
        let owner = value.owner
        var record = NativeSubscriptionRunDirectory.Record(version: 1,
            owner: .init(pid: owner.pid, seconds: 0, microseconds: 0, executable: owner.executable),
            executable: value.executable, child: value.child, attested: value.attested, processGroup: value.processGroup)
        if changeChildStart, let child = record.child {
            record.child = .init(pid: child.pid, seconds: 0, microseconds: 0, executable: child.executable)
        }
        try JSONEncoder().encode(record).write(to: url)
    }
}
