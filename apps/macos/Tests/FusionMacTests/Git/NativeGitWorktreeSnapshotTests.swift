import Foundation
import XCTest
@testable import FusionMac

final class NativeGitWorktreeSnapshotTests: XCTestCase {
    private let oid = String(repeating: "a", count: 40)

    func testPorcelainKeepsExactPathsAndAllWorktreeStates() throws {
        let raw = Data("worktree /repo\0HEAD \(oid)\0branch refs/heads/main\0\0worktree /topic\nfolder\0HEAD \(oid)\0detached\0locked reason\nwith newline\0\0worktree /missing\0HEAD \(oid)\0branch refs/heads/topic\0prunable gitdir file points to non-existent location\0\0".utf8)
        let snapshot = try NativeGitWorktreeSnapshot.parse(raw)
        XCTAssertEqual(snapshot.entries.count, 3)
        XCTAssertEqual(snapshot.entries[1].id, Data("/topic\nfolder".utf8))
        XCTAssertEqual(snapshot.entries[1].folderLabel, "/topic\\u{A}folder")
        XCTAssertTrue(snapshot.entries[1].isDetached)
        XCTAssertEqual(snapshot.entries[1].lockedReason, Data("reason\nwith newline".utf8))
        XCTAssertFalse(snapshot.entries[1].isRemovalCandidate)
        XCTAssertFalse(snapshot.entries[2].isRemovalCandidate)
        XCTAssertFalse(snapshot.entries[0].isRemovalCandidate)
    }

    func testLinkedOrdinaryRowIsOnlyRemovalCandidateNotPermission() throws {
        let snapshot = try NativeGitWorktreeSnapshot.parse(Data("worktree /repo\0HEAD \(oid)\0branch refs/heads/main\0\0worktree /topic\0HEAD \(oid)\0branch refs/heads/topic\0\0".utf8))
        XCTAssertTrue(snapshot.entries[1].isRemovalCandidate)
        XCTAssertEqual(snapshot.entries[1].branchLabel, "topic")
        XCTAssertEqual(snapshot.entries[1].removalMessage,
            "Remove worktree folder /topic? Git will refuse removal if it contains changes or untracked files. The branch will be kept.")
    }

    func testBareAndUnbornHeadAreRepresented() throws {
        let bare = try NativeGitWorktreeSnapshot.parse(Data("worktree /bare\0bare\0\0".utf8))
        XCTAssertTrue(bare.entries[0].isBare)
        XCTAssertNil(bare.entries[0].head)
        XCTAssertFalse(bare.entries[0].isRemovalCandidate)
        let unborn = try NativeGitWorktreeSnapshot.parse(Data("worktree /repo\0HEAD \(String(repeating: "0", count: 40))\0branch refs/heads/main\0\0".utf8))
        XCTAssertEqual(unborn.entries[0].branchLabel, "main")
    }

    func testRejectsTruncationDuplicatesMalformedPathsAndConflictingStates() throws {
        let records = [
            "worktree /repo\0HEAD \(oid)\0branch refs/heads/main\0",
            "worktree /repo\0HEAD \(oid)\0HEAD \(oid)\0branch refs/heads/main\0\0",
            "worktree relative\0HEAD \(oid)\0detached\0\0",
            "worktree /repo/../outside\0HEAD \(oid)\0detached\0\0",
            "worktree /repo\0HEAD \(oid)\0branch refs/heads/main\0detached\0\0",
            "worktree /repo\0HEAD bad\0detached\0\0",
            "worktree /repo\0bare\0HEAD \(oid)\0\0",
            "worktree /repo\0HEAD \(oid)\0detached\0unexpected value\0\0",
            "worktree /repo\0HEAD \(oid)\0detached\0\0worktree /repo\0HEAD \(oid)\0detached\0\0"
        ]
        for wire in records { XCTAssertThrowsError(try NativeGitWorktreeSnapshot.parse(Data(wire.utf8)), wire) }
        XCTAssertThrowsError(try NativeGitWorktreeSnapshot.parse(Data()))
    }

    func testInvalidUTF8CanDisplayButCannotBecomeURL() throws {
        let wire = Data("worktree /repo\0HEAD \(oid)\0detached\0\0worktree /".utf8) + Data([0xff]) + Data("\0HEAD \(oid)\0detached\0\0".utf8)
        let snapshot = try NativeGitWorktreeSnapshot.parse(wire)
        XCTAssertNil(snapshot.entries[1].folderURL)
        XCTAssertEqual(snapshot.entries[1].folderLabel, "/\\xFF")
        XCTAssertFalse(snapshot.entries[1].isRemovalCandidate)
    }
}
