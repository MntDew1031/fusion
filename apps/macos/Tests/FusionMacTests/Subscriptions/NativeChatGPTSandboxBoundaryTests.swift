import Foundation
import XCTest
@testable import FusionMac

final class NativeChatGPTSandboxBoundaryTests: XCTestCase {
    func testActualEphemeralRunProfileWritesOnlyInsideRunAndCannotAlterLease() async throws {
        let fixture = try NativeChatGPTSessionFixture(accessToken: "synthetic-sandbox-boundary-token")
        _ = try await fixture.signIn()
        let admission = try await fixture.session.prepareRun(modelID: "new-model", minimumValidity: 10)
        let credential = try await fixture.session.consumeLaunchCredential(admission)
        let session = fixture.session, admissionID = admission.id
        addTeardownBlock { await session.settle(admissionID, confirmed: true) }
        let base = URL(fileURLWithPath: "/private/tmp/fusion-chatgpt-boundary-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var safeToRemove = true
        defer { if safeToRemove { try? FileManager.default.trashItem(at: base, resultingItemURL: nil) } }
        let root = base.appendingPathComponent("run", isDirectory: true)
        let program = try codexLaunchFixture()
        let launch = try NativeCodexAccountLaunch.prepareChatGPTFixture(stateRoot: root, credential: credential, program: program)
        defer {
            credential.revoke()
            let cleanup = launch.lease.releaseAfterOwnedDrain()
            safeToRemove = cleanup == .settled
            XCTAssertEqual(cleanup, .settled)
        }

        XCTAssertTrue(launch.chatGPTCredential === credential)
        XCTAssertTrue(launch.arguments.contains("cli_auth_credentials_store=\"ephemeral\""))
        XCTAssertFalse(launch.arguments.contains("cli_auth_credentials_store=\"file\""))
        let vendorIndex = try XCTUnwrap(launch.arguments.firstIndex(of: program.executable.path))
        let sandboxArguments = Array(launch.arguments[..<vendorIndex])
        XCTAssertEqual(sandboxArguments.filter { $0 == "-p" }.count, 1)

        let outside = base.appendingPathComponent("outside", isDirectory: true)
        let settings = root.appendingPathComponent("home/.codex/settings.json")
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var denied: [URL] = []
        for name in ["session", "history", "cache"] {
            let directory = outside.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            denied.append(directory.appendingPathComponent("write.txt"))
        }
        let lease = root.appendingPathComponent(".fusion-process.json")
        let originalLease = try Data(contentsOf: lease)
        denied += [lease, root.appendingPathComponent(".fusion-process.pending")]

        // An unsandboxed child proves the synthetic sibling is writable by this user.
        let control = outside.appendingPathComponent("session/control.txt")
        XCTAssertEqual(try write(control, launch: launch, sandboxArguments: []).status, 0)
        try FileManager.default.trashItem(at: control, resultingItemURL: nil)
        let before = try relativeFiles(in: base)

        for path in denied {
            let result = try write(path, launch: launch, sandboxArguments: sandboxArguments)
            XCTAssertNotEqual(result.status, 0, "Unexpected write to \(path.path): \(result.output)")
            if path != lease { XCTAssertFalse(FileManager.default.fileExists(atPath: path.path)) }
        }
        XCTAssertEqual(try Data(contentsOf: lease), originalLease)

        let allowed = try write(settings, launch: launch, sandboxArguments: sandboxArguments)
        XCTAssertEqual(allowed.status, 0, allowed.output)
        XCTAssertEqual(try Data(contentsOf: settings), Data("synthetic\n".utf8))
        XCTAssertEqual(try relativeFiles(in: base).subtracting(before), ["run/home/.codex/settings.json"])
    }

    private func write(_ path: URL, launch: NativeCodexAccountLaunch,
                       sandboxArguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: sandboxArguments.isEmpty ? "/bin/sh" : "/usr/bin/sandbox-exec")
        process.arguments = sandboxArguments + (sandboxArguments.isEmpty ? [] : ["/bin/sh"]) +
            ["-c", "printf 'synthetic\\n' > \"$1\"", "fixture", path.path]
        process.environment = launch.environment
        process.currentDirectoryURL = launch.directory
        process.standardOutput = output; process.standardError = output
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: bytes, as: UTF8.self))
    }

    private func relativeFiles(in root: URL) throws -> Set<String> {
        guard let iterator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else {
            throw CocoaError(.fileReadUnknown)
        }
        return try Set(iterator.compactMap { item in
            let url = item as! URL
            return try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
                ? String(url.path.dropFirst(root.path.count + 1)) : nil
        })
    }
}
