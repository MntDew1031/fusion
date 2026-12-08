import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeGitWorktreeDestinationGrantTests: XCTestCase {
    func testEmptyGrantIsSingleUseAndClosesAllResources() throws {
        let fixture = try GitSandboxFixture(); defer { fixture.removeIfSettled() }
        let budget = ProjectResourceBudget()
        let grant = try NativeGitWorktreeDestinationGrant(selection: .fixtureForTesting(fixture.home), budget: budget, unscopedFixtureForTesting: true)
        try grant.claim(); XCTAssertThrowsError(try grant.claim())
        try grant.requireEmpty()
        try grant.requireDisjoint(from: fixture.repo)
        XCTAssertThrowsError(try grant.requireDisjoint(from: fixture.home))
        grant.closeAfterDrain(); grant.closeAfterDrain()
        XCTAssertThrowsError(try grant.validate())
        XCTAssertEqual(budget.snapshot().reservations, 0)
    }

    func testNonemptySymlinkAndReplacedFolderCannotAuthorizeDestination() throws {
        let fixture = try GitSandboxFixture(); defer { fixture.removeIfSettled() }
        let budget = ProjectResourceBudget()
        let grant = try NativeGitWorktreeDestinationGrant(selection: .fixtureForTesting(fixture.home), budget: budget, unscopedFixtureForTesting: true)
        defer { grant.closeAfterDrain() }
        try Data("keep".utf8).write(to: fixture.home.appendingPathComponent("file"))
        XCTAssertThrowsError(try grant.requireEmpty())
        let moved = fixture.home.deletingLastPathComponent().appendingPathComponent("old-home")
        try FileManager.default.moveItem(at: fixture.home, to: moved)
        try FileManager.default.createDirectory(at: fixture.home, withIntermediateDirectories: false)
        XCTAssertThrowsError(try grant.validate())
        let link = fixture.home.deletingLastPathComponent().appendingPathComponent("linked-home")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: moved)
        XCTAssertThrowsError(try NativeGitWorktreeDestinationGrant(selection: .fixtureForTesting(link), budget: budget, unscopedFixtureForTesting: true))
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent("file")), Data("keep".utf8))
    }
}
