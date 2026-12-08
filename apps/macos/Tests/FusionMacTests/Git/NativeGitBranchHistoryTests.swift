import Foundation
import FusionCore
import Darwin
import XCTest
@testable import FusionMac

final class NativeGitBranchHistoryTests: XCTestCase {
    private let oid = String(repeating: "a", count: 40)

    func testBranchListMarksCurrentAndKeepsRemoteTrackingReadOnly() throws {
        let wire = Data("refs/heads/main\0\(oid)\0\nrefs/heads/topic\0\(oid)\0\nrefs/remotes/origin/main\0\(oid)\0\nrefs/remotes/origin/HEAD\0\(oid)\0refs/remotes/origin/main\n".utf8)
        let rows = try NativeGitBranchHistory.parseBranches(wire, current: Data("main".utf8))
        XCTAssertEqual(rows.map(\.displayName), ["main", "topic", "origin/main"])
        XCTAssertEqual(rows.map(\.isCurrent), [true, false, false])
        XCTAssertEqual(rows.map(\.isRemoteTracking), [false, false, true])
    }

    func testHistoryAndChangedFilesKeepRawIdentity() throws {
        let history = try NativeGitBranchHistory.parseHistory(Data("\(oid)\0Synthetic subject\0Fixture Author\02 days ago\0\n".utf8))
        XCTAssertEqual(history.map(\.hash), [oid])
        XCTAssertEqual(history[0].subject, "Synthetic subject")
        XCTAssertEqual(history[0].author, "Fixture Author")
        let files = try NativeGitBranchHistory.parseChangedFiles(Data("M\0src/a.swift\0D\0old.txt\0".utf8))
        XCTAssertEqual(files.map(\.status), ["Modified", "Deleted"])
        XCTAssertEqual(files.map(\.path), [Data("src/a.swift".utf8), Data("old.txt".utf8)])
    }

    func testMalformedAndOversizedRecordsFailClosed() {
        XCTAssertThrowsError(try NativeGitBranchHistory.parseBranches(Data("refs/heads/main\0bad\0\n".utf8), current: nil))
        XCTAssertThrowsError(try NativeGitBranchHistory.parseHistory(Data("\(oid)\0subject\0author\0age\n".utf8)))
        XCTAssertThrowsError(try NativeGitBranchHistory.parseChangedFiles(Data("M\0../escape\0".utf8)))
        XCTAssertThrowsError(try NativeGitBranchHistory.parseHistory(Data(repeating: 65, count: 4 * 1_048_576 + 1)))
        XCTAssertFalse(NativeGitBranchMutationRequest.validName("-force"))
        XCTAssertFalse(NativeGitBranchMutationRequest.validName("feature/../escape"))
        XCTAssertFalse(NativeGitBranchMutationRequest.validName("feature/.hidden"))
        XCTAssertTrue(NativeGitBranchMutationRequest.validName("feature/work"))
    }
}

final class NativeGitBranchReadOperationTests: XCTestCase {
    func testNativePagesBranchesAndMergeDetailUseFirstParent() async throws {
        let h = try ReadHarness(); defer { h.remove() }
        try await h.initialize()
        let base = try await h.commitFile("a.txt", content: "base\n", message: "base")
        _ = try await h.command(["branch", "topic"])
        _ = try await h.commitFile("b.txt", content: "main\n", message: "main change")
        _ = try await h.command(["switch", "topic"])
        _ = try await h.commitFile("a.txt", content: "topic\n", message: "topic change")
        _ = try await h.command(["switch", "main"])
        _ = try await h.command(["-c", "user.name=Fixture Author", "-c", "user.email=fixture@example.invalid",
                                 "merge", "--no-ff", "topic", "-m", "merge fixture"])
        let merge = try await h.head()
        _ = try await h.command(["update-ref", "refs/remotes/origin/main", merge])

        guard case .branchesReady(let branchReceipt) = try await h.read(.branches) else {
            return XCTFail("Expected native branch receipt")
        }
        XCTAssertEqual(branchReceipt.branches.map(\.displayName), ["main", "topic", "origin/main"])
        XCTAssertEqual(branchReceipt.branches.map(\.isCurrent), [true, false, false])
        XCTAssertEqual(branchReceipt.branches.map(\.isRemoteTracking), [false, false, true])

        guard case .historyReady(let first) = try await h.read(.history(skip: 0)) else {
            return XCTFail("Expected native history page")
        }
        XCTAssertEqual(first.commits.first?.hash, merge)
        XCTAssertEqual(first.commits.first?.subject, "merge fixture")
        XCTAssertEqual(first.commits.first?.author, "Fixture Author")
        guard case .historyReady(let second) = try await h.read(.history(skip: 1)) else {
            return XCTFail("Expected second native history page")
        }
        XCTAssertNotEqual(second.commits.first?.hash, merge)
        XCTAssertTrue(first.commits.contains { $0.hash == base })

        guard case .commitFilesReady(let files) = try await h.read(.commitFiles(oid: merge)) else {
            return XCTFail("Expected native changed files")
        }
        XCTAssertEqual(files.files.map(\.path), [Data("a.txt".utf8)])
        guard case .commitDiffReady(let detail) = try await h.read(.commitDiff(oid: merge, path: Data("a.txt".utf8))) else {
            return XCTFail("Expected native commit diff")
        }
        guard case .text(let patch) = detail.payload else { return XCTFail("Expected text patch") }
        XCTAssertNotNil(patch.rawBytes.range(of: Data("-base\n+topic\n".utf8)))
        XCTAssertTrue(h.operations.allSatisfy(\.isSettled))
    }

    private final class ReadHarness: @unchecked Sendable {
        let git: GitSandboxFixture
        let budget = ProjectResourceBudget()
        var tool: NativeGitToolLocator.Tool?
        var operations: [NativeGitReadOperation] = []
        init() throws { git = try GitSandboxFixture() }
        func initialize() async throws {
            tool = try await git.locate()
            _ = try await command(["init", "--initial-branch=main"])
        }
        func command(_ arguments: [String]) async throws -> Data {
            let result = try await git.run(try XCTUnwrap(tool).executable,
                ["-C", git.repo.path] + arguments,
                environment: NativeGitReadSandbox.environment(scratch: git.home))
            guard result.snapshot.termination == .exited, result.exitCode == 0,
                  result.snapshot.cleanup == .settled, result.snapshot.stdoutEOF, result.snapshot.stderrEOF,
                  result.snapshot.readersClosed, result.snapshot.process == .confirmed else { throw CocoaError(.fileReadUnknown) }
            return result.stdout
        }
        func commitFile(_ name: String, content: String, message: String) async throws -> String {
            try Data(content.utf8).write(to: git.repo.appendingPathComponent(name))
            _ = try await command(["add", "--", name])
            _ = try await command(["-c", "user.name=Fixture Author", "-c", "user.email=fixture@example.invalid",
                                   "commit", "-m", message])
            return try await head()
        }
        func head() async throws -> String {
            String(decoding: try await command(["rev-parse", "HEAD"]), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func read(_ request: NativeGitReadRequest) async throws -> NativeGitReadOperation.Outcome {
            let operation = NativeGitReadOperation(lease: try ReadLease(root: git.repo), request: request, budget: budget)
            operations.append(operation)
            return await operation.result()
        }
        func remove() { if operations.allSatisfy(\.isSettled) { git.removeIfSettled() } }
    }

    private actor ReadLease: ProjectRepositoryReadLease {
        nonisolated let selection: ProjectSelectionContext
        nonisolated let descriptor: Int32
        private var claimed = false, closed = false
        init(root: URL) throws {
            descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard descriptor >= 3 else { throw CocoaError(.fileReadUnknown) }
            selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
                grantID: ProjectGrantID(), grantRevision: 1,
                rootIdentity: try ProjectDescriptorIdentity.read(descriptor).fileIdentity,
                displayName: "Synthetic", persistence: .sessionOnly)
        }
        func claim() throws {
            guard !claimed, !closed else { throw ProjectAccessError.staleSelection }
            claimed = true
        }
        func validate() throws {
            guard claimed, !closed else { throw ProjectAccessError.staleSelection }
        }
        func closeAfterDrain() async {
            if !closed { closed = true; Darwin.close(descriptor) }
        }
        deinit { if !closed { Darwin.close(descriptor) } }
    }
}

@MainActor
final class NativeGitBranchMutationOperationTests: XCTestCase {
    func testCreateFromHeadThenSwitchCleanBranch() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        let head = try await h.head()
        let created = await (try await h.operation(.create, name: "topic", head: head)).result()
        XCTAssertEqual(created.branchResult, "topic", created.diagnostic ?? String(describing: created.failure))
        XCTAssertNil(created.failure); XCTAssertTrue(created.isSettled)
        let topicHead = try await h.command(["rev-parse", "topic"])
        XCTAssertEqual(topicHead, Data((head + "\n").utf8))
        let switched = await (try await h.operation(.switchTo, name: "topic", head: head, target: head)).result()
        XCTAssertEqual(switched.branchResult, "topic", switched.diagnostic ?? String(describing: switched.failure))
        XCTAssertNil(switched.failure); XCTAssertFalse(switched.needsInspection)
        let switchedRef = try await h.command(["symbolic-ref", "HEAD"])
        XCTAssertEqual(switchedRef, Data("refs/heads/topic\n".utf8))
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testSwitchRefusesDirtyOverwriteAndPreservesWorkingFile() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        _ = try await h.command(["branch", "topic"])
        _ = try await h.command(["switch", "topic"])
        try Data("topic\n".utf8).write(to: h.git.repo.appendingPathComponent("file.txt"))
        _ = try await h.command(["add", "--", "file.txt"])
        _ = try await h.commit("topic")
        let target = try await h.head()
        _ = try await h.command(["switch", "main"])
        try Data("dirty\n".utf8).write(to: h.git.repo.appendingPathComponent("file.txt"))
        let current = try await h.head()
        let result = await (try await h.operation(.switchTo, name: "topic", head: current, target: target)).result()
        XCTAssertEqual(result.failure, .commandFailed)
        XCTAssertNil(result.branchResult)
        XCTAssertTrue(result.diagnostic?.contains("overwritten") == true)
        XCTAssertEqual(try Data(contentsOf: h.git.repo.appendingPathComponent("file.txt")), Data("dirty\n".utf8))
        let unchangedRef = try await h.command(["symbolic-ref", "HEAD"])
        XCTAssertEqual(unchangedRef, Data("refs/heads/main\n".utf8))
        XCTAssertTrue(result.isSettled)
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testSwitchRefusesAssumeValidIndexBeforeCheckout() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        _ = try await h.command(["branch", "topic"])
        _ = try await h.command(["switch", "topic"])
        try Data("topic\n".utf8).write(to: h.git.repo.appendingPathComponent("file.txt"))
        _ = try await h.command(["add", "--", "file.txt"])
        _ = try await h.commit("topic")
        let target = try await h.head()
        _ = try await h.command(["switch", "main"])
        _ = try await h.command(["update-index", "--assume-unchanged", "file.txt"])
        try Data("hidden dirty\n".utf8).write(to: h.git.repo.appendingPathComponent("file.txt"))
        let current = try await h.head()
        let result = await (try await h.operation(.switchTo, name: "topic", head: current, target: target)).result()
        XCTAssertEqual(result.failure, .unsupportedRepository)
        XCTAssertNil(result.branchResult); XCTAssertFalse(result.needsInspection)
        XCTAssertEqual(try Data(contentsOf: h.git.repo.appendingPathComponent("file.txt")), Data("hidden dirty\n".utf8))
        let currentRef = try await h.command(["symbolic-ref", "HEAD"])
        XCTAssertEqual(currentRef, Data("refs/heads/main\n".utf8))
        await h.close()
    }

    func testExecutablePostCheckoutHookRefusesSwitchBeforeGitWrites() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        _ = try await h.command(["branch", "topic"])
        let hook = h.git.repo.appendingPathComponent(".git/hooks/post-checkout")
        try Data("#!/bin/sh\nexit 88\n".utf8).write(to: hook)
        XCTAssertEqual(chmod(hook.path, 0o700), 0)
        let head = try await h.head()
        let result = await (try await h.operation(.switchTo, name: "topic", head: head, target: head)).result()
        XCTAssertEqual(result.failure, .unavailable)
        XCTAssertNil(result.branchResult); XCTAssertFalse(result.needsInspection)
        XCTAssertTrue(result.diagnostic?.contains("post-checkout") == true)
        let currentRef = try await h.command(["symbolic-ref", "HEAD"])
        XCTAssertEqual(currentRef, Data("refs/heads/main\n".utf8))
        await h.close()
    }

    func testFixtureGlobalCustomHookPathRefusesCreateWithoutExposingPath() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        let marker = h.git.home.appendingPathComponent("synthetic-private-hooks").path
        try Data("[core]\n hooksPath = \(marker)\n".utf8)
            .write(to: h.git.home.appendingPathComponent(".gitconfig"))
        let head = try await h.head()
        let result = await (try await h.operation(.create, name: "topic", head: head)).result()
        XCTAssertEqual(result.failure, .unavailable)
        XCTAssertNil(result.branchResult); XCTAssertFalse(result.needsInspection)
        XCTAssertTrue(result.diagnostic?.contains("custom hooks") == true)
        XCTAssertFalse(result.diagnostic?.contains(marker) == true)
        let refs = try await h.command(["for-each-ref", "--format=%(refname)", "refs/heads/topic"])
        XCTAssertTrue(refs.isEmpty)
        await h.close()
    }

    private final class Bookmarks: SecurityScopedBookmarking, @unchecked Sendable {
        func start(_ url: URL) -> Bool { true }
        func stop(_ url: URL) {}
        func createReadWrite(_ url: URL) throws -> Data { Data([1]) }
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
        let pane = UUID()
        var store: ProjectWindowStore?
        var tool: NativeGitToolLocator.Tool?
        var operations: [NativeGitBranchMutationOperation] = []
        init() throws {
            git = try GitSandboxFixture()
            service = ProjectAccessService(storage: ProjectGrantStorage(rootURL: git.root.appendingPathComponent("metadata"), budget: budget),
                bookmarks: Bookmarks(), budget: budget, indexSecurityScoping: Scoping(), profileID: LocalProfileID())
        }
        func initialize() async throws {
            tool = try await git.locate()
            _ = try await command(["init", "--initial-branch=main"])
            try Data("base\n".utf8).write(to: git.repo.appendingPathComponent("file.txt"))
            _ = try await command(["add", "--", "file.txt"])
            _ = try await commit("base")
            let store = ProjectWindowStore(access: service, reader: LocalDirectoryReader(budget: budget), budget: budget)
            self.store = store; await store.syncPanes([pane])
            let picker = try XCTUnwrap(store.chooseFolder())
            store.pickerCompleted(.success([git.repo]), request: picker)
            store.rememberAccess = false; store.confirmConsent()
            await store.waitForOpening(); XCTAssertNotNil(store.selection)
        }
        func command(_ arguments: [String]) async throws -> Data {
            let result = try await git.run(try XCTUnwrap(tool).executable, ["-C", git.repo.path] + arguments)
            guard result.snapshot.termination == .exited, result.exitCode == 0,
                  result.snapshot.cleanup == .settled, result.snapshot.stdoutEOF, result.snapshot.stderrEOF,
                  result.snapshot.readersClosed, result.snapshot.process == .confirmed else {
                throw CocoaError(.fileReadUnknown)
            }
            return result.stdout
        }
        func commit(_ message: String) async throws -> Data {
            try await command(["-c", "user.name=Fixture Author", "-c", "user.email=fixture@example.invalid", "commit", "-m", message])
        }
        func head() async throws -> String {
            String(decoding: try await command(["rev-parse", "HEAD"]), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func operation(_ action: NativeGitBranchMutationRequest.Action, name: String, head: String,
                       target: String? = nil) async throws -> NativeGitBranchMutationOperation {
            let status = try GitStatusParser.parse(await command(["status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all", "--no-renames"]))
            let request = try XCTUnwrap(NativeGitBranchMutationRequest(action: action, name: name,
                expectedHead: .commit(head), expectedBranch: status.branch, targetOID: target))
            let intent = NativeGitIndexMutationIntent(branch: request, statusOperationID: UUID(),
                statusGeneration: UUID(), sessionID: UUID())
            let scope = try XCTUnwrap(ProjectRepositoryIndexActionScope.request(in: XCTUnwrap(store),
                paneID: pane, intent: intent) { true })
            let operation = NativeGitBranchMutationOperation(authorization: try scope.authorizeOperation(),
                actionScope: scope, service: service, registry: registry, budget: budget, policyHomeForTesting: git.home)
            operations.append(operation); return operation
        }
        func close() async { await store?.close() }
        func remove() { if operations.allSatisfy(\.isSettled) { git.removeIfSettled() } }
    }
}
