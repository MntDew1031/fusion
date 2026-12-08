import AppKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeRecoveryMatrixPersistenceTests: XCTestCase {
    private enum Crash: Error { case interrupted }

    func testCrashDuringChatCreationPublishesNoHalfChatAndCanRetry() async throws {
        let root = try fixture()
        let owner = LocalProfileID()
        let first = NativeChatFolderMetadata(ownerID: owner, createdAtMilliseconds: 1)
        let second = NativeChatFolderMetadata(ownerID: owner, createdAtMilliseconds: 1)
        let original = try transaction("Already saved")
        let new = try transaction("Draft creation")
        let operation = UUID()
        _ = try await NativeChatFolderStore(rootURL: root, ownerID: owner)
            .create(metadata: first, initialRecords: [original])

        let interrupted = NativeChatFolderStore(rootURL: root, ownerID: owner, checkpoint: {
            if $0 == .stagingSynced { throw Crash.interrupted }
        })
        do {
            _ = try await interrupted.create(metadata: second, initialRecords: [new], operationID: operation)
            XCTFail("Fixture did not stop before publication")
        } catch Crash.interrupted {}

        let staging = root.appendingPathComponent("chats-v2/.staging")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path).count, 1)
        let reopened = NativeChatFolderStore(rootURL: root, ownerID: owner)
        let beforeRetry = try await reopened.list()
        XCTAssertEqual(beforeRetry.map(\.id), [first.id])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [])
        let recovered = try await reopened.snapshot(threadID: first.id)
        XCTAssertEqual(recovered.page.records, [original])
        let published = try await reopened.create(metadata: second, initialRecords: [new], operationID: operation)
        let replay = try await reopened.create(metadata: second, initialRecords: [new], operationID: operation)
        XCTAssertEqual(replay.metadata, published.metadata)
        XCTAssertEqual(replay.page.records, [new])
    }

    func testCrashDuringMessageAppendRepairsCompleteLogOnFirstRead() async throws {
        let root = try fixture()
        let owner = LocalProfileID()
        let metadata = NativeChatFolderMetadata(ownerID: owner, createdAtMilliseconds: 1)
        let first = try transaction("First durable message")
        let last = try transaction("Last complete message")
        let interrupted = NativeChatFolderStore(rootURL: root, ownerID: owner, checkpoint: {
            if $0 == .logSynced { throw Crash.interrupted }
        })
        let created = try await interrupted.create(metadata: metadata, initialRecords: [first])
        do {
            _ = try await interrupted.append(threadID: metadata.id, transaction: last,
                expectedRevision: created.metadata.revision)
            XCTFail("Fixture did not stop between log and metadata publication")
        } catch Crash.interrupted {}

        let log = root.appendingPathComponent("chats-v2/\(metadata.id.uuidString)/messages.jsonl")
        let validLog = try Data(contentsOf: log)
        let file = try FileHandle(forWritingTo: log)
        try file.seekToEnd()
        try file.write(contentsOf: Data("{\"interrupted\":".utf8))
        try file.synchronize()
        try file.close()

        let reopened = NativeChatFolderStore(rootURL: root, ownerID: owner)
        let recovered = try await reopened.snapshot(threadID: metadata.id)
        XCTAssertEqual(recovered.page.records, [last, first])
        XCTAssertEqual(recovered.metadata.revision, created.metadata.revision + 1)
        let repaired = try Data(contentsOf: log)
        XCTAssertEqual(repaired, validLog, "Opening the chat must remove only its torn suffix")
        XCTAssertEqual(repaired.last, 10)
        let lines = repaired.split(separator: 10)
        XCTAssertEqual(lines.count, 2)
        for line in lines { XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(line))) }
        let replay = try await reopened.append(threadID: metadata.id, transaction: last,
            expectedRevision: created.metadata.revision)
        XCTAssertEqual(replay.metadata, recovered.metadata)
        XCTAssertEqual(replay.page.records, [last, first])
    }

    func testSideRunAcrossSyntheticWakeCleansOnCloseAndRelaunchSweepsOrphan() throws {
        let root = try fixture()
        let stateRoot = root.appendingPathComponent("vendor-fixture")
        let executable = URL(fileURLWithPath: "/bin/bash")
        let launch = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: stateRoot,
            executable: executable, protocolProfile: .candidate2_1_318)
        let config = URL(fileURLWithPath: try XCTUnwrap(launch.environment["CLAUDE_CONFIG_DIR"]))
        let outside = config.appendingPathComponent("outside-transcript")
        let run = try launch.makeSideChatDirectory()
        let settings = run.root.appendingPathComponent("fusion-text-fixture.json")
        let side = try launch.sideChatLaunch(run: run.root, settings: settings)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        child.arguments = side.prefixArguments + ["--noprofile", "--norc", "-c",
            """
            printf ready > "$HOME/before-sleep" || exit 11
            IFS= read -r wake || exit 12
            [[ "$wake" == wake ]] || exit 13
            printf continued > "$HOME/after-wake" || exit 14
            if printf forbidden > "$1"; then exit 15; fi
            """, "fixture", outside.path]
        child.environment = side.environment
        child.currentDirectoryURL = side.directory
        let input = Pipe()
        child.standardInput = input
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer {
            try? input.fileHandleForWriting.close()
            if child.isRunning { child.terminate(); child.waitUntilExit() }
        }
        let beforeSleep = run.root.appendingPathComponent("before-sleep")
        let deadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: beforeSleep.path), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: beforeSleep.path))
        try run.persistChild(pid: child.processIdentifier, executable: executable)
        let leaseFile = run.root.appendingPathComponent(NativeSubscriptionRunDirectory.recordName)
        let opened = try JSONDecoder().decode(NativeSubscriptionRunDirectory.Record.self, from: Data(contentsOf: leaseFile))
        let exitedChild = try XCTUnwrap(opened.child)
        let workspaceEvents = NotificationCenter()
        let wake = workspaceEvents.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { _ in
            try? input.fileHandleForWriting.write(contentsOf: Data("wake\n".utf8))
        }
        defer { workspaceEvents.removeObserver(wake) }
        workspaceEvents.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertTrue(child.isRunning)
        workspaceEvents.post(name: NSWorkspace.didWakeNotification, object: nil)
        try input.fileHandleForWriting.close()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: run.root.appendingPathComponent("after-wake").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.path))
        XCTAssertEqual(run.removeAfterOwnedDrain(), .settled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.root.path))

        let abandoned = try launch.makeSideChatDirectory()
        let path = abandoned.root.appendingPathComponent(NativeSubscriptionRunDirectory.recordName)
        let value = try JSONDecoder().decode(NativeSubscriptionRunDirectory.Record.self, from: Data(contentsOf: path))
        // The real sweep compares PID and start identity. Reuse the harmless
        // test PID with a different start time to simulate a departed owner.
        let exitedOwner = NativeSubscriptionRunDirectory.ProcessIdentity(
            pid: value.owner.pid, seconds: 0, microseconds: 0, executable: value.owner.executable)
        let orphan = NativeSubscriptionRunDirectory.Record(version: value.version,
            owner: exitedOwner, executable: value.executable, child: exitedChild, attested: true,
            processGroup: value.processGroup)
        try JSONEncoder().encode(orphan).write(to: path)
        try Data("Synthetic orphan log".utf8).write(to: abandoned.root.appendingPathComponent("transcript"))
        XCTAssertEqual(launch.lease.releaseAfterOwnedDrain(), .settled)
        let restarted = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: stateRoot,
            executable: executable, protocolProfile: .candidate2_1_318)
        defer { XCTAssertEqual(restarted.lease.releaseAfterOwnedDrain(), .settled) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.root.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.path))
    }

    private func transaction(_ text: String) throws -> NativeChatFolderTransaction {
        try NativeChatFolderTransaction(messages: [
            NativeChatMessageRecord(role: .user, content: text, createdAt: Date(timeIntervalSince1970: 1))
        ], updatedAtMilliseconds: 1_000)
    }

    private func fixture() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-72z-persistence-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return root
    }
}
