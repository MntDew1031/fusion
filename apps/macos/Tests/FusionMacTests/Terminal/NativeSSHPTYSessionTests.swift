import Foundation
import FusionCore
import SwiftTerm
import XCTest
@testable import FusionMac

final class NativeSSHPTYSessionTests: XCTestCase {
    func testLegacyReconnectRecordMigratesAndErasesThePlaintextFile() throws {
        let fixture = try Fixture(lostCloseAcknowledgment: false)
        defer { try? FileManager.default.trashItem(at: fixture.root, resultingItemURL: nil) }
        let previous = NativeSSHPTYRecord(hostID: fixture.hostID, sessionID: String(repeating: "ab", count: 16),
                                         secret: String(repeating: "ac70", count: 16))
        let name = NativeSSHPTYRecord.file(fixture.paneID)
        try NativeSSHPrivateStorage(directory: fixture.records).write(JSONEncoder().encode(previous), to: name)

        let readBack = try fixture.store.load(fixture.paneID)
        XCTAssertTrue(readBack == previous)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.records.appendingPathComponent(name).path))
        XCTAssertTrue(try fixture.store.load(fixture.paneID) == previous)
        XCTAssertNil(try fixture.store.load(UUID()))
        try fixture.store.remove(previous, paneID: fixture.paneID)
        XCTAssertNil(try fixture.store.load(fixture.paneID))
    }

    func testLegacyReconnectRecordSurvivesAKeychainWriteFailure() throws {
        let fixture = try Fixture(lostCloseAcknowledgment: false)
        defer { try? FileManager.default.trashItem(at: fixture.root, resultingItemURL: nil) }
        let previous = NativeSSHPTYRecord(hostID: fixture.hostID, sessionID: String(repeating: "ab", count: 16),
                                         secret: String(repeating: "ac70", count: 16))
        let name = NativeSSHPTYRecord.file(fixture.paneID)
        let storage = try NativeSSHPrivateStorage(directory: fixture.records)
        let original = try JSONEncoder().encode(previous)
        try storage.write(original, to: name)
        fixture.backend.failWrites()
        XCTAssertThrowsError(try fixture.store.load(fixture.paneID))
        XCTAssertTrue(try storage.read(name) == original)
    }

    func testFramedSSHLaunchReattachesAtLastOffsetAndClosesTheSameSession() async throws {
        try await assertReattachesAndCloses(lostCloseAcknowledgment: false)
    }

    func testLostCloseAcknowledgmentUsesVerifiedListToConfirmSettlement() async throws {
        try await assertReattachesAndCloses(lostCloseAcknowledgment: true)
    }

    @MainActor
    func testRendererAcceptsInputAfterSSHReattach() async throws {
        try await assertRendererAcceptsInputAfterSSHReattach(workspaceHold: false)
    }

    @MainActor
    func testSSHReattachDoesNotReleaseWorkspaceInputHold() async throws {
        try await assertRendererAcceptsInputAfterSSHReattach(workspaceHold: true)
    }

    @MainActor
    private func assertRendererAcceptsInputAfterSSHReattach(workspaceHold: Bool) async throws {
        let fixture = try Fixture(lostCloseAcknowledgment: false)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let identity = TerminalSessionIdentity()
        let session = try await fixture.launch(identity)
        let binding = NativeTerminalRendererBinding(session: session)
        do {
            try await wait { binding.remoteStatus == .reconnecting }
            try await wait { await session.snapshot().pendingOutputBytes == 0 }
            if workspaceHold { XCTAssertTrue(binding.setInputEnabled(false)) }
            await session.reconnect()
            try await wait { binding.remoteStatus == .attached }
            let terminal = try XCTUnwrap(binding.hostView as? TerminalView)
            if workspaceHold {
                terminal.insertText("held", replacementRange: NSRange(location: NSNotFound, length: 0))
                XCTAssertEqual(binding.pendingInputBytes, 0)
                XCTAssertTrue(binding.setInputEnabled(true))
            }
            terminal.insertText("input", replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertEqual(binding.pendingInputBytes, 5, "Renderer did not reopen the input gate")
            if binding.pendingInputBytes == 5 {
                try await wait { FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("input-received").path) }
            }
        } catch {
            try? await session.stop(identity: identity)
            try? await wait { await session.snapshot().state == .exited }
            _ = await binding.disposeIfExited()
            throw error
        }
        try await session.stop(identity: identity)
        try await wait { await session.snapshot().state == .exited }
        _ = await binding.disposeIfExited()
    }

    private func assertReattachesAndCloses(lostCloseAcknowledgment: Bool) async throws {
        let fixture = try Fixture(lostCloseAcknowledgment: lostCloseAcknowledgment)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let identity = TerminalSessionIdentity()
        let session = try await fixture.launch(identity)
        do {
            try await wait { await session.snapshot().remoteStatus == .reconnecting }
            let first = try await session.peekOutput(identity: identity)
            XCTAssertEqual(first?.bytes, Data("one".utf8))
            if let first { try await session.acknowledgeOutput(identity: identity, sequence: first.sequence) }
            await session.reconnect()
            try await wait { await session.snapshot().remoteStatus == .attached }
            try await wait { await session.snapshot().pendingOutputBytes == 3 }
            let replay = try await session.peekOutput(identity: identity)
            XCTAssertEqual(replay?.bytes, Data("two".utf8))
            if let replay { try await session.acknowledgeOutput(identity: identity, sequence: replay.sequence) }
            try await session.write(Data("input".utf8), identity: identity)
            try await wait { FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("input-received").path) }
            try await session.stop(identity: identity)
            try await wait { await session.snapshot().state == .exited }
            XCTAssertNil(try fixture.store.load(fixture.paneID))
        } catch {
            try? await session.stop(identity: identity)
            try? await wait { await session.snapshot().state == .exited }
            throw error
        }
    }

    func testRelaunchListsSavedSessionAndReplaysOnlyWhenStillAlive() async throws {
        for alive in [true, false] {
            let fixture = try Fixture(lostCloseAcknowledgment: false, restored: alive)
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let identity = TerminalSessionIdentity()
            let record = NativeSSHPTYRecord(hostID: fixture.hostID, sessionID: String(repeating: "ab", count: 16),
                secret: String(repeating: "cd", count: 32))
            try fixture.store.save(record, paneID: fixture.paneID)
            let session = try await fixture.launch(identity, prior: record)
            do {
                if alive {
                    try await wait { await session.snapshot().pendingOutputBytes == 7 }
                    let batch = try await session.peekOutput(identity: identity)
                    XCTAssertEqual(batch?.bytes, Data("history".utf8))
                    try await session.stop(identity: identity, detachPersistent: true)
                    try await wait { await session.snapshot().state == .exited }
                    XCTAssertEqual(try fixture.store.load(fixture.paneID), record)
                } else {
                    try await wait { await session.snapshot().state == .exited }
                    let snapshot = await session.snapshot()
                    XCTAssertEqual(snapshot.remoteStatus, .ended)
                    XCTAssertNil(try fixture.store.load(fixture.paneID))
                }
            } catch {
                try? await session.stop(identity: identity, detachPersistent: true)
                try? await wait { await session.snapshot().state == .exited }
                throw error
            }
        }
    }

    private func wait(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                throw CocoaError(.fileReadUnknown)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    struct Fixture {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-ssh-pty-" + UUID().uuidString, isDirectory: true)
        let hostID = UUID()
        let paneID = UUID()
        var records: URL { root.appendingPathComponent("records") }
        let backend = RecordKeychain()
        var store: NativeSSHPTYRecordStore { NativeSSHPTYRecordStore(directory: records, backend: backend) }

        init(lostCloseAcknowledgment: Bool, restored: Bool? = nil) throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            if lostCloseAcknowledgment { try Data().write(to: root.appendingPathComponent("lost-close-ack")) }
            if let restored { try Data().write(to: root.appendingPathComponent(restored ? "restored-alive" : "restored-ended")) }
            try Self.script.write(to: root.appendingPathComponent("peer.py"), atomically: true, encoding: .utf8)
        }

        func launch(_ identity: TerminalSessionIdentity, prior: NativeSSHPTYRecord? = nil) async throws -> NativeTerminalSession {
            let life = NativeSSHLaunchLifetime(home: try NativeTerminalHome.create(in: root))
            let plan = NativeSSHPTYPlan(hostID: hostID, paneID: paneID, recordStore: store, prior: prior) { operation, deadline in
                let arguments = operation.argument.split(separator: " ").map(String.init)
                return try NativeOwnedDuplexProcess.launch(executable: URL(fileURLWithPath: "/usr/bin/python3"),
                    arguments: [root.appendingPathComponent("peer.py").path] + arguments,
                    cwdDescriptor: life.home.descriptor, environment: ["PATH": "/usr/bin:/bin"],
                    lifetime: life, admission: .init(deadline: deadline))
            }
            let ssh = NativeSSHLaunch(hostID: hostID, arguments: [], agentSocket: nil, lifetime: life, persistent: plan)
            // Framed starts must use the reviewed helper link, not the legacy local PTY spawn.
            return try await NativeTerminalSession.launch(helper: URL(fileURLWithPath: "/nonexistent-bootstrap"),
                identity: identity, ssh: ssh)
        }

        private static let script = #"""
        import base64, json, pathlib, struct, sys
        def read():
            size = sys.stdin.buffer.read(4)
            if not size:
                return None
            data = sys.stdin.buffer.read(struct.unpack(">I", size)[0])
            return data[0], json.loads(data[5:])
        def send(kind, **values):
            data = bytes((0,0,0,0,1)) + json.dumps(dict(type=kind, **values)).encode()
            sys.stdout.buffer.write(struct.pack(">I", len(data)) + data)
            sys.stdout.buffer.flush()
        op = sys.argv[1]
        session = "ab" * 16
        code, obj = read()
        assert code == 1
        assert op == "pty-list" or len(obj["secret"]) == 64
        directory = pathlib.Path(__file__).parent
        failures = directory / "fail-attach-count"
        if op == "pty-attach" and failures.exists():
            remaining = int(failures.read_text())
            if remaining > 0:
                failures.write_text(str(remaining - 1))
                raise SystemExit(9)
        if op == "pty-start":
            assert not any(directory.glob("restored-*"))
            send("ready", id=session, offset=0)
            send("data", offset=0, data=base64.b64encode(b"one").decode())
        elif op == "pty-attach" and (directory / "restored-alive").exists():
            assert sys.argv[2:] == [session, "0"]
            send("ready", id=session, offset=0)
            send("data", offset=0, data=base64.b64encode(b"history").decode())
            read()
        elif op == "pty-attach":
            assert sys.argv[2:] == [session, "3"]
            send("ready", id=session, offset=3)
            send("data", offset=2, data=base64.b64encode(b"etwo").decode())
            message = read()
            if message:
                assert message[0] == 2 and base64.b64decode(message[1]["data"]) == b"input"
                pathlib.Path(__file__).with_name("input-received").touch()
            read()
        elif op == "pty-close":
            assert sys.argv[2] == session
            if not pathlib.Path(__file__).with_name("lost-close-ack").exists():
                send("exit", id=session, offset=0)
        elif op == "pty-list":
            send("sessions", sessions=[{"id":session}] if (directory / "restored-alive").exists() else [])
        else:
            raise SystemExit(3)
        """#
    }
}

final class RecordKeychain: NativeKeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private var refusesWrites = false

    func read(account: String) throws -> Data? { lock.withLock { items[account] } }

    func write(_ data: Data, account: String) throws {
        try lock.withLock {
            guard !refusesWrites else { throw NativeSSHFailure.storageUnavailable }
            items[account] = data
        }
    }

    func remove(account: String) throws { lock.withLock { items[account] = nil } }
    func failWrites() { lock.withLock { refusesWrites = true } }
}
