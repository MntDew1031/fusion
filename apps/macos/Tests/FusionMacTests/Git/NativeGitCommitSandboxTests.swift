import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeGitCommitSandboxTests: XCTestCase {
    func testIsolatedCommitRunsLocalHookAndLeavesLiveIndexHeadAndWorktreeUntouched() async throws {
        let f = try GitSandboxFixture(); defer { f.removeIfSettled() }
        let tool = try await f.locate(); try await f.setupRepository(tool)
        let file = f.repo.appendingPathComponent("file.txt")
        try Data("staged\n".utf8).write(to: file)
        _ = try await f.git(tool, ["add", "--", "file.txt"])
        try Data("unstaged\n".utf8).write(to: file)
        let git = f.repo.appendingPathComponent(".git")
        let index = try Data(contentsOf: git.appendingPathComponent("index"))
        let head = try Data(contentsOf: git.appendingPathComponent("HEAD"))
        let snapshot = f.home.appendingPathComponent("snapshot")
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: false)
        _ = try await f.run(tool.executable, ["init", "--quiet", "-b", "main", snapshot.path])
        try index.write(to: snapshot.appendingPathComponent(".git/index"))
        try Data((git.appendingPathComponent("objects").path + "\n").utf8)
            .write(to: snapshot.appendingPathComponent(".git/objects/info/alternates"))
        let hook = git.appendingPathComponent("hooks/pre-commit")
        try Data("#!/bin/sh\nprintf hook-ran >&2\n".utf8).write(to: hook)
        XCTAssertEqual(chmod(hook.path, 0o700), 0)
        let args = ["--git-dir=" + snapshot.appendingPathComponent(".git").path,
            "--work-tree=" + f.repo.path, "-c", "user.name=Fixture", "-c", "user.email=fixture@invalid",
            "-c", "core.hooksPath=" + git.appendingPathComponent("hooks").path,
            "-c", "commit.gpgsign=false", "-c", "gc.auto=0", "commit", "-m", "staged only"]
        let result = try await f.run(tool.sandboxExecutable,
            NativeGitCommitSandbox.arguments(tool: tool, repository: f.repo, scratch: f.home, gitArguments: args))
        XCTAssertEqual(result.exitCode, 0, String(decoding: result.stderr, as: UTF8.self))
        XCTAssertTrue(String(decoding: result.stderr, as: UTF8.self).contains("hook-ran"))
        XCTAssertEqual(try Data(contentsOf: git.appendingPathComponent("index")), index)
        XCTAssertEqual(try Data(contentsOf: git.appendingPathComponent("HEAD")), head)
        XCTAssertEqual(try Data(contentsOf: file), Data("unstaged\n".utf8))
        let committed = try await f.run(tool.executable,
            ["--git-dir=" + snapshot.appendingPathComponent(".git").path, "show", "HEAD:file.txt"])
        XCTAssertEqual(committed.stdout, Data("staged\n".utf8))
    }
}
