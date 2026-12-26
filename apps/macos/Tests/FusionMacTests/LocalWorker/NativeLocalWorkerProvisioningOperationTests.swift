import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeLocalWorkerProvisioningOperationTests: XCTestCase {
    func testProvisioningCreatesOneReadyPrivateTaskAndLeavesSourceUnchanged() async throws {
        let git = try GitSandboxFixture(); defer { git.removeIfSettled() }
        let tool = try await git.locate()
        try await git.setupRepository(tool)
        let sourceFile = git.repo.appendingPathComponent("README.md")
        try Data("base\n".utf8).write(to: sourceFile)
        _ = try await git.git(tool, ["add", "--", "README.md"])
        _ = try await git.git(tool, ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                                     "-c", "commit.gpgsign=false", "commit", "--quiet", "-m", "base"])
        let sourceHead = try Data(contentsOf: git.repo.appendingPathComponent(".git/HEAD"))
        let sourceBytes = try Data(contentsOf: sourceFile)

        let sourceDescriptor = open(git.repo.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(sourceDescriptor, 0)
        let selection = try Self.selection(for: sourceDescriptor)
        let lease = ProvisioningLease(selection: selection, descriptor: sourceDescriptor)
        let privateRoot = git.root.appendingPathComponent("worker-private", isDirectory: true)
        let storeRoot = git.root.appendingPathComponent("worker-store", isDirectory: true)
        try FileManager.default.createDirectory(at: privateRoot, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let parent = try NativeLocalWorkerPrivateCheckoutParent.open(root: privateRoot)
        let store = try NativeLocalWorkerTaskStore(rootURL: storeRoot)
        let taskID = UUID(uuidString: "00000000-0000-0000-0000-000000000050")!
        let request = NativeLocalWorkerProvisioningOperation.Request(
            modelID: LocalWorkerTestModel.id,
            brief: "Inspect README in the isolated checkout.",
            compactPlan: "Read README and report verified evidence.",
            allowedPaths: ["README.md"],
            validationCommands: [],
            scope: .init(toolNames: ["readFile"], approvalMode: "reviewed")
        )
        let operation = NativeLocalWorkerProvisioningOperation(
            store: store, sourceLease: lease, privateParent: parent, request: request, taskID: taskID
        )

        let outcome = await operation.result()
        let task: NativeLocalWorkerTaskStore.Task
        switch outcome {
        case .provisioned(let value): task = value
        case .failed(let failure):
            let stage = await operation.diagnosticStage
            XCTFail("Unexpected provisioning failure at \(stage): \(failure)"); return
        case .cleanupIncomplete(let failure):
            let stage = await operation.diagnosticStage
            XCTFail("Unexpected cleanup failure at \(stage): \(failure)"); return
        }

        XCTAssertEqual(task.id, taskID)
        XCTAssertEqual(task.phase, .ready)
        XCTAssertEqual(task.attempt, 0)
        XCTAssertEqual(task.model, LocalWorkerTestModel.id)
        XCTAssertEqual(task.worktree.relativePath, ".")
        XCTAssertEqual(task.worktree.branch, NativeLocalWorkerTaskSnapshot.branchName(for: taskID))
        XCTAssertNotNil(task.worktree.checkoutWitness)
        XCTAssertEqual(task.worktree.statusDigest.utf8.count, 64)
        let persistedTasks = try await store.tasks()
        XCTAssertEqual(persistedTasks, [task])
        XCTAssertEqual(try Data(contentsOf: sourceFile), sourceBytes)
        XCTAssertEqual(try Data(contentsOf: git.repo.appendingPathComponent(".git/HEAD")), sourceHead)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: privateRoot.appendingPathComponent("task-" + taskID.uuidString.lowercased()).path
        ))
        let leaseClosed = await lease.wasClosed()
        XCTAssertTrue(leaseClosed)
    }

    func testFullAccessDeclaredCommandPersistsImmutableTaskCommand() async throws {
        let git = try GitSandboxFixture(); defer { git.removeIfSettled() }
        let tool = try await git.locate()
        try await git.setupRepository(tool)
        let sourceFile = git.repo.appendingPathComponent("README.md")
        try Data("base\n".utf8).write(to: sourceFile)
        _ = try await git.git(tool, ["add", "--", "README.md"])
        _ = try await git.git(tool, ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                                     "-c", "commit.gpgsign=false", "commit", "--quiet", "-m", "base"])

        let sourceDescriptor = open(git.repo.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(sourceDescriptor, 0)
        let lease = ProvisioningLease(selection: try Self.selection(for: sourceDescriptor), descriptor: sourceDescriptor)
        let privateRoot = git.root.appendingPathComponent("worker-private", isDirectory: true)
        let storeRoot = git.root.appendingPathComponent("worker-store", isDirectory: true)
        try FileManager.default.createDirectory(at: privateRoot, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let parent = try NativeLocalWorkerPrivateCheckoutParent.open(root: privateRoot)
        let store = try NativeLocalWorkerTaskStore(rootURL: storeRoot)
        let taskID = UUID(uuidString: "00000000-0000-0000-0000-000000000051")!
        let operation = NativeLocalWorkerProvisioningOperation(
            store: store, sourceLease: lease, privateParent: parent,
            request: .init(
                modelID: LocalWorkerTestModel.id,
                brief: "Inspect README and run the declared status check.",
                compactPlan: "Read README, run the named validation command, and report the receipt.",
                allowedPaths: ["README.md"], validationCommands: ["git status --short"],
                scope: .init(toolNames: ["readFile", "runCommand"], approvalMode: "fullAccess")
            ), taskID: taskID
        )

        let outcome = await operation.result()
        guard case .provisioned(let task) = outcome else {
            XCTFail("Expected declared full-access command to provision, got \(outcome)")
            return
        }

        XCTAssertEqual(task.scopeSnapshot.toolNames, ["readFile", "runCommand"])
        XCTAssertEqual(task.scopeSnapshot.approvalMode, "fullAccess")
        XCTAssertEqual(task.validationCommands.count, 1)
        let declaration = try XCTUnwrap(task.validationCommands.first)
        XCTAssertEqual(declaration.command, "git status --short")
        XCTAssertEqual(declaration.workingDirectory, ".")
        XCTAssertEqual(declaration.timeoutSeconds, 600)
        XCTAssertEqual(declaration.definitionDigest.count, 64)
        XCTAssertNotEqual(declaration.id, declaration.command)
        let persistedTasks = try await store.tasks()
        let leaseClosed = await lease.wasClosed()
        XCTAssertEqual(persistedTasks, [task])
        XCTAssertTrue(leaseClosed)
    }

    func testRunCommandScopeIsRejectedBeforeCopyingTheSource() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/FusionLocalWorkerProvisioning-" + UUID().uuidString,
                       isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        let privateRoot = root.appendingPathComponent("private", isDirectory: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent(".git", isDirectory: true),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: privateRoot, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try Data("ref: refs/heads/main\n".utf8).write(to: source.appendingPathComponent(".git/HEAD"))
        try Data("source\n".utf8).write(to: source.appendingPathComponent("README.md"))
        let descriptor = open(source.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        let lease = ProvisioningLease(selection: try Self.selection(for: descriptor), descriptor: descriptor)
        let parent = try NativeLocalWorkerPrivateCheckoutParent.open(root: privateRoot)
        let store = try NativeLocalWorkerTaskStore(rootURL: root.appendingPathComponent("store", isDirectory: true))
        let taskID = UUID()
        let operation = NativeLocalWorkerProvisioningOperation(
            store: store,
            sourceLease: lease,
            privateParent: parent,
            request: .init(
                modelID: LocalWorkerTestModel.id,
                brief: "Run the check.", compactPlan: "Use one command.", allowedPaths: ["README.md"],
                validationCommands: ["git status --short"],
                scope: .init(toolNames: ["readFile", "runCommand"], approvalMode: "reviewed")
            ),
            taskID: taskID
        )

        let outcome = await operation.result()
        XCTAssertEqual(outcome.failure, .invalidRequest)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: privateRoot.appendingPathComponent("task-" + taskID.uuidString.lowercased()).path
        ))
        let persistedTasks = try await store.tasks()
        XCTAssertTrue(persistedTasks.isEmpty)
    }

    private static func selection(for descriptor: Int32) throws -> ProjectSelectionContext {
        .init(
            requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(), grantID: ProjectGrantID(), grantRevision: 1,
            rootIdentity: try ProjectDescriptorIdentity.read(descriptor).fileIdentity,
            displayName: "Provisioning fixture", persistence: .sessionOnly
        )
    }
}

private actor ProvisioningLease: ProjectRepositoryReadLease {
    nonisolated let selection: ProjectSelectionContext
    nonisolated let descriptor: Int32
    private let retainedDescriptor: TestDescriptor
    private var claimed = false
    private var closed = false

    init(selection: ProjectSelectionContext, descriptor: Int32) {
        self.selection = selection
        retainedDescriptor = TestDescriptor(descriptor)
        self.descriptor = descriptor
    }

    func claim() throws {
        guard !claimed, !closed else { throw CocoaError(.fileReadNoPermission) }
        claimed = true
    }

    func validate() async throws {
        guard claimed, !closed else { throw CocoaError(.fileReadNoPermission) }
    }

    func closeAfterDrain() async {
        guard !closed else { return }
        closed = true
        retainedDescriptor.close()
    }

    func wasClosed() -> Bool { closed }
}

private final class TestDescriptor: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32

    init(_ descriptor: Int32) { self.descriptor = descriptor }

    func close() {
        lock.withLock {
            guard descriptor >= 0 else { return }
            Darwin.close(descriptor)
            descriptor = -1
        }
    }

    deinit { close() }
}

private extension NativeLocalWorkerProvisioningOperation.Outcome {
    var failure: NativeLocalWorkerProvisioningOperation.Failure? {
        switch self {
        case .provisioned: nil
        case .failed(let failure), .cleanupIncomplete(let failure): failure
        }
    }
}
