import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeGitWorktreeOperationTests: XCTestCase {
    func testRealCreateListAndRemoveKeepsBranchAndMainCheckout() async throws {
        let harness = try Harness(); defer { harness.removeIfSettled() }
        try await harness.initialize()
        let destination = try harness.destination("topic folder")
        let operation = try harness.operation(destination: destination, branch: "topic")
        let created = await operation.result()
        XCTAssertNotNil(created.worktreeResult, "\(String(describing: created.failure))")
        XCTAssertTrue(created.isSettled)
        let list = try await harness.list()
        let entry = try XCTUnwrap(list.entries.first { $0.id == Data(destination.url.path.utf8) })
        XCTAssertEqual(entry.branchLabel, "topic")
        XCTAssertEqual(try Data(contentsOf: destination.url.appendingPathComponent("tracked.txt")), Data("original\n".utf8))
        let removed = try harness.operation(destination: harness.reopen(destination.url), entry: entry)
        let outcome = await removed.result()
        XCTAssertNotNil(outcome.worktreeResult, "\(String(describing: outcome.failure))")
        XCTAssertTrue(outcome.isSettled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.url.path))
        XCTAssertEqual(try Data(contentsOf: harness.git.repo.appendingPathComponent("tracked.txt")), Data("original\n".utf8))
        let branches = try await harness.command(["branch", "--list", "topic"])
        XCTAssertTrue(String(decoding: branches, as: UTF8.self).contains("topic"))
        await harness.close()
    }

    func testDirtyUntrackedAndIgnoredFilesRefuseRemoval() async throws {
        let harness = try Harness(); defer { harness.removeIfSettled() }
        try await harness.initialize()
        let destination = try harness.destination("dirty")
        let created = await (try harness.operation(destination: destination, branch: "dirty")).result()
        XCTAssertNotNil(created.worktreeResult)
        let snapshot = try await harness.list()
        let entry = try XCTUnwrap(snapshot.entries.last)
        let paths = ["tracked.txt", "untracked.txt", "ignored.tmp"]
        for path in paths {
            try Data("keep me\n".utf8).write(to: destination.url.appendingPathComponent(path))
            let operation = try harness.operation(destination: harness.reopen(destination.url), entry: entry)
            let result = await operation.result()
            XCTAssertNil(result.worktreeResult)
            XCTAssertEqual(result.failure, .repositoryChanged)
            XCTAssertEqual(try Data(contentsOf: destination.url.appendingPathComponent(path)), Data("keep me\n".utf8))
            if path == "tracked.txt" { try Data("original\n".utf8).write(to: destination.url.appendingPathComponent(path)) }
            else { try FileManager.default.removeItem(at: destination.url.appendingPathComponent(path)) }
        }
        await harness.close()
    }

    func testNonemptyDestinationAndPrecancelDoNotCreateBranch() async throws {
        let harness = try Harness(); defer { harness.removeIfSettled() }
        try await harness.initialize()
        let destination = try harness.destination("not-empty")
        try Data("keep\n".utf8).write(to: destination.url.appendingPathComponent("keep.txt"))
        let blocked = try harness.operation(destination: destination, branch: "blocked")
        let blockedResult = await blocked.result()
        XCTAssertNil(blockedResult.worktreeResult)
        let cancelled = try harness.operation(destination: harness.destination("cancelled"), branch: "cancelled")
        cancelled.cancel()
        let result = await cancelled.result()
        XCTAssertEqual(result.failure, .cancelled)
        XCTAssertTrue(result.isSettled)
        let branches = try await harness.command(["branch", "--list", "blocked", "cancelled"])
        XCTAssertTrue(branches.isEmpty)
        XCTAssertTrue(harness.registry.reservations.isEmpty)
        await harness.close()
    }

    func testHiddenWorkingChangesInIndexFlagsRefuseRemoval() async throws {
        let harness = try Harness(); defer { harness.removeIfSettled() }
        try await harness.initialize()
        for (ordinal, flag) in ["--assume-unchanged", "--skip-worktree"].enumerated() {
            let destination = try harness.destination("flagged-\(ordinal)")
            let created = await (try harness.operation(destination: destination, branch: "flagged-\(ordinal)")).result()
            XCTAssertNotNil(created.worktreeResult)
            _ = try await harness.command(["-C", destination.url.path, "update-index", flag, "--", "tracked.txt"])
            let changed = Data("hidden working changes\n".utf8)
            try changed.write(to: destination.url.appendingPathComponent("tracked.txt"))
            let omitted = try await harness.command(["-C", destination.url.path, "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignored"])
            XCTAssertTrue(omitted.isEmpty, "This fixture must reproduce Git omitting flagged changes")
            let snapshot = try await harness.list()
            let entry = try XCTUnwrap(snapshot.entries.first { $0.id == Data(destination.url.path.utf8) })
            let operation = try harness.operation(destination: harness.reopen(destination.url), entry: entry)
            let result = await operation.result()
            XCTAssertNil(result.worktreeResult)
            XCTAssertEqual(result.failure, .unsupportedRepository)
            XCTAssertEqual(result.diagnostic, "This worktree index uses unsupported flags or cached status data. Nothing was removed.")
            XCTAssertEqual(try Data(contentsOf: destination.url.appendingPathComponent("tracked.txt")), changed)
            let gitfile = try String(contentsOf: destination.url.appendingPathComponent(".git"), encoding: .utf8)
            let admin = URL(fileURLWithPath: String(gitfile.dropFirst(8).dropLast()))
            XCTAssertFalse(FileManager.default.fileExists(atPath: admin.appendingPathComponent("index.lock").path))
        }
        await harness.close()
    }

    func testLinkedIndexIsCooperativelyLockedAndReplacementAtAdmissionRefusesRemoval() async throws {
        let harness = try Harness(); defer { harness.removeIfSettled() }
        try await harness.initialize()
        let destination = try harness.destination("replacement")
        let created = await (try harness.operation(destination: destination, branch: "replacement")).result()
        XCTAssertNotNil(created.worktreeResult)
        let snapshot = try await harness.list()
        let entry = try XCTUnwrap(snapshot.entries.first { $0.id == Data(destination.url.path.utf8) })
        let gitfile = try String(contentsOf: destination.url.appendingPathComponent(".git"), encoding: .utf8)
        let admin = URL(fileURLWithPath: String(gitfile.dropFirst(8).dropLast()))
        let index = admin.appendingPathComponent("index")
        let original = try Data(contentsOf: index)
        let operation = try harness.operation(destination: harness.reopen(destination.url), entry: entry,
            hooks: .init(beforeRemovalAdmission: {
                let competing = open(admin.appendingPathComponent("index.lock").path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
                XCTAssertEqual(competing, -1)
                XCTAssertEqual(errno, EEXIST)
                if competing >= 0 { Darwin.close(competing) }
                do { try original.write(to: index, options: .atomic) }
                catch { XCTFail("Could not replace disposable index: \(error)") }
            }))
        let result = await operation.result()
        XCTAssertNil(result.worktreeResult)
        XCTAssertEqual(result.failure, .repositoryChanged)
        XCTAssertEqual(try Data(contentsOf: destination.url.appendingPathComponent("tracked.txt")), Data("original\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: admin.appendingPathComponent("index.lock").path))
        await harness.close()
    }

    func testWorktreeDiagnosticsDoNotEchoStderrPathsOrIdentity() {
        let diagnostic = NativeGitWorktreeOperation.commandFailureDiagnostic(Data("fatal: /private/customer-file: Permission denied\nuser@example.invalid".utf8))
        XCTAssertTrue(diagnostic.contains("folder access"))
        XCTAssertFalse(diagnostic.contains("customer")); XCTAssertFalse(diagnostic.contains("example.invalid"))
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
    @MainActor private final class Harness {
        let git: GitSandboxFixture
        let budget = ProjectResourceBudget(), registry = NativeGitRepositoryWriterRegistry()
        let service: ProjectAccessService
        let pane = UUID()
        var store: ProjectWindowStore?
        var tool: NativeGitToolLocator.Tool?
        var operations: [NativeGitWorktreeOperation] = []
        init() throws {
            git = try GitSandboxFixture()
            service = ProjectAccessService(storage: ProjectGrantStorage(rootURL: git.repo.deletingLastPathComponent().appendingPathComponent("metadata"), budget: budget),
                bookmarks: Bookmarks(), budget: budget, indexSecurityScoping: Scoping(), profileID: LocalProfileID())
        }
        func initialize() async throws {
            tool = try await git.locate()
            _ = try await command(["init", "--quiet", "--initial-branch=main"])
            try Data("original\n".utf8).write(to: git.repo.appendingPathComponent("tracked.txt"))
            try Data("*.tmp\n".utf8).write(to: git.repo.appendingPathComponent(".gitignore"))
            _ = try await command(["add", "--", "tracked.txt", ".gitignore"])
            _ = try await command(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--quiet", "-m", "Fixture"])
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
            let result = try await git.run(try XCTUnwrap(tool).executable, ["-C", git.repo.path] + arguments)
            guard git.isComplete(result) else { throw CocoaError(.fileReadUnknown) }
            return result.stdout
        }
        func list() async throws -> NativeGitWorktreeSnapshot {
            try NativeGitWorktreeSnapshot.parse(await command(["worktree", "list", "--porcelain", "-z"]))
        }
        func destination(_ name: String) throws -> NativeGitWorktreeDestinationGrant {
            let url = git.repo.deletingLastPathComponent().appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            return try reopen(url)
        }
        func reopen(_ url: URL) throws -> NativeGitWorktreeDestinationGrant {
            try NativeGitWorktreeDestinationGrant(selection: .fixtureForTesting(url), budget: budget, unscopedFixtureForTesting: true)
        }
        func operation(destination: NativeGitWorktreeDestinationGrant, branch: String? = nil,
                       entry: NativeGitWorktreeSnapshot.Entry? = nil,
                       hooks: NativeGitWorktreeOperation.TestHooks = .init()) throws -> NativeGitWorktreeOperation {
            var hooks = hooks
            hooks.policyHome = git.home
            let request = NativeGitWorktreeRequest(action: entry == nil ? .create : .remove,
                branch: branch, entry: entry, destinationGrantID: destination.id)
            let intent = NativeGitIndexMutationIntent(worktree: request, statusOperationID: UUID(), statusGeneration: UUID(), sessionID: UUID())
            let scope = try XCTUnwrap(ProjectRepositoryIndexActionScope.request(in: XCTUnwrap(store), paneID: pane,
                intent: intent, anchorIsCurrent: { true }))
            let operation = NativeGitWorktreeOperation(authorization: try scope.authorizeOperation(), actionScope: scope,
                service: service, destination: destination, budget: budget, registry: registry, hooksForTesting: hooks)
            operations.append(operation); return operation
        }
        func close() async { _ = await store?.close() }
        func removeIfSettled() { if operations.allSatisfy(\.isSettled) { git.removeIfSettled() } }
    }
}
