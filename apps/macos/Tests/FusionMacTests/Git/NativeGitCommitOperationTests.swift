import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeGitCommitOperationTests: XCTestCase {
    func testStagedOnlyCommitRunsHookAndPublishesReflogWithoutChangingIndexOrWorktree() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        try await h.stage("staged\n")
        try Data("working\n".utf8).write(to: h.git.repo.appendingPathComponent("file.txt"))
        try h.hook("printf hook-ran >&2\n")
        let index = try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index"))
        let config = try Data(contentsOf: h.git.repo.appendingPathComponent(".git/config"))
        let operation = try await h.operation(message: "Only staged bytes")
        let result = await operation.result()
        XCTAssertNotNil(result.commitHash, "\(String(describing: result.failure)): \(result.diagnostic ?? "")")
        XCTAssertNil(result.failure); XCTAssertTrue(result.isSettled); XCTAssertFalse(result.needsInspection)
        XCTAssertTrue(result.diagnostic?.contains("hook-ran") == true)
        let committed = try await h.command(["show", "HEAD:file.txt"])
        XCTAssertEqual(committed, Data("staged\n".utf8))
        XCTAssertEqual(try Data(contentsOf: h.git.repo.appendingPathComponent("file.txt")), Data("working\n".utf8))
        XCTAssertEqual(try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index")), index)
        XCTAssertEqual(try Data(contentsOf: h.git.repo.appendingPathComponent(".git/config")), config)
        let log = try await h.command(["reflog", "--format=%H", "-1"])
        XCTAssertEqual(String(decoding: log, as: UTF8.self), (result.commitHash ?? "missing") + "\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.repo.appendingPathComponent(".git/HEAD.lock").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.repo.appendingPathComponent(".git/index.lock").path))
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testExistingPackedHeadOnNestedBranchCommitsExactParent() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        try await h.stage("first\n")
        _ = try await h.command(["commit", "-m", "baseline"])
        _ = try await h.command(["branch", "-m", "feature/work"])
        _ = try await h.command(["pack-refs", "--all"])
        let old = try await h.command(["rev-parse", "HEAD"])
        try await h.stage("second\n")
        let operation = try await h.operation(message: "nested branch")
        let result = await operation.result()
        XCTAssertNotNil(result.commitHash, result.diagnostic ?? String(describing: result.failure))
        XCTAssertNil(result.failure); XCTAssertFalse(result.needsInspection)
        let parent = try await h.command(["rev-parse", "HEAD^"])
        let branch = try await h.command(["symbolic-ref", "HEAD"])
        XCTAssertEqual(parent, old); XCTAssertEqual(branch, Data("refs/heads/feature/work\n".utf8))
        let log = try await h.command(["reflog", "--format=%H", "-1"])
        XCTAssertEqual(String(decoding: log, as: UTF8.self), (result.commitHash ?? "missing") + "\n")
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testHookFailureSurfacesOutputAndNeverPublishesOrBypasses() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        try await h.stage("staged\n")
        try h.hook("printf 'fixture hook refuses commit' >&2\nexit 17\n")
        let operation = try await h.operation(message: "Must fail")
        let result = await operation.result()
        XCTAssertNil(result.commitHash); XCTAssertEqual(result.failure, .hookFailed)
        XCTAssertTrue(result.diagnostic?.contains("fixture hook refuses commit") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.repo.appendingPathComponent(".git/refs/heads/main").path))
        XCTAssertTrue(result.isSettled)
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testHookCannotReadOutsideGrantedRepositoryOrWriteLiveWorktree() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        try await h.stage("staged\n")
        let outside = h.git.root.appendingPathComponent("private-stand-in")
        try Data("must stay private".utf8).write(to: outside)
        try h.hook("if /bin/cat '\(outside.path)' 2>/dev/null; then exit 91; fi\nif printf bad > file.txt 2>/dev/null; then exit 92; fi\nprintf 'denied as expected' >&2\n")
        let operation = try await h.operation(message: "Contained hook")
        let result = await operation.result()
        XCTAssertNotNil(result.commitHash, result.diagnostic ?? "missing diagnostic")
        XCTAssertFalse(result.diagnostic?.contains("must stay private") == true)
        XCTAssertEqual(try Data(contentsOf: h.git.repo.appendingPathComponent("file.txt")), Data("staged\n".utf8))
        await h.close()
    }

    func testChangedIndexAndEmptyMessageRefuseBeforeHooks() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        try await h.stage("first\n")
        let stale = try await h.operation(message: "stale")
        try await h.stage("second\n")
        let staleResult = await stale.result()
        XCTAssertEqual(staleResult.failure, .repositoryChanged); XCTAssertNil(staleResult.commitHash)
        let empty = try await h.operation(message: " \n ")
        let emptyResult = await empty.result()
        XCTAssertEqual(emptyResult.failure, .emptyMessage); XCTAssertNil(emptyResult.commitHash)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.repo.appendingPathComponent(".git/refs/heads/main").path))
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testMissingIdentityUsesGitErrorAndDoesNotPublish() async throws {
        let h = try Harness(); try await h.initialize(identity: false); defer { h.remove() }
        try await h.stage("staged\n")
        let operation = try await h.operation(message: "identity required")
        let result = await operation.result()
        XCTAssertNil(result.commitHash)
        XCTAssertTrue(result.diagnostic?.contains("identity") == true || result.diagnostic?.contains("user.email") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.repo.appendingPathComponent(".git/refs/heads/main").path))
        await h.close()
    }

    func testCommitResolvesFixtureGlobalIdentityWithXDGFallback() async throws {
        let h = try Harness(); try await h.initialize(identity: false); defer { h.remove() }
        let global = h.git.home.appendingPathComponent(".gitconfig")
        let xdgDirectory = h.git.home.appendingPathComponent(".config/git")
        try FileManager.default.createDirectory(at: xdgDirectory, withIntermediateDirectories: true)
        let xdg = xdgDirectory.appendingPathComponent("config")
        let globalBytes = Data("[user]\nname = Global Fixture\n".utf8)
        let xdgBytes = Data("[user]\nname = XDG Fixture\nemail = xdg@example.invalid\n".utf8)
        try globalBytes.write(to: global)
        try xdgBytes.write(to: xdg)
        try await h.stage("content\n")
        let result = await (try await h.operation(message: "Global fixture identity")).result()
        XCTAssertNotNil(result.commitHash)
        if result.commitHash != nil {
            let author = try await h.command(["log", "-1", "--format=%an <%ae>"])
            XCTAssertTrue(author == Data("Global Fixture <xdg@example.invalid>\n".utf8))
        }
        XCTAssertTrue(try Data(contentsOf: global) == globalBytes)
        XCTAssertTrue(try Data(contentsOf: xdg) == xdgBytes)
        await h.close()
    }

    func testCommitRefusalNamesRequiredSigningAndCustomHookKeys() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        try await h.stage("content\n")
        _ = try await h.command(["config", "commit.gpgsign", "true"])
        let signing = await (try await h.operation(message: "Signing required")).result()
        XCTAssertNil(signing.commitHash)
        XCTAssertTrue(signing.diagnostic?.contains("commit.gpgsign") == true)
        _ = try await h.command(["config", "--unset", "commit.gpgsign"])
        _ = try await h.command(["config", "core.hooksPath", "fixture-hooks"])
        let hooks = await (try await h.operation(message: "Custom hooks")).result()
        XCTAssertNil(hooks.commitHash)
        XCTAssertTrue(hooks.diagnostic?.contains("core.hooksPath") == true)
        XCTAssertFalse(hooks.diagnostic?.contains("fixture-hooks") == true)
        await h.close()
    }

    func testEmptyIndexRefusesBeforeHooksAndPreservesHeadAndWorkingFile() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        try await h.stage("committed\n")
        _ = try await h.command(["commit", "-m", "baseline"])
        let old = try await h.command(["rev-parse", "HEAD"])
        let path = h.git.repo.appendingPathComponent("file.txt")
        let working = Data("unstaged\n".utf8)
        try working.write(to: path)
        try h.hook("printf 'must not run' >&2\nexit 17\n")
        let operation = try await h.operation(message: "Nothing staged")
        let result = await operation.result()
        XCTAssertEqual(result.failure, .emptyIndex)
        XCTAssertNil(result.commitHash)
        XCTAssertNil(result.diagnostic)
        let current = try await h.command(["rev-parse", "HEAD"])
        XCTAssertEqual(current, old)
        XCTAssertEqual(try Data(contentsOf: path), working)
        await h.close()
    }

    func testCommitProofRejectsHookChangedTreeOrParent() throws {
        let tree = String(repeating: "a", count: 40), parent = String(repeating: "b", count: 40)
        try NativeGitCommitOperation.validateCommit(Data("tree \(tree)\nparent \(parent)\nauthor Fixture\n\nmessage\n".utf8), tree: tree, parent: parent)
        XCTAssertThrowsError(try NativeGitCommitOperation.validateCommit(Data("tree \(parent)\nparent \(parent)\n\nmessage".utf8), tree: tree, parent: parent))
        XCTAssertThrowsError(try NativeGitCommitOperation.validateCommit(Data("tree \(tree)\nparent \(tree)\n\nmessage".utf8), tree: tree, parent: parent))
        XCTAssertFalse(NativeGitCommitOperation.validBranch("../outside"))
        XCTAssertFalse(NativeGitCommitOperation.validBranch("a.lock"))
        XCTAssertFalse(NativeGitCommitOperation.validBranch("feature//work"))
        XCTAssertFalse(NativeGitCommitOperation.validBranch("feature/.hidden"))
        XCTAssertFalse(NativeGitCommitOperation.validBranch("feature/a.lock/work"))
        XCTAssertTrue(NativeGitCommitOperation.validBranch("feature/work"))
    }

    func testCommitDoesNotCopyConfigOrExposeIdentityInHookDiagnostics() async throws {
        let h = try Harness(); try await h.initialize(identity: false); defer { h.remove() }
        let global = h.git.home.appendingPathComponent(".gitconfig")
        let config = Data("[user]\nname = Fixture Identity\nemail = private-identity@example.invalid\n[credential]\nhelper = fixture-private-helper\n".utf8)
        try config.write(to: global)
        try await h.stage("content\n")
        try h.hook("""
        test ! -e "$GIT_DIR/config" || exit 91
        printf 'fixture received %s %s\\n' "$GIT_AUTHOR_NAME" "$GIT_AUTHOR_EMAIL" >&2
        exit 17
        """)
        let result = await (try await h.operation(message: "Check hook isolation")).result()
        XCTAssertNil(result.commitHash)
        XCTAssertTrue(result.diagnostic?.contains("fixture received [identity withheld] [identity withheld]") == true)
        XCTAssertFalse(result.diagnostic?.contains("Fixture Identity") == true)
        XCTAssertFalse(result.diagnostic?.contains("private-identity@example.invalid") == true)
        XCTAssertFalse(result.diagnostic?.contains("fixture-private-helper") == true)
        XCTAssertTrue(try Data(contentsOf: global) == config)
        await h.close()
    }

    private final class Bookmarks: SecurityScopedBookmarking, @unchecked Sendable {
        func start(_ url: URL) -> Bool { true }; func stop(_ url: URL) {}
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
        var store: ProjectWindowStore?
        let pane = UUID()
        var tool: NativeGitToolLocator.Tool?
        var operations: [NativeGitCommitOperation] = []
        init() throws {
            git = try GitSandboxFixture()
            service = ProjectAccessService(storage: ProjectGrantStorage(rootURL: git.root.appendingPathComponent("metadata"), budget: budget),
                bookmarks: Bookmarks(), budget: budget, indexSecurityScoping: Scoping(), profileID: LocalProfileID())
        }
        func initialize(identity: Bool = true) async throws {
            tool = try await git.locate(); _ = try await command(["init", "--initial-branch=main"])
            if identity {
                _ = try await command(["config", "user.name", "Fixture"])
                _ = try await command(["config", "user.email", "fixture@example.invalid"])
            }
            let store = ProjectWindowStore(access: service, reader: LocalDirectoryReader(budget: budget), budget: budget)
            self.store = store; await store.syncPanes([pane])
            let request = try XCTUnwrap(store.chooseFolder())
            store.pickerCompleted(.success([git.repo]), request: request)
            store.rememberAccess = false; store.confirmConsent()
            await store.waitForOpening(); XCTAssertNotNil(store.selection)
        }
        func command(_ arguments: [String]) async throws -> Data {
            let result = try await git.run(try XCTUnwrap(tool).executable, ["-C", git.repo.path] + arguments)
            guard git.isComplete(result) else { throw CocoaError(.fileReadUnknown) }; return result.stdout
        }
        func stage(_ text: String) async throws {
            try Data(text.utf8).write(to: git.repo.appendingPathComponent("file.txt"))
            _ = try await command(["add", "--", "file.txt"])
        }
        func hook(_ body: String) throws {
            let path = git.repo.appendingPathComponent(".git/hooks/pre-commit")
            try Data(("#!/bin/sh\n" + body).utf8).write(to: path)
            XCTAssertEqual(chmod(path.path, 0o700), 0)
        }
        func operation(message: String, hooks: NativeGitCommitOperation.TestHooks = .init()) async throws -> NativeGitCommitOperation {
            var hooks = hooks
            hooks.identityHome = git.home
            let status = try GitStatusParser.parse(await command(["status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all", "--no-renames"]))
            let index = try Data(contentsOf: git.repo.appendingPathComponent(".git/index"))
            let request = NativeGitCommitRequest(head: status.head, branch: status.branch, indexSHA256: Data(SHA256.hash(data: index)), message: message)
            let intent = NativeGitIndexMutationIntent(commit: request, statusOperationID: UUID(), statusGeneration: UUID(), sessionID: UUID())
            let action = try XCTUnwrap(ProjectRepositoryIndexActionScope.request(in: XCTUnwrap(store), paneID: pane, intent: intent) { true })
            let operation = NativeGitCommitOperation(authorization: try action.authorizeOperation(), actionScope: action,
                service: service, registry: registry, budget: budget, hooksForTesting: hooks)
            operations.append(operation); return operation
        }
        func close() async { await store?.close() }
        func remove() { if operations.allSatisfy(\.isSettled) { git.removeIfSettled() } }
    }
}
