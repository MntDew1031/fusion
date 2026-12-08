import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeAgentPathMutationHostTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/private/tmp/FusionAgentPathTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    private func call(_ host: NativeAgentWorkspaceHost, _ path: String, to destination: String? = nil) -> NativeWorkspaceToolCall {
        .init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: destination == nil ? "createDirectory" : "movePath", arguments: .init(path: path, destination: destination))
    }
    private func write(_ path: String, _ text: String) throws { try Data(text.utf8).write(to: root.appendingPathComponent(path)) }
    private func text(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
    private func mkdir(_ path: String) throws { try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: false) }
    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path) }
    private func commit(_ host: NativeAgentWorkspaceHost, _ review: NativeAgentMutationReview) async throws -> NativeWorkspaceToolResult {
        await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
    }
    private func rejected(_ host: NativeAgentWorkspaceHost, _ request: NativeWorkspaceToolCall) async {
        do { _ = try await host.prepareMutation(request); XCTFail("Unexpected prepared operation") } catch { }
    }
    private func record() throws -> String {
        try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: root.path).first {
            $0.hasPrefix(".fusion-agent-recovery-") && $0 != ".fusion-agent-recovery-lock" && $0 != ".fusion-agent-recovery-archive"
        })
    }
    private func metadata(_ path: String) throws -> stat {
        var result = stat()
        guard Darwin.lstat(root.appendingPathComponent(path).path, &result) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return result
    }

    func testDirectoryReviewHasNoTextOrSideEffectsThenCanCreateFileInside() async throws {
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let review = try await host.prepareMutation(call(host, "Sources"))
        XCTAssertEqual(review.operation, .createDirectory)
        XCTAssertEqual(review.affectedPaths, ["Sources"])
        XCTAssertNil(review.destination); XCTAssertNil(review.oldText); XCTAssertNil(review.sourceIdentity)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        let result = try await commit(host, review)
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try metadata("Sources").st_mode & S_IFMT, S_IFDIR)
        XCTAssertEqual(try metadata("Sources").st_mode & 0o777, 0o700)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Sources").path), [])
        let replay = try await commit(host, review); XCTAssertFalse(replay.success)
        let create = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "createFile", arguments: .init(path: "Sources/main.swift", text: "print(\"hello\")\n"))
        let file = try await host.prepareMutation(create)
        let created = try await commit(host, file)
        XCTAssertTrue(created.success, created.output)
        XCTAssertEqual(try text("Sources/main.swift"), "print(\"hello\")\n")
    }
    func testDirectoriesRejectExistingItemsMissingParentsAndReadOnlyGrants() async throws {
        try mkdir("existing"); try write("file", "keep")
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        for path in ["existing", "file", "missing/nested", "../outside", ".FUSION-AGENT-RECOVERY-1/new"] {
            await rejected(host, call(host, path))
        }
        let readOnly = try NativeAgentWorkspaceHost(rootURL: root)
        await rejected(readOnly, call(readOnly, "new"))
        let result = await host.execute(call(host, "new"))
        XCTAssertFalse(result.success)
        XCTAssertEqual(try text("file"), "keep")
        XCTAssertFalse(exists("missing")); XCTAssertFalse(exists("new"))
    }
    func testDirectoryCollisionAppearingBeforeCommitIsNotReplaced() async throws {
        let fixture = root!
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, mutationCheckpoint: { boundary in
            if case .beforeCommit = boundary {
                try FileManager.default.createDirectory(at: fixture.appendingPathComponent("new"), withIntermediateDirectories: false)
                try Data("external".utf8).write(to: fixture.appendingPathComponent("new/keep.txt"))
            }
        })
        let review = try await host.prepareMutation(call(host, "new"))
        let result = try await commit(host, review)
        XCTAssertFalse(result.success, result.output)
        XCTAssertEqual(try text("new/keep.txt"), "external")
        XCTAssertTrue(exists(try record() + "/directory"))
    }
    func testDirectoryCancelledBeforeCommitRetainsStageAndDoesNotPublish() async throws {
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, mutationCheckpoint: { boundary in
            if case .beforeCommit = boundary { throw CancellationError() }
        })
        let review = try await host.prepareMutation(call(host, "new"))
        let result = try await commit(host, review)
        XCTAssertFalse(result.success); XCTAssertTrue(result.output.contains("before commit"))
        XCTAssertFalse(exists("new")); XCTAssertTrue(exists(try record() + "/directory"))
    }
    func testDirectoryAfterCommitInterruptionKeepsPublishedDirectoryAndEvidence() async throws {
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, mutationCheckpoint: { boundary in
            if case .afterCommit = boundary { throw CancellationError() }
        })
        let review = try await host.prepareMutation(call(host, "new"))
        let result = try await commit(host, review)
        XCTAssertFalse(result.success); XCTAssertTrue(result.output.contains("may have changed"))
        XCTAssertFalse(result.output.contains("No project path was created"))
        XCTAssertEqual(try metadata("new").st_mode & S_IFMT, S_IFDIR)
        XCTAssertTrue(exists(try record() + "/intent.json"))
        XCTAssertFalse(exists(try record() + "/verified.json"))
    }
    func testDirectoryPopulatedDuringVerificationIsPreservedOnUncertainty() async throws {
        let fixture = root!
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, mutationCheckpoint: { boundary in
            if case .afterCommit = boundary { try Data("new work".utf8).write(to: fixture.appendingPathComponent("new/work.txt")) }
        })
        let review = try await host.prepareMutation(call(host, "new"))
        let result = try await commit(host, review)
        XCTAssertFalse(result.success); XCTAssertTrue(result.output.contains("may have changed"))
        XCTAssertEqual(try text("new/work.txt"), "new work")
    }
    func testMoveBetweenParentsPreservesExactFileIdentityBytesAndPermissions() async throws {
        try mkdir("source"); try mkdir("target")
        let contents = "héllo 🌍\n"
        try write("source/main.swift", contents)
        XCTAssertEqual(chmod(root.appendingPathComponent("source/main.swift").path, 0o751), 0)
        let before = try metadata("source/main.swift")
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let review = try await host.prepareMutation(call(host, "source/main.swift", to: "target/renamed.swift"))
        XCTAssertEqual(review.operation, .moveFile)
        XCTAssertEqual(review.destination, "target/renamed.swift")
        XCTAssertEqual(review.affectedPaths, ["source/main.swift", "target/renamed.swift"])
        XCTAssertEqual(review.oldText, contents); XCTAssertNotNil(review.sourceIdentity)
        XCTAssertTrue(exists("source/main.swift")); XCTAssertFalse(exists("target/renamed.swift"))
        let result = try await commit(host, review)
        XCTAssertTrue(result.success, result.output)
        XCTAssertFalse(exists("source/main.swift")); XCTAssertEqual(try text("target/renamed.swift"), contents)
        let after = try metadata("target/renamed.swift")
        XCTAssertEqual(after.st_ino, before.st_ino); XCTAssertEqual(after.st_dev, before.st_dev)
        XCTAssertEqual(after.st_mode, before.st_mode); XCTAssertEqual(after.st_uid, before.st_uid); XCTAssertEqual(after.st_gid, before.st_gid)
        let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        let recovery = try XCTUnwrap(receipt["recoveryPath"] as? String)
        XCTAssertEqual(try text(recovery + "/original"), contents)
        let replay = try await commit(host, review); XCTAssertFalse(replay.success)
    }
    func testMoveRejectsCollisionCaseOnlyAliasAndUnsupportedSourceKinds() async throws {
        try write("source", "original"); try write("target", "keep"); try mkdir("directory")
        try write("large", String(repeating: "x", count: NativeWorkspaceToolLimits.maximumTextBytes + 1))
        try Data([0, 255]).write(to: root.appendingPathComponent("binary"))
        XCTAssertEqual(mkfifo(root.appendingPathComponent("fifo").path, 0o600), 0)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("source"))
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        await rejected(host, call(host, "source", to: "target"))
        await rejected(host, call(host, "source", to: "SOURCE"))
        await rejected(host, call(host, "source", to: "source"))
        for path in ["directory", "large", "binary", "fifo", "link"] { await rejected(host, call(host, path, to: "unused")) }
        XCTAssertEqual(link(root.appendingPathComponent("source").path, root.appendingPathComponent("hardlink").path), 0)
        await rejected(host, call(host, "hardlink", to: "unused"))
        XCTAssertEqual(try text("source"), "original"); XCTAssertEqual(try text("target"), "keep")
        XCTAssertFalse(exists("unused"))
    }
    func testMoveRejectsEscapesReservedTargetsAndSymlinkParents() async throws {
        try mkdir("real"); try write("source", "original")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: root.appendingPathComponent("real"))
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        for target in ["../outside", "/private/tmp/outside", ".FUSION-AGENT-RECOVERY-1/original", "alias/moved", "missing/moved"] {
            await rejected(host, call(host, "source", to: target))
        }
        XCTAssertEqual(try text("source"), "original"); XCTAssertFalse(exists("real/moved"))
    }
    func testMoveSourceChangedAfterReviewIsNotMoved() async throws {
        try write("source", "original")
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let review = try await host.prepareMutation(call(host, "source", to: "target"))
        try write("source", "external edit")
        let result = try await commit(host, review)
        XCTAssertFalse(result.success); XCTAssertEqual(try text("source"), "external edit"); XCTAssertFalse(exists("target"))
    }
    func testMoveDestinationParentReplacementIsRejected() async throws {
        try mkdir("destination"); try write("source", "original")
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let review = try await host.prepareMutation(call(host, "source", to: "destination/target"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("destination"), to: root.appendingPathComponent("detached"))
        try mkdir("destination")
        let result = try await commit(host, review)
        XCTAssertFalse(result.success); XCTAssertEqual(try text("source"), "original")
        XCTAssertFalse(exists("destination/target")); XCTAssertFalse(exists("detached/target"))
    }
    func testMoveSourceParentReplacementIsRejected() async throws {
        try mkdir("parent"); try write("parent/source", "original")
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let review = try await host.prepareMutation(call(host, "parent/source", to: "target"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("parent"), to: root.appendingPathComponent("detached"))
        try mkdir("parent"); try write("parent/source", "other")
        let result = try await commit(host, review)
        XCTAssertFalse(result.success); XCTAssertEqual(try text("parent/source"), "other")
        XCTAssertEqual(try text("detached/source"), "original"); XCTAssertFalse(exists("target"))
    }
    func testMoveCancelledBeforeCommitKeepsSourceAndRecoverySnapshot() async throws {
        try write("source", "original")
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, mutationCheckpoint: { boundary in
            if case .beforeCommit = boundary { throw CancellationError() }
        })
        let review = try await host.prepareMutation(call(host, "source", to: "target"))
        let result = try await commit(host, review)
        XCTAssertFalse(result.success); XCTAssertTrue(result.output.contains("before commit"))
        XCTAssertEqual(try text("source"), "original"); XCTAssertFalse(exists("target"))
        XCTAssertEqual(try text(try record() + "/original"), "original")
    }
    func testMoveAfterCommitInterruptionRetainsCompleteDestinationAndBackup() async throws {
        try write("source", "original")
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, mutationCheckpoint: { boundary in
            if case .afterCommit = boundary { throw CancellationError() }
        })
        let review = try await host.prepareMutation(call(host, "source", to: "target"))
        let result = try await commit(host, review)
        XCTAssertFalse(result.success); XCTAssertTrue(result.output.contains("may have changed"))
        XCTAssertFalse(result.output.contains("No project path was created or moved"))
        XCTAssertFalse(exists("source")); XCTAssertEqual(try text("target"), "original")
        XCTAssertEqual(try text(try record() + "/original"), "original")
    }
    func testSourceRecreatedAfterMoveIsNeverRemovedByRollback() async throws {
        try write("source", "original")
        let fixture = root!
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, mutationCheckpoint: { boundary in
            if case .afterCommit = boundary { try Data("new work".utf8).write(to: fixture.appendingPathComponent("source")) }
        })
        let review = try await host.prepareMutation(call(host, "source", to: "target"))
        let result = try await commit(host, review)
        XCTAssertFalse(result.success); XCTAssertTrue(result.output.contains("may have changed"))
        XCTAssertEqual(try text("source"), "new work"); XCTAssertEqual(try text("target"), "original")
    }
    func testRevokedGrantOrFenceCannotCreateDirectoryOrMoveFile() async throws {
        try write("source", "original")
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let move = try await host.prepareMutation(call(host, "source", to: "target"))
        let fence = try NativeWorkspacePublicationFence(grantID: host.grantID); fence.revoke()
        let denied = await host.commitMutation(reviewID: move.id, authorization: fence)
        XCTAssertFalse(denied.success); XCTAssertEqual(try text("source"), "original"); XCTAssertFalse(exists("target"))
        let directory = try await host.prepareMutation(call(host, "new"))
        await host.revoke()
        let revoked = try await commit(host, directory)
        XCTAssertFalse(revoked.success); XCTAssertFalse(exists("new"))
    }
}
