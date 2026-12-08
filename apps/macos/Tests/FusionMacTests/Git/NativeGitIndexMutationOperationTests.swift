import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

// Baseline adapter passes the selection to the old whole-file route so RED is
// an executed byte mismatch, not a missing-symbol compilation failure.
#if FUSION_HUNK_BASELINE
private struct NativeGitHunkSelection {
    let preview: NativeGitReadOperation.PreviewReceipt
    let ordinal: Int
    init(preview: NativeGitReadOperation.PreviewReceipt, ordinal: Int) throws {
        self.preview = preview; self.ordinal = ordinal
    }
}
#endif

@MainActor
final class NativeGitIndexMutationOperationTests: XCTestCase {
    typealias Operation = NativeGitIndexMutationOperation

    func testResolvingOneConflictRequiresSavedMarkerFreeFileAndStagesOnlyThatPath() async throws {
        let root = try disposablePath("FusionConflictFixture")
        let h = try Harness(rootURL: root); try await h.initialize(); defer { h.remove() }
        for name in ["selected.txt", "other.txt"] { try Data("base\n".utf8).write(to: h.git.repo.appendingPathComponent(name)) }
        _ = try await h.command(["add", "--", "selected.txt", "other.txt"])
        _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "-m", "base"])
        _ = try await h.command(["checkout", "-qb", "side"])
        for name in ["selected.txt", "other.txt"] { try Data("side\n".utf8).write(to: h.git.repo.appendingPathComponent(name)) }
        _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "-am", "side"])
        _ = try await h.command(["checkout", "-q", "main"])
        for name in ["selected.txt", "other.txt"] { try Data("main\n".utf8).write(to: h.git.repo.appendingPathComponent(name)) }
        _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "-am", "main"])
        _ = try? await h.command(["merge", "side"])
        let before = try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index"))
        let unresolved = try XCTUnwrap(h.store?.makeGitSession(paneID: h.pane, gitJournalRoot: h.journal))
        unresolved.refresh(); await unresolved.waitForRead()
        let row = NativeGitChangesPresentation.Row.ID(group: .conflicts, path: Data("selected.txt".utf8))
        XCTAssertTrue(unresolved.selectPreview(rowID: row))
        await unresolved.waitForRead()
        XCTAssertNil(unresolved.mutationSelection(rowID: row))
        unresolved.retire(); _ = await unresolved.drain()
        XCTAssertEqual(try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index")), before)
        try Data("resolved\n".utf8).write(to: h.git.repo.appendingPathComponent("selected.txt"))
        let preview = try await h.preview(path: "selected.txt", staged: false)
        let selected = try await h.operation(path: "selected.txt", action: .resolve, resolutionPreview: preview)
        assertCommitted(await selected.result())
        let staged = try await h.command(["show", ":selected.txt"])
        XCTAssertEqual(staged, Data("resolved\n".utf8))
        let status = try GitStatusParser.parse(try await h.command(["status", "--porcelain=v2", "-z", "--branch"]))
        XCTAssertEqual(status.entries.first { $0.path.bytes == Data("other.txt".utf8) }?.kind, .unmerged)
        XCTAssertNotEqual(status.entries.first { $0.path.bytes == Data("selected.txt".utf8) }?.kind, .unmerged)
        XCTAssertNotNil(try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index")).range(of: Data("REUC".utf8)))
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testSelectedHunkStagesOnlyOneOfTwoAndReversesOnlySelectedStagedHunk() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        let original = (1...30).map { "line \($0)\n" }.joined()
        let changed = original.replacingOccurrences(of: "line 2\n", with: "first change\n")
            .replacingOccurrences(of: "line 28\n", with: "last change\n")
        let path = "-selected\tline\n.txt"
        let file = h.git.repo.appendingPathComponent(path)
        try Data(original.utf8).write(to: file)
        _ = try await h.command(["add", "--", path])
        _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "-m", "baseline"])
        try Data(changed.utf8).write(to: file)
        let preview = try await h.preview(path: path, staged: false)
        let selected = try NativeGitHunkSelection(preview: preview, ordinal: 1)
        let stage = try await h.operation(path: path, action: .stage, hunk: selected)
        assertCommitted(await stage.result())
        let staged = try await h.command(["show", ":" + path])
        XCTAssertEqual(staged, Data(original.replacingOccurrences(of: "line 28\n", with: "last change\n").utf8))
        _ = try await h.command(["add", "--", path])
        let stagedPreview = try await h.preview(path: path, staged: true)
        let reverse = try await h.operation(path: path, action: .unstage,
            hunk: NativeGitHunkSelection(preview: stagedPreview, ordinal: 0))
        assertCommitted(await reverse.result())
        let remaining = try await h.command(["show", ":" + path])
        XCTAssertEqual(remaining, staged)
        XCTAssertEqual(try Data(contentsOf: file), Data(changed.utf8))
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testHunkRejectsSameStatusChangedWorkingBytesBeforeMutation() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        let file = h.git.repo.appendingPathComponent("selected.txt")
        try Data("old\n".utf8).write(to: file)
        _ = try await h.command(["add", "--", "selected.txt"])
        _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "-m", "baseline"])
        try Data("preview\n".utf8).write(to: file)
        let preview = try await h.preview(path: "selected.txt", staged: false)
        let selected = try NativeGitHunkSelection(preview: preview, ordinal: 0)
        let before = try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index"))
        try Data("changed after preview\n".utf8).write(to: file)
        let stage = try await h.operation(path: "selected.txt", action: .stage, hunk: selected)
        let result = await stage.result()
        XCTAssertEqual(result.index, .notCommitted)
        XCTAssertEqual(result.failure, .repositoryChanged)
        XCTAssertEqual(try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index")), before)
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

#if !FUSION_HUNK_BASELINE
    func testHunkRejectsChangeDuringFinalValidationAndUnrelatedIndexChange() async throws {
        for changeIndex in [false, true] {
            let h = try Harness(); try await h.initialize(); defer { h.remove() }
            let file = h.git.repo.appendingPathComponent("selected.txt")
            try Data("old\n".utf8).write(to: file)
            _ = try await h.command(["add", "--", "selected.txt"])
            _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "-m", "baseline"])
            try Data("preview\n".utf8).write(to: file)
            let preview = try await h.preview(path: "selected.txt", staged: false)
            let selected = try NativeGitHunkSelection(preview: preview, ordinal: 0)
            if changeIndex {
                try Data("other\n".utf8).write(to: h.git.repo.appendingPathComponent("other.txt"))
                _ = try await h.command(["add", "--", "other.txt"])
            }
            let before = try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index"))
            let stage = try await h.operation(path: "selected.txt", action: .stage, hunk: selected,
                hooks: .init(checkpoint: { phase in
                    if !changeIndex && phase == .finalValidation {
                        try? Data("changed at final boundary\n".utf8).write(to: file)
                    }
                }))
            let result = await stage.result()
            XCTAssertEqual(result.index, .notCommitted)
            XCTAssertEqual(result.failure, .repositoryChanged)
            XCTAssertEqual(try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index")), before)
            await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }
#endif

    func testRecoveryReviewRemainsInspectableButCannotStageAndRefreshInvalidatesSelection() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        let path = try await makeAgentRecovery(in: h.git.repo)
        let before = try Data(contentsOf: h.git.repo.appendingPathComponent(path))
        try Data("user-owned\n".utf8).write(to: h.git.repo.appendingPathComponent(".fusion-agent-recovery-not-a-journal"))
        let session = try XCTUnwrap(h.store?.makeGitSession(paneID: h.pane, gitJournalRoot: h.journal))
        session.refresh(); await session.waitForRead()
        let recoveryPath = Data(path.utf8)
        XCTAssertFalse(try XCTUnwrap(session.receipt).status.entries.contains { $0.path.bytes == recoveryPath },
                       "Fusion recovery directories are ignored by default")
        // Git Changes must still protect recognized metadata if an explicit project rule surfaces it.
        let directory = try XCTUnwrap(path.split(separator: "/").first)
        try Data("!/\(directory)/\n".utf8).write(to: h.git.repo.appendingPathComponent(".gitignore"),
                                                  options: .withoutOverwriting)
        session.refresh(); await session.waitForRead()
        XCTAssertTrue(try XCTUnwrap(session.receipt).recognizedRecoveryPaths.contains(recoveryPath))
        let metadataRow = NativeGitChangesPresentation.Row.ID(group: .recoveryMetadata, path: recoveryPath)
        XCTAssertNil(session.mutationSelection(rowID: metadataRow))
        XCTAssertTrue(session.selectPreview(rowID: metadataRow))
        await session.waitForRead()
        XCTAssertEqual(session.previewPhase, .ready)
        let userRow = NativeGitChangesPresentation.Row.ID(group: .untracked,
            path: Data(".fusion-agent-recovery-not-a-journal".utf8))
        let oldSelection = try XCTUnwrap(session.mutationSelection(rowID: userRow))
        session.refresh(); await session.waitForRead()
        XCTAssertNil(session.previewSelection)
        XCTAssertFalse(session.mutate(selection: oldSelection))
        let operation = try await h.operation(path: path, action: .stage)
        let refused = await operation.result()
        XCTAssertEqual(refused.index, .notCommitted)
        XCTAssertEqual(refused.failure, .recoveryMetadataProtected)
        XCTAssertNil(refused.blob)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.repo.appendingPathComponent(".git/index").path))
        let ordinary = try await h.operation(path: ".fusion-agent-recovery-not-a-journal", action: .stage)
        assertCommitted(await ordinary.result())
        XCTAssertEqual(try Data(contentsOf: h.git.repo.appendingPathComponent(path)), before)
        session.retire(); let drained = await session.drain(); XCTAssertTrue(drained)
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testAlreadyTrackedRecoveryFileRemainsExplicitlyActionable() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        let path = try await makeAgentRecovery(in: h.git.repo)
        // Seed a pre-existing tracked entry despite the automatic ignore rule.
        _ = try await h.command(["add", "-f", "--", path])
        let session = try XCTUnwrap(h.store?.makeGitSession(paneID: h.pane, gitJournalRoot: h.journal))
        session.refresh(); await session.waitForRead()
        XCTAssertFalse(try XCTUnwrap(session.receipt).recognizedRecoveryPaths.contains(Data(path.utf8)))
        let row = NativeGitChangesPresentation.Row.ID(group: .staged, path: Data(path.utf8))
        XCTAssertNotNil(session.mutationSelection(rowID: row))
        let before = try Data(contentsOf: h.git.repo.appendingPathComponent(path))
        let operation = try await h.operation(path: path, action: .unstage)
        assertCommitted(await operation.result())
        XCTAssertEqual(try Data(contentsOf: h.git.repo.appendingPathComponent(path)), before)
        session.retire(); let drained = await session.drain(); XCTAssertTrue(drained)
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    private func makeAgentRecovery(in root: URL) async throws -> String {
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "createFile", arguments: .init(path: "agent-created.txt", text: "new\n"))
        let review = try await host.prepareMutation(call)
        let result = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertTrue(result.success, result.output)
        await host.revoke()
        let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        return try XCTUnwrap(receipt["recoveryPath"] as? String) + "/intent.json"
    }

    func testProductionWindowSessionStagesAndUnstagesAndInvalidatesAnotherPane() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        let store = try XCTUnwrap(h.store), otherPane = UUID()
        await store.syncPanes([h.pane, otherPane])
        let file = h.git.repo.appendingPathComponent("session.txt"), saved = Data("saved from session\n".utf8)
        try saved.write(to: file)
        let session = try XCTUnwrap(store.makeGitSession(paneID: h.pane, gitJournalRoot: h.journal))
        let observer = try XCTUnwrap(store.makeGitSession(paneID: otherPane, gitJournalRoot: h.journal))
        session.refresh(); await session.waitForRead()
        observer.refresh(); await observer.waitForRead()
        _ = try XCTUnwrap(session.receipt, "Source session status: \(session.phase), failure: \(String(describing: session.failure))")
        let oldObserver = try XCTUnwrap(observer.receipt).operationID
        let untracked = NativeGitChangesPresentation.Row.ID(group: .untracked, path: Data("session.txt".utf8))
        XCTAssertTrue(session.canMutate(selection: session.mutationSelection(rowID: untracked)))
        XCTAssertTrue(session.mutate(selection: session.mutationSelection(rowID: untracked)))
        XCTAssertFalse(session.mutate(selection: session.mutationSelection(rowID: untracked)))
        await session.waitForMutation(); await session.waitForRead(); await observer.waitForRead()
        assertCommitted(try XCTUnwrap(session.mutationOutcome))
        let staged = try await h.command(["show", ":session.txt"])
        XCTAssertEqual(staged, saved)
        XCTAssertNil(observer.receipt)
        XCTAssertTrue(observer.isSettled, "Peer invalidation must not bypass window read admission")
        observer.refresh(); await observer.waitForRead()
        XCTAssertNotEqual(observer.receipt?.operationID, oldObserver)
        XCTAssertFalse(observer.canMutate(selection: observer.mutationSelection(rowID: untracked)))
        let stagedRow = NativeGitChangesPresentation.Row.ID(group: .staged, path: Data("session.txt".utf8))
        XCTAssertTrue(session.canMutate(selection: session.mutationSelection(rowID: stagedRow)))
        XCTAssertTrue(session.mutate(selection: session.mutationSelection(rowID: stagedRow)))
        await session.waitForMutation(); await session.waitForRead(); await observer.waitForRead()
        assertCommitted(try XCTUnwrap(session.mutationOutcome))
        let entries = try await h.command(["ls-files", "-z"])
        XCTAssertTrue(entries.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), saved)
        XCTAssertTrue(session.isSettled); XCTAssertTrue(observer.isSettled)
        session.retire(); observer.retire()
        let firstDrained = await session.drain(), secondDrained = await observer.drain()
        XCTAssertTrue(firstDrained); XCTAssertTrue(secondDrained)
        await h.close()
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testProductionServiceStagesSavedBinaryExecutableAndUnstagesUnbornWithoutChangingWorktree() async throws {
        let h = try Harness(); try await h.initialize()
        defer { h.remove() }
        let name = "-binary,tab\tline\n.bin", bytes = Data([0, 1, 255, 10])
        let file = h.git.repo.appendingPathComponent(name)
        try bytes.write(to: file); XCTAssertEqual(chmod(file.path, 0o755), 0)
        let stage = try await h.operation(path: name, action: .stage)
        let result = await stage.result()
        assertCommitted(result)
        XCTAssertFalse(result.needsInspection)
        let entries = try await h.command(["ls-files", "--stage", "-z"])
        XCTAssertTrue(entries.starts(with: Data("100755 ".utf8)))
        let actualOutput1 = try await h.command(["show", ":" + name])
        XCTAssertEqual(actualOutput1, bytes)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        let unstage = try await h.operation(path: name, action: .unstage)
        let removed = await unstage.result(); assertCommitted(removed)
        let actualOutput2 = try await h.command(["ls-files", "-z"])
        XCTAssertTrue(actualOutput2.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertTrue(stage.isSettled); XCTAssertTrue(unstage.isSettled)
        XCTAssertTrue(h.registry.reservations.isEmpty)
        await h.close()
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testExistingHeadPartialStagingPreservesOtherEntryAndUnstageRestoresCapturedHead() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        try Data("head\n".utf8).write(to: h.git.repo.appendingPathComponent("selected.txt"))
        try Data("other\n".utf8).write(to: h.git.repo.appendingPathComponent("other.txt"))
        _ = try await h.command(["add", "--", "selected.txt", "other.txt"])
        _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "-m", "baseline"])
        let before = try await h.command(["ls-files", "--stage", "--", "other.txt"])
        let saved = Data("saved second\n".utf8)
        try saved.write(to: h.git.repo.appendingPathComponent("selected.txt"))
        let stage = try await h.operation(path: "selected.txt", action: .stage)
        assertCommitted(await stage.result())
        let actualOutput3 = try await h.command(["show", ":selected.txt"])
        XCTAssertEqual(actualOutput3, saved)
        let actualOutput4 = try await h.command(["ls-files", "--stage", "--", "other.txt"])
        XCTAssertEqual(actualOutput4, before)
        let unstage = try await h.operation(path: "selected.txt", action: .unstage)
        assertCommitted(await unstage.result())
        let actualOutput5 = try await h.command(["show", ":selected.txt"])
        XCTAssertEqual(actualOutput5, Data("head\n".utf8))
        XCTAssertEqual(try Data(contentsOf: h.git.repo.appendingPathComponent("selected.txt")), saved)
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testEmptyFileModeOnlyReuseDeletionAndRestoration() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        let file = h.git.repo.appendingPathComponent("empty.txt")
        try Data().write(to: file)
        let initial = try await h.operation(path: "empty.txt", action: .stage)
        assertCommitted(await initial.result())
        let emptyBlob = try await h.command(["show", ":empty.txt"]); XCTAssertTrue(emptyBlob.isEmpty)
        _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "-m", "empty baseline"])
        XCTAssertEqual(chmod(file.path, 0o755), 0)
        let mode = try await h.operation(path: "empty.txt", action: .stage)
        let changed = await mode.result(); assertCommitted(changed)
        XCTAssertEqual(changed.blob?.disposition, .reusedExisting)
        let staged = try await h.command(["ls-files", "--stage", "--", "empty.txt"])
        XCTAssertTrue(staged.starts(with: Data("100755 ".utf8)))
        try FileManager.default.removeItem(at: file)
        let deletion = try await h.operation(path: "empty.txt", action: .stage)
        assertCommitted(await deletion.result())
        let absent = try await h.command(["ls-files", "-z"]); XCTAssertTrue(absent.isEmpty)
        let restore = try await h.operation(path: "empty.txt", action: .unstage)
        assertCommitted(await restore.result())
        let restored = try await h.command(["show", ":empty.txt"]); XCTAssertTrue(restored.isEmpty)
        let restoredEntry = try await h.command(["ls-files", "--stage", "--", "empty.txt"])
        XCTAssertTrue(restoredEntry.starts(with: Data("100644 ".utf8)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "Unstage never recreates the working file")
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testCancellationBeforeStartBeforePublicationAndAfterPublicationPreservesTruthfulDisposition() async throws {
        for phase: Operation.Phase in [.notStarted, .preparingLock, .publishing, .finalizing] {
            let h = try Harness(); try await h.initialize(); defer { h.remove() }
            try Data("saved\n".utf8).write(to: h.git.repo.appendingPathComponent("saved.txt"))
            let box = OperationBox()
            let operation = try await h.operation(path: "saved.txt", action: .stage, hooks: .init(checkpoint: {
                if $0 == phase { box.cancel() }
            }))
            box.value = operation
            if phase == .notStarted { operation.cancel() }
            async let first = operation.result()
            async let second = operation.result()
            let values = await [first, second]
            XCTAssertEqual(values[0].index, values[1].index)
            if phase == .finalizing {
                assertCommitted(values[0]); XCTAssertNil(values[0].failure)
                let actualOutput6 = try await h.command(["show", ":saved.txt"])
                XCTAssertEqual(actualOutput6, Data("saved\n".utf8))
            } else {
                XCTAssertEqual(values[0].index, .notCommitted); XCTAssertEqual(values[0].failure, .cancelled)
                XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.repo.appendingPathComponent(".git/index").path))
            }
            XCTAssertTrue(operation.isSettled)
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.repo.appendingPathComponent(".git/index.lock").path))
            if phase == .preparingLock || phase == .publishing { XCTAssertNotNil(values[0].blob) }
            box.value = nil
            await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testForeignIndexLockRemainsAndNoIndexIsPublished() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        try Data("saved\n".utf8).write(to: h.git.repo.appendingPathComponent("saved.txt"))
        let foreign = h.git.repo.appendingPathComponent(".git/index.lock")
        let operation = try await h.operation(path: "saved.txt", action: .stage)
        try Data("foreign lock".utf8).write(to: foreign)
        let result = await operation.result()
        XCTAssertEqual(result.index, .notCommitted); XCTAssertEqual(result.failure, .indexLocked)
        XCTAssertEqual(try Data(contentsOf: foreign), Data("foreign lock".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.repo.appendingPathComponent(".git/index").path))
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testSavedFileOrExternalIndexChangeBeforePublicationIsPreserved() async throws {
        for replaceIndex in [false, true] {
            let h = try Harness(); try await h.initialize(); defer { h.remove() }
            let file = h.git.repo.appendingPathComponent("saved.txt"), index = h.git.repo.appendingPathComponent(".git/index")
            try Data("first\n".utf8).write(to: file)
            _ = try await h.command(["add", "--", "saved.txt"])
            let externalIndex = try Data(contentsOf: index)
            try Data("second\n".utf8).write(to: file)
            let originalIndex = try Data(contentsOf: index)
            let operation = try await h.operation(path: "saved.txt", action: .stage, hooks: .init(checkpoint: {
                if $0 == .finalValidation {
                    if replaceIndex { try! externalIndex.write(to: index, options: .atomic) }
                    else { try! Data("third\n".utf8).write(to: file) }
                }
            }))
            let result = await operation.result()
            XCTAssertEqual(result.index, .notCommitted); XCTAssertEqual(result.failure, .repositoryChanged)
            XCTAssertEqual(try Data(contentsOf: index), originalIndex)
            XCTAssertEqual(try Data(contentsOf: file), Data((replaceIndex ? "second\n" : "third\n").utf8))
            await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testAttributesRefuseBeforeJournalOrRepositoryWrites() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        try Data("raw\n".utf8).write(to: h.git.repo.appendingPathComponent("saved.txt"))
        try Data("*.txt text\n".utf8).write(to: h.git.repo.appendingPathComponent(".gitattributes"))
        let operation = try await h.operation(path: "saved.txt", action: .stage)
        let result = await operation.result()
        XCTAssertEqual(result.index, .notCommitted); XCTAssertEqual(result.failure, .unsupportedRepository)
        XCTAssertNil(result.blob)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.journal.path))
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testRemovedOrReplacedBlobAfterInstallationRefusesIndexPublication() async throws {
        for replace in [false, true] {
            let h = try Harness(); try await h.initialize(); defer { h.remove() }
            let bytes = Data("saved blob\n".utf8)
            try bytes.write(to: h.git.repo.appendingPathComponent("saved.txt"))
            let oid = Data(Insecure.SHA1.hash(data: Data("blob \(bytes.count)\0".utf8) + bytes))
            let hex = oid.map { String(format: "%02x", $0) }.joined()
            let object = h.git.repo.appendingPathComponent(".git/objects/" + hex.prefix(2) + "/" + hex.dropFirst(2))
            let operation = try await h.operation(path: "saved.txt", action: .stage, hooks: .init(checkpoint: {
                if $0 == .preparingLock {
                    if replace { try! Data("foreign corrupt object".utf8).write(to: object, options: .atomic) }
                    else { try! FileManager.default.removeItem(at: object) }
                }
            }))
            let result = await operation.result()
            XCTAssertEqual(result.index, .notCommitted); XCTAssertNotNil(result.failure)
            XCTAssertNotNil(result.blob, "Observed additive receipt survives later failure")
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.repo.appendingPathComponent(".git/index").path))
            if replace { XCTAssertEqual(try Data(contentsOf: object), Data("foreign corrupt object".utf8)) }
            await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testRevokedActionStopsNativeWorkBeforeBlobInstallationWithoutCancelCallback() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        try Data("saved\n".utf8).write(to: h.git.repo.appendingPathComponent("saved.txt"))
        let leaf = LeafBox()
        let operation = try await h.operation(path: "saved.txt", action: .stage, hooks: .init(checkpoint: {
            if $0 == .installingBlob { leaf.invalidate() }
        }))
        leaf.value = h.lastActionLiveness
        let result = await operation.result()
        XCTAssertEqual(result.index, .notCommitted); XCTAssertEqual(result.failure, .accessRevoked)
        XCTAssertNil(result.blob)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.repo.appendingPathComponent(".git/index").path))
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testHeldEOFKeepsServiceAndRegistryOwnedUntilActualDrain() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        try Data("saved\n".utf8).write(to: h.git.repo.appendingPathComponent("saved.txt"))
        let writer = HeldWriter(); defer { writer.close() }
        let operation = try await h.operation(path: "saved.txt", action: .stage,
            deadline: .now.advanced(by: .seconds(2)), hooks: .init(process: .init(observeWriterBeforeSpawn: {
                if $0 == .stdout { writer.adopt(dup($1)) }
            })))
        let first = await operation.result()
        XCTAssertEqual(first.index, .notCommitted); XCTAssertFalse(first.isSettled)
        XCTAssertEqual(h.registry.reservations.count, 1)
        let held = await operation.drain(); XCTAssertFalse(held)
        writer.close()
        let end = ContinuousClock.now.advanced(by: .seconds(3))
        while !operation.isSettled && ContinuousClock.now < end {
            _ = await operation.drain()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(operation.isSettled); XCTAssertTrue(h.registry.reservations.isEmpty)
        let same = await operation.result()
        XCTAssertEqual(same.index, first.index); XCTAssertEqual(same.isSettled, first.isSettled, "Shared original result is immutable")
        XCTAssertEqual(operation.latestOutcome?.isSettled, true)
        XCTAssertEqual(operation.latestOutcome?.index, first.index)
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

#if !FUSION_HUNK_BASELINE
    func testDiscardNamesExactlyOneFileAndRefusesAStalePreviewBeforeRestoringIndexBytes() async throws {
        let harness = try Harness()
        defer { harness.remove() }
        try await harness.initialize()
        let leaf = harness.git.repo.appendingPathComponent("reviewed-discard.txt")
        try Data("committed\n".utf8).write(to: leaf)
        _ = try await harness.command(["add", "--", "reviewed-discard.txt"])
        _ = try await harness.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                                       "commit", "-m", "Initial fixture"])
        let head = try await harness.command(["rev-parse", "HEAD"])
        try Data("staged\n".utf8).write(to: leaf)
        _ = try await harness.command(["add", "--", "reviewed-discard.txt"])
        let index = try Data(contentsOf: harness.git.repo.appendingPathComponent(".git/index"))
        try Data("unstaged\n".utf8).write(to: leaf)
        let session = try XCTUnwrap(harness.store?.makeGitSession(paneID: harness.pane, gitJournalRoot: harness.journal))
        session.refresh()
        await session.waitForRead()
        let row = NativeGitChangesPresentation.Row.ID(group: .unstaged, path: Data("reviewed-discard.txt".utf8))
        XCTAssertNil(session.discardMutationSelection(rowID: row), "No action before selecting and reading the file")
        XCTAssertTrue(session.selectPreview(rowID: row))
        await session.waitForRead()
        let action = try XCTUnwrap(session.discardMutationSelection(rowID: row))
        let confirmation = NativeGitDiscardConfirmation(selection: action, displayPath: "reviewed-discard.txt")
        XCTAssertTrue(confirmation.message.contains("“reviewed-discard.txt”"))
        XCTAssertTrue(confirmation.message.contains("Staged and committed work will stay unchanged"))
        XCTAssertEqual(try Data(contentsOf: leaf), Data("unstaged\n".utf8))

        try Data("newer unstaged\n".utf8).write(to: leaf)
        XCTAssertTrue(session.mutate(selection: confirmation.selection))
        await session.waitForMutation()
        XCTAssertEqual(session.mutationOutcome?.failure, .repositoryChanged)
        XCTAssertEqual(try Data(contentsOf: leaf), Data("newer unstaged\n".utf8))
        await session.waitForRead()
        XCTAssertTrue(session.selectPreview(rowID: row))
        await session.waitForRead()
        XCTAssertTrue(session.mutate(selection: try XCTUnwrap(session.discardMutationSelection(rowID: row))))
        await session.waitForMutation()
        XCTAssertEqual(session.mutationOutcome?.discarded, true)
        XCTAssertEqual(try Data(contentsOf: leaf), Data("staged\n".utf8))
        XCTAssertEqual(try Data(contentsOf: harness.git.repo.appendingPathComponent(".git/index")), index)
        let finalHead = try await harness.command(["rev-parse", "HEAD"])
        XCTAssertEqual(finalHead, head)
        session.retire()
        _ = await session.drain()
        await harness.close()
    }
#endif

    private final class LeafBox: @unchecked Sendable {
        private let lock = NSLock(); private var held: ProjectRepositoryIndexLiveness?
        var value: ProjectRepositoryIndexLiveness? { get { lock.withLock { held } } set { lock.withLock { held = newValue } } }
        func invalidate() { value?.invalidateAndWait() }
    }
    private final class HeldWriter: @unchecked Sendable {
        private let lock = NSLock(); private var fd: Int32 = -1
        func adopt(_ value: Int32) { lock.withLock { precondition(fd == -1); fd = value } }
        func close() { lock.withLock { if fd >= 0 { Darwin.close(fd); fd = -1 } } }
    }

    private func assertCommitted(_ value: Operation.Outcome, file: StaticString = #filePath, line: UInt = #line) {
        guard case .committed = value.index else { return XCTFail("Expected committed, got \(value.index), \(String(describing: value.failure))", file: file, line: line) }
        XCTAssertNil(value.failure, file: file, line: line); XCTAssertTrue(value.isSettled, file: file, line: line)
    }
    private final class OperationBox: @unchecked Sendable {
        private let lock = NSLock(); private var held: Operation?
        var value: Operation? { get { lock.withLock { held } } set { lock.withLock { held = newValue } } }
        func cancel() { value?.cancel() }
    }
    private final class Bookmarks: SecurityScopedBookmarking, @unchecked Sendable {
        func start(_ url: URL) -> Bool { true }
        func stop(_ url: URL) {}
        func createReadWrite(_ url: URL) throws -> Data { try createReadOnly(url) }
        func createReadOnly(_ url: URL) -> Data { Data([1]) }
        func resolve(_ data: Data) throws -> ProjectBookmarkResolution { throw ProjectError.rootContinuityUnproven }
    }
    private struct Scoping: ProjectRepositoryIndexSecurityScoping {
        func start(_ url: URL, permit: ProjectRepositoryIndexAccessPermit) -> Bool { true }
        func stop(_ url: URL) {}
    }
    @MainActor private final class Harness {
        let git: GitSandboxFixture
        let budget = ProjectResourceBudget(), registry = NativeGitRepositoryWriterRegistry()
        let service: ProjectAccessService
        let journal: URL
        var store: ProjectWindowStore?
        let pane = UUID()
        var tool: NativeGitToolLocator.Tool?
        var operations: [Operation] = []
        var lastActionLiveness: ProjectRepositoryIndexLiveness?
        init(rootURL: URL? = nil) throws {
            git = try GitSandboxFixture(rootURL: rootURL)
            journal = git.repo.deletingLastPathComponent().appendingPathComponent("journal-" + UUID().uuidString)
            service = ProjectAccessService(storage: ProjectGrantStorage(rootURL: git.repo.deletingLastPathComponent().appendingPathComponent("metadata-" + UUID().uuidString), budget: budget),
                bookmarks: Bookmarks(), budget: budget, indexSecurityScoping: Scoping(), profileID: LocalProfileID())
        }
        func initialize() async throws {
            tool = try await git.locate()
            _ = try await command(["init", "--initial-branch=main"])
            let store = ProjectWindowStore(access: service, reader: LocalDirectoryReader(budget: budget), budget: budget)
            self.store = store
            await store.syncPanes([pane])
            let request = try XCTUnwrap(store.chooseFolder())
            store.pickerCompleted(.success([git.repo]), request: request)
            store.rememberAccess = false; store.confirmConsent()
            await store.waitForOpening()
            XCTAssertNotNil(store.selection)
        }
        func command(_ arguments: [String]) async throws -> Data {
            let capture = try await git.run(try XCTUnwrap(tool).executable, ["-C", git.repo.path] + arguments)
            guard git.isComplete(capture) else { throw CocoaError(.fileReadUnknown) }
            return capture.stdout
        }
        func preview(path: String, staged: Bool) async throws -> NativeGitReadOperation.PreviewReceipt {
            let session = try XCTUnwrap(store?.makeGitSession(paneID: pane, gitJournalRoot: journal))
            session.refresh(); await session.waitForRead()
            let entry = try XCTUnwrap(session.receipt?.status.entries.first { $0.path.bytes == Data(path.utf8) })
            XCTAssertTrue(session.selectPreview(rowID: .init(group: entry.kind == .unmerged ? .conflicts : staged ? .staged : .unstaged,
                                                              path: Data(path.utf8))))
            await session.waitForRead()
            let receipt = try XCTUnwrap(session.preview)
            session.retire(); _ = await session.drain()
            return receipt
        }
        func operation(path: String, action: NativeGitIndexMutationIntent.Action,
                       hunk: NativeGitHunkSelection? = nil,
                       resolutionPreview: NativeGitReadOperation.PreviewReceipt? = nil,
                       deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(15)),
                       hooks: Operation.TestHooks = .init()) async throws -> Operation {
            let status = try GitStatusParser.parse(try await command(["status", "--porcelain=v2", "-z", "--branch", "--ahead-behind", "--untracked-files=all", "--no-renames"]))
            let entry = try XCTUnwrap(status.entries.first { $0.path.bytes == Data(path.utf8) })
            let store = try XCTUnwrap(store), selection = try XCTUnwrap(store.selection)
            let scope: NativeGitPreviewScope = action == .unstage ? .staged : entry.kind == .untracked ? .untracked : .workingTree
            let anchor = hunk?.preview.anchor ?? resolutionPreview?.anchor ?? NativeGitPreviewSelection(statusOperationID: UUID(), statusGeneration: UUID(), sessionID: UUID(), paneID: pane,
                project: selection, entry: entry, head: status.head, branch: status.branch, scope: scope)
            let intent = try NativeGitIndexMutationIntent(action: action, rawPath: entry.path.bytes,
                statusOperationID: anchor.statusOperationID, statusGeneration: anchor.statusGeneration, sessionID: anchor.sessionID,
                resolutionPreview: resolutionPreview)
            let actionScope = try XCTUnwrap(ProjectRepositoryIndexActionScope.request(in: store, paneID: pane, intent: intent) { true })
            let authorization = try actionScope.authorizeOperation()
            lastActionLiveness = authorization.actionLiveness
#if FUSION_HUNK_BASELINE
            let operation = Operation(authorization: authorization, actionScope: actionScope, anchor: anchor,
                service: service, journalRoot: journal, registry: registry, deadline: deadline, budget: budget, hooksForTesting: hooks)
#else
            let operation = Operation(authorization: authorization, actionScope: actionScope, anchor: anchor,
                service: service, journalRoot: journal, registry: registry, deadline: deadline, budget: budget, hooksForTesting: hooks, hunk: hunk)
#endif
            operations.append(operation); return operation
        }
        func close() async { await store?.close() }
        func remove() { if operations.allSatisfy(\.isSettled) { git.removeIfSettled() } }
    }
}
