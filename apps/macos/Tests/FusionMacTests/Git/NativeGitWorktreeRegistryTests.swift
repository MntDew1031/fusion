import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeGitWorktreeRegistryTests: XCTestCase {
    func testRegistryObservationDetectsChangesAndDoesNotFollowGitdir() throws {
        let fixture = try GitSandboxFixture(); defer { fixture.removeIfSettled() }
        let root = fixture.repo.appendingPathComponent(".git")
        let admin = root.appendingPathComponent("worktrees/topic")
        try FileManager.default.createDirectory(at: admin, withIntermediateDirectories: true)
        try Data("../..\n".utf8).write(to: admin.appendingPathComponent("commondir"))
        try Data("/does-not-exist/topic/.git\n".utf8).write(to: admin.appendingPathComponent("gitdir"))
        try Data("ref: refs/heads/topic\n".utf8).write(to: admin.appendingPathComponent("HEAD"))
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0); defer { Darwin.close(fd) }
        let budget = ProjectResourceBudget()
        let first = try NativeGitWorktreeRegistry.capture(git: fd, budget: budget, check: {})
        XCTAssertNotNil(first)
        try Data("ref: refs/heads/changed\n".utf8).write(to: admin.appendingPathComponent("HEAD"))
        XCTAssertNotEqual(try NativeGitWorktreeRegistry.capture(git: fd, budget: budget, check: {}), first)
        try FileManager.default.removeItem(at: admin.appendingPathComponent("HEAD"))
        try FileManager.default.createSymbolicLink(atPath: admin.appendingPathComponent("HEAD").path, withDestinationPath: "/outside/head")
        XCTAssertThrowsError(try NativeGitWorktreeRegistry.capture(git: fd, budget: budget, check: {}))
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testConventionalEmptyWorktreeRefsIsAllowedButPopulatedOrLinkedRefsIsRefused() throws {
        let fixture = try GitSandboxFixture(); defer { fixture.removeIfSettled() }
        let root = fixture.repo.appendingPathComponent(".git")
        let refs = root.appendingPathComponent("worktrees/topic/refs")
        try FileManager.default.createDirectory(at: refs, withIntermediateDirectories: true)
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0); defer { Darwin.close(fd) }
        let budget = ProjectResourceBudget()
        XCTAssertNotNil(try NativeGitWorktreeRegistry.capture(git: fd, budget: budget, check: {}))
        try Data("preserve reference".utf8).write(to: refs.appendingPathComponent("bisect"))
        XCTAssertThrowsError(try NativeGitWorktreeRegistry.capture(git: fd, budget: budget, check: {}))
        try FileManager.default.removeItem(at: refs)
        try FileManager.default.createSymbolicLink(at: refs, withDestinationURL: fixture.home)
        XCTAssertThrowsError(try NativeGitWorktreeRegistry.capture(git: fd, budget: budget, check: {}))
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testRedirectedCommonDirectoryIsRejected() throws {
        let fixture = try GitSandboxFixture(); defer { fixture.removeIfSettled() }
        let root = fixture.repo.appendingPathComponent(".git")
        let admin = root.appendingPathComponent("worktrees/topic")
        try FileManager.default.createDirectory(at: admin, withIntermediateDirectories: true)
        try Data("/outside\n".utf8).write(to: admin.appendingPathComponent("commondir"))
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0); defer { Darwin.close(fd) }
        let budget = ProjectResourceBudget()
        XCTAssertThrowsError(try NativeGitWorktreeRegistry.capture(git: fd, budget: budget, check: {}))
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }
}
