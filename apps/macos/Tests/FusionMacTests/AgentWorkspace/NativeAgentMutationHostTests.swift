import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeAgentMutationHostTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/private/tmp/FusionAgentMutationTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    private func call(_ host: NativeAgentWorkspaceHost, path: String = "new.txt", text: String = "hello\n", old: String? = nil) -> NativeWorkspaceToolCall {
        .init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
              toolName: old == nil ? "createFile" : "replaceFile",
              arguments: .init(path: path, text: text, expectedHash: old.map(hash)))
    }
    private func hash(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    private func write(_ path: String, _ text: String) throws { try Data(text.utf8).write(to: root.appendingPathComponent(path)) }
    private func text(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
    private func commit(_ host: NativeAgentWorkspaceHost, _ review: NativeAgentMutationReview) async throws -> NativeWorkspaceToolResult {
        await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
    }
    private func failsPrepare(_ host: NativeAgentWorkspaceHost, _ call: NativeWorkspaceToolCall) async {
        do { _ = try await host.prepareMutation(call); XCTFail("Unexpected prepared mutation") } catch { }
    }

    func test74VThirtyThreeVerifiedEditsKeepPendingRecoveryEvidence() async throws {
        let interrupted = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, protectedPaths: .init(protectedRoots: []), mutationCheckpoint: { boundary in
            if case .beforeCommit = boundary { throw CancellationError() }
        })
        let pendingReview = try await interrupted.prepareMutation(call(interrupted, path: "pending.txt"))
        let pending = try await commit(interrupted, pendingReview)
        XCTAssertFalse(pending.success)
        let pendingPath = ".fusion-agent-recovery-" + pendingReview.id.uuidString.lowercased()
        try write("edited.txt", "version 0")
        for index in 1...33 {
            // Reopen to exercise normal admission across host lifetimes.
            let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, protectedPaths: .init(protectedRoots: []))
            let review = try await host.prepareMutation(call(host, path: "edited.txt",
                text: "version \(index)", old: "version \(index - 1)"))
            let result = try await commit(host, review)
            XCTAssertTrue(result.success, "Edit \(index): \(result.output)")
            guard result.success else { return }
            let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            let recovery = try XCTUnwrap(receipt["recoveryPath"] as? String)
            XCTAssertEqual(try text(recovery + "/original"), "version \(index - 1)")
        }
        XCTAssertEqual(try text("edited.txt"), "version 33")
        XCTAssertEqual(try text(pendingPath + "/proposed"), "hello\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(pendingPath + "/verified.json").path))
    }

    func test74VLegacySettledRecordFreesOneSlotWithoutTrustingMarkers() async throws {
        try write("edited.txt", "before")
        let first = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, protectedPaths: .init(protectedRoots: []))
        let review = try await first.prepareMutation(call(first, path: "edited.txt", text: "after", old: "before"))
        let result = try await commit(first, review)
        XCTAssertTrue(result.success, result.output)
        let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        let location = try XCTUnwrap(receipt["recoveryPath"] as? String)
        let legacy = ".fusion-agent-recovery-" + review.id.uuidString.lowercased()
        if location != legacy {
            try FileManager.default.moveItem(at: root.appendingPathComponent(location), to: root.appendingPathComponent(legacy))
        }
        for index in 0..<31 {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(".fusion-agent-recovery-pending-\(index)"), withIntermediateDirectories: false)
        }
        let reopened = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, protectedPaths: .init(protectedRoots: []))
        let next = try await reopened.prepareMutation(call(reopened, path: "edited.txt", text: "newest", old: "after"))
        let committed = try await commit(reopened, next)
        XCTAssertTrue(committed.success, committed.output)
        XCTAssertEqual(try text("edited.txt"), "newest")
        XCTAssertEqual(try text(".fusion-agent-recovery-archive/" + legacy + "/original"), "before")
        for index in 0..<31 {
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".fusion-agent-recovery-pending-\(index)").path))
        }
    }

    func test74VLegacyAdmissionFindsSettledRecordsAfterThirtyOneUnknownEntries() async throws {
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, protectedPaths: .init(protectedRoots: []))
        for index in 0..<2 {
            let path = "edited-\(index).txt"
            try write(path, "before")
            let review = try await host.prepareMutation(call(host, path: path, text: "after", old: "before"))
            let result = try await commit(host, review)
            XCTAssertTrue(result.success, result.output)
            let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            let location = try XCTUnwrap(receipt["recoveryPath"] as? String)
            let legacy = ".fusion-agent-recovery-" + review.id.uuidString.lowercased()
            if location != legacy { try FileManager.default.moveItem(at: root.appendingPathComponent(location), to: root.appendingPathComponent(legacy)) }
        }
        for index in 0..<31 {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(".fusion-agent-recovery-!pending-\(index)"), withIntermediateDirectories: false)
        }
        let next = try await host.prepareMutation(call(host, path: "edited-0.txt", text: "newest", old: "after"))
        let result = try await commit(host, next)
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try text("edited-0.txt"), "newest")
        for index in 0..<31 {
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".fusion-agent-recovery-!pending-\(index)").path))
        }
    }

    func test74VUnprovenLegacyRecordsDoNotManufactureCapacity() async throws {
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, protectedPaths: .init(protectedRoots: []))
        try write("edited.txt", "before")
        let review = try await host.prepareMutation(call(host, path: "edited.txt", text: "after", old: "before"))
        let result = try await commit(host, review)
        XCTAssertTrue(result.success, result.output)
        let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        let location = try XCTUnwrap(receipt["recoveryPath"] as? String)
        let legacy = ".fusion-agent-recovery-" + review.id.uuidString.lowercased()
        if location != legacy { try FileManager.default.moveItem(at: root.appendingPathComponent(location), to: root.appendingPathComponent(legacy)) }
        try FileManager.default.linkItem(at: root.appendingPathComponent(legacy + "/original"), to: root.appendingPathComponent("external-original-alias"))
        for _ in 0..<31 {
            let path = ".fusion-agent-recovery-" + UUID().uuidString.lowercased()
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: false)
            try write(path + "/verified.json", "{\"verified\":true}")
        }
        let next = try await host.prepareMutation(call(host, path: "edited.txt", text: "newest", old: "after"))
        let refused = try await commit(host, next)
        XCTAssertFalse(refused.success, refused.output)
        XCTAssertTrue(refused.output.contains("32 retained"))
        XCTAssertEqual(try text("edited.txt"), "after")
        XCTAssertEqual(try text(legacy + "/original"), "before")
    }

    func test74VArchivePreflightRefusesUnsafeLocationsAndAcceptsOwner0755() async throws {
        for kind in ["file", "symlink", "unsafe-mode", "owner-0755"] {
            let project = root.appendingPathComponent(kind)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
            let archive = project.appendingPathComponent(".fusion-agent-recovery-archive")
            if kind == "file" {
                try Data("unrelated fixture".utf8).write(to: archive)
            } else if kind == "symlink" {
                let target = project.appendingPathComponent("ordinary-folder")
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
                try FileManager.default.createSymbolicLink(at: archive, withDestinationURL: target)
            } else {
                try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: false)
                XCTAssertEqual(chmod(archive.path, kind == "unsafe-mode" ? 0o777 : 0o755), 0)
            }
            let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, protectedPaths: .init(protectedRoots: []))
            for tool in ["createFile", "createDirectory"] {
                let path = tool == "createFile" ? "new.txt" : "new-folder"
                let request = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
                    toolName: tool, arguments: .init(path: path, text: tool == "createFile" ? "new contents" : nil))
                let review = try await host.prepareMutation(request)
                let result = try await commit(host, review)
                XCTAssertEqual(result.success, kind == "owner-0755", result.output)
                XCTAssertEqual(FileManager.default.fileExists(atPath: project.appendingPathComponent(path).path), kind == "owner-0755")
            }
            if kind == "owner-0755" {
                var metadata = stat()
                XCTAssertEqual(lstat(archive.path, &metadata), 0)
                XCTAssertEqual(metadata.st_mode & 0o777, 0o755)
            }
        }
    }

    func test74VFullTypedToolsRefuseRecoveryNamespaces() async throws {
        let recovery = ".fusion-agent-recovery-fixture"
        try FileManager.default.createDirectory(at: root.appendingPathComponent(recovery), withIntermediateDirectories: false)
        try write(recovery + "/original", "synthetic recovery")
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, protectedPaths: .init(protectedRoots: []))
        for path in [recovery + "/original", root.appendingPathComponent(recovery + "/original").path] {
            let read = await host.execute(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
                toolName: "readFile", arguments: .init(path: path)), allowOutsidePaths: true)
            XCTAssertFalse(read.success, read.output)
            do {
                _ = try await host.prepareMutation(call(host, path: path, text: "changed", old: "synthetic recovery"),
                    allowOutsidePaths: true)
                XCTFail("Full typed tools admitted recovery mutation")
            } catch { }
        }
        XCTAssertEqual(try text(recovery + "/original"), "synthetic recovery")
    }

    func testReviewedCreateCheckpointsAbsenceBeforeNativePublication() async throws {
        let ledger = root.deletingLastPathComponent().appendingPathComponent("FusionCheckpointLedger-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: ledger) }
        let store = NativeProjectCheckpointStore(rootURL: ledger)
        let profile = LocalProfileID()
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, mutationCheckpoint: { boundary in
            if case .beforeCommit = boundary {
                let privateFiles = try FileManager.default.contentsOfDirectory(atPath: ledger.path)
                guard privateFiles.contains(where: { UUID(uuidString: $0) != nil }) else {
                    throw NativeAgentMutationFailure.unavailable
                }
            }
        })
        let review = try await host.prepareMutation(call(host))
        let key = NativeProjectCheckpointStore.ProjectKey(profileID: profile, rootIdentity: host.rootIdentity)
        let result = await host.commitMutationWithSettlement(reviewID: review.id, authorization: try .init(grantID: host.grantID),
            checkpointStore: store, profileID: profile, chatID: "fixture-chat", turnID: "fixture-turn")
        XCTAssertTrue(result.toolResult.success, result.toolResult.output)
        let items = try await store.list(project: key)
        let saved = try await store.load(id: XCTUnwrap(items.first?.id), project: key)
        XCTAssertEqual(saved.chatID, "fixture-chat")
        XCTAssertEqual(saved.turnID, "fixture-turn")
        XCTAssertEqual(saved.files.count, 1)
        XCTAssertNil(saved.files.first?.before.data)
        XCTAssertEqual(saved.files.first?.expectedAfter?.data, Data("hello\n".utf8))
        XCTAssertEqual(saved.files.first?.expectedAfter?.mode, 0o600)
    }

    func testSelectedHunkCheckpointUsesOnlyTheApprovedText() async throws {
        let original = "one\nunchanged\nthree\n"
        let proposal = "first\nunchanged\nthird\n"
        try write("review.txt", original)
        let ledger = root.deletingLastPathComponent().appendingPathComponent("FusionHunkLedger-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: ledger) }
        let store = NativeProjectCheckpointStore(rootURL: ledger)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let profile = LocalProfileID()
        let request = call(host, path: "review.txt", text: proposal, old: original)
        let review = try await host.prepareMutation(request)
        let optionalPlan = try await host.mutationHunkPlan(reviewID: review.id)
        let plan = try XCTUnwrap(optionalPlan)
        XCTAssertEqual(plan.hunks.count, 2)
        let selected = try await host.selectMutationHunks(reviewID: review.id, call: request, hunkIDs: [0])
        let result = await host.commitMutationWithSettlement(reviewID: selected.id, authorization: try .init(grantID: host.grantID),
            checkpointStore: store, profileID: profile)
        XCTAssertTrue(result.toolResult.success, result.toolResult.output)
        let key = NativeProjectCheckpointStore.ProjectKey(profileID: profile, rootIdentity: host.rootIdentity)
        let list = try await store.list(project: key)
        let checkpoint = try await store.load(id: XCTUnwrap(list.first?.id), project: key)
        XCTAssertEqual(checkpoint.files.first?.before.data, Data(original.utf8))
        XCTAssertEqual(checkpoint.files.first?.expectedAfter?.data, Data("first\nunchanged\nthree\n".utf8))
        XCTAssertEqual(try text("review.txt"), "first\nunchanged\nthree\n")
    }

    func testUnwritableCheckpointRefusesReviewedPublication() async throws {
        try write("unsafe-ledger", "fixture")
        let store = NativeProjectCheckpointStore(rootURL: root.appendingPathComponent("unsafe-ledger"))
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let review = try await host.prepareMutation(call(host))
        let committed = await host.commitMutationWithSettlement(reviewID: review.id, authorization: try .init(grantID: host.grantID),
            checkpointStore: store, profileID: LocalProfileID())
        XCTAssertFalse(committed.toolResult.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("new.txt").path))
    }

    func testReadGrantCannotPrepareOrExecuteWrites() async throws {
        let host = try NativeAgentWorkspaceHost(rootURL: root)
        await failsPrepare(host, call(host))
        let result = await host.execute(call(host))
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("new.txt").path))
    }
    func testReviewMakesNoDiskChangesAndCreateWritesExactCompleteUTF8Once() async throws {
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let bytes = "héllo 🌍\n\n"
        let review = try await host.prepareMutation(call(host, text: bytes))
        XCTAssertNil(review.oldText); XCTAssertNil(review.sourceIdentity)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        let result = try await commit(host, review)
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try text("new.txt"), bytes)
        XCTAssertTrue(result.output.contains(hash(bytes)))
        let replay = try await commit(host, review)
        XCTAssertFalse(replay.success)
    }
    func testReplacePreservesOriginalAndExecutablePermissions() async throws {
        try write("script.sh", "old\n")
        XCTAssertEqual(chmod(root.appendingPathComponent("script.sh").path, 0o755), 0)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let review = try await host.prepareMutation(call(host, path: "script.sh", text: "new\n", old: "old\n"))
        XCTAssertEqual(review.oldText, "old\n"); XCTAssertNotNil(review.sourceIdentity)
        let result = try await commit(host, review)
        XCTAssertTrue(result.success, result.output)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        let recovery = try XCTUnwrap(object["recoveryPath"] as? String)
        XCTAssertEqual(try text(recovery + "/original"), "old\n")
        XCTAssertEqual(try text(recovery + "/proposed"), "old\n")
        XCTAssertEqual(try text("script.sh"), "new\n")
        var metadata = stat(); XCTAssertEqual(stat(root.appendingPathComponent("script.sh").path, &metadata), 0)
        XCTAssertEqual(metadata.st_mode & 0o777, 0o755)
    }
    func testCollisionAndChangedHashNeverClobber() async throws {
        try write("new.txt", "existing")
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        await failsPrepare(host, call(host))
        await failsPrepare(host, call(host, old: "wrong"))
        let review = try await host.prepareMutation(call(host, old: "existing"))
        try write("new.txt", "external change")
        let result = try await commit(host, review)
        XCTAssertFalse(result.success); XCTAssertEqual(try text("new.txt"), "external change")
    }
    func testRejectsSymlinksHardlinksSpecialFilesAndOversizeText() async throws {
        try write("original", "old")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("original"))
        XCTAssertEqual(link(root.appendingPathComponent("original").path, root.appendingPathComponent("hardlink").path), 0)
        XCTAssertEqual(mkfifo(root.appendingPathComponent("fifo").path, 0o600), 0)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        for path in ["link", "hardlink", "fifo"] { await failsPrepare(host, call(host, path: path, old: "old")) }
        await failsPrepare(host, call(host, text: String(repeating: "x", count: NativeWorkspaceToolLimits.maximumTextBytes + 1)))
        await failsPrepare(host, call(host, path: "../escape"))
    }
    func testExtendedAttributesAreRejectedInsteadOfSilentlyLost() async throws {
        try write("new.txt", "old")
        let target = root.appendingPathComponent("new.txt").path
        let result = "metadata".withCString { value in setxattr(target, "com.fusion.test", value, 8, 0, 0) }
        XCTAssertEqual(result, 0)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        await failsPrepare(host, call(host, old: "old"))
        XCTAssertEqual(try text("new.txt"), "old")
    }
    func testParentReplacementAfterReviewNeverCreatesInReplacementDirectory() async throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("nested"), withIntermediateDirectories: false)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let review = try await host.prepareMutation(call(host, path: "nested/new.txt"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("nested"), to: root.appendingPathComponent("moved"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("nested"), withIntermediateDirectories: false)
        let result = try await commit(host, review)
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("nested/new.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("moved/new.txt").path))
    }
    func testRevokedFenceAndRejectedReviewCannotWrite() async throws {
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let review = try await host.prepareMutation(call(host))
        let fence = try NativeWorkspacePublicationFence(grantID: host.grantID); fence.revoke()
        let result = await host.commitMutation(reviewID: review.id, authorization: fence)
        XCTAssertFalse(result.success)
        let second = try await host.prepareMutation(call(host))
        await host.cancelPendingMutation(reviewID: second.id)
        let rejected = try await commit(host, second)
        XCTAssertFalse(rejected.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("new.txt").path))
    }
    func testCancellationBeforeCommitRetainsRecoveryWithoutWritingDestination() async throws {
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, mutationCheckpoint: { boundary in
            if case .beforeCommit = boundary { throw CancellationError() }
        })
        let review = try await host.prepareMutation(call(host))
        let result = try await commit(host, review)
        XCTAssertFalse(result.success); XCTAssertTrue(result.output.contains("before commit"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("new.txt").path))
        let recovery = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: root.path).first(where: { $0.hasPrefix(".fusion-agent-recovery-") && $0 != ".fusion-agent-recovery-lock" && $0 != ".fusion-agent-recovery-archive" }))
        XCTAssertEqual(try text(recovery + "/proposed"), "hello\n")
    }
    func testInterruptionAfterSwapPreservesOriginalAndReportsUncertain() async throws {
        try write("new.txt", "old")
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, mutationCheckpoint: { boundary in
            if case .afterCommit = boundary { throw CancellationError() }
        })
        let review = try await host.prepareMutation(call(host, old: "old"))
        let result = try await commit(host, review)
        XCTAssertFalse(result.success); XCTAssertTrue(result.output.contains("may have changed"))
        XCTAssertFalse(result.output.contains("No destination file was written"))
        XCTAssertEqual(try text("new.txt"), "hello\n")
        let recovery = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: root.path).first(where: { $0.hasPrefix(".fusion-agent-recovery-") && $0 != ".fusion-agent-recovery-lock" && $0 != ".fusion-agent-recovery-archive" }))
        XCTAssertEqual(try text(recovery + "/original"), "old")
        XCTAssertEqual(try text(recovery + "/proposed"), "old")
    }
    func testRecoveryNamespaceHiddenProtectedAndBoundedAcrossLaunches() async throws {
        for index in 0..<32 { try FileManager.default.createDirectory(at: root.appendingPathComponent(".fusion-agent-recovery-\(index)"), withIntermediateDirectories: false) }
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        await failsPrepare(host, call(host, path: ".FUSION-AGENT-RECOVERY-0/new"))
        let listing = await host.execute(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID, toolName: "listDirectory", arguments: .init(path: ".")))
        XCTAssertTrue(listing.success); XCTAssertFalse(listing.output.contains("fusion-agent-recovery"))
        let review = try await host.prepareMutation(call(host))
        let result = try await commit(host, review)
        XCTAssertFalse(result.success); XCTAssertTrue(result.output.contains("32 retained"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 33)
    }
}
