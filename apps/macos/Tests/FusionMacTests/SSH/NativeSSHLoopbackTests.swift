import Darwin
import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeSSHLoopbackTests: XCTestCase {
    func testLoopbackObservationAuthenticationAndRotation() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-ssh-native-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("sessions", isDirectory: true)
        let first = root.appendingPathComponent("host-first")
        let second = root.appendingPathComponent("host-second")
        let client = root.appendingPathComponent("fixture-key")
        let wrong = root.appendingPathComponent("wrong-key")
        for key in [first, second, client, wrong] {
            let keygen = process("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", key.path], root: root)
            try keygen.run()
            keygen.waitUntilExit()
            XCTAssertEqual(keygen.terminationStatus, 0)
        }
        let port = try unusedPort()
        let correct = try NativeSSHStore.keyFile(client)
        var host = NativeSSHHost(name: "Owned SSH Fixture", hostname: "127.0.0.1", port: port, user: NSUserName(),
                                 authentication: correct)
        var daemon: Process?
        defer { stop(daemon) }
        daemon = try await start(hostKey: first, clientKey: client, root: root, port: port)
        let initial = try await NativeSSHTransport.observe(host: host, sessionsDirectory: sessions)
        XCTAssertEqual(initial.algorithm, "ssh-ed25519")
        await expect(.hostKeyUnknown) {
            try await NativeSSHTransport.test(host: host, agentSocket: nil, sessionsDirectory: sessions)
        }
        host.pin = initial
        try await NativeSSHTransport.test(host: host, agentSocket: nil, sessionsDirectory: sessions)
        try await checkManualStop(host: host, sessions: sessions)
        host.authentication = try NativeSSHStore.keyFile(wrong)
        await expect(.authFailed) {
            try await NativeSSHTransport.test(host: host, agentSocket: nil, sessionsDirectory: sessions)
        }
        host.authentication = correct
        stop(daemon)
        daemon = try await start(hostKey: second, clientKey: client, root: root, port: port)
        let observed = try await NativeSSHTransport.observe(host: host, sessionsDirectory: sessions)
        XCTAssertNotEqual(initial.fingerprint, observed.fingerprint)
        await expect(.hostKeyChanged) {
            try await NativeSSHTransport.test(host: host, agentSocket: nil, sessionsDirectory: sessions)
        }
        host.pin = observed
        try await NativeSSHTransport.test(host: host, agentSocket: nil, sessionsDirectory: sessions)
        stop(daemon)
        daemon = nil
        await expect(.refused) {
            _ = try await NativeSSHTransport.observe(host: host, sessionsDirectory: sessions)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: sessions.path), [])
    }

    private func checkManualStop(host: NativeSSHHost, sessions: URL) async throws {
        let helper = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/FusionTerminalBootstrap")
        let store = WorkspaceTerminalStore(resolveHelper: { helper })
        let pane = UUID()
        let enrollmentDirectory = sessions.deletingLastPathComponent().appendingPathComponent("enrollment")
        let enrollment = NativeSSHStore(directory: enrollmentDirectory)
        let enrolled = try enrollment.add(name: host.name, hostname: host.hostname, port: host.port,
                                          user: host.user, authentication: host.authentication)
        try enrollment.trust(key: try XCTUnwrap(host.pin), for: enrolled.id)
        let reviewed = try XCTUnwrap(enrollment.hosts.first)
        let pinned = try NativeSSHTransport.prepareLaunch(host: reviewed, agentSocket: nil, sessionsDirectory: sessions)
        let launch = NativeSSHLaunch(hostID: pinned.hostID,
            arguments: pinned.arguments + ["printf 'FUSION_STOP_READY\\n'; exec /bin/sleep 30"],
            agentSocket: pinned.agentSocket, lifetime: pinned.lifetime)
        let started = await store.startSSH(paneID: pane, launch: launch)
        XCTAssertTrue(started)
        let binding = try XCTUnwrap(store.renderers[pane])
        defer { addTeardownBlock { _ = await store.finishClosedWindow() } }
        try await wait { binding.renderedBytes >= "FUSION_STOP_READY".utf8.count }
        let launchSnapshot = pinned.lifetime.home.url.appendingPathComponent("known_hosts")
        let beforeRemoval = try Data(contentsOf: launchSnapshot)
        let enrollmentStorage = try NativeSSHPrivateStorage(directory: enrollmentDirectory)
        XCTAssertEqual(try enrollmentStorage.read("known_hosts"), beforeRemoval)
        try enrollment.remove(reviewed)
        XCTAssertTrue(enrollment.hosts.isEmpty)
        XCTAssertEqual(try enrollmentStorage.read("known_hosts"), Data())
        XCTAssertEqual(try Data(contentsOf: launchSnapshot), beforeRemoval)
        XCTAssertEqual(store.sshHostID(paneID: pane), enrolled.id)
        XCTAssertEqual(binding.state, .running)
        await store.stop(paneID: pane)
        try await wait { store.canStartSSH(paneID: pane) }
        XCTAssertEqual(binding.terminalOutcome, "Stopped")
        let closed = await store.finishClosedWindow()
        XCTAssertTrue(closed)
    }

    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NativeSSHFailure.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func expect(_ expected: NativeSSHFailure, _ action: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do { try await action(); XCTFail("Expected SSH refusal", file: file, line: line) }
        catch { XCTAssertEqual(error as? NativeSSHFailure, expected, file: file, line: line) }
    }

    private func process(_ executable: String, _ arguments: [String], root: URL) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = root
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": root.path, "TMPDIR": root.path, "LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    private func stop(_ process: Process?) {
        guard let process else { return }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }

    private func start(hostKey: URL, clientKey: URL, root: URL, port: Int) async throws -> Process {
        let config = root.appendingPathComponent("sshd_config")
        let log = root.appendingPathComponent(UUID().uuidString)
        // StrictModes rejects the /private/tmp ancestor. The scratch root
        // remains mode 0700 and the only authorized key belongs to this test.
        let text = """
        ListenAddress 127.0.0.1
        Port \(port)
        HostKey \(hostKey.path)
        AuthorizedKeysFile \(clientKey.path).pub
        PidFile \(root.path)/server.pid
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        PermitUserRC no
        AuthenticationMethods publickey
        StrictModes no
        UsePAM no
        SetEnv HOME=\(root.path) ZDOTDIR=\(root.path)
        LogLevel INFO

        """
        try Data(text.utf8).write(to: config)
        let child = process("/usr/sbin/sshd", ["-D", "-E", log.path, "-f", config.path], root: root)
        try child.run()
        do {
            for _ in 0..<100 {
                guard child.isRunning else { throw NativeSSHFailure.unreachable }
                if let data = try? Data(contentsOf: log), String(decoding: data, as: UTF8.self).contains("Server listening on 127.0.0.1") {
                    return child
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            throw NativeSSHFailure.timeout
        } catch { stop(child); throw error }
    }

    private func unusedPort() throws -> Int {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw NativeSSHFailure.unreachable }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, length) }
        }
        guard result == 0, withUnsafeMutablePointer(to: &address, { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }) == 0 else { throw NativeSSHFailure.unreachable }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}
