import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeLocalWorkerExecutionTests: XCTestCase {
    func testDeliveredToolSequenceCreatesRestartCheckpoint() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let harness = try await fixture.attachedHarness()

        let firstRead = fixture.readCall()
        let mutation = fixture.replaceCall()
        let command = fixture.commandCall()
        let finalRead = fixture.readCall()
        let steps: [(call: NativeWorkspaceToolCall, result: NativeWorkspaceToolResult, executed: Bool)] = [
            (firstRead, try fixture.readResult(for: firstRead, text: "before\n", fence: harness.binding.publicationFence), false),
            (mutation, try fixture.mutationResult(for: mutation, text: "new value\n", fence: harness.binding.publicationFence), false),
            (command, try fixture.commandResult(fence: harness.binding.publicationFence), true),
            (finalRead, try fixture.readResult(for: finalRead, text: "new value\n", fence: harness.binding.publicationFence), false),
        ]

        for step in steps {
            let reference = try await harness.bridge.commit(step.call, step.result, step.executed)
            try await harness.bridge.resolve(reference, .delivered)
        }

        let stored = try await harness.storedTask()
        XCTAssertEqual(stored.receipts.map(\.sequence), [1, 2, 3, 4])
        XCTAssertEqual(stored.receipts.map(\.kind), [.read, .mutation, .command, .read])
        XCTAssertEqual(stored.receipts.map(\.delivery), [.delivered, .delivered, .delivered, .delivered])
        XCTAssertEqual(stored.receipts.map(\.callID), steps.map(\.call.callID))
        XCTAssertEqual(stored.receipts[2].commandID, fixture.validationCommandID)
        XCTAssertEqual(stored.receipts[2].command.exitCode, 0)
        XCTAssertEqual(stored.receipts[3].path, "README.md")
        XCTAssertEqual(stored.receipts[3].sha256, fixture.digest("new value\n"))
        let checkpoint = try XCTUnwrap(stored.resumeCheckpoint)
        XCTAssertEqual(checkpoint.attempt, harness.task.attempt)
        XCTAssertEqual(checkpoint.deliveredReceiptSequence, 4)
        XCTAssertEqual(checkpoint.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(checkpoint.receiptCount, 4)
        XCTAssertEqual(checkpoint.stage, "Task history through attempt 1, receipt 4")
        XCTAssertTrue(checkpoint.untrustedSummary.contains("README.md"))
        XCTAssertTrue(checkpoint.untrustedSummary.contains("Sources/App.swift"))
        XCTAssertFalse(checkpoint.untrustedSummary.contains(fixture.validationCommand))
        XCTAssertFalse(checkpoint.untrustedSummary.contains("Focused check passed"))
        let expectedDigest = try await harness.store.taskHistoryResumeCheckpointDigest(
            taskID: harness.task.id,
            attempt: harness.task.attempt,
            deliveredReceiptSequence: 4
        )
        XCTAssertEqual(checkpoint.sourceDigest, expectedDigest)
    }

    func testReadReceiptIsPendingUntilExactDeliveryResolution() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let harness = try await fixture.attachedHarness()
        let call = fixture.readCall()
        let result = try fixture.readResult(for: call, text: "local receipt evidence\n",
                                             fence: harness.binding.publicationFence)

        let reference = try await harness.bridge.commit(call, result, false)
        XCTAssertEqual(reference.taskID, harness.task.id)
        XCTAssertEqual(reference.attempt, harness.task.attempt)
        XCTAssertEqual(reference.sequence, 1)
        XCTAssertEqual(reference.callID, call.callID)

        var stored = try await harness.storedTask()
        let pending = try XCTUnwrap(stored.receipts.first)
        XCTAssertEqual(pending.kind, .read)
        XCTAssertEqual(pending.delivery, .pending)
        XCTAssertEqual(pending.path, "README.md")
        XCTAssertEqual(pending.byteCount, "local receipt evidence\n".utf8.count)
        XCTAssertEqual(pending.sha256, fixture.digest("local receipt evidence\n"))
        XCTAssertNil(stored.resumeCheckpoint)

        try await harness.bridge.resolve(reference, .delivered)
        stored = try await harness.storedTask()
        XCTAssertEqual(stored.receipts.count, 1)
        XCTAssertEqual(stored.receipts.first?.delivery, .delivered)
        let checkpoint = try XCTUnwrap(stored.resumeCheckpoint)
        XCTAssertEqual(checkpoint.deliveredReceiptSequence, 1)
        XCTAssertEqual(checkpoint.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(checkpoint.receiptCount, 1)
        XCTAssertEqual(checkpoint.stage, "Task history through attempt 1, receipt 1")

        let reopenedStore = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let restoredTasks = try await reopenedStore.tasks()
        let restored = try XCTUnwrap(restoredTasks.first)
        XCTAssertEqual(restored.resumeCheckpoint, checkpoint)
    }

    func testCheckpointWaitsForTheContiguousDeliveredReceiptPrefix() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let harness = try await fixture.attachedHarness()
        let first = fixture.readCall()
        let second = fixture.readCall()
        let firstReference = try await harness.bridge.commit(
            first,
            fixture.readResult(for: first, text: "first\n", fence: harness.binding.publicationFence),
            false
        )
        let secondReference = try await harness.bridge.commit(
            second,
            fixture.readResult(for: second, text: "second\n", fence: harness.binding.publicationFence),
            false
        )

        try await harness.bridge.resolve(secondReference, .delivered)
        var stored = try await harness.storedTask()
        XCTAssertNil(stored.resumeCheckpoint)

        try await harness.bridge.resolve(firstReference, .delivered)
        stored = try await harness.storedTask()
        XCTAssertEqual(stored.resumeCheckpoint?.deliveredReceiptSequence, 2)
        XCTAssertEqual(stored.resumeCheckpoint?.evidenceVersion, .taskHistoryV2)
        XCTAssertEqual(stored.resumeCheckpoint?.receiptCount, 2)
    }

    func testReplaceFileRequiresVerifiedInScopeHostReceipt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let harness = try await fixture.attachedHarness()

        let malformed = fixture.replaceCall()
        await assertCommitRejected(
            harness.bridge,
            call: malformed,
            result: .init(success: true, output: "not a host receipt", publicationFence: harness.binding.publicationFence),
            commandExecuted: false
        )

        let unverified = fixture.replaceCall()
        await assertCommitRejected(
            harness.bridge,
            call: unverified,
            result: try fixture.mutationResult(for: unverified, text: "new value\n", status: "written", fence: harness.binding.publicationFence),
            commandExecuted: false
        )

        let outOfScope = fixture.replaceCall(path: "Secrets.txt")
        await assertCommitRejected(
            harness.bridge,
            call: outOfScope,
            result: try fixture.mutationResult(for: outOfScope, text: "new value\n", fence: harness.binding.publicationFence),
            commandExecuted: false
        )
        let rejectedStored = try await harness.storedTask()
        XCTAssertTrue(rejectedStored.receipts.isEmpty)

        let accepted = fixture.replaceCall()
        let reference = try await harness.bridge.commit(
            accepted,
            fixture.mutationResult(for: accepted, text: "new value\n", fence: harness.binding.publicationFence),
            false
        )
        XCTAssertEqual(reference.sequence, 1)
        let acceptedStored = try await harness.storedTask()
        let receipt = try XCTUnwrap(acceptedStored.receipts.first)
        XCTAssertEqual(receipt.kind, .mutation)
        XCTAssertEqual(receipt.path, "Sources/App.swift")
        XCTAssertEqual(receipt.byteCount, "new value\n".utf8.count)
        XCTAssertEqual(receipt.sha256, fixture.digest("new value\n"))
    }

    func testPartialHunkMutationIsRecordedByPublicationBridge() async throws {
        var fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("FusionWorkerPartialReview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let sourceDirectory = workspace.appendingPathComponent("Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        let sourceURL = sourceDirectory.appendingPathComponent("App.swift")
        let original = "first\nkeep\nlast\n"
        let proposed = "FIRST\nkeep\nLAST\n"
        let partial = "first\nkeep\nLAST\n"
        try Data(original.utf8).write(to: sourceURL)
        let host = try NativeAgentWorkspaceHost(rootURL: workspace, allowsEditing: true)
        fixture.runtimeGrantID = host.grantID
        let harness = try await fixture.attachedHarness()
        let call = NativeWorkspaceToolCall(
            callID: UUID().uuidString.lowercased(), grantID: host.grantID, toolName: "replaceFile",
            arguments: .init(path: "Sources/App.swift", text: proposed, expectedHash: fixture.digest(original))
        )
        let review = try await host.prepareMutation(call)
        let selected = try await host.selectMutationHunks(reviewID: review.id, call: call, hunkIDs: [1])
        XCTAssertEqual(selected.newText, partial)
        let result = await host.commitMutation(
            reviewID: selected.id, authorization: try .init(grantID: host.grantID)
        )
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try Data(contentsOf: sourceURL), Data(partial.utf8))
        let proof = try XCTUnwrap(result.selectedMutation)
        XCTAssertNoThrow(try NativeSubscriptionMutationReceipt.validate(Data(result.output.utf8), call: call, selected: proof))
        let fencedResult = NativeWorkspaceToolResult(
            success: result.success, output: result.output,
            publicationFence: harness.binding.publicationFence, selectedMutation: proof
        )
        let reference = try await harness.bridge.commit(call, fencedResult, false)
        try await harness.bridge.resolve(reference, .delivered)
        let stored = try await harness.storedTask()
        let receipt = try XCTUnwrap(stored.receipts.first)
        XCTAssertEqual(receipt.kind, .mutation)
        XCTAssertEqual(receipt.delivery, .delivered)
        XCTAssertEqual(receipt.path, "Sources/App.swift")
        XCTAssertEqual(receipt.byteCount, partial.utf8.count)
        XCTAssertEqual(receipt.sha256, fixture.digest(partial))
    }

    func testCommandReceiptRequiresExecutedNativeCommandAndRetainsStructuredEvidence() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let harness = try await fixture.attachedHarness()
        let skipped = fixture.commandCall()
        let result = try fixture.commandResult(fence: harness.binding.publicationFence)

        await assertCommitRejected(harness.bridge, call: skipped, result: result, commandExecuted: false)
        let rejectedStored = try await harness.storedTask()
        XCTAssertTrue(rejectedStored.receipts.isEmpty)

        let executed = fixture.commandCall()
        let reference = try await harness.bridge.commit(executed, result, true)
        XCTAssertEqual(reference.sequence, 1)
        let acceptedStored = try await harness.storedTask()
        let receipt = try XCTUnwrap(acceptedStored.receipts.first)
        XCTAssertEqual(receipt.kind, .command)
        XCTAssertEqual(receipt.command.status, "completed")
        XCTAssertEqual(receipt.command.exitCode, 0)
        XCTAssertTrue(receipt.command.launched)
        XCTAssertEqual(receipt.command.outputDigest, fixture.digest("Focused check passed.\n"))
        XCTAssertEqual(receipt.command.outputExcerpt, "Focused check passed.\n")
        XCTAssertEqual(receipt.commandID, fixture.validationCommandID)
        let declaration = try NativeLocalWorkerTaskStore.ValidationCommand(
            id: fixture.validationCommandID, command: fixture.validationCommand
        )
        XCTAssertEqual(receipt.commandDefinitionDigest, declaration.definitionDigest)
    }

    func testCommandReceiptKeepsSafeOutputBelowTheExcerptLimit() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let harness = try await fixture.attachedHarness()
        let rawOutput = "line one\r\nline two\u{001B}[2K\n"
        let call = fixture.commandCall()
        let result = try fixture.commandResult(output: rawOutput, fence: harness.binding.publicationFence)

        _ = try await harness.bridge.commit(call, result, true)
        let stored = try await harness.storedTask()
        let receipt = try XCTUnwrap(stored.receipts.first)
        let excerpt = try XCTUnwrap(receipt.command.outputExcerpt)
        XCTAssertEqual(receipt.command.outputDigest, fixture.digest(rawOutput))
        XCTAssertEqual(excerpt, "line one\nline two[2K\n")
        XCTAssertFalse(excerpt.contains("\r"))
        XCTAssertFalse(excerpt.contains("\u{001B}"))
        XCTAssertFalse(excerpt.contains("\u{FFFD}"))
    }

    func testCommandReceiptTruncatesToASafeTailContainingTheFinalFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let harness = try await fixture.attachedHarness()
        let failure = "TEST FAILURE: expected final diagnostic\n"
        let rawOutput = String(repeating: "🧱", count: 600) + failure
        let call = fixture.commandCall()
        let result = try fixture.commandResult(output: rawOutput, fence: harness.binding.publicationFence)

        _ = try await harness.bridge.commit(call, result, true)
        let stored = try await harness.storedTask()
        let excerpt = try XCTUnwrap(stored.receipts.first?.command.outputExcerpt)
        XCTAssertLessThanOrEqual(excerpt.utf8.count, NativeLocalWorkerTaskStore.maximumCommandOutputExcerptBytes)
        XCTAssertTrue(excerpt.hasPrefix("[... output truncated; tail retained ...]\n"))
        XCTAssertTrue(excerpt.contains(failure))
        XCTAssertFalse(excerpt.contains("\u{FFFD}"))
    }

    func testCommandReceiptKeepsEmptyAndWhitespaceExcerptSemantics() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let harness = try await fixture.attachedHarness()
        let empty = fixture.commandCall()
        let whitespace = fixture.commandCall()

        _ = try await harness.bridge.commit(
            empty,
            try fixture.commandResult(output: "", fence: harness.binding.publicationFence),
            true
        )
        _ = try await harness.bridge.commit(
            whitespace,
            try fixture.commandResult(output: " \t\n", fence: harness.binding.publicationFence),
            true
        )

        let receipts = try await harness.storedTask().receipts
        XCTAssertNil(receipts[0].command.outputExcerpt)
        XCTAssertEqual(receipts[1].command.outputExcerpt, " \t\n")
    }

    func testDeclaredCommandRejectsRawShellUnknownIDAndPathBeforeItsHostRuns() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let invocations = HandlerInvocationRecorder()
        let harness = try await fixture.attachedHarness { _, _ in
            invocations.record()
            return .init(success: true, output: "The command host must not run.")
        }
        let invalidCalls = [
            NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: fixture.runtimeGrantID,
                                    toolName: "runCommand", arguments: .init(path: ".", command: fixture.validationCommand)),
            NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: fixture.runtimeGrantID,
                                    toolName: "runCommand", arguments: .init(path: ".", commandID: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee")),
            NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: fixture.runtimeGrantID,
                                    toolName: "runCommand", arguments: .init(path: "subdir", commandID: fixture.validationCommandID)),
        ]
        for call in invalidCalls {
            let result = await harness.binding.handler(call, .unmanaged)
            XCTAssertFalse(result.success)
            XCTAssertEqual(result.output, NativeLocalWorkerExecution.scopeDeniedOutput)
        }
        XCTAssertEqual(invocations.count, 0)
    }

    func testRepeatedCallIDAndOutOfScopeCallCannotAppendSecondReceipt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let harness = try await fixture.attachedHarness()
        let first = fixture.readCall()
        let firstResult = try fixture.readResult(for: first, text: "first\n", fence: harness.binding.publicationFence)
        _ = try await harness.bridge.commit(first, firstResult, false)

        await assertCommitRejected(harness.bridge, call: first, result: firstResult, commandExecuted: false)
        let escaped = fixture.readCall(path: "Secrets.txt")
        await assertCommitRejected(
            harness.bridge,
            call: escaped,
            result: try fixture.readResult(for: escaped, text: "secret\n", fence: harness.binding.publicationFence),
            commandExecuted: false
        )

        let stored = try await harness.storedTask()
        XCTAssertEqual(stored.receipts.count, 1)
        XCTAssertEqual(stored.receipts.first?.callID, first.callID)
        XCTAssertEqual(stored.nextReceiptSequence, 2)
    }

    func testAttachedBindingRejectsOutOfScopeMutationBeforeHostAndPersistsNoMutationReceipt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let invocations = HandlerInvocationRecorder()
        let harness = try await fixture.attachedHarness { _, _ in
            invocations.record()
            return .init(success: true, output: "The out-of-scope handler must not run.")
        }
        let outOfScope = fixture.replaceCall(path: "Secrets.txt")

        let rejected = await harness.binding.handler(outOfScope, .unmanaged)
        XCTAssertFalse(rejected.success)
        XCTAssertEqual(rejected.output, NativeLocalWorkerExecution.scopeDeniedOutput)
        XCTAssertTrue(rejected.publicationFence === harness.binding.publicationFence)
        XCTAssertEqual(invocations.count, 0)

        let reference = try await harness.bridge.commit(outOfScope, rejected, false)
        XCTAssertEqual(reference.sequence, 1)
        let stored = try await harness.storedTask()
        let receipt = try XCTUnwrap(stored.receipts.first)
        XCTAssertEqual(receipt.kind, .noMutation)
        XCTAssertEqual(receipt.delivery, .pending)
        XCTAssertEqual(receipt.detail, "Task scope denied this tool, path, or command before native execution.")
        XCTAssertEqual(receipt.path, "")
        XCTAssertEqual(receipt.byteCount, -1)
    }

    func testRevokedDeliveryResolvesExactReceiptWithoutReusingSequence() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let harness = try await fixture.attachedHarness()
        let first = fixture.readCall()
        let firstReference = try await harness.bridge.commit(
            first,
            fixture.readResult(for: first, text: "before revocation\n", fence: harness.binding.publicationFence),
            false
        )
        try await harness.bridge.resolve(firstReference, .notDeliveredAfterRevocation)

        let second = fixture.readCall()
        let secondReference = try await harness.bridge.commit(
            second,
            fixture.readResult(for: second, text: "after revocation\n", fence: harness.binding.publicationFence),
            false
        )
        XCTAssertEqual(firstReference.sequence, 1)
        XCTAssertEqual(secondReference.sequence, 2)
        XCTAssertNotEqual(firstReference.callID, secondReference.callID)

        let stored = try await harness.storedTask()
        XCTAssertEqual(stored.receipts.map(\.sequence), [1, 2])
        XCTAssertEqual(stored.receipts.map(\.delivery), [.notDeliveredAfterRevocation, .pending])
        XCTAssertEqual(stored.receipts[0].callID, firstReference.callID)
        XCTAssertEqual(stored.receipts[1].callID, secondReference.callID)
        XCTAssertNil(stored.resumeCheckpoint,
                     "A revoked receipt or later pending outcome must clear automatic task-history context.")
    }

    func testInactiveTaskCannotCreateExecution() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let ready = try await store.create(fixture.draft(), now: 1)
        XCTAssertThrowsError(try NativeLocalWorkerExecution(store: store, activeTask: ready,
                                                            revalidatedSelection: fixture.selection()))
    }

    func testExecutionRequiresFreshExactProjectSelectionWithoutConflatingAgentGrant() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = try NativeLocalWorkerTaskStore(rootURL: fixture.root)
        let ready = try await store.create(fixture.draft(), now: 1)
        let active = try await store.beginAfterFreshRevalidation(taskID: ready.id, now: 2)

        // The binding has a fresh per-agent-run grant. It must not be compared
        // to the durable ProjectSelectionContext grant.
        XCTAssertNoThrow(try NativeLocalWorkerExecution(store: store, activeTask: active,
                                                         revalidatedSelection: fixture.selection()))

        XCTAssertThrowsError(try NativeLocalWorkerExecution(
            store: store,
            activeTask: active,
            revalidatedSelection: fixture.selection(grantRevision: 2)
        ))
    }

    func testProjectSnapshotRetainsOnlyInertCurrentSelectionComparisonFields() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let selection = fixture.selection(persistence: .remembered)
        let snapshot = try NativeLocalWorkerTaskStore.ProjectSnapshot(selection: selection)

        XCTAssertEqual(snapshot.profileID, fixture.profileID.rawValue.uuidString.lowercased())
        XCTAssertEqual(snapshot.grantID, fixture.projectGrantID.rawValue.uuidString.lowercased())
        XCTAssertEqual(snapshot.grantRevision, 1)
        XCTAssertEqual(snapshot.rootIdentity, "AQIDBA")
        XCTAssertEqual(snapshot.displayName, "Project")
        XCTAssertEqual(snapshot.persistence, "remembered")
        XCTAssertTrue(try snapshot.matches(selection))
        XCTAssertFalse(try snapshot.matches(fixture.selection(grantRevision: 2)))
    }

    private func assertCommitRejected(
        _ bridge: NativeWorkspaceToolPublicationBridge,
        call: NativeWorkspaceToolCall,
        result: NativeWorkspaceToolResult,
        commandExecuted: Bool
    ) async {
        do {
            _ = try await bridge.commit(call, result, commandExecuted)
            XCTFail("Expected Local Worker receipt commit to be rejected")
        } catch {
            // The executor's validation error is deliberately not a transport
            // contract. The durable-store observation below proves no receipt
            // was appended when a caller needs that fact.
        }
    }

    private struct Harness {
        let store: NativeLocalWorkerTaskStore
        let task: NativeLocalWorkerTaskStore.Task
        let binding: NativeWorkspaceRunBinding
        let bridge: NativeWorkspaceToolPublicationBridge

        func storedTask() async throws -> NativeLocalWorkerTaskStore.Task {
            let tasks = try await store.tasks()
            return try XCTUnwrap(tasks.first)
        }
    }

    private final class HandlerInvocationRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var invocationCount = 0

        var count: Int { lock.withLock { invocationCount } }
        func record() { lock.withLock { invocationCount += 1 } }
    }

    private struct Fixture {
        let root: URL
        let projectGrantID = ProjectGrantID(UUID(uuidString: "11111111-1111-1111-1111-111111111111")!)
        var runtimeGrantID = "12345678-1234-1234-1234-123456789abc"
        let profileID = LocalProfileID(UUID(uuidString: "22222222-2222-2222-2222-222222222222")!)
        let rootIdentity = try! ProjectFileIdentity(bytes: Data([1, 2, 3, 4]))
        let validationCommand = "swift test --filter NativeLocalWorkerExecutionTests"
        let validationCommandID = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"

        init() throws {
            root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("FusionLocalWorkerExecution-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            guard chmod(root.path, 0o700) == 0 else { throw POSIXError(.EPERM) }
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }

        func digest(_ text: String) -> String {
            SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        func draft() throws -> NativeLocalWorkerTaskStore.Draft {
            try .init(
                brief: "Read, update, and verify the selected worktree files.",
                compactPlan: "Use host receipts for every result and report only persisted evidence.",
                allowedPaths: ["README.md", "Sources/App.swift"],
                validationCommands: [validationCommand], validationCommandIDs: [validationCommandID],
                project: try .init(selection: selection()),
                worktree: .init(relativePath: ".", repositoryIdentity: "repository", rootIdentity: "worktree",
                                baseHEAD: String(repeating: "a", count: 40), branch: "codex/local-worker-execution-tests",
                                statusDigest: String(repeating: "b", count: 64)),
                scope: .init(toolNames: ["readFile", "replaceFile", "runCommand"], approvalMode: "fullAccess")
            )
        }

        func selection(grantRevision: UInt64 = 1,
                       persistence: ProjectGrantPersistence = .sessionOnly) -> ProjectSelectionContext {
            .init(requestID: UUID(), windowID: UUID(), profileID: profileID,
                  grantID: projectGrantID, grantRevision: grantRevision,
                  rootIdentity: rootIdentity, displayName: "Project", persistence: persistence)
        }

        func binding(handler: @escaping NativeWorkspaceToolHandler) throws -> NativeWorkspaceRunBinding {
            let configuration = try NativeWorkspaceConfiguration(
                grantID: runtimeGrantID,
                tools: ["readFile", "replaceFile", "runCommand"],
                projectName: "Project",
                declaredCommandIDs: [validationCommandID]
            )
            return try NativeWorkspaceRunBinding(configuration: configuration, handler: handler)
        }

        func attachedHarness() async throws -> Harness {
            try await attachedHarness { _, _ in
                .init(success: false, output: "Fixture handler is not invoked by bridge tests.")
            }
        }

        func attachedHarness(handler: @escaping NativeWorkspaceToolHandler) async throws -> Harness {
            let store = try NativeLocalWorkerTaskStore(rootURL: root)
            let task = try await store.create(draft(), now: 1)
            let active = try await store.beginAfterFreshRevalidation(taskID: task.id, now: 2)
            let execution = try NativeLocalWorkerExecution(store: store, activeTask: active,
                                                            revalidatedSelection: selection())
            let binding = try await execution.attaching(to: try binding(handler: handler))
            return try .init(store: store, task: active, binding: binding,
                             bridge: XCTUnwrap(binding.publicationBridge))
        }

        func readCall(path: String = "README.md") -> NativeWorkspaceToolCall {
            .init(callID: UUID().uuidString.lowercased(), grantID: runtimeGrantID, toolName: "readFile",
                  arguments: .init(path: path))
        }

        func replaceCall(path: String = "Sources/App.swift") -> NativeWorkspaceToolCall {
            .init(callID: UUID().uuidString.lowercased(), grantID: runtimeGrantID, toolName: "replaceFile",
                  arguments: .init(path: path, text: "new value\n", expectedHash: String(repeating: "a", count: 64)))
        }

        func commandCall() -> NativeWorkspaceToolCall {
            .init(callID: UUID().uuidString.lowercased(), grantID: runtimeGrantID, toolName: "runCommand",
                  arguments: .init(path: ".", commandID: validationCommandID))
        }

        func readResult(for call: NativeWorkspaceToolCall, text: String,
                        fence: NativeWorkspacePublicationFence) throws -> NativeWorkspaceToolResult {
            .init(success: true, output: try json([
                "path": call.arguments.path,
                "text": text,
                "byteCount": text.utf8.count,
                "sha256": digest(text),
            ]), publicationFence: fence)
        }

        func mutationResult(for call: NativeWorkspaceToolCall, text: String,
                            status: String = "written-and-verified",
                            fence: NativeWorkspacePublicationFence) throws -> NativeWorkspaceToolResult {
            .init(success: true, output: try json([
                "path": call.arguments.path,
                "byteCount": text.utf8.count,
                "sha256": digest(text),
                "recoveryPath": ".fusion-agent-recovery-\(UUID().uuidString.lowercased())",
                "status": status,
            ]), publicationFence: fence)
        }

        func commandResult(output: String = "Focused check passed.\n",
                           fence: NativeWorkspacePublicationFence) throws -> NativeWorkspaceToolResult {
            .init(success: true, output: try json([
                "status": "completed",
                "output": output,
                "exitCode": 0,
                "truncated": false,
                "timedOut": false,
                "cancelled": false,
                "launched": true,
                "cleanupIncomplete": false,
                "workspaceChanged": false,
                "message": "Focused check passed.",
            ]), publicationFence: fence)
        }

        private func json(_ object: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        }
    }
}
