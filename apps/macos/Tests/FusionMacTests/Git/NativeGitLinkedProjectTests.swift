import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeGitLinkedProjectTests: XCTestCase {
    func testOrdinaryLinkedWorktreeOpenedAsProjectReadsItsOwnStatusAndDiff() async throws {
        let git = try GitSandboxFixture()
        defer { git.removeIfSettled() }
        let tool = try await git.locate()
        _ = try await git.git(tool, ["init", "--quiet", "-b", "main", git.repo.path])
        try Data("main\n".utf8).write(to: git.repo.appendingPathComponent("tracked.txt"))
        _ = try await git.git(tool, ["add", "--", "tracked.txt"])
        _ = try await git.git(tool, ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                                     "-c", "commit.gpgsign=false", "commit", "--quiet", "-m", "Baseline"])
        let linked = git.root.appendingPathComponent("linked", isDirectory: true)
        _ = try await git.git(tool, ["worktree", "add", "--quiet", "-b", "topic", linked.path])
        let mainHEAD = try await git.git(tool, ["rev-parse", "HEAD"])
        let mainIndex = try Data(contentsOf: git.repo.appendingPathComponent(".git/index"))
        try Data("linked edit\n".utf8).write(to: linked.appendingPathComponent("tracked.txt"))
        try Data("fixture-ignored\n".utf8).write(to: git.repo.appendingPathComponent(".git/info/exclude"))
        try Data("ignored fixture\n".utf8).write(to: linked.appendingPathComponent("fixture-ignored"))

        let budget = ProjectResourceBudget()
        let service = ProjectAccessService(
            storage: ProjectGrantStorage(rootURL: git.root.appendingPathComponent("metadata"), budget: budget),
            bookmarks: Bookmarks(), budget: budget, indexSecurityScoping: Scoping(), profileID: LocalProfileID())
        let store = ProjectWindowStore(access: service, reader: LocalDirectoryReader(budget: budget), budget: budget)
        let pane = UUID()
        await store.syncPanes([pane])
        let picker = try XCTUnwrap(store.chooseFolder())
        store.pickerCompleted(.success([linked]), request: picker)
        store.rememberAccess = false
        store.confirmConsent()
        await store.waitForOpening()
        let selection = try XCTUnwrap(store.selection)
        let unboundScope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: store, paneID: pane))
        let unboundRead = NativeGitReadOperation(
            lease: try await service.repositoryReadLease(authorization: unboundScope.authorizeOperation()),
            budget: budget)
        guard case .failed(.linkedWorktreeGitfile) = await unboundRead.result() else {
            await store.close()
            return XCTFail("Linked project read must require its explicit primary binding")
        }
        XCTAssertTrue(unboundRead.isSettled)
        XCTAssertTrue(store.authorizeLinkedGitPrimary(git.root, selection: selection))
        XCTAssertFalse(unboundScope.isCurrent)
        let wrong = try XCTUnwrap(ProjectRepositoryReadScope.request(in: store, paneID: pane))
        let wronglyBound = NativeGitReadOperation(
            lease: try await service.repositoryReadLease(authorization: wrong.authorizeOperation()),
            budget: budget, hooksForTesting: .init(unscopedLinkedFixture: true), linkedPrimaryURL: git.root)
        guard case .failed(.linkedWorktreeGitfile) = await wronglyBound.result() else {
            await store.close()
            return XCTFail("Linked project must refuse a different primary checkout")
        }
        XCTAssertTrue(store.authorizeLinkedGitPrimary(git.repo, selection: selection))
        XCTAssertFalse(wrong.isCurrent)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: store, paneID: pane))

        let statusOperation = NativeGitReadOperation(
            lease: try await service.repositoryReadLease(authorization: scope.authorizeOperation()),
            budget: budget, hooksForTesting: .init(unscopedLinkedFixture: true), linkedPrimaryURL: git.repo)
        let linkedStatus = await statusOperation.result()
        guard case .ready(let status) = linkedStatus else {
            await store.close()
            if case .failed(let reason) = linkedStatus { return XCTFail("Linked project status failed: \(reason)") }
            return XCTFail("Linked project must publish its own Git status")
        }
        XCTAssertTrue(statusOperation.isSettled)
        XCTAssertEqual(status.selection, selection)
        XCTAssertEqual(status.status.branch, Data("topic".utf8))
        XCTAssertEqual(status.status.entries.count, 1)
        let entry = try XCTUnwrap(status.status.entries.first { $0.path.bytes == Data("tracked.txt".utf8) })
        XCTAssertEqual(entry.worktreeStatus, Character("M").asciiValue)
        let anchor = NativeGitPreviewSelection(statusOperationID: status.operationID,
            statusGeneration: status.generation, sessionID: UUID(), paneID: pane,
            project: status.selection, entry: entry, head: status.status.head,
            branch: status.status.branch, scope: .workingTree)
        let previewOperation = NativeGitReadOperation(
            lease: try await service.repositoryReadLease(authorization: scope.authorizeOperation()),
            request: .selectedFile(anchor), budget: budget,
            hooksForTesting: .init(unscopedLinkedFixture: true), linkedPrimaryURL: git.repo)
        guard case .previewReady(let preview) = await previewOperation.result(),
              case .text(let diff) = preview.payload else {
            await store.close()
            return XCTFail("Linked project must publish its selected-file diff")
        }
        XCTAssertTrue(previewOperation.isSettled)
        XCTAssertEqual(preview.selection, selection)
        XCTAssertNotNil(diff.rawBytes.range(of: Data("-main\n".utf8)))
        XCTAssertNotNil(diff.rawBytes.range(of: Data("+linked edit\n".utf8)))
        let gitfile = try String(contentsOf: linked.appendingPathComponent(".git"), encoding: .utf8)
        XCTAssertTrue(gitfile.hasPrefix("gitdir: "))
        let linkedAdmin = URL(fileURLWithPath: String(gitfile.dropFirst(8).dropLast()))
        let linkedIndexURL = linkedAdmin.appendingPathComponent("index")
        let linkedIndexBeforeStage = try Data(contentsOf: linkedIndexURL)
        let linkedBranchURL = git.repo.appendingPathComponent(".git/refs/heads/topic")
        let linkedHEADBeforeCommit = try Data(contentsOf: linkedBranchURL)
        let registry = NativeGitRepositoryWriterRegistry()
        let linkedStage = try await stage(preview: preview, hunk: NativeGitHunkSelection(preview: preview, ordinal: 0),
            store: store, pane: pane, service: service, budget: budget, registry: registry,
            journalRoot: git.root.appendingPathComponent("linked-journal"))
        assertCommitted(linkedStage)
        let linkedIndexAfterStage = try Data(contentsOf: linkedIndexURL)
        XCTAssertNotEqual(linkedIndexAfterStage, linkedIndexBeforeStage)
        XCTAssertEqual(try Data(contentsOf: linkedBranchURL), linkedHEADBeforeCommit)
        XCTAssertEqual(try Data(contentsOf: git.repo.appendingPathComponent(".git/index")), mainIndex)

        try Data("[user]\nname = Fixture\nemail = fixture@example.invalid\n".utf8)
            .write(to: git.home.appendingPathComponent(".gitconfig"))
        let preCommit = git.repo.appendingPathComponent(".git/hooks/pre-commit")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: preCommit)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: preCommit.path)
        let stagedStatus = try await readStatus(service: service, scope: scope, budget: budget, linkedPrimary: git.repo)
        let request = NativeGitCommitRequest(head: stagedStatus.status.head, branch: stagedStatus.status.branch,
            indexSHA256: Data(SHA256.hash(data: linkedIndexAfterStage)), message: "Linked fixture commit")
        let intent = NativeGitIndexMutationIntent(commit: request, statusOperationID: stagedStatus.operationID,
            statusGeneration: stagedStatus.generation, sessionID: UUID())
        let action = try XCTUnwrap(ProjectRepositoryIndexActionScope.request(in: store, paneID: pane,
            intent: intent, anchorIsCurrent: { true }))
        let commit = NativeGitCommitOperation(authorization: try action.authorizeOperation(), actionScope: action,
            service: service, registry: registry, budget: budget,
            hooksForTesting: .init(identityHome: git.home))
        let commitResult = await commit.result()
        XCTAssertNotNil(commitResult.commitHash, String(describing: commitResult.failure))
        XCTAssertNil(commitResult.failure)
        XCTAssertTrue(commitResult.isSettled)
        let linkedHEADAfterCommit = try Data(contentsOf: linkedBranchURL)
        XCTAssertNotEqual(linkedHEADAfterCommit, linkedHEADBeforeCommit)
        XCTAssertEqual(try Data(contentsOf: linkedIndexURL), linkedIndexAfterStage)

        let finalMainHEAD = try await git.git(tool, ["rev-parse", "HEAD"])
        XCTAssertEqual(finalMainHEAD.stdout, mainHEAD.stdout)
        XCTAssertEqual(try Data(contentsOf: git.repo.appendingPathComponent(".git/index")), mainIndex)
        let finalMainStatus = try await git.git(tool, ["status", "--porcelain=v1", "-z"])
        XCTAssertTrue(finalMainStatus.stdout.isEmpty)

        let mainService = ProjectAccessService(
            storage: ProjectGrantStorage(rootURL: git.root.appendingPathComponent("main-metadata"), budget: budget),
            bookmarks: Bookmarks(), budget: budget, indexSecurityScoping: Scoping(), profileID: LocalProfileID())
        let mainStore = ProjectWindowStore(access: mainService, reader: LocalDirectoryReader(budget: budget), budget: budget)
        let mainPane = UUID()
        await mainStore.syncPanes([mainPane])
        let mainPicker = try XCTUnwrap(mainStore.chooseFolder())
        mainStore.pickerCompleted(.success([git.repo]), request: mainPicker)
        mainStore.rememberAccess = false
        mainStore.confirmConsent()
        await mainStore.waitForOpening()
        let mainScope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: mainStore, paneID: mainPane))
        try Data("main edit\n".utf8).write(to: git.repo.appendingPathComponent("tracked.txt"))
        let mainStatus = try await readStatus(service: mainService, scope: mainScope, budget: budget)
        let mainEntry = try XCTUnwrap(mainStatus.status.entries.first { $0.path.bytes == Data("tracked.txt".utf8) })
        let mainAnchor = NativeGitPreviewSelection(statusOperationID: mainStatus.operationID,
            statusGeneration: mainStatus.generation, sessionID: UUID(), paneID: mainPane,
            project: mainStatus.selection, entry: mainEntry, head: mainStatus.status.head,
            branch: mainStatus.status.branch, scope: .workingTree)
        let mainPreviewOperation = NativeGitReadOperation(
            lease: try await mainService.repositoryReadLease(authorization: mainScope.authorizeOperation()),
            request: .selectedFile(mainAnchor), budget: budget)
        guard case .previewReady(let mainPreview) = await mainPreviewOperation.result() else {
            await mainStore.close(); await store.close()
            return XCTFail("Main project must publish its selected-file diff")
        }
        let mainStage = try await stage(preview: mainPreview, hunk: nil,
            store: mainStore, pane: mainPane, service: mainService, budget: budget, registry: registry,
            journalRoot: git.root.appendingPathComponent("main-journal"))
        assertCommitted(mainStage)
        XCTAssertNotEqual(try Data(contentsOf: git.repo.appendingPathComponent(".git/index")), mainIndex)
        let mainHEADAfterStage = try await git.git(tool, ["rev-parse", "HEAD"])
        XCTAssertEqual(mainHEADAfterStage.stdout, mainHEAD.stdout)
        XCTAssertEqual(try Data(contentsOf: linkedIndexURL), linkedIndexAfterStage)
        XCTAssertEqual(try Data(contentsOf: linkedBranchURL), linkedHEADAfterCommit)
        await mainStore.close()
        await store.close()
    }

    private func readStatus(service: ProjectAccessService, scope: ProjectRepositoryReadScope,
                            budget: ProjectResourceBudget, linkedPrimary: URL? = nil) async throws -> NativeGitReadOperation.Receipt {
        let operation = NativeGitReadOperation(
            lease: try await service.repositoryReadLease(authorization: scope.authorizeOperation()),
            budget: budget, hooksForTesting: .init(unscopedLinkedFixture: linkedPrimary != nil),
            linkedPrimaryURL: linkedPrimary)
        guard case .ready(let receipt) = await operation.result() else {
            XCTFail("Expected native Git status for opened project")
            throw CocoaError(.fileReadUnknown)
        }
        XCTAssertTrue(operation.isSettled)
        return receipt
    }

    private func stage(preview: NativeGitReadOperation.PreviewReceipt, hunk: NativeGitHunkSelection?,
                       store: ProjectWindowStore, pane: UUID, service: ProjectAccessService,
                       budget: ProjectResourceBudget, registry: NativeGitRepositoryWriterRegistry,
                       journalRoot: URL) async throws -> NativeGitIndexMutationOperation.Outcome {
        let anchor = preview.anchor
        let intent = try NativeGitIndexMutationIntent(action: .stage, rawPath: anchor.entry.path.bytes,
            statusOperationID: anchor.statusOperationID, statusGeneration: anchor.statusGeneration,
            sessionID: anchor.sessionID, hunk: hunk)
        let action = try XCTUnwrap(ProjectRepositoryIndexActionScope.request(in: store, paneID: pane,
            intent: intent, anchorIsCurrent: { true }))
        let operation = NativeGitIndexMutationOperation(authorization: try action.authorizeOperation(),
            actionScope: action, anchor: anchor, service: service, journalRoot: journalRoot,
            registry: registry, budget: budget, hunk: hunk)
        return await operation.result()
    }

    private func assertCommitted(_ value: NativeGitIndexMutationOperation.Outcome,
                                 file: StaticString = #filePath, line: UInt = #line) {
        guard case .committed = value.index else {
            return XCTFail("Expected committed index, got \(value.index), \(String(describing: value.failure))",
                file: file, line: line)
        }
        XCTAssertNil(value.failure, file: file, line: line)
        XCTAssertTrue(value.isSettled, file: file, line: line)
    }

    private final class Bookmarks: SecurityScopedBookmarking, @unchecked Sendable {
        func start(_ url: URL) -> Bool { true }
        func stop(_ url: URL) {}
        func createReadWrite(_ url: URL) throws -> Data { Data([1]) }
        func createReadOnly(_ url: URL) throws -> Data { Data([1]) }
        func resolve(_ data: Data) throws -> ProjectBookmarkResolution { throw ProjectError.rootContinuityUnproven }
    }

    private struct Scoping: ProjectRepositoryIndexSecurityScoping {
        func start(_ url: URL, permit: ProjectRepositoryIndexAccessPermit) -> Bool { true }
        func stop(_ url: URL) {}
    }
}
