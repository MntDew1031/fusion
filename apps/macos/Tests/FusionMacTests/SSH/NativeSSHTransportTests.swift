import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeSSHTransportTests: XCTestCase {
    func testValidationRejectsArgumentAndKnownHostsInjection() throws {
        for hostname in ["-oProxyCommand=anything", "host\nother", "host user", "user@host", "host/path", ""] {
            XCTAssertThrowsError(try host(hostname: hostname).validate())
        }
        for hostname in ["127.0.0.1", "::1", "test.example", "my-host"] { XCTAssertNoThrow(try host(hostname: hostname).validate()) }
        var invalid = host(); invalid.port = 0
        XCTAssertThrowsError(try invalid.validate())
        invalid.port = 65536
        XCTAssertThrowsError(try invalid.validate())
        invalid = host(); invalid.user = "user\nother"
        XCTAssertThrowsError(try invalid.validate())
    }

    func testObservationPrefersExistingPinAlgorithmAndRejectsAmbiguity() throws {
        let ed = key(byte: 1), changed = key(byte: 2)
        let rsa = key(algorithm: "ssh-rsa", byte: 3)
        let response = Data("# harmless banner\nfixture \(ed.algorithm) \(ed.key)\nfixture \(rsa.algorithm) \(rsa.key)\n".utf8)
        XCTAssertEqual(try NativeSSHTransport.parseObservation(response), ed)
        XCTAssertEqual(try NativeSSHTransport.parseObservation(response, preferredAlgorithm: "ssh-rsa"), rsa)
        XCTAssertThrowsError(try NativeSSHTransport.parseObservation(Data("fixture \(ed.algorithm) \(ed.key)\nfixture \(changed.algorithm) \(changed.key)\n".utf8)))
        XCTAssertThrowsError(try NativeSSHTransport.parseObservation(Data("fixture ssh-ed25519 invalid\n".utf8)))
        XCTAssertNil(try NativeSSHTransport.parseObservation(Data()))
        XCTAssertTrue(ed.fingerprint.hasPrefix("SHA256:"))
        XCTAssertNotEqual(ed.fingerprint, changed.fingerprint)
    }

    func testUnknownPinRefusesBeforeResolvingAuthenticationOrCreatingFiles() throws {
        var unknown = host()
        unknown.authentication = .keyFile(bookmark: Data([1]))
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertThrowsError(try NativeSSHTransport.prepareLaunch(host: unknown, agentSocket: nil, sessionsDirectory: root)) {
            XCTAssertEqual($0 as? NativeSSHFailure, .hostKeyUnknown)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testMissingAndNonSocketAgentsFailClosedAndCleanScratch() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        var pinned = host(); pinned.pin = key()
        for socket in [Optional<String>.none, "/nonexistent-fixture-agent", "/dev/null", "/tmp/%agent"] {
            XCTAssertThrowsError(try NativeSSHTransport.prepareLaunch(host: pinned, agentSocket: socket, sessionsDirectory: root)) {
                XCTAssertEqual($0 as? NativeSSHFailure, .agentUnavailable)
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testKeyPathsCannotUseOpenSSHTokenOrEnvironmentExpansion() {
        for path in ["/tmp/key%h", "/tmp/key${HOME}", "/tmp/key\nother"] {
            XCTAssertThrowsError(try NativeSSHTransport.validateKeyURL(URL(fileURLWithPath: path)))
        }
        XCTAssertNoThrow(try NativeSSHTransport.validateKeyURL(URL(fileURLWithPath: "/tmp/fixture key")))
    }

    func testPinnedLaunchUsesOnlySelectedAgentAndFixedSafeOptions() throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let socketPath = root.appendingPathComponent("agent").path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return XCTFail("Fixture socket creation failed") }
        defer { close(fd); _ = unlink(socketPath) }
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8) + [UInt8(0)]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return XCTFail("Fixture socket path too long") }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        var pinned = host(); pinned.pin = key()
        let sessions = root.appendingPathComponent("sessions")
        var launch: NativeSSHLaunch? = try NativeSSHTransport.prepareLaunch(host: pinned, agentSocket: socketPath, interactive: false, sessionsDirectory: sessions)
        let args = try XCTUnwrap(launch?.arguments)
        for expected in ["/dev/null", "StrictHostKeyChecking=yes", "IdentityFile=none", "CertificateFile=none", "UseKeychain=no",
                         "AddKeysToAgent=no", "ForwardAgent=no", "ForwardX11=no", "ClearAllForwardings=yes", "ProxyCommand=none",
                         "PermitLocalCommand=no", "ControlPath=none", "BatchMode=yes", "PasswordAuthentication=no",
                         "HostKeyAlgorithms=ssh-ed25519", "HostKeyAlias=" + pinned.knownHostsName] {
            XCTAssertTrue(args.contains(expected), expected)
        }
        XCTAssertEqual(args.suffix(3), ["--", "127.0.0.1", "printf 'fusion-ssh-ok\\n'"])
        XCTAssertEqual(launch?.hostID, pinned.id)
        XCTAssertEqual(launch?.agentSocket, socketPath)
        let pinPath = try XCTUnwrap(launch?.lifetime.home.url.appendingPathComponent("known_hosts"))
        XCTAssertEqual(try String(contentsOf: pinPath), "\(pinned.knownHostsName) ssh-ed25519 \(key().key)\n")
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: pinPath.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        launch = nil
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: sessions.path), [])
    }

    func testFailureCategoriesAndMinimalEnvironment() {
        let cases: [(String, NativeSSHFailure)] = [
            ("Connection refused", .refused), ("Connection timed out", .timeout), ("No route to host", .unreachable),
            ("REMOTE HOST IDENTIFICATION HAS CHANGED!", .hostKeyChanged), ("Host key verification failed", .hostKeyUnknown),
            ("Permission denied (publickey)", .authFailed), ("communication with agent failed", .agentUnavailable),
            ("Connection reset by peer", .disconnected), ("no matching host key type found", .hostKeyChanged)
        ]
        for (stderr, expected) in cases { XCTAssertEqual(NativeSSHFailure.classify(stderr: stderr), expected) }
        let environment = NativeSSHTransport.environment(agentSocket: nil)
        XCTAssertNil(environment["SSH_AUTH_SOCK"])
        XCTAssertEqual(environment["SSH_ASKPASS_REQUIRE"], "never")
        XCTAssertEqual(Set(environment.keys), Set(["PATH", "HOME", "LANG", "LC_ALL", "TERM", "SSH_ASKPASS_REQUIRE"]))
    }

    func testCancelledCleanupWaitRetainsIncompleteChildUntilActualSettlement() async throws {
        let root = scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = try NativeTerminalHome.create(in: root)
        let lifetime = NativeSSHLaunchLifetime(home: home)
        let held = SSHHeldWriter()
        defer { held.close() }
        let child = try NativeOwnedReadProcess.launchForTesting(executable: URL(fileURLWithPath: "/usr/bin/true"),
            arguments: [], cwdDescriptor: home.descriptor, environment: NativeSSHTransport.environment(agentSocket: nil),
            lifetime: lifetime, admission: .init(deadline: .now.advanced(by: .milliseconds(150))),
            limits: .init(stdoutBytes: 1024, stderrBytes: 1024, cleanupTimeout: .milliseconds(100)),
            hooks: .init(observeWriterBeforeSpawn: { stream, fd in if stream == .stdout { try held.duplicate(fd) } }))
        guard case .incomplete = await child.result() else { return XCTFail("Held fixture pipe must produce incomplete cleanup") }
        let completed = expectation(description: "Physical settlement releases the SSH task")
        let waiter = Task {
            await NativeSSHTransport.waitForSettlement(child)
            held.markCompleted()
            completed.fulfill()
        }
        waiter.cancel()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(held.completed)
        XCTAssertTrue(child.retainsLifetime(lifetime))
        held.close()
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(child.snapshot.cleanup, .settled)
    }

    private func host(hostname: String = "127.0.0.1") -> NativeSSHHost {
        NativeSSHHost(name: "Fixture", hostname: hostname, port: 22222, user: "fixture", authentication: .agent)
    }
    private func key(algorithm: String = "ssh-ed25519", byte: UInt8 = 1) -> NativeSSHHostKey {
        let name = Array(algorithm.utf8)
        let blob = Data([0, 0, 0, UInt8(name.count)] + name + [0, 0, 0, 32] + Array(repeating: byte, count: 32))
        return NativeSSHHostKey(algorithm: algorithm, key: blob.base64EncodedString())
    }
    private func scratch() -> URL {
        URL(fileURLWithPath: "/private/tmp/fssh-" + UUID().uuidString.prefix(12), isDirectory: true)
    }
}

private final class SSHHeldWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32 = -1
    private var finished = false
    var completed: Bool { lock.withLock { finished } }
    func markCompleted() { lock.withLock { finished = true } }
    func duplicate(_ fd: Int32) throws {
        try lock.withLock {
            descriptor = fcntl(fd, F_DUPFD_CLOEXEC, 3)
            guard descriptor >= 0 else { throw NativeSSHFailure.storageUnavailable }
        }
    }
    func close() { lock.withLock { if descriptor >= 0 { Darwin.close(descriptor); descriptor = -1 } } }
}
