import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceAgentAccessTests: XCTestCase {
    func test75EFailedDurableCommitCannotPublishOrRetainBroaderGrant() async throws {
        for adopting in [false, true] {
            let url = try fixture()
            defer { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) }
            let host = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: true)
            let selected = selection(host), store = NativeAgentWorkspaceAccessStore()
            if !adopting { await store.replaceHost(host, selection: selected) }
            else { await host.revoke() }
            var commits = 0
            let reject: @MainActor () async -> Bool = { commits += 1; return false }
            if adopting {
                store.adoptSelectedFolder(url: url, selection: selected, chatMode: .askForApproval,
                    capabilities: .readWriteCommands, commitGrant: reject, isCurrent: { true })
            } else {
                store.folderChoiceOverride = { done in done(url) }
                store.choose(window: nil, selection: selected, allowEditing: false, allowCommands: false,
                    commitGrant: reject, isCurrent: { true })
            }
            for _ in 0..<200 where store.isPreparingProjectAccess { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(commits, 1)
            XCTAssertFalse(store.isEnabled(for: selected))
            XCTAssertFalse(store.allowsEditing)
            XCTAssertFalse(store.allowsCommands)
            XCTAssertEqual(store.errorMessage, "Project access could not be saved. Grant access again to continue.")
            store.disconnect()
        }
    }

    func test75F11RejectedStaleCallerPreservesTheCurrentChatsGrant() async throws {
        let url = try fixture()
        defer { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) }
        let host = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: true)
        let commands = try NativeAgentCommandHost(rootURL: url, grantID: host.grantID)
        let selected = selection(host), store = NativeAgentWorkspaceAccessStore()
        store.selectChatApprovalMode(.fullAccess)
        await store.replaceHost(host, selection: selected, commands: commands)
        let original = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        let sendAuthorityIsCurrent = store.captureSendAuthority()

        XCTAssertNil(try store.binding(selection: selected, isCurrent: { false }),
                     "A stale presentation cannot acquire a binding")

        XCTAssertTrue(store.isEnabled(for: selected), "Rejecting that caller must not discard this chat's current grant")
        XCTAssertTrue(store.hasCurrentRootIdentity(for: selected))
        XCTAssertTrue(store.allowsEditing)
        XCTAssertTrue(store.allowsCommands)
        XCTAssertTrue(sendAuthorityIsCurrent())
        XCTAssertTrue(original.publicationFence.authorize(grantID: original.configuration.grantId))
        let retained = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        XCTAssertEqual(retained.configuration, original.configuration)
        let result = await call(original)
        XCTAssertTrue(result.success, result.output)
        store.disconnect()
    }

    func test75F11SynchronousRootPreflightRefusesMovedReplacedLinkedAndDisconnectedRoots() async throws {
        let url = try fixture()
        let moved = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + "-moved")
        defer { trash(url); trash(moved) }
        let host = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: true)
        let selected = selection(host), store = NativeAgentWorkspaceAccessStore()
        XCTAssertFalse(store.hasCurrentRootIdentity(for: selected))
        await store.replaceHost(host, selection: selected)
        XCTAssertTrue(store.hasCurrentRootIdentity(for: selected))
        XCTAssertFalse(store.hasCurrentRootIdentity(for: selection(host)))
        try FileManager.default.moveItem(at: url, to: moved)
        XCTAssertFalse(store.hasCurrentRootIdentity(for: selected))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        XCTAssertFalse(store.hasCurrentRootIdentity(for: selected))
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: moved)
        XCTAssertFalse(store.hasCurrentRootIdentity(for: selected), "A path alias cannot replace the captured root")
        XCTAssertTrue(store.isEnabled(for: selected), "The check reports identity only; it never mutates grant ownership")
        store.disconnect()
        XCTAssertFalse(store.hasCurrentRootIdentity(for: selected))
    }

    func testRepeatedReadAdoptionDoesNotDowngradeSameSelectionOrRevokeCapturedBinding() async throws {
        let url = try fixture(); defer { try? FileManager.default.removeItem(at: url) }
        let host = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: true)
        let commands = try NativeAgentCommandHost(rootURL: url, grantID: host.grantID)
        let selected = selection(host), store = NativeAgentWorkspaceAccessStore()
        await store.replaceHost(host, selection: selected, commands: commands)
        let captured = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))

        store.adoptSelectedFolder(url: url, selection: selected, isCurrent: { true })
        XCTAssertFalse(store.isPreparingReadAccess(for: selected))
        await Task.yield()
        let retained = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        XCTAssertEqual(retained.configuration.grantId, captured.configuration.grantId)
        XCTAssertEqual(retained.configuration.tools, captured.configuration.tools)
        XCTAssertTrue(store.allowsEditing)
        XCTAssertTrue(store.allowsCommands)
        let result = await call(captured)
        XCTAssertTrue(result.success, result.output)
        store.disconnect()
    }

    func testClosingSideChatPreservesTheSurvivingChatsProjectGrant() async throws {
        let url = try fixture(); defer { try? FileManager.default.removeItem(at: url) }
        let workspace = WorkspaceStore()
        workspace.requestPreset(.twoChats)
        let survivor = workspace.layout.panes[0].id, removed = workspace.layout.panes[1].id
        let host = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: true)
        let selected = selection(host)
        await workspace.agentAccess.replaceHost(host, selection: selected)
        let binding = try XCTUnwrap(workspace.agentAccess.binding(selection: selected, isCurrent: {
            !workspace.isClosed && !workspace.isInputFrozen && workspace.layout.panes.contains { $0.id == survivor }
        }))
        let removedBinding = try XCTUnwrap(workspace.agentAccess.binding(selection: selected, isCurrent: {
            !workspace.isClosed && !workspace.isInputFrozen && workspace.layout.panes.contains { $0.id == removed }
        }))

        workspace.requestClose(removed)

        XCTAssertEqual(workspace.layout.panes.map(\.id), [survivor])
        XCTAssertFalse(workspace.isInputFrozen)
        XCTAssertTrue(workspace.agentAccess.isEnabled(for: selected))
        let retained = try XCTUnwrap(workspace.agentAccess.binding(selection: selected, isCurrent: { true }))
        XCTAssertEqual(retained.configuration.grantId, binding.configuration.grantId)
        XCTAssertEqual(retained.configuration.tools, binding.configuration.tools)
        let result = await call(binding)
        XCTAssertTrue(result.success, result.output)
        let stale = await call(removedBinding)
        XCTAssertFalse(stale.success)
        workspace.agentAccess.disconnect()
    }

    func testWindowCloseAndQuitFreezeStillRevokeProjectAccess() async throws {
        for quitting in [false, true] {
            let url = try fixture(); defer { try? FileManager.default.removeItem(at: url) }
            let workspace = WorkspaceStore()
            workspace.nativeCloseIsProtected = { true }
            let host = try NativeAgentWorkspaceHost(rootURL: url)
            let selected = selection(host)
            await workspace.agentAccess.replaceHost(host, selection: selected)
            let binding = try XCTUnwrap(workspace.agentAccess.binding(selection: selected, isCurrent: { true }))

            if quitting {
                let preparation = try XCTUnwrap(workspace.prepareForNativeQuit())
                XCTAssertTrue(preparation.freeze())
            } else {
                XCTAssertTrue(workspace.requestNativeWindowClose(retry: {}))
            }

            XCTAssertTrue(workspace.isInputFrozen)
            XCTAssertFalse(workspace.agentAccess.isEnabled(for: selected))
            let stale = await call(binding)
            XCTAssertFalse(stale.success)
            _ = await workspace.finishNativeClose()?.value
        }
    }

    func testFreshSelectedFolderAutomaticallyGrantsOnlyReadToolsAndProjectName() async throws {
        let url = try fixture(); defer { try? FileManager.default.removeItem(at: url) }
        let identityHost = try NativeAgentWorkspaceHost(rootURL: url)
        let selected = selection(identityHost), store = NativeAgentWorkspaceAccessStore()
        await identityHost.revoke()
        store.adoptSelectedFolder(url: url, selection: selected, isCurrent: { true })
        XCTAssertTrue(store.isPreparingReadAccess(for: selected))
        XCTAssertThrowsError(try store.binding(selection: selected, isCurrent: { true })) {
            XCTAssertEqual($0 as? NativeRuntimeError, .projectAccessPreparing)
        }
        for _ in 0..<200 where !store.isEnabled(for: selected) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(store.isPreparingReadAccess(for: selected))
        let firstChat = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        let newChat = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        XCTAssertEqual(newChat.configuration.tools, NativeAgentWorkspaceHost.advertisedToolNames)
        XCTAssertEqual(newChat.configuration.projectName, selected.displayName)
        XCTAssertEqual(firstChat.configuration.grantId, newChat.configuration.grantId)
        XCTAssertFalse(store.allowsEditing); XCTAssertFalse(store.allowsCommands)
        let result = await call(newChat); XCTAssertTrue(result.success)
        store.disconnect()
        let stale = await call(firstChat); XCTAssertFalse(stale.success)
    }

    func testSelectedFolderWrongRootStaleDisconnectAndUnavailableNeverGrant() async throws {
        let first = try fixture(), second = try fixture()
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        let identityHost = try NativeAgentWorkspaceHost(rootURL: first)
        let selected = selection(identityHost); await identityHost.revoke()
        for mode in 0..<4 {
            let store = NativeAgentWorkspaceAccessStore(), owner = AccessOwnerState()
            let url = mode == 0 ? second : mode == 3 ? first.appendingPathComponent("missing") : first
            store.adoptSelectedFolder(url: url, selection: selected, isCurrent: { owner.active })
            if mode == 1 { owner.active = false }
            if mode == 2 { store.disconnect() }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertFalse(store.isPreparingReadAccess(for: selected), "mode \(mode)")
            XCTAssertFalse(store.isEnabled(for: selected), "mode \(mode)")
            XCTAssertNil(try store.binding(selection: selected, isCurrent: { owner.active }))
            if mode == 3 { XCTAssertNotNil(store.errorMessage) }
            store.disconnect()
        }
    }

    func testNewerReadAdoptionAndDisconnectCannotBeClearedByOlderQueuedWork() async throws {
        let first = try fixture(), second = try fixture()
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        let firstHost = try NativeAgentWorkspaceHost(rootURL: first)
        let secondHost = try NativeAgentWorkspaceHost(rootURL: second)
        let firstSelection = selection(firstHost), secondSelection = selection(secondHost)
        await firstHost.revoke(); await secondHost.revoke()
        let store = NativeAgentWorkspaceAccessStore()
        // Both requests are queued without yielding the actor. The older task
        // must neither publish its root nor clear the newer pending token.
        store.adoptSelectedFolder(url: first, selection: firstSelection, isCurrent: { true })
        store.adoptSelectedFolder(url: second, selection: secondSelection, isCurrent: { true })
        XCTAssertFalse(store.isPreparingReadAccess(for: firstSelection))
        XCTAssertTrue(store.isPreparingReadAccess(for: secondSelection))
        XCTAssertThrowsError(try store.binding(selection: secondSelection, isCurrent: { true })) {
            XCTAssertEqual($0 as? NativeRuntimeError, .projectAccessPreparing)
        }
        for _ in 0..<200 where !store.isEnabled(for: secondSelection) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(store.isEnabled(for: secondSelection))
        XCTAssertFalse(store.isEnabled(for: firstSelection))
        XCTAssertFalse(store.isPreparingReadAccess(for: secondSelection))
        XCTAssertNotNil(try store.binding(selection: secondSelection, isCurrent: { true }))

        store.adoptSelectedFolder(url: first, selection: firstSelection, isCurrent: { true })
        store.disconnect()
        XCTAssertFalse(store.isPreparingReadAccess(for: firstSelection))
        store.adoptSelectedFolder(url: second, selection: secondSelection, isCurrent: { true })
        XCTAssertTrue(store.isPreparingReadAccess(for: secondSelection))
        for _ in 0..<200 where !store.isEnabled(for: secondSelection) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(store.isEnabled(for: secondSelection))
        XCTAssertFalse(store.isPreparingReadAccess(for: secondSelection))
        store.disconnect()
    }

    private func fixture() throws -> URL {
        let url = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("FusionAgentAccess-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        try Data("private fixture content".utf8).write(to: url.appendingPathComponent("value.txt"))
        return url
    }

    private func selection(_ host: NativeAgentWorkspaceHost) -> ProjectSelectionContext {
        .init(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(), grantID: ProjectGrantID(),
              grantRevision: 1, rootIdentity: host.rootIdentity, displayName: host.displayName, persistence: .sessionOnly)
    }

    private func call(_ binding: NativeWorkspaceRunBinding) async -> NativeWorkspaceToolResult {
        await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: binding.configuration.grantId,
            toolName: "readFile", arguments: .init(path: "value.txt")), .unmanaged)
    }

    func testDisconnectImmediatelyInvalidatesRetainedBinding() async throws {
        let url = try fixture(); defer { try? FileManager.default.removeItem(at: url) }
        let host = try NativeAgentWorkspaceHost(rootURL: url), store = NativeAgentWorkspaceAccessStore()
        let selected = selection(host)
        await store.replaceHost(host, selection: selected)
        let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        XCTAssertEqual(binding.configuration.tools, ["listDirectory", "readFile", "readFileRange", "searchFiles"])
        let before = await call(binding)
        XCTAssertTrue(before.success)
        XCTAssertTrue(try XCTUnwrap(before.publicationFence).authorize(grantID: binding.configuration.grantId))
        store.disconnect()
        XCTAssertFalse(try XCTUnwrap(before.publicationFence).authorize(grantID: binding.configuration.grantId))
        XCTAssertFalse(store.isEnabled(for: selected))
        let after = await call(binding)
        XCTAssertFalse(after.success)
        XCTAssertFalse(after.output.contains("private fixture content"))
        XCTAssertNil(try store.binding(selection: selected, isCurrent: { true }))
    }

    func testChangingSelectionRevokesOriginalGrant() async throws {
        let url = try fixture(); defer { try? FileManager.default.removeItem(at: url) }
        let host = try NativeAgentWorkspaceHost(rootURL: url), store = NativeAgentWorkspaceAccessStore()
        let selected = selection(host)
        await store.replaceHost(host, selection: selected)
        let original = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        // The same folder identity with a different request is a different selection.
        XCTAssertNil(try store.binding(selection: selection(host), isCurrent: { true }))
        let stale = await call(original)
        XCTAssertFalse(stale.success)
    }

    func testMismatchedFolderCannotGrantAccess() async throws {
        let first = try fixture(), second = try fixture()
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        let wanted = try NativeAgentWorkspaceHost(rootURL: first)
        let wrong = try NativeAgentWorkspaceHost(rootURL: second), store = NativeAgentWorkspaceAccessStore()
        let selected = selection(wanted)
        await store.replaceHost(wrong, selection: selected)
        XCTAssertFalse(store.isEnabled(for: selected))
        XCTAssertNil(try store.binding(selection: selected, isCurrent: { true }))
        let result = await wrong.execute(.init(callID: UUID().uuidString.lowercased(), grantID: wrong.grantID,
            toolName: "readFile", arguments: .init(path: "value.txt")))
        XCTAssertFalse(result.success)
        await wanted.revoke()
    }

    func testWindowOwnerPredicateInvalidatesRetainedBinding() async throws {
        let url = try fixture(); defer { try? FileManager.default.removeItem(at: url) }
        let host = try NativeAgentWorkspaceHost(rootURL: url), store = NativeAgentWorkspaceAccessStore()
        let selected = selection(host), owner = AccessOwnerState()
        await store.replaceHost(host, selection: selected)
        let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { owner.active }))
        owner.active = false
        let stale = await call(binding)
        XCTAssertFalse(stale.success)
        XCTAssertFalse(stale.output.contains("private fixture content"))
        store.disconnect()
    }

    func testApprovedCreateWritesDiskAndReturnsVerifiedResult() async throws {
        let url = try fixture(); defer { try? FileManager.default.removeItem(at: url) }
        let host = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: true), store = NativeAgentWorkspaceAccessStore()
        let selected = selection(host)
        var releases = 0
        store.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease { releases += 1 } }
        await store.replaceHost(host, selection: selected)
        store.requireApprovalForSession()
        let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        let operation = Task { await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "createFile", arguments: .init(path: "created.swift", text: "print(\"Fusion\")\n")), .unmanaged) }
        let review = try await waitForReview(store)
        XCTAssertEqual(review.newText, "print(\"Fusion\")\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("created.swift").path))
        store.resolveReview(id: review.id, approved: true)
        let result = await operation.value
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try String(contentsOf: url.appendingPathComponent("created.swift"), encoding: .utf8), review.newText)
        XCTAssertEqual(releases, 1)
        XCTAssertFalse(store.isApplying)
        XCTAssertEqual(store.mutationStatus, "Saved and verified: created.swift")
        store.disconnect()
    }

    func testInheritedAndExplicitAskReviewOrdinaryProjectFilesBeforeWriting() async throws {
        for explicit in [false, true] {
            let url = try fixture(); defer { try? FileManager.default.removeItem(at: url) }
            let host = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: true)
            let store = NativeAgentWorkspaceAccessStore()
            let selected = selection(host)
            store.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease {} }
            await store.replaceHost(host, selection: selected)
            if explicit { store.selectChatApprovalMode(.askForApproval) }
            let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
            let path = ".example-settings"
            let target = url.appendingPathComponent(path)
            let operation = Task { await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
                toolName: "createFile", arguments: .init(path: path, text: "synthetic\n")), .unmanaged) }
            defer { operation.cancel(); store.resolveReview(approved: false) }
            let review = try await waitForReview(store)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
            store.resolveReview(id: review.id, approved: true)
            let result = await operation.value
            XCTAssertTrue(result.success, result.output)
            if result.success { XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "synthetic\n") }
            store.disconnect()
        }
    }

    func testDeclineAndDisconnectDrainReviewWithoutWriting() async throws {
        for disconnect in [false, true] {
            let url = try fixture(); defer { try? FileManager.default.removeItem(at: url) }
            let host = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: true), store = NativeAgentWorkspaceAccessStore()
            let selected = selection(host)
            store.acquireMutationLease = { _, _ in XCTFail("Declined edit acquired commit lease"); return NativeAgentEditorMutationLease {} }
            await store.replaceHost(host, selection: selected)
            store.requireApprovalForSession()
            let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
            let operation = Task { await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
                toolName: "createFile", arguments: .init(path: "declined.txt", text: "no")), .unmanaged) }
            let review = try await waitForReview(store)
            if disconnect { store.disconnect() } else { store.resolveReview(id: review.id, approved: false) }
            let result = await operation.value
            XCTAssertFalse(result.success)
            XCTAssertNil(store.pendingReview)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("declined.txt").path))
            store.disconnect()
        }
    }

    func testCancelledApprovalResumesWithoutWrite() async throws {
        let url = try fixture(); defer { try? FileManager.default.removeItem(at: url) }
        let host = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: true), store = NativeAgentWorkspaceAccessStore()
        let selected = selection(host)
        store.acquireMutationLease = { _, _ in XCTFail("Cancelled edit acquired commit lease"); return NativeAgentEditorMutationLease {} }
        await store.replaceHost(host, selection: selected)
        store.requireApprovalForSession()
        let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        let operation = Task { await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "createFile", arguments: .init(path: "cancelled.txt", text: "no")), .unmanaged) }
        _ = try await waitForReview(store)
        operation.cancel()
        let result = await operation.value
        XCTAssertFalse(result.success)
        XCTAssertNil(store.pendingReview)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("cancelled.txt").path))
        store.disconnect()
    }

    func testApprovedFolderCreateAndMoveReachNativeDiskThroughBinding() async throws {
        let url = try fixture(); defer { try? FileManager.default.removeItem(at: url) }
        let host = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: true), store = NativeAgentWorkspaceAccessStore()
        let selected = selection(host)
        var releases = 0
        store.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease { releases += 1 } }
        await store.replaceHost(host, selection: selected)
        store.requireApprovalForSession()
        let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        XCTAssertTrue(binding.configuration.tools.contains("createDirectory"))
        XCTAssertTrue(binding.configuration.tools.contains("movePath"))
        let folder = Task { await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "createDirectory", arguments: .init(path: "Sources")), .unmanaged) }
        let folderReview = try await waitForReview(store)
        XCTAssertEqual(folderReview.operation, .createDirectory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("Sources").path))
        store.resolveReview(id: folderReview.id, approved: true)
        let folderResult = await folder.value
        XCTAssertTrue(folderResult.success, folderResult.output)
        XCTAssertEqual(store.mutationStatus, "Folder created and verified: Sources")

        let move = Task { await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "movePath", arguments: .init(path: "value.txt", destination: "Sources/renamed.txt")), .unmanaged) }
        let moveReview = try await waitForReview(store)
        XCTAssertEqual(moveReview.operation, .moveFile)
        XCTAssertEqual(moveReview.affectedPaths, ["value.txt", "Sources/renamed.txt"])
        XCTAssertEqual(moveReview.oldText, "private fixture content")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.appendingPathComponent("value.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("Sources/renamed.txt").path))
        store.resolveReview(id: moveReview.id, approved: true)
        let moveResult = await move.value
        XCTAssertTrue(moveResult.success, moveResult.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("value.txt").path))
        XCTAssertEqual(try String(contentsOf: url.appendingPathComponent("Sources/renamed.txt"), encoding: .utf8), "private fixture content")
        XCTAssertEqual(store.mutationStatus, "Moved and verified: Sources/renamed.txt")
        XCTAssertEqual(releases, 2)
        store.disconnect()
    }

    func testDecliningPathOperationsPreservesDirectoryAndSource() async throws {
        for name in ["createDirectory", "movePath"] {
            let url = try fixture(); defer { try? FileManager.default.removeItem(at: url) }
            let host = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: true), store = NativeAgentWorkspaceAccessStore()
            let selected = selection(host)
            store.acquireMutationLease = { _, _ in XCTFail("Declined operation acquired lease"); return NativeAgentEditorMutationLease {} }
            await store.replaceHost(host, selection: selected)
            store.requireApprovalForSession()
            let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
            let operation = Task { await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
                toolName: name, arguments: .init(path: name == "movePath" ? "value.txt" : "new-folder",
                    destination: name == "movePath" ? "renamed.txt" : nil)), .unmanaged) }
            let review = try await waitForReview(store)
            store.resolveReview(id: review.id, approved: false)
            let result = await operation.value
            XCTAssertFalse(result.success)
            XCTAssertEqual(try String(contentsOf: url.appendingPathComponent("value.txt"), encoding: .utf8), "private fixture content")
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("new-folder").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("renamed.txt").path))
            store.disconnect()
        }
    }

    func testAskOutsideFolderChoiceOnlyPermitsTheExactEditAndNeverGrantsReading() async throws {
        let project = try fixture(), outside = try fixture()
        defer { trash(project); trash(outside) }
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true)
        let store = NativeAgentWorkspaceAccessStore(), selected = selection(host)
        store.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease {} }
        await store.replaceHost(host, selection: selected)
        let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        XCTAssertEqual(binding.configuration.allowsOutsideEdits, true)
        XCTAssertNil(binding.configuration.allowsOutsidePaths)
        var allowedFolders: [URL] = []
        store.outsideEditChoiceOverride = { folder, done in
            allowedFolders.append(folder)
            done(allowedFolders.count == 1 ? outside : nil)
        }
        let first = outside.appendingPathComponent("first.txt"), second = outside.appendingPathComponent("second.txt")
        let accepted = await binding.handler(outsideCall("createFile", first, binding, text: "synthetic"), .unmanaged)
        let declined = await binding.handler(outsideCall("createFile", second, binding, text: "no"), .unmanaged)
        let refused = await binding.handler(outsideCall("readFile", first, binding), .unmanaged)
        XCTAssertTrue(accepted.success, accepted.output)
        XCTAssertFalse(declined.success, declined.output)
        XCTAssertFalse(refused.success, refused.output)
        XCTAssertEqual(allowedFolders.map(\.path), [outside.path, outside.path])
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "synthetic")
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
    }

    func testApproveForMeRunsSafeOutsideCreateAndAsksBeforeReplacing() async throws {
        let project = try fixture(), outside = try fixture()
        defer { trash(project); trash(outside) }
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true)
        let store = NativeAgentWorkspaceAccessStore(), selected = selection(host)
        store.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease {} }
        await store.replaceHost(host, selection: selected)
        store.selectChatApprovalMode(.approveForMe)
        let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        let target = outside.appendingPathComponent("ordinary.txt")
        var choices = 0
        store.outsideEditChoiceOverride = { _, done in choices += 1; done(nil) }
        let accepted = await binding.handler(outsideCall("createFile", target, binding, text: "synthetic"), .unmanaged)
        XCTAssertTrue(accepted.success, accepted.output)
        XCTAssertEqual(choices, 0)
        let replace = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "replaceFile",
            arguments: .init(path: target.path, text: "declined", expectedHash: String(repeating: "a", count: 64)))
        let declined = await binding.handler(replace, .unmanaged)
        XCTAssertFalse(declined.success, declined.output)
        XCTAssertEqual(choices, 1)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "synthetic")
    }

    private func outsideCall(_ tool: String, _ url: URL, _ binding: NativeWorkspaceRunBinding,
                             text: String? = nil) -> NativeWorkspaceToolCall {
        .init(callID: UUID().uuidString.lowercased(), grantID: binding.configuration.grantId,
              toolName: tool, arguments: .init(path: url.path, text: text))
    }

    private func trash(_ url: URL) {
        try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    private func waitForReview(_ store: NativeAgentWorkspaceAccessStore) async throws -> NativeAgentMutationReview {
        for _ in 0..<500 {
            if let review = store.pendingReview { return review }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NativeRuntimeError.timedOut
    }
}

@MainActor private final class AccessOwnerState { var active = true }
