import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeLocalWorkerCheckoutLeaseTests: XCTestCase {
    func testClaimsOnceAndIssuesOneBindingForExactPrivateCheckoutAndOrderedScope() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let prepared = try await fixture.prepare(tools: ["readFile", "replaceFile"])
        let owner = BindingOwner(mode: .exact)
        let lease = try NativeLocalWorkerCheckoutLease(
            task: prepared.task,
            selection: fixture.selection,
            worktree: prepared.task.worktree,
            checkout: prepared.checkout,
            bindingOwner: owner
        )

        try await lease.claim()
        try await lease.validate()
        await assertFailure(.alreadyClaimed) { try await lease.claim() }

        let binding = try await lease.workspaceBinding()
        XCTAssertEqual(binding.configuration.tools, ["readFile", "replaceFile"])
        let observation = await owner.observation()
        XCTAssertEqual(observation.makeCount, 1)
        XCTAssertEqual(observation.checkoutDescriptor, prepared.checkout.descriptor)
        XCTAssertEqual(observation.checkoutRoot, prepared.checkout.root)
        XCTAssertEqual(observation.taskID, prepared.task.id)
        XCTAssertEqual(observation.selection, fixture.selection)
        XCTAssertEqual(observation.toolNames, ["readFile", "replaceFile"])
        var checkoutMetadata = stat()
        XCTAssertEqual(fstat(prepared.checkout.descriptor, &checkoutMetadata), 0)
        XCTAssertEqual(
            observation.workspaceRootIdentity,
            try ProjectDescriptorIdentity(metadata: checkoutMetadata).fileIdentity
        )

        await assertFailure(.alreadyBound) { _ = try await lease.workspaceBinding() }
        await lease.cancel()
        XCTAssertFalse(binding.publicationFence.authorize(grantID: binding.configuration.grantId))
        let settled = await lease.drain()
        XCTAssertTrue(settled)
    }

    func testCommandScopeIssuesOnlyItsDeclaredCommandIDsToTheBinding() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let prepared = try await fixture.prepare(tools: ["readFile", "runCommand"])
        let owner = BindingOwner(mode: .exact)
        let lease = try NativeLocalWorkerCheckoutLease(
            task: prepared.task,
            selection: fixture.selection,
            worktree: prepared.task.worktree,
            checkout: prepared.checkout,
            bindingOwner: owner
        )
        try await lease.claim()
        let binding = try await lease.workspaceBinding()
        XCTAssertEqual(binding.configuration.declaredCommandIDs, prepared.task.validationCommands.map(\.id))
        let observation = await owner.observation()
        XCTAssertEqual(observation.makeCount, 1)
        await lease.cancel()
        let drained = await lease.drain()
        XCTAssertTrue(drained)
    }

    func testRejectsReorderedBindingAndRevokesItsFence() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let prepared = try await fixture.prepare(tools: ["readFile", "replaceFile"])
        let owner = BindingOwner(mode: .reordered)
        let lease = try NativeLocalWorkerCheckoutLease(
            task: prepared.task,
            selection: fixture.selection,
            worktree: prepared.task.worktree,
            checkout: prepared.checkout,
            bindingOwner: owner
        )

        try await lease.claim()
        await assertFailure(.invalidBinding) { _ = try await lease.workspaceBinding() }
        let observation = await owner.observation()
        XCTAssertEqual(observation.makeCount, 1)
        XCTAssertEqual(observation.cancelCount, 1)
        let settled = await lease.drain()
        XCTAssertTrue(settled)
    }

    func testRejectsTaskSelectionAndWorktreeWitnessMismatches() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try await fixture.prepare(tools: ["readFile"])
        let second = try await fixture.prepare(tools: ["readFile"])
        let owner = BindingOwner(mode: .exact)

        XCTAssertThrowsError(try NativeLocalWorkerCheckoutLease(
            task: first.task,
            selection: fixture.selection,
            worktree: first.task.worktree,
            checkout: second.checkout,
            bindingOwner: owner
        )) {
            XCTAssertEqual($0 as? NativeLocalWorkerCheckoutLease.Failure, .invalidTask)
        }

        let staleSelection = ProjectSelectionContext(
            requestID: UUID(),
            windowID: fixture.selection.windowID,
            profileID: fixture.selection.profileID,
            grantID: ProjectGrantID(),
            grantRevision: fixture.selection.grantRevision,
            rootIdentity: fixture.selection.rootIdentity,
            displayName: fixture.selection.displayName,
            persistence: fixture.selection.persistence
        )
        XCTAssertThrowsError(try NativeLocalWorkerCheckoutLease(
            task: first.task,
            selection: staleSelection,
            worktree: first.task.worktree,
            checkout: first.checkout,
            bindingOwner: owner
        )) {
            XCTAssertEqual($0 as? NativeLocalWorkerCheckoutLease.Failure, .staleSelection)
        }

        let staleWorktree = NativeLocalWorkerTaskStore.WorktreeSnapshot(
            relativePath: first.task.worktree.relativePath,
            repositoryIdentity: first.task.worktree.repositoryIdentity,
            rootIdentity: first.task.worktree.rootIdentity,
            baseHEAD: first.task.worktree.baseHEAD,
            branch: first.task.worktree.branch,
            statusDigest: String(repeating: "c", count: 64)
        )
        XCTAssertThrowsError(try NativeLocalWorkerCheckoutLease(
            task: first.task,
            selection: fixture.selection,
            worktree: staleWorktree,
            checkout: first.checkout,
            bindingOwner: owner
        )) {
            XCTAssertEqual($0 as? NativeLocalWorkerCheckoutLease.Failure, .staleWorktree)
        }
        let observation = await owner.observation()
        XCTAssertEqual(observation.makeCount, 0)
    }

    func testValidationRejectsReplacedPrivateCheckoutPath() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let prepared = try await fixture.prepare(tools: ["readFile"])
        let owner = BindingOwner(mode: .exact)
        let lease = try NativeLocalWorkerCheckoutLease(
            task: prepared.task,
            selection: fixture.selection,
            worktree: prepared.task.worktree,
            checkout: prepared.checkout,
            bindingOwner: owner
        )
        try await lease.claim()

        let held = fixture.root.appendingPathComponent("held-" + UUID().uuidString, isDirectory: true)
        XCTAssertEqual(rename(prepared.checkout.root.path, held.path), 0)
        XCTAssertEqual(mkdir(prepared.checkout.root.path, 0o700), 0)

        await assertFailure(.staleCheckout) { try await lease.validate() }
        await lease.cancel()
        let settled = await lease.drain()
        XCTAssertTrue(settled)
    }

    func testFreshFullAccessOwnerReadsAndWritesOnlyItsLivePrivateCheckoutBinding() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let prepared = try await fixture.prepare(tools: ["readFile", "replaceFile"])
        let lease = try NativeLocalWorkerCheckoutLease(
            task: prepared.task,
            selection: fixture.selection,
            worktree: prepared.task.worktree,
            checkout: prepared.checkout,
            bindingOwner: NativeLocalWorkerFullAccessBindingOwner()
        )

        try await lease.claim()
        let binding = try await lease.workspaceBinding()
        let read = NativeWorkspaceToolCall(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "readFile",
            arguments: .init(path: "README.md")
        )
        let original = await binding.handler(read, .unmanaged)
        XCTAssertTrue(original.success)
        let decoded = try JSONSerialization.jsonObject(with: Data(original.output.utf8)) as? [String: Any]
        let digest = try XCTUnwrap(decoded?["sha256"] as? String)

        let checkoutFile = prepared.checkout.root.appendingPathComponent("README.md")
        var originalMetadata = stat()
        XCTAssertEqual(lstat(checkoutFile.path, &originalMetadata), 0)
        XCTAssertEqual(originalMetadata.st_gid, getegid())

        let replace = NativeWorkspaceToolCall(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "replaceFile",
            arguments: .init(path: "README.md", text: "changed by Local Worker\n", expectedHash: digest)
        )
        let changed = await binding.handler(replace, .unmanaged)
        XCTAssertTrue(changed.success, changed.output)
        XCTAssertEqual(try String(contentsOf: checkoutFile), "changed by Local Worker\n")
        var changedMetadata = stat()
        XCTAssertEqual(lstat(checkoutFile.path, &changedMetadata), 0)
        XCTAssertEqual(changedMetadata.st_gid, originalMetadata.st_gid,
                       "The real writer must preserve the checkout file's group.")

        await lease.cancel()
        let afterCancel = await binding.handler(read, .unmanaged)
        XCTAssertFalse(afterCancel.success)
        let drained = await lease.drain()
        XCTAssertTrue(drained)
    }

    func testFullAccessOwnerRejectsReuseForADifferentCheckoutOrSourceSelection() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try await fixture.prepare(tools: ["readFile"])
        let replacement = try await fixture.prepare(tools: ["readFile"])
        let owner = NativeLocalWorkerFullAccessBindingOwner()
        let lease = try NativeLocalWorkerCheckoutLease(
            task: first.task,
            selection: fixture.selection,
            worktree: first.task.worktree,
            checkout: first.checkout,
            bindingOwner: owner
        )

        try await lease.claim()
        _ = try await lease.workspaceBinding()

        await assertBindingOwnerFailure(.invalidCheckout) {
            try await owner.validate(
                checkout: replacement.checkout,
                taskID: replacement.task.id,
                selection: fixture.selection,
                orderedToolNames: replacement.task.scopeSnapshot.toolNames,
                validationCommands: replacement.task.validationCommands
            )
        }

        let replacementSelection = ProjectSelectionContext(
            requestID: UUID(),
            windowID: fixture.selection.windowID,
            profileID: fixture.selection.profileID,
            grantID: ProjectGrantID(),
            grantRevision: fixture.selection.grantRevision + 1,
            rootIdentity: try ProjectFileIdentity(bytes: Data([9, 8, 7, 6])),
            displayName: "Replacement source project",
            persistence: fixture.selection.persistence
        )
        await assertBindingOwnerFailure(.invalidCheckout) {
            try await owner.validate(
                checkout: first.checkout,
                taskID: first.task.id,
                selection: replacementSelection,
                orderedToolNames: first.task.scopeSnapshot.toolNames,
                validationCommands: first.task.validationCommands
            )
        }

        await lease.cancel()
        let drained = await lease.drain()
        XCTAssertTrue(drained)
    }

    func testFullAccessOwnerRunsOnlyTheDeclaredPrivateCheckoutCommand() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let prepared = try await fixture.prepare(tools: ["readFile", "runCommand"])
        let lease = try NativeLocalWorkerCheckoutLease(
            task: prepared.task,
            selection: fixture.selection,
            worktree: prepared.task.worktree,
            checkout: prepared.checkout,
            bindingOwner: NativeLocalWorkerFullAccessBindingOwner()
        )
        try await lease.claim()
        let binding = try await lease.workspaceBinding()
        let declaration = try XCTUnwrap(prepared.task.validationCommands.first)
        XCTAssertEqual(declaration.timeoutSeconds, 600)
        let context = NativeWorkspaceToolExecutionContext(
            beginApproval: {}, endApproval: {}, beginExecution: {}, endExecution: {},
            publicationFence: binding.publicationFence
        )
        let raw = NativeWorkspaceToolCall(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "runCommand",
            arguments: .init(path: ".", command: "printf 'not-authorized\\n'")
        )
        let rawResult = await binding.handler(raw, context)
        XCTAssertFalse(rawResult.success)

        let declared = NativeWorkspaceToolCall(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "runCommand",
            arguments: .init(path: ".", commandID: declaration.id)
        )
        let result = await binding.handler(declared, context)
        XCTAssertTrue(result.success, result.output)
        let receipt = try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any]
        XCTAssertEqual(receipt?["launched"] as? Bool, true)
        XCTAssertEqual(receipt?["exitCode"] as? Int, 0)

        await lease.cancel()
        let drained = await lease.drain()
        XCTAssertTrue(drained)
    }

    func testPrivateWorktreeServiceRetainsFreshSourceOnlyThroughPrivateCheckoutDrain() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let prepared = try await fixture.prepare(tools: ["readFile"])
        let source = SourceLease(selection: fixture.selection)
        let service = NativeLocalWorkerPrivateWorktreeService(
            sourceLease: source,
            privateParent: fixture.parent,
            bindingOwner: NativeLocalWorkerFullAccessBindingOwner()
        )

        let lease = try await service.worktreeLease(task: prepared.task, selection: fixture.selection)
        try await lease.claim()
        try await lease.validate()
        let binding = try await lease.workspaceBinding()
        XCTAssertEqual(binding.configuration.projectName, prepared.checkout.root.lastPathComponent)
        let closedBeforeDrain = await source.wasClosed()
        XCTAssertFalse(closedBeforeDrain)

        await lease.cancel()
        let drained = await lease.drain()
        XCTAssertTrue(drained)
        let closedAfterDrain = await source.wasClosed()
        XCTAssertTrue(closedAfterDrain)
    }

    func testPrivateWorktreeServiceDoesNotCloseSourceAfterItsClaimFails() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let prepared = try await fixture.prepare(tools: ["readFile"])
        let source = SourceLease(selection: fixture.selection, rejectsClaim: true)
        let service = NativeLocalWorkerPrivateWorktreeService(
            sourceLease: source,
            privateParent: fixture.parent,
            bindingOwner: NativeLocalWorkerFullAccessBindingOwner()
        )

        do {
            _ = try await service.worktreeLease(task: prepared.task, selection: fixture.selection)
            XCTFail("Expected source admission to fail")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerPrivateWorktreeService.Failure, .unavailable)
        }
        let closed = await source.wasClosed()
        XCTAssertFalse(closed)
    }

    func testPrivateWorktreeServiceCannotUpgradeAReviewedTaskToFullAccess() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let prepared = try await fixture.prepare(tools: ["readFile"], approvalMode: "reviewed")
        let source = SourceLease(selection: fixture.selection)
        let service = NativeLocalWorkerPrivateWorktreeService(
            sourceLease: source,
            privateParent: fixture.parent,
            bindingOwner: NativeLocalWorkerFullAccessBindingOwner()
        )

        do {
            _ = try await service.worktreeLease(task: prepared.task, selection: fixture.selection)
            XCTFail("A reviewed task needs a reviewed binding owner.")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerPrivateWorktreeService.Failure, .invalidTask)
        }
        let closed = await source.wasClosed()
        XCTAssertFalse(closed)
    }

    private func assertFailure(
        _ expected: NativeLocalWorkerCheckoutLease.Failure,
        operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("Expected \(expected)")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerCheckoutLease.Failure, expected)
        }
    }

    private func assertBindingOwnerFailure(
        _ expected: NativeLocalWorkerFullAccessBindingOwner.Failure,
        operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("Expected \(expected)")
        } catch {
            XCTAssertEqual(error as? NativeLocalWorkerFullAccessBindingOwner.Failure, expected)
        }
    }
}

private actor BindingOwner: NativeLocalWorkerAuthorizedWorkspaceBindingOwner {
    enum Mode { case exact, reordered }

    struct Observation: Sendable {
        let makeCount: Int
        let cancelCount: Int
        let checkoutDescriptor: Int32?
        let checkoutRoot: URL?
        let taskID: UUID?
        let selection: ProjectSelectionContext?
        let toolNames: [String]
        let workspaceRootIdentity: ProjectFileIdentity?
    }

    private let mode: Mode
    private var makes = 0
    private var cancels = 0
    private var descriptor: Int32?
    private var root: URL?
    private var observedTaskID: UUID?
    private var observedSelection: ProjectSelectionContext?
    private var observedTools: [String] = []
    private var hostRootIdentity: ProjectFileIdentity?

    init(mode: Mode) { self.mode = mode }

    func validate(
        checkout: NativeLocalWorkerPrivateCheckout,
        taskID: UUID,
        selection: ProjectSelectionContext,
        orderedToolNames: [String],
        validationCommands: [NativeLocalWorkerTaskStore.ValidationCommand]
    ) async throws {
        try checkout.validate()
        descriptor = checkout.descriptor
        root = checkout.root
        observedTaskID = taskID
        observedSelection = selection
        observedTools = orderedToolNames
    }

    func makeHandler(
        checkout: NativeLocalWorkerPrivateCheckout,
        workspaceHost: NativeAgentWorkspaceHost,
        taskID: UUID,
        selection: ProjectSelectionContext,
        orderedToolNames: [String],
        validationCommands: [NativeLocalWorkerTaskStore.ValidationCommand]
    ) async throws -> NativeLocalWorkerAuthorizedWorkspaceHandler {
        try checkout.validate()
        makes += 1
        descriptor = checkout.descriptor
        root = checkout.root
        observedTaskID = taskID
        observedSelection = selection
        observedTools = orderedToolNames
        hostRootIdentity = workspaceHost.rootIdentity
        let tools = mode == .reordered ? Array(orderedToolNames.reversed()) : orderedToolNames
        return .init(orderedToolNames: tools, handler: { _, _ in
            .init(success: false, output: "Test-local authorization owner does not execute workspace operations.")
        })
    }

    func cancel() async { cancels += 1 }
    func drain() async -> Bool { true }

    func observation() -> Observation {
        .init(makeCount: makes, cancelCount: cancels, checkoutDescriptor: descriptor,
              checkoutRoot: root, taskID: observedTaskID, selection: observedSelection,
              toolNames: observedTools, workspaceRootIdentity: hostRootIdentity)
    }
}

private actor SourceLease: ProjectRepositoryReadLease {
    nonisolated let selection: ProjectSelectionContext
    nonisolated let descriptor: Int32 = -1
    private var claimed = false
    private var closed = false
    private let rejectsClaim: Bool

    init(selection: ProjectSelectionContext, rejectsClaim: Bool = false) {
        self.selection = selection
        self.rejectsClaim = rejectsClaim
    }

    func claim() throws {
        guard !rejectsClaim, !claimed, !closed else { throw ProjectAccessError.staleSelection }
        claimed = true
    }

    func validate() async throws {
        guard claimed, !closed else { throw ProjectAccessError.staleSelection }
    }

    func closeAfterDrain() async { closed = true }
    func wasClosed() -> Bool { closed }
}

private final class Fixture {
    struct Prepared {
        let task: NativeLocalWorkerTaskStore.Task
        let checkout: NativeLocalWorkerPrivateCheckout
    }

    let root: URL
    let selection: ProjectSelectionContext
    private let source: URL
    let parent: NativeLocalWorkerPrivateCheckoutParent
    private let store: NativeLocalWorkerTaskStore

    init() throws {
        root = FusionTestHomeVolume.baseDirectory
            .appendingPathComponent("FusionLocalWorkerCheckoutLease-" + UUID().uuidString, isDirectory: true)
        source = root.appendingPathComponent("source", isDirectory: true)
        let privateRoot = root.appendingPathComponent("private", isDirectory: true)
        let storeRoot = root.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(
            at: source.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(
            at: privateRoot,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        // /private/tmp inherits wheel, which an ordinary user cannot apply to
        // a replacement staged in Application Support. Model the production
        // app-private checkout parent with the user's group before snapshotting;
        // keep the real writer's requirement to preserve destination metadata.
        guard chown(privateRoot.path, uid_t.max, getegid()) == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try Data("ref: refs/heads/main\n".utf8).write(to: source.appendingPathComponent(".git/HEAD"))
        try Data("private checkout fixture\n".utf8).write(to: source.appendingPathComponent("README.md"))
        parent = try NativeLocalWorkerPrivateCheckoutParent.open(root: privateRoot)
        store = try NativeLocalWorkerTaskStore(rootURL: storeRoot)
        selection = ProjectSelectionContext(
            requestID: UUID(),
            windowID: UUID(),
            profileID: LocalProfileID(),
            grantID: ProjectGrantID(),
            grantRevision: 1,
            rootIdentity: try ProjectFileIdentity(bytes: Data([1, 2, 3, 4])),
            displayName: "Source project",
            persistence: .sessionOnly
        )
    }

    func prepare(tools: [String], approvalMode: String = "fullAccess") async throws -> Prepared {
        let taskID = UUID()
        let sourceDescriptor = open(source.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard sourceDescriptor >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { Darwin.close(sourceDescriptor) }
        let snapshot = try NativeLocalWorkerTaskSnapshot.create(
            taskID: taskID,
            sourceDescriptor: sourceDescriptor,
            privateParentDescriptor: parent.descriptor
        )
        let checkout = try NativeLocalWorkerPrivateCheckout.open(parent: parent, snapshot: snapshot)
        let worktree = NativeLocalWorkerTaskStore.WorktreeSnapshot(
            relativePath: ".",
            repositoryIdentity: "repository-" + taskID.uuidString.lowercased(),
            rootIdentity: "checkout-" + taskID.uuidString.lowercased(),
            baseHEAD: String(repeating: "a", count: 40),
            branch: NativeLocalWorkerTaskSnapshot.branchName(for: taskID),
            statusDigest: String(repeating: "b", count: 64),
            checkoutWitness: .init(snapshot: checkout.snapshot)
        )
        let draft = try NativeLocalWorkerTaskStore.Draft(
            taskID: taskID,
            brief: "Inspect the private checkout.",
            compactPlan: "Use only the exact authorized workspace binding.",
            allowedPaths: ["README.md"],
            validationCommands: tools.contains("runCommand") ? ["printf 'local-worker-command\\n'"] : [],
            project: try .init(selection: selection),
            worktree: worktree,
            scope: .init(toolNames: tools, approvalMode: approvalMode)
        )
        return Prepared(task: try await store.create(draft), checkout: checkout)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
