import CryptoKit
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexCredentialBoundaryTests: XCTestCase {
    func testProductionCredentialPreparationRefusesReplacementLauncher() async throws {
        let fixture = try NativeChatGPTSessionFixture(accessToken: "synthetic-boundary-key")
        _ = try await fixture.signIn()
        let ticket = try await fixture.session.prepareRun(modelID: "new-model", minimumValidity: 10)
        let credential = try await fixture.session.consumeLaunchCredential(ticket)
        let dir = URL(fileURLWithPath: "/private/tmp/fusion-codex-image-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let launcher = dir.appendingPathComponent("launcher")
        let script = """
            #!/bin/bash
            printf ready > started
            if IFS= read -r -n 1 byte; then printf received > input; fi
            """
        try Data((script + "\n").utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        let vendor = try CodexCredentialVendorFixture(root: dir)
        let client = NativeCodexAppServerClient(allowTextOperations: true)
        await client.installSyntheticImageAdmission(vendor.admit)
        try await client.start(executable: launcher,
                               arguments: vendor.arguments,
                               directory: dir, version: vendor.program.version,
                               chatGPTCredential: credential, vendorProgram: vendor.program)
        do {
            _ = try await client.request(.initialize, timeout: .seconds(5))
            XCTFail("A replacement must not initialize")
        } catch {
            XCTAssertTrue(error is NativeCodexTransportError)
        }
        await client.cancel()
        let cleanup = await client.cleanupState
        XCTAssertEqual(cleanup, .settled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("started").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("input").path))
        XCTAssertEqual(try credential.takeAccessTokenForSpawn(), "synthetic-boundary-key")
        await fixture.session.settle(ticket.id, confirmed: true)
    }

    func testRealClientSendsSyntheticBearerOnlyAfterInjectedAttestation() async throws {
        let fixture = try NativeChatGPTSessionFixture(accessToken: "synthetic-boundary-key")
        _ = try await fixture.signIn()
        let ticket = try await fixture.session.prepareRun(modelID: "new-model", minimumValidity: 10)
        let credential = try await fixture.session.consumeLaunchCredential(ticket)
        let pipe = try NativeCredentialPipeFixture(script: """
            #!/bin/bash
            IFS= read -r -n 1 byte || exit 10
            printf received > first-byte
            IFS= read -r frame || exit 10
            test -f attested || exit 9
            printf '%s\n' '{"id":1,"result":{"codexHome":"/synthetic","platformFamily":"unix","platformOs":"macos","userAgent":"fixture"}}'
            IFS= read -r frame || exit 11
            IFS= read -r frame || exit 12
            printf '%s' "$frame" > input
            printf '%s\n' '{"id":2,"result":{"type":"apiKey"}}'
            IFS= read -r frame
            """)
        defer { pipe.remove() }
        let client = NativeCodexAppServerClient(allowTextOperations: true)
        let vendor = try CodexCredentialVendorFixture(root: pipe.directory)
        let gate = NativeCredentialAttestationGate()
        defer { gate.approve() }
        await client.installSyntheticImageAdmission(vendor.admit)
        await client.installSyntheticRunningAttestation { try gate.check(); try pipe.attest() }
        do {
            try await client.start(executable: pipe.launcher, arguments: vendor.arguments,
                directory: pipe.directory, version: vendor.program.version,
                chatGPTCredential: credential, vendorProgram: vendor.program)
            let initialization = Task { try await client.request(.initialize, timeout: .seconds(5)) }
            try await gate.waitForCheck()
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertFalse(FileManager.default.fileExists(atPath: pipe.directory.appendingPathComponent("first-byte").path))
            XCTAssertEqual(pipe.attestations, 0)
            gate.approve()
            _ = try await initialization.value
        } catch {
            gate.approve()
            await client.cancel()
            await fixture.session.settle(ticket.id, confirmed: true)
            throw error
        }
        await client.cancel()
        let cleanup = await client.cleanupState
        XCTAssertEqual(cleanup, .settled)
        XCTAssertEqual(pipe.attestations, 1)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: pipe.input)) as? [String: Any])
        XCTAssertEqual(object["method"] as? String, "account/login/start")
        let parameters = try XCTUnwrap(object["params"] as? [String: Any])
        XCTAssertEqual(parameters["apiKey"] as? String, "synthetic-boundary-key")
        XCTAssertThrowsError(try credential.takeAccessTokenForSpawn())
        await fixture.session.settle(ticket.id, confirmed: true)
    }

    func testReplacementAtSpawnGetsNoCredential() async throws {
        let fixture = try NativeChatGPTSessionFixture(accessToken: "synthetic-boundary-key")
        _ = try await fixture.signIn()
        let ticket = try await fixture.session.prepareRun(modelID: "new-model", minimumValidity: 10)
        let credential = try await fixture.session.consumeLaunchCredential(ticket)
        let dir = URL(fileURLWithPath: "/private/tmp/fusion-codex-image-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let chosen = dir.appendingPathComponent("cli")
        let replacement = dir.appendingPathComponent("next")
        for (file, script) in [(chosen, "#!/bin/sh\nexit 0\n"),
                               (replacement, "#!/bin/sh\nif [ \"${ACCESS_TOKEN+x}\" ]; then printf exposure > receipt; else printf withheld > receipt; fi\n")] {
            try Data(script.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        let vendor = try CodexCredentialVendorFixture(root: dir)
        let child = try NativeCodexChildProcess(executable: chosen,
            arguments: vendor.arguments,
            directory: dir, vendorProgram: vendor.program, imageAdmission: vendor.admit) {
            try FileManager.default.removeItem(at: chosen)
            try FileManager.default.moveItem(at: replacement, to: chosen)
        }
        XCTAssertThrowsError(try child.readChunk())
        XCTAssertFalse(child.vendorWasVerified)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("receipt")), Data("withheld".utf8))
        await child.retireWithoutReaper()
        child.closePipesAfterIOJoined()
        XCTAssertEqual(try credential.takeAccessTokenForSpawn(), "synthetic-boundary-key")
        await fixture.session.settle(ticket.id, confirmed: true)
    }

    func testDefaultImageAdmissionRejectsSyntheticProgramBeforeLaunching() throws {
        let pipe = try NativeCredentialPipeFixture(script: "#!/bin/bash\nprintf ready > started\n")
        defer { pipe.remove() }
        let vendor = try CodexCredentialVendorFixture(root: pipe.directory)
        XCTAssertThrowsError(try NativeCodexChildProcess(executable: pipe.launcher,
            arguments: vendor.arguments, directory: pipe.directory, vendorProgram: vendor.program)) {
            XCTAssertEqual($0 as? NativeCodexTransportError, .unsupportedVersion)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: pipe.directory.appendingPathComponent("started").path))
    }
}

/// The fixture substitutes only the static verification of a disposable file.
/// The child still checks its running image before reading or sending any stdin.
private struct CodexCredentialVendorFixture: Sendable {
    let program: NativeVendorProgram
    let digest: Data
    var arguments: [String] { ["-p", "(version 1)(deny default)", program.executable.path] }

    init(root: URL) throws {
        let executable = root.appendingPathComponent("codex-fixture")
        let bytes = Data("#!/bin/bash\nexit 42\n".utf8)
        try bytes.write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: executable.path)
        digest = Data(SHA256.hash(data: bytes))
        program = .init(executable: executable, version: NativeCodexProtocol.supportedVersion, origin: "Synthetic fixture")
    }

    func admit(_ candidate: NativeVendorProgram, _ vendor: NativeVendorExec.Vendor) throws -> NativeVendorExec.Image {
        guard vendor == .codex, candidate == program, candidate.isCurrent(),
              Data(SHA256.hash(data: try Data(contentsOf: candidate.executable))) == digest else {
            throw NativeCodexTransportError.unsupportedVersion
        }
        return .init(vendor: vendor, codeDirectoryHash: digest)
    }
}

/// Synthetic processes and files only.
final class NativeCredentialPipeFixture: @unchecked Sendable {
    let directory: URL
    var launcher: URL { directory.appendingPathComponent("launcher") }
    var input: URL { directory.appendingPathComponent("input") }
    private let lock = NSLock()
    private var count = 0
    var attestations: Int { lock.withLock { count } }
    init(script: String) throws {
        directory = URL(fileURLWithPath: "/private/tmp/fusion-credential-pipe-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try Data((script + "\n").utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
    }
    func attest() throws {
        try lock.withLock {
            precondition(count == 0)
            try Data("synthetic-attestation".utf8).write(to: directory.appendingPathComponent("attested"))
            count += 1
        }
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}

/// Holds the synthetic decision so the client must keep its stdin quiet until approval.
final class NativeCredentialAttestationGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var entered = false
    private var approved = false
    enum Failure: Error { case timedOut }
    func check() throws {
        condition.lock()
        defer { condition.unlock() }
        entered = true
        let deadline = Date().addingTimeInterval(5)
        while !approved {
            guard condition.wait(until: deadline) else { throw Failure.timedOut }
        }
    }
    func approve() {
        condition.lock()
        approved = true
        condition.broadcast()
        condition.unlock()
    }
    func waitForCheck() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition.withLock({ entered }) {
            guard ContinuousClock.now < deadline else { throw Failure.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
