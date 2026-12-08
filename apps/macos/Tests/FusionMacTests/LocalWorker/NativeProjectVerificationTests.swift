import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeProjectVerificationTests: XCTestCase {
    private var fixture: URL!
    private var project: URL!
    private var protectedPaths: NativeAgentProtectedPaths!

    override func setUpWithError() throws {
        fixture = URL(fileURLWithPath: "/private/tmp/FusionVerificationTests-" + UUID().uuidString)
        project = fixture.appendingPathComponent("project", isDirectory: true)
        let subscriptions = fixture.appendingPathComponent("Subscriptions", isDirectory: true)
        let vault = fixture.appendingPathComponent("credential-vault", isDirectory: true)
        let codex = fixture.appendingPathComponent(".codex", isDirectory: true)
        let claude = fixture.appendingPathComponent(".claude", isDirectory: true)
        let keychains = fixture.appendingPathComponent("Keychains", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        for root in [subscriptions, vault, codex, claude, keychains] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data("fixture-only".utf8).write(to: root.appendingPathComponent("sentinel"))
        }
        protectedPaths = .init(protectedRoots: [subscriptions, vault, codex, claude, keychains])
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: fixture)
    }

    private func worker(root: URL? = nil) throws -> NativeProjectVerification {
        let selected = root ?? project!
        var metadata = stat()
        guard lstat(selected.path, &metadata) == 0 else { throw AgentWorkspaceFailure.unavailable }
        return NativeProjectVerification(rootURL: selected,
            expectedRootIdentity: try ProjectDescriptorIdentity(metadata: metadata).fileIdentity,
            protectedPaths: protectedPaths)
    }

    func testPassFailureAndNoAutomaticRun() async throws {
        let worker = try self.worker()
        let marker = project.appendingPathComponent("marker")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        let passed = try await worker.run(command: "printf done > marker; printf passed")
        XCTAssertTrue(passed.passed, passed.message)
        XCTAssertEqual(passed.exitCode, 0)
        XCTAssertEqual(passed.output, "passed")
        XCTAssertEqual(passed.displayStatus, "Verification passed (exit 0).")
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "done")
        let failed = try await worker.run(command: "printf failed; exit 7")
        XCTAssertFalse(failed.passed)
        XCTAssertEqual(failed.exitCode, 7)
        XCTAssertEqual(failed.output, "failed")
        XCTAssertEqual(failed.displayStatus, "Verification failed (exit 7).")
    }

    func testSyntheticProtectedPathsAndEnvironmentAreDenied() async throws {
        let worker = try self.worker()
        let environmentName = "FUSION_VERIFICATION_FAKE_TOKEN"
        XCTAssertEqual(setenv(environmentName, "fixture-only", 1), 0)
        defer { unsetenv(environmentName) }
        let roots = protectedPaths.protectedRoots
        for (index, root) in roots.enumerated() {
            try FileManager.default.createSymbolicLink(
                at: project.appendingPathComponent("alias-\(index)"), withDestinationURL: root)
        }
        let probes = roots.enumerated().map { index, root in
            "if cat '\(root.path)/sentinel' >/dev/null 2>&1; then exit \(index + 10); fi\n"
                + "if cat alias-\(index)/sentinel >/dev/null 2>&1; then exit \(index + 20); fi\n"
        }.joined()
        let result = try await worker.run(command: probes + "test -z \"${\(environmentName)+x}\" && printf denied")
        XCTAssertTrue(result.passed, result.message)
        XCTAssertEqual(result.output, "denied")
        let settled = await worker.waitForSettlement()
        XCTAssertTrue(settled)
    }

    func testProtectedProjectRootIsRefusedBeforeLaunch() async throws {
        let worker = try self.worker(root: fixture)
        do {
            _ = try await worker.run(command: "printf should-not-run > escaped")
            XCTFail("Accepted a root containing protected fixture paths")
        } catch is NativeAgentProtectedPathFailure { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.appendingPathComponent("escaped").path))
    }

    func testReplacementRootIsRefused() async throws {
        let worker = try self.worker()
        let old = fixture.appendingPathComponent("old-project")
        try FileManager.default.moveItem(at: project, to: old)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        do {
            _ = try await worker.run(command: "printf should-not-run > marker")
            XCTFail("Accepted a replacement root")
        } catch AgentWorkspaceFailure.changed { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("marker").path))
    }

    func testGitMetadataWritesDeniedAndLinkedGitdirRefused() async throws {
        let dotGit = project.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: dotGit, withIntermediateDirectories: false)
        let head = dotGit.appendingPathComponent("HEAD")
        try Data("fixture-head".utf8).write(to: head)
        let worker = try self.worker()
        let denial = try await worker.run(command: "if (printf bad > .git/HEAD) 2>/dev/null; then exit 11; fi; printf safe")
        XCTAssertTrue(denial.passed, denial.message)
        XCTAssertTrue(denial.output.contains("safe"))
        XCTAssertEqual(try String(contentsOf: head, encoding: .utf8), "fixture-head")

        try FileManager.default.removeItem(at: dotGit)
        let redirected = project.appendingPathComponent("repo-admin", isDirectory: true)
        try FileManager.default.createDirectory(at: redirected, withIntermediateDirectories: false)
        let redirectedHead = redirected.appendingPathComponent("HEAD")
        try Data("fixture-head".utf8).write(to: redirectedHead)
        try Data("gitdir: repo-admin\n".utf8).write(to: project.appendingPathComponent(".git"))
        let linked = try await worker.run(command: "printf bad > repo-admin/HEAD")
        XCTAssertFalse(linked.launched)
        XCTAssertTrue(linked.message.contains("linked Git worktree"))
        XCTAssertEqual(try String(contentsOf: redirectedHead, encoding: .utf8), "fixture-head")
    }

    func testCheckpointRecoveryEvidenceIsUnavailableToWorker() async throws {
        let worker = try self.worker()
        let name = ".fusion-checkpoint-recovery-" + UUID().uuidString.lowercased()
        let url = project.appendingPathComponent(name)
        let bytes = Data("owned fixture recovery".utf8)
        try bytes.write(to: url)
        let result = try await worker.run(command: """
            if cat '\(name)' >/dev/null 2>&1; then exit 10; fi
            if /bin/rm '\(name)' 2>/dev/null; then exit 11; fi
            printf protected
            """)
        XCTAssertTrue(result.passed, result.message)
        XCTAssertEqual(result.output, "protected")
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testStopSettlesOnlyOwnedCommandGroup() async throws {
        let worker = try self.worker()
        let ready = project.appendingPathComponent("ready")
        let running = Task { try await worker.run(command: "printf ready > ready; /bin/sleep 30", timeoutSeconds: 40) }
        for _ in 0..<300 {
            if FileManager.default.fileExists(atPath: ready.path) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard FileManager.default.fileExists(atPath: ready.path) else {
            await worker.stop()
            _ = try? await running.value
            XCTFail("Verification did not start")
            return
        }
        await worker.stop()
        let result = try await running.value
        XCTAssertTrue(result.cancelled)
        XCTAssertEqual(result.displayStatus, "Verification stopped.")
        XCTAssertFalse(result.passed)
        let settled = await worker.waitForSettlement()
        XCTAssertTrue(settled)
    }
}
