import Darwin
import Foundation
import XCTest
@testable import FusionMac

@MainActor final class Native74AUpdateCrashTests: XCTestCase {
    private static let originKey = "FUSION_74A_OWNED_CRASH_FEED"
    private static let rootKey = "FUSION_74A_OWNED_CRASH_STAGE"

    func testCrashDuringVerificationRestartsWithFreshStage() async throws {
        let root = try disposablePath("74a-update-stage-crash")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Fusion.app"), withIntermediateDirectories: false)
        let download = try await AdmissionLoopbackServer(body: "synthetic-dmg")
        let server = try await AdmissionLoopbackServer(body: """
            {"version":"0.1.432","build":999999,"dmg_url":"http://127.0.0.1:\(download.port)/dmg",
             "dmg_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","dmg_size":13,
             "minimum_macos":"14.0","release_notes":"Synthetic recovery"}
            """)
        let origin = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/manifest"))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let script = root.appendingPathComponent("verify.sh")
        try """
            [[ "$1" == --verify && "$(/bin/cat "$2/update.dmg")" == synthetic-dmg ]] || exit 1
            printf '%s\n' "$2" > "${0%/*}/before-crash"
            for iteration in {1..300}; do
              [[ -f "${0%/*}/release-fixture" ]] && break
              /bin/sleep 0.01
            done
            : > "${0%/*}/old-verifier-exited"
            exit 1
            """.write(to: script, atomically: true, encoding: .utf8)
        let logURL = root.appendingPathComponent("crash-child.log")
        try Data().write(to: logURL, options: .withoutOverwriting)
        let log = try FileHandle(forWritingTo: logURL)
        defer { try? log.close() }
        var environment = ProcessInfo.processInfo.environment
        environment[Self.originKey] = origin.absoluteString
        environment[Self.rootKey] = root.path
        let status = try await runArchiveEvidenceChild(executable: CommandLine.arguments[0],
            arguments: ["-XCTest", "FusionMacTests.Native74AUpdateCrashTests/testOwnedUpdateStageCrashWorker",
                        Bundle(for: type(of: self)).bundleURL.path],
            environment: environment, log: log, timeout: 15)
        let childLog = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertEqual(status & 0x7f, SIGKILL, childLog)
        let oldPath = try String(contentsOf: root.appendingPathComponent("before-crash"), encoding: .utf8)
            .trimmingCharacters(in: .newlines)
        let abandoned = URL(fileURLWithPath: oldPath)
        XCTAssertEqual(abandoned.deletingLastPathComponent().path, root.path)
        XCTAssertTrue(abandoned.lastPathComponent.hasPrefix("fusion-update-"))
        XCTAssertEqual(download.requestCount, 1)
        try Data().write(to: root.appendingPathComponent("release-fixture"), options: .withoutOverwriting)
        let exited = root.appendingPathComponent("old-verifier-exited")
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: exited.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: exited.path))

        let recovered = controller(root: root, origin: origin, defaults: defaults)
        XCTAssertNil(recovered.readyPresentation)
        XCTAssertNil(recovered.lastCheck)
        try """
            [[ "$1" == --verify && "$2" != "$(/bin/cat "${0%/*}/before-crash")" &&
               "$(/bin/cat "$2/update.dmg")" == synthetic-dmg ]] || exit 1
            printf '%s\n' "$2" > "${0%/*}/after-crash"
            """.write(to: script, atomically: true, encoding: .utf8)
        await recovered.checkIfDue()
        XCTAssertEqual(recovered.readyPresentation?.version, "0.1.432")
        XCTAssertNotNil(recovered.lastCheck)
        XCTAssertEqual(download.requestCount, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("after-crash").path))
        await recovered.checkIfDue()
        XCTAssertEqual(download.requestCount, 2, "The verified recovery does not download again")
        XCTAssertEqual(try String(contentsOf: abandoned.appendingPathComponent("update.dmg"), encoding: .utf8), "synthetic-dmg")
    }

    func testOwnedUpdateStageCrashWorker() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment[Self.rootKey], let rawOrigin = environment[Self.originKey] else { return }
        let root = URL(fileURLWithPath: path)
        let origin = try XCTUnwrap(URL(string: rawOrigin))
        guard root.lastPathComponent.hasPrefix("74a-update-stage-crash-"),
              root.deletingLastPathComponent().lastPathComponent.hasPrefix("fusion-test-"),
              origin.scheme == "http", origin.host == "127.0.0.1", origin.port != nil,
              FileManager.default.fileExists(atPath: root.appendingPathComponent("verify.sh").path) else {
            return XCTFail("Invalid owned crash fixture")
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: root.lastPathComponent))
        let updates = controller(root: root, origin: origin, defaults: defaults)
        let check = Task { await updates.checkNow() }
        defer { check.cancel() }
        let began = root.appendingPathComponent("before-crash")
        for _ in 0..<300 where !FileManager.default.fileExists(atPath: began.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard FileManager.default.fileExists(atPath: began.path),
              updates.checkProgress?.label == "Verifying…",
              updates.readyPresentation == nil, updates.lastCheck == nil else {
            return XCTFail("Crash must occur during verification before any ready stage")
        }
        Darwin.raise(SIGKILL)
        XCTFail("Owned fixture survived SIGKILL")
    }

    private func controller(root: URL, origin: URL, defaults: UserDefaults) -> NativeUpdateController {
        NativeUpdateController(feed: NativeUpdateFeed(), feedURL: origin,
            installedAppURL: root.appendingPathComponent("Fusion.app"), stagingParent: root,
            updaterScript: root.appendingPathComponent("verify.sh"), defaults: defaults,
            currentBuild: 432, terminate: { XCTFail("A verification fixture must not restart Fusion") })
    }
}
