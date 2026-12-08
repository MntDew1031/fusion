import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeVendorProgramsTests: XCTestCase {
    private func program(_ version: String) -> NativeVendorProgram {
        .init(executable: URL(fileURLWithPath: "/private/tmp/fusion-test/" + version),
              version: version, origin: "Homebrew")
    }

    func testCandidateDiagnosticNeverIncludesUntrustedErrorDetails() {
        XCTAssertThrowsError(try NativeVendorPrograms.verifyingCandidate(version: "0.174.0") {
            throw NSError(domain: "Synthetic Security detail", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "/synthetic/private/account-detail"])
        }) { error in
            guard let rejection = error as? NativeVendorPrograms.CandidateRejection else {
                return XCTFail("Newest-candidate failures need a fixed typed diagnostic")
            }
            XCTAssertEqual(rejection.version, "0.174.0")
            XCTAssertNil(rejection.relativePath)
            XCTAssertEqual(rejection.reason, .packageVerificationFailed)
            XCTAssertEqual(rejection.status.reason, "The package could not be verified.")
        }
    }

    func testCandidateDiagnosticOmitsUnsafePathsAndRejectsInvalidVersionBeforeInspection() {
        for path in ["/synthetic/private/detail", "../runtime.json", "voice/../runtime.json", "voice/unsafe\nname", "voice//runtime.json"] {
            XCTAssertThrowsError(try NativeVendorPrograms.verifyingCandidate(version: "0.174.0") {
                throw NativeVendorPrograms.PackageRejection(relativePath: path, reason: .signatureRejected)
            }) { error in
                guard let rejection = error as? NativeVendorPrograms.CandidateRejection else { return XCTFail("Expected candidate rejection") }
                XCTAssertNil(rejection.relativePath)
                XCTAssertEqual(rejection.status.reason, "The package signature could not be verified.")
            }
        }
        XCTAssertThrowsError(try NativeVendorPrograms.verifyingCandidate(version: "0.174.0\nprivate-detail") {
            XCTFail("Malformed versions cannot reach package inspection")
        }) { XCTAssertEqual($0 as? NativeVendorPrograms.Failure, .incompatible) }
    }

    @MainActor
    func testCandidateDiagnosticReachesNativeConnectionAndLocalizedSendingErrors() {
        let path = "codex-resources/voice/runtime.json"
        XCTAssertThrowsError(try NativeVendorPrograms.verifyingCandidate(version: "0.174.0") {
            throw NativeVendorPrograms.PackageRejection(relativePath: path, reason: .unsignedExecutableContent)
        }) { error in
            let expected = "Installed CLI 0.174.0 could not be verified. " + path + ": Unsigned executable content is not permitted."
            XCTAssertEqual(NativeCodexSubscriptionStore.connectionFailureMessage(error), expected)
            XCTAssertEqual(NativeClaudeSubscriptionStore.failureMessage(error), expected)
            let forwarded = NativeCodexChatRuntime.failure(error)
            XCTAssertEqual(forwarded as? NativeVendorPrograms.CandidateRejection,
                error as? NativeVendorPrograms.CandidateRejection)
            XCTAssertEqual((forwarded as? LocalizedError)?.errorDescription, expected,
                "Native chat renders this typed LocalizedError after runtime forwarding")
        }
        let unknown = NSError(domain: "/synthetic/private/account-detail", code: -1)
        XCTAssertFalse(NativeCodexSubscriptionStore.connectionFailureMessage(unknown).contains("account-detail"))
        XCTAssertFalse(NativeClaudeSubscriptionStore.failureMessage(unknown).contains("account-detail"))
    }

    func testNewestCompatibleVendorProgramByNumericVersion() throws {
        let result = try NativeVendorPrograms.select([program("0.9.0"), program("0.10.0")]) { _ in }
        XCTAssertEqual(result.program.version, "0.10.0")
        XCTAssertNil(result.notice)
    }

    func testMissingContractUsesOlderVersionAndNamesTheRejectedVersion() throws {
        let result = try NativeVendorPrograms.select([program("0.165.0"), program("0.170.0")]) {
            if $0.version == "0.170.0" { throw NativeVendorPrograms.Failure.incompatible }
        }
        XCTAssertEqual(result.program.version, "0.165.0")
        XCTAssertEqual(result.notice, "Codex 0.170.0 is installed but not supported yet. Using 0.165.0.")
    }

    func testRefusesUnsignedAndWrongVendorBeforeProbingAnExecutable() throws {
        let candidates = [program("0.171.0"), program("0.170.0"), program("0.165.0")]
        var probed: [String] = []
        let result = try NativeVendorPrograms.select(candidates, signature: { $0.version == "0.165.0" }) {
            probed.append($0.version)
        }
        XCTAssertEqual(probed, ["0.165.0"])
        XCTAssertEqual(result.program.version, "0.165.0")
    }

    func testUnsettledProbeDoesNotChooseOlderCopy() {
        var probed: [String] = []
        XCTAssertThrowsError(try NativeVendorPrograms.select([program("0.165.0"), program("0.170.0")]) {
            probed.append($0.version)
            throw NativeVendorPrograms.Failure.probeUnsettled
        }) { error in
            guard case NativeVendorPrograms.Failure.probeUnsettled = error else {
                XCTFail("unsettled ownership must stop selection")
                return
            }
        }
        XCTAssertEqual(probed, ["0.170.0"])
    }

    func testProbeRunsWithALargeExactExecutableMappingPolicy() throws {
        let executable = URL(fileURLWithPath: "/bin/bash")
        let mappings = (0..<30).map { index in
            NativeVendorPackage.File(path: "lib/p\(index)/" +
                String(repeating: "a", count: 40) + ".dylib", byteCount: 0, digest: "", signed: true)
        }
        let package = NativeVendorPackage(name: "Codex", version: "0.174.0", team: "2DC432GLL2",
            executable: "bash", installCommand: "", singleFileSource: false, files: mappings)
        let program = NativeVendorProgram(executable: executable, version: package.version,
                                          origin: "Fixture", packageSnapshot: package)
        let output = try NativeVendorPrograms.probeForTesting(program, arguments: ["-c", "printf 'offline fixture'"]) { _ in }
        XCTAssertEqual(output, "offline fixture")
    }

    func testUnresponsiveProbeKeepsSelectionBlockedUntilOwnedChildExits() async throws {
        let state = ProbeState()
        let program = NativeVendorProgram(executable: URL(fileURLWithPath: "/bin/bash"),
                                          version: "0.170.0", origin: "Fixture")
        let task = Task.detached {
            defer { state.finished = true }
            return try? NativeVendorPrograms.probeForTesting(program,
                arguments: ["-c", "printf '%s' \"$$\" > \"$TMPDIR/pid\"; trap '' TERM; while [ ! -f \"$TMPDIR/done\" ]; do :; done; printf 'ok\\n'"],
                observeRoot: { state.root = $0 })
        }
        let root = try await state.awaitRoot()
        let pidFile = root.appendingPathComponent("pid")
        var pid: Int32?
        for _ in 0..<500 {
            if let data = try? Data(contentsOf: pidFile), let text = String(data: data, encoding: .utf8),
               let value = Int32(text) { pid = value; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(pid)
        try await Task.sleep(for: .milliseconds(10_500))
        if state.finished, let pid {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            let observed = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
            XCTAssertTrue(observed != size || info.pbi_status == UInt32(SZOMB),
                          "probe must not finish while its original child is still running")
        }
        try? Data().write(to: root.appendingPathComponent("done"))
        _ = await task.value
        if let pid {
            for _ in 0..<500 {
                var info = proc_bsdinfo()
                let size = Int32(MemoryLayout<proc_bsdinfo>.size)
                if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) != size ||
                    info.pbi_status == UInt32(SZOMB) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        try? FileManager.default.removeItem(at: root)
    }

    func testGeneratedSchemaOutputIsBoundedWhileChildRuns() async throws {
        let state = ProbeState()
        let program = NativeVendorProgram(executable: URL(fileURLWithPath: "/bin/bash"),
                                          version: "0.170.0", origin: "Fixture")
        let task = Task.detached {
            defer { state.finished = true }
            return try? NativeVendorPrograms.probeForTesting(program,
                arguments: ["-c", "i=0; while [ \"$i\" -lt 100 ]; do printf '%*s' 65536 '' >> \"$TMPDIR/schemas/huge\"; i=$((i + 1)); done; while [ ! -f \"$TMPDIR/done\" ]; do :; done"],
                observeRoot: { root in
                    state.root = root
                    try? FileManager.default.createDirectory(at: root.appendingPathComponent("schemas"), withIntermediateDirectories: false)
                })
        }
        let root = try await state.awaitRoot()
        try await Task.sleep(for: .seconds(2))
        let size = (try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("schemas/huge").path)[.size] as? Int) ?? 0
        XCTAssertLessThanOrEqual(size, 4_194_304, "schema files need an OS write limit during generation")
        try? Data().write(to: root.appendingPathComponent("done"))
        _ = await task.value
        try? FileManager.default.removeItem(at: root)
    }

    func testTooManyGeneratedFilesStopProbeDuringRun() async throws {
        let state = ProbeState()
        let program = NativeVendorProgram(executable: URL(fileURLWithPath: "/bin/bash"),
                                          version: "0.170.0", origin: "Fixture")
        let task = Task.detached {
            defer { state.finished = true }
            return try? NativeVendorPrograms.probeForTesting(program,
                arguments: ["-c", "i=0; while [ \"$i\" -lt 2200 ]; do printf x > \"$TMPDIR/schemas/$i\"; i=$((i + 1)); done; while [ ! -f \"$TMPDIR/done\" ]; do :; done"],
                observeRoot: { root in
                    state.root = root
                    try? FileManager.default.createDirectory(at: root.appendingPathComponent("schemas"), withIntermediateDirectories: false)
                })
        }
        let root = try await state.awaitRoot()
        try await Task.sleep(for: .seconds(6))
        XCTAssertTrue(state.finished, "file-count limit must stop a probe before its deadline")
        try? Data().write(to: root.appendingPathComponent("done"))
        _ = await task.value
        try? FileManager.default.removeItem(at: root)
    }
}

private final class ProbeState: @unchecked Sendable {
    private let lock = NSLock()
    private var storedRoot: URL?
    private var storedFinished = false
    var root: URL? {
        get { lock.withLock { storedRoot } }
        set { lock.withLock { storedRoot = newValue } }
    }
    var finished: Bool {
        get { lock.withLock { storedFinished } }
        set { lock.withLock { storedFinished = newValue } }
    }
    func awaitRoot() async throws -> URL {
        for _ in 0..<500 {
            if let root { return root }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NativeVendorPrograms.Failure.incompatible
    }
}
