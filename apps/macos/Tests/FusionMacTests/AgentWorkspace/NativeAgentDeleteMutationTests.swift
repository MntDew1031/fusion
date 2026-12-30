import Darwin
import Foundation
import XCTest
@testable import FusionMac

/// Uses the existing mutation entrypoint so the red patch compiles before delete support.
/// Every filesystem mutation belongs to this test's disposable root; no recycler is invoked.
final class NativeAgentDeleteMutationTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/private/tmp/FusionAgentDeleteTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func write(_ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(path))
    }
    private func text(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }
    private func mkdir(_ path: String) throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: false)
    }
    private func call(_ host: NativeAgentWorkspaceHost, _ path: String) -> NativeWorkspaceToolCall {
        .init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
              toolName: "trashPath", arguments: .init(path: path))
    }
    private func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() }
    private func apply(_ host: NativeAgentWorkspaceHost, _ review: NativeAgentMutationReview) async throws -> NativeWorkspaceToolResult {
        await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
    }
    private func assertRejected(_ host: NativeAgentWorkspaceHost, _ path: String,
                                file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let review = try await host.prepareMutation(call(host, path))
            await host.cancelPendingMutation(reviewID: review.id)
            XCTFail("Unsafe delete was admitted: \(path)", file: file, line: line)
        } catch { }
    }

    func testDeleteReviewShowsExactFileAndDeclineLeavesEveryByteAndNameUnchanged() async throws {
        let original = "These are the actual reviewed bytes.\nSecond line.\n"
        try write("old-notes.md", original)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let before = try names()
        let review = try await host.prepareMutation(call(host, "old-notes.md"))
        XCTAssertEqual(review.operation.rawValue, "trashPath")
        XCTAssertEqual(review.affectedPaths, ["old-notes.md"])
        XCTAssertEqual(review.oldText, original)
        XCTAssertEqual(review.newText, "")
        XCTAssertNotNil(review.sourceIdentity)
        XCTAssertEqual(try names(), before, "Preparing review must not create recovery files or touch the source")
        XCTAssertEqual(try text("old-notes.md"), original)
        await host.cancelPendingMutation(reviewID: review.id)
        let cancelled = try await apply(host, review)
        XCTAssertFalse(cancelled.success)
        XCTAssertEqual(try names(), before)
        XCTAssertEqual(try text("old-notes.md"), original)
    }

    func testFolderDeleteReviewIncludesAllNestedNamesAndActualFileContentsWithoutWrites() async throws {
        try mkdir("folder"); try mkdir("folder/nested"); try mkdir("folder/empty")
        try write("folder/first.txt", "first full contents\n")
        try write("folder/nested/second.txt", "second full contents\n")
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let review = try await host.prepareMutation(call(host, "folder"))
        XCTAssertEqual(review.operation.rawValue, "trashPath")
        XCTAssertEqual(review.affectedPaths.sorted(), ["folder", "folder/empty", "folder/first.txt", "folder/nested", "folder/nested/second.txt"])
        let inventory = try XCTUnwrap(review.oldText)
        for path in review.affectedPaths { XCTAssertTrue(inventory.contains(path), "Missing inventory entry: \(path)") }
        XCTAssertTrue(inventory.contains("first full contents\n"))
        XCTAssertTrue(inventory.contains("second full contents\n"))
        XCTAssertEqual(try names(), ["folder"])
        XCTAssertEqual(try text("folder/first.txt"), "first full contents\n")
        XCTAssertEqual(try text("folder/nested/second.txt"), "second full contents\n")
        await host.cancelPendingMutation(reviewID: review.id)
        XCTAssertEqual(try names(), ["folder"])
    }

    func testSameNameSameBytesReplacementAfterDeleteReviewRequiresFreshReview() async throws {
        try write("source", "reviewed")
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let review = try await host.prepareMutation(call(host, "source"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("source"), to: root.appendingPathComponent("old-inode"))
        try write("source", "reviewed")
        let result = try await apply(host, review)
        XCTAssertFalse(result.success)
        XCTAssertEqual(try text("source"), "reviewed")
        XCTAssertEqual(try text("old-inode"), "reviewed")
        let replay = try await apply(host, review)
        XCTAssertFalse(replay.success)
        let fresh = try await host.prepareMutation(call(host, "source"))
        XCTAssertNotEqual(fresh.id, review.id)
        XCTAssertNotEqual(fresh.sourceIdentity, review.sourceIdentity)
        await host.cancelPendingMutation(reviewID: fresh.id)
    }

    func testNestedSameNameSameBytesReplacementInvalidatesWholeFolderDelete() async throws {
        try mkdir("folder"); try write("folder/item", "reviewed")
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let review = try await host.prepareMutation(call(host, "folder"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("folder/item"), to: root.appendingPathComponent("old-inode"))
        try write("folder/item", "reviewed")
        let result = try await apply(host, review)
        XCTAssertFalse(result.success)
        XCTAssertEqual(try text("folder/item"), "reviewed")
        XCTAssertEqual(try text("old-inode"), "reviewed")
    }

    func testChangedBytesAndAddedDescendantInvalidateDeleteReview() async throws {
        try mkdir("folder"); try write("folder/item", "reviewed")
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let bytesReview = try await host.prepareMutation(call(host, "folder"))
        try write("folder/item", "changed")
        let changed = try await apply(host, bytesReview)
        XCTAssertFalse(changed.success)
        XCTAssertEqual(try text("folder/item"), "changed")
        let treeReview = try await host.prepareMutation(call(host, "folder"))
        try write("folder/new", "new work")
        let added = try await apply(host, treeReview)
        XCTAssertFalse(added.success)
        XCTAssertEqual(try text("folder/item"), "changed")
        XCTAssertEqual(try text("folder/new"), "new work")
    }

    func testTreeChangeAtBeforeCommitBoundaryPreservesNewWorkAndRequiresFreshReview() async throws {
        try mkdir("folder"); try write("folder/item", "reviewed")
        let fixture = root!
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, mutationCheckpoint: { boundary in
            if case .beforeCommit = boundary {
                try Data("late work".utf8).write(to: fixture.appendingPathComponent("folder/new"))
            }
        })
        let review = try await host.prepareMutation(call(host, "folder"))
        let result = try await apply(host, review)
        XCTAssertFalse(result.success)
        XCTAssertEqual(try text("folder/item"), "reviewed")
        XCTAssertEqual(try text("folder/new"), "late work")
    }

    func testRevokedFenceAndRevokedHostCannotApplyReviewedDelete() async throws {
        try write("source", "keep")
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let review = try await host.prepareMutation(call(host, "source"))
        let fence = try NativeWorkspacePublicationFence(grantID: host.grantID)
        fence.revoke()
        let denied = await host.commitMutation(reviewID: review.id, authorization: fence)
        XCTAssertFalse(denied.success)
        XCTAssertEqual(try text("source"), "keep")
        let next = try await host.prepareMutation(call(host, "source"))
        await host.revoke()
        let revoked = try await apply(host, next)
        XCTAssertFalse(revoked.success)
        XCTAssertEqual(try text("source"), "keep")
    }

    func testDeleteDeniesRootEscapesProtectedNamesLinksAndReadOnlyGrants() async throws {
        try write("keep", "keep")
        try mkdir("folder"); try write("folder/file", "folder contents")
        try mkdir(".fusion-agent-recovery-fixture")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("keep"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("folder/link"), withDestinationURL: root.appendingPathComponent("keep"))
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        XCTAssertTrue(host.enabledToolNames.contains("trashPath"), "Valid delete must be offered before refusal coverage is meaningful")
        let before = try names()
        for path in [".", "../outside", root.appendingPathComponent("keep").path, ".fusion-agent-recovery-fixture", "link", "folder"] {
            await assertRejected(host, path)
        }
        let readOnly = try NativeAgentWorkspaceHost(rootURL: root)
        await assertRejected(readOnly, "keep")
        XCTAssertEqual(try names(), before)
        XCTAssertEqual(try text("keep"), "keep")
        XCTAssertEqual(try text("folder/file"), "folder contents")
    }
}
