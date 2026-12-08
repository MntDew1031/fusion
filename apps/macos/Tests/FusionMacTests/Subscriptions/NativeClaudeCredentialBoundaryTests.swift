import CryptoKit
import Foundation
import XCTest
@testable import FusionMac

final class NativeClaudeCredentialBoundaryTests: XCTestCase {
    func testRealClientRejectsReplacementBeforeAnyStdinAndSettlesOwnedProcess() async throws {
        let pipe = try NativeCredentialPipeFixture(script: """
            #!/bin/bash
            printf ready > started
            printf '%s\n' "If the browser didn't open, visit: https://claude.com/cai/oauth/authorize?state=fixture"
            if IFS= read -r -n 1 byte; then printf received > input; fi
            """)
        defer { pipe.remove() }
        let stub = try CredentialVendorStub(in: pipe.directory)
        let launch = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: pipe.directory.appendingPathComponent("state"))
        let observed = CredentialProcessObservation()
        let client = NativeClaudeAccountClient(launch: launch, accountProcessFactory: { _, _ in
            let process = try NativeClaudeAccountProcess(executable: pipe.launcher,
                arguments: stub.arguments, directory: pipe.directory,
                environment: launch.environment, lifetime: launch.lease, vendorProgram: stub.program,
                vendorImageAdmission: stub.admit)
            XCTAssertThrowsError(try process.write(Data("synthetic-code#fixture\n".utf8))) {
                XCTAssertEqual($0 as? NativeClaudeAccountError, .unsupportedVersion)
            }
            observed.install(process)
            return process
        })
        do {
            try await client.login(subscription: true) { challenge in
                XCTFail("An unverified replacement cannot present an accepted login challenge")
                try? await client.submitAuthorizationCode("synthetic-code#fixture", loginID: challenge.id)
            }
            XCTFail("A replacement must be rejected")
        } catch {
            XCTAssertEqual(error as? NativeClaudeAccountError, .unsupportedVersion)
        }
        let cleanup = await client.disconnectState()
        XCTAssertEqual(cleanup, .settled)
        let process = try XCTUnwrap(observed.process)
        XCTAssertEqual(process.physicalCleanupState, .settled)
        XCTAssertEqual(process.closeOwnedIOAfterJoin(), .settled)
        XCTAssertFalse(launch.lease.isHeld)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pipe.directory.appendingPathComponent("started").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pipe.input.path), "Even one stdin byte would create the receipt")
    }

    func testRealClientSendsSyntheticCodeOnlyAfterInjectedAttestation() async throws {
        try await assertWriteChecksAttestationBeforePhysicalStdin()
        let pipe = try NativeCredentialPipeFixture(script: """
            #!/bin/bash
            printf '%s\n' "If the browser didn't open, visit: https://claude.com/cai/oauth/authorize?state=fixture"
            IFS= read -r -n 1 byte || exit 10
            printf received > first-byte
            IFS= read -r frame || exit 10
            test -f attested || exit 9
            printf '%s%s\n' "$byte" "$frame" > input
            """)
        defer { pipe.remove() }
        let stub = try CredentialVendorStub(in: pipe.directory)
        let launch = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: pipe.directory.appendingPathComponent("state"))
        let observed = CredentialProcessObservation()
        let gate = NativeCredentialAttestationGate()
        defer { gate.approve() }
        let client = NativeClaudeAccountClient(launch: launch, accountProcessFactory: { _, _ in
            let process = try NativeClaudeAccountProcess(executable: pipe.launcher,
                arguments: stub.arguments, directory: pipe.directory,
                environment: launch.environment, lifetime: launch.lease, vendorProgram: stub.program,
                vendorImageAdmission: stub.admit)
            process.installSyntheticRunningAttestation { try gate.check(); try pipe.attest() }
            observed.install(process)
            return process
        })
        do {
            let login = Task {
                try await client.login(subscription: true) { challenge in
                    XCTAssertEqual(pipe.attestations, 1)
                    do { try await client.submitAuthorizationCode("synthetic-code#fixture", loginID: challenge.id) }
                    catch { XCTFail("Synthetic code handoff failed") }
                }
            }
            try await gate.waitForCheck()
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertFalse(FileManager.default.fileExists(atPath: pipe.directory.appendingPathComponent("first-byte").path))
            XCTAssertEqual(pipe.attestations, 0)
            gate.approve()
            try await login.value
        } catch {
            gate.approve()
            _ = await client.disconnectState()
            throw error
        }
        let cleanup = await client.disconnectState()
        XCTAssertEqual(cleanup, .settled)
        XCTAssertEqual(pipe.attestations, 1)
        XCTAssertEqual(try Data(contentsOf: pipe.input), Data("synthetic-code#fixture\n".utf8))
        let process = try XCTUnwrap(observed.process)
        XCTAssertEqual(process.physicalCleanupState, .settled)
        XCTAssertEqual(process.closeOwnedIOAfterJoin(), .settled)
        XCTAssertFalse(launch.lease.isHeld)
    }

    func testDefaultClaudeImageAdmissionRefusesIdenticalStubBeforeSpawn() async throws {
        let pipe = try NativeCredentialPipeFixture(script: """
            #!/bin/bash
            printf ready > started
            """)
        defer { pipe.remove() }
        let stub = try CredentialVendorStub(in: pipe.directory)
        XCTAssertThrowsError(try NativeVendorPrograms.package(for: .claude)
            .verifyExecutable(at: stub.program.executable))
        do {
            let child = try NativeClaudeAccountProcess(executable: pipe.launcher,
                arguments: stub.arguments, directory: pipe.directory, vendorProgram: stub.program)
            XCTFail("Default admission must reject the stub before spawning")
            _ = await child.drainState()
            _ = child.closeOwnedIOAfterJoin()
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .unsupportedVersion)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: pipe.directory.appendingPathComponent("started").path))
    }

    func testProductionCallSitesUseDefaultAdmissionAndAccountHome() throws {
        let macOS = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = macOS.appendingPathComponent("Sources/FusionMac")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var admissionDeclarations = 0
        var accountHomeDeclarations = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (line, source) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                if source.range(of: #"\bvendorImageAdmission\s*:"#, options: .regularExpression) != nil {
                    XCTAssertTrue(source.contains("vendorImageAdmission: VendorImageAdmission = NativeVendorExec.Image.init(program:vendor:)"),
                                  "Explicit production verifier at \(file.lastPathComponent):\(line + 1)")
                    admissionDeclarations += 1
                }
                if source.range(of: #"\baccountHomeLookup\s*:"#, options: .regularExpression) != nil {
                    XCTAssertTrue(source.contains("accountHomeLookup: () -> String? = systemAccountHome"),
                                  "Explicit production home witness at \(file.lastPathComponent):\(line + 1)")
                    accountHomeDeclarations += 1
                }
                XCTAssertNil(source.range(of: #"Image\s*\(\s*vendor\s*:"#, options: .regularExpression))
            }
        }
        XCTAssertEqual(admissionDeclarations, 1)
        XCTAssertEqual(accountHomeDeclarations, 1)
    }

    /// The login path attests before even reading its challenge. Exercise the
    /// same physical writer before any read, too, so it protects its own boundary.
    private func assertWriteChecksAttestationBeforePhysicalStdin() async throws {
        let pipe = try NativeCredentialPipeFixture(script: """
            #!/bin/bash
            IFS= read -r -n 1 byte || exit 10
            printf received > first-byte
            IFS= read -r frame || exit 10
            printf '%s%s\n' "$byte" "$frame" > input
            """)
        defer { pipe.remove() }
        let stub = try CredentialVendorStub(in: pipe.directory)
        let child = try NativeClaudeAccountProcess(executable: pipe.launcher,
            arguments: stub.arguments, directory: pipe.directory, vendorProgram: stub.program,
            vendorImageAdmission: stub.admit)
        let gate = NativeCredentialAttestationGate()
        child.installSyntheticRunningAttestation { try gate.check(); try pipe.attest() }
        let expected = Data("synthetic-code#fixture\n".utf8)
        let writer = Task.detached { try child.write(expected) }
        do {
            try await gate.waitForCheck()
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertFalse(FileManager.default.fileExists(atPath: pipe.directory.appendingPathComponent("first-byte").path),
                           "The child received a byte before attestation")
            XCTAssertEqual(pipe.attestations, 0)
            gate.approve()
            try await writer.value
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !child.hasExited, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(child.exitCode, 0)
            XCTAssertEqual(try Data(contentsOf: pipe.input), expected)
            XCTAssertEqual(pipe.attestations, 1)
        } catch {
            gate.approve()
            _ = await writer.result
            _ = await child.drainState()
            _ = child.closeOwnedIOAfterJoin()
            throw error
        }
        let settlement = await child.drainState()
        XCTAssertEqual(settlement, .settled)
        XCTAssertEqual(child.closeOwnedIOAfterJoin(), .settled)
    }
}

/// Both the executable path and every byte belong to the disposable fixture.
private struct CredentialVendorStub: Sendable {
    let program: NativeVendorProgram
    let sha256: Data
    var arguments: [String] { ["-p", "(version 1)(deny default)", program.executable.path] }

    init(in directory: URL) throws {
        let home = directory.appendingPathComponent("home", isDirectory: true)
        let executable = NativeVendorPrograms.privateExecutable(for: .claude, home: home)
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let bytes = Data("#!/bin/bash\nexit 42\n".utf8)
        try bytes.write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        sha256 = Data(SHA256.hash(data: bytes))
        program = NativeVendorProgram(executable: executable,
            version: NativeVendorPrograms.package(for: .claude).version, origin: "Synthetic credential fixture")
    }

    func admit(_ candidate: NativeVendorProgram, _ vendor: NativeVendorExec.Vendor) throws -> NativeVendorExec.Image {
        guard vendor == .claude, candidate == program, candidate.isCurrent(),
              Data(SHA256.hash(data: try Data(contentsOf: program.executable))) == sha256 else {
            throw NativeCodexTransportError.unsupportedVersion
        }
        return .init(vendor: vendor, codeDirectoryHash: sha256)
    }
}

private final class CredentialProcessObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var value: NativeClaudeAccountProcess?
    var process: NativeClaudeAccountProcess? { lock.withLock { value } }
    func install(_ process: NativeClaudeAccountProcess) { lock.withLock { value = process } }
}
