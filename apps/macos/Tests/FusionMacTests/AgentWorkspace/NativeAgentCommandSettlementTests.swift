import AppKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

#if DEBUG
@MainActor
final class NativeAgentCommandSettlementTests: XCTestCase {
    func testReviewedEditThenCommandReleasesEveryWindowBeforeQuitPreparation() async throws {
        try await reviewedEditThenCommandQuit(.confirmed)
    }

    func testReviewedEditThenPendingCommandRefusesQuitTruthfullyUntilConfirmed() async throws {
        try await reviewedEditThenCommandQuit(.pending)
    }

    func testReviewedEditThenLostCommandRefusesQuitTruthfullyWithoutReleasingHold() async throws {
        try await reviewedEditThenCommandQuit(.lost)
    }

    func testScopedDisconnectThenRetryReadDoesNotRetainCompletedCommandHold() async throws {
        try await reviewedEditThenCommandQuit(.confirmed, retryAfterDisconnect: true)
    }

    private func reviewedEditThenCommandQuit(_ settlement: NativeAgentCommandSettlementState,
                                             retryAfterDisconnect: Bool = false) async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let h = RecoveryHarness(), owner = h.services.makeWindow(), other = h.services.makeWindow()
        try await h.open(owner)
        let selected = try XCTUnwrap(owner.selection)
        let workspaces = [owner, other].map { window in
            let workspace = WorkspaceStore()
            workspace.nativeCloseIsProtected = { true }
            workspace.projects = window
            return workspace
        }
        let grants = workspaces[0].chatAccess
        let chat = NativeChatModelSelectionKey(ownerID: selected.profileID, threadID: UUID())
        let store = grants.session(for: chat)
        // Keep the real all-window mutation owner; only project metadata uses the existing synthetic harness.
        store.acquireMutationLease = { _, review in try h.services.acquireAgentMutation(selection: selected, review: review) }
        store.acquireCommandLease = { _ in try h.services.acquireAgentCommand(selection: selected) }
        await store.replaceHost(f.host, selection: f.selected, commands: f.commands)
        store.requireApprovalForSession()
        XCTAssertEqual(store.approvalMode, .askForApproval)
        let binding = try XCTUnwrap(store.binding(selection: f.selected, isCurrent: { true }))
        let edit = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: f.host.grantID,
            toolName: "createFile", arguments: .init(path: "invoice.txt", text: "reviewed invoice 👩‍💻\n"))
        let editing = Task { await binding.handler(edit, .init(beginApproval: {}, endApproval: {})) }
        for _ in 0..<300 where store.pendingReview == nil { try await Task.sleep(for: .milliseconds(10)) }
        store.resolveReview(id: try XCTUnwrap(store.pendingReview?.id), approved: true)
        let edited = await editing.value
        XCTAssertTrue(edited.success, edited.output)
        XCTAssertEqual(try Data(contentsOf: f.root.appendingPathComponent("invoice.txt")), Data("reviewed invoice 👩‍💻\n".utf8))
        XCTAssertFalse(owner.agentMutationHold); XCTAssertFalse(other.agentMutationHold)

        let paneID = UUID(), pane = try other.editors.ensurePane(paneID: paneID)
        let origin = try EditorSourceBinding(profileID: selected.profileID, windowID: other.windowID, paneID: paneID,
            grantID: selected.grantID, grantRevision: selected.grantRevision, authorityEpoch: UUID(), rootIdentity: selected.rootIdentity,
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("retained.txt".utf8))]),
            fileIdentity: ProjectFileIdentity(bytes: Data([108])))
        let copy = try pane.insert(EditorDocument(source: origin, baseline: EditorTextCodec.decode(Data("baseline".utf8))),
            displayName: "retained.txt")
        let mount = NativeEditorMountView(); mount.bind(copy.session)
        defer { mount.unbind() }
        try copy.session.replaceText("detached e\u{301} 👩‍💻 copy")
        try copy.session.select(range: NSRange(location: 2, length: 3))
        copy.detachSource()
        let retained = copy.document, selectedRange = copy.session.selectedRange, undoBytes = copy.session.logicalUndoBytes

        let control = NativeAgentCommandSettlementTestControl(), recorder = CommandSettlementRecorder()
        if settlement != .confirmed { await f.commands.setSettlementTestControl(control) }
        let command = call(f, command: "sh -c 'cat invoice.txt'")
        let ownership = NativeLocalCommandOwnership(publicationFence: binding.publicationFence), token = UUID()
        try ownership.beginCall(command, token: token)
        let executing = Task { await binding.handler(command, .init(beginApproval: {}, endApproval: {},
            beginExecution: { try ownership.beganExecution(token: token) },
            registerCommandSettlement: { handle in recorder.record(handle); ownership.register(handle, token: token) })) }
        try await approve(store)
        let result = await executing.value
        ownership.handlerJoined(token: token)
        ownership.closeRegistrationAfterHandlerJoin()
        XCTAssertTrue(result.success, result.output)
        let handle = try XCTUnwrap(recorder.handles.first)
        XCTAssertEqual(recorder.handles.count, 1)
        if settlement == .lost {
            control.releaseNativeSettlement(simulateLostOwnership: true)
            let confirmed = await handle.waitForSettlement()
            XCTAssertFalse(confirmed)
        }
        if settlement != .confirmed {
            XCTAssertEqual(handle.state, settlement)
            XCTAssertEqual(ownership.state, settlement == .pending ? .pending : .ownershipUnknown)
            XCTAssertTrue(copy.session.isEditingSuspended)
            XCTAssertThrowsError(try copy.session.replaceText("must remain held"))
            XCTAssertFalse(copy.session.undo())
            XCTAssertEqual(copy.document.bytesForExportedCopy(), retained.bytesForExportedCopy())
            XCTAssertEqual(copy.session.selectedRange, selectedRange)
            XCTAssertEqual(copy.session.logicalUndoBytes, undoBytes)
            for workspace in workspaces {
                XCTAssertTrue(workspace.projects?.agentMutationHold == true)
                XCTAssertNil(workspace.prepareForNativeQuit())
                let quit = NativeQuitCoordinator { _, _ in XCTFail("Blocked work must not show a close confirmation") }
                quit.register(id: UUID(), owner: workspace, refusalReason: { workspace.nativeQuitRefusalReason },
                              prepare: { workspace.prepareForNativeQuit() })
                XCTAssertEqual(quit.requestTermination { _ in XCTFail("Refusal must be synchronous") }, .terminateCancel)
                XCTAssertTrue(quit.errorMessage?.contains("Project editing remains paused") == true,
                              quit.errorMessage ?? "Missing refusal reason")
            }
            if settlement == .lost {
                // Synthetic native loss keeps the actual safety lease quarantined; never clear it for test cleanup.
                grants.disconnectAll()
                XCTAssertTrue(owner.agentMutationHold); XCTAssertTrue(other.agentMutationHold)
                return
            }
            control.releaseNativeSettlement()
            let confirmed = await handle.waitForSettlement()
            XCTAssertTrue(confirmed)
        }
        XCTAssertEqual(handle.state, .confirmed)
        XCTAssertEqual(ownership.state, .settled)
        XCTAssertFalse(store.isApplying)
        XCTAssertFalse(copy.session.isEditingSuspended)
        XCTAssertFalse(copy.session.isClosed)
        XCTAssertEqual(copy.document.bytesForExportedCopy(), retained.bytesForExportedCopy())
        XCTAssertEqual(copy.document.source, retained.source)
        XCTAssertEqual(copy.document.revision, retained.revision)
        XCTAssertEqual(copy.session.selectedRange, selectedRange)
        XCTAssertEqual(copy.session.logicalUndoBytes, undoBytes)
        XCTAssertFalse(pane.isAdmittedSourceEditor(copy.id))
        XCTAssertTrue(copy.session.undo()); XCTAssertEqual(copy.document.text, "baseline")
        XCTAssertTrue(copy.session.redo()); XCTAssertEqual(copy.document.bytesForExportedCopy(), retained.bytesForExportedCopy())
        if retryAfterDisconnect {
            let reader = try NativeAgentWorkspaceHost(rootURL: f.root)
            await grants.projectReads.replaceHost(reader, selection: f.selected)
            grants.disconnect(chat)
            XCTAssertFalse(grants.access(for: chat).isEnabled(for: f.selected))
            let branch = NativeChatModelSelectionKey(ownerID: chat.ownerID, threadID: UUID())
            let retry = try XCTUnwrap(grants.access(for: branch).binding(selection: f.selected, isCurrent: { true }))
            let read = await retry.handler(.init(callID: UUID().uuidString.lowercased(), grantID: retry.configuration.grantId,
                toolName: "readFile", arguments: .init(path: "invoice.txt")), .unmanaged)
            XCTAssertTrue(read.success)
            XCTAssertFalse(grants.access(for: branch).allowsEditing)
            XCTAssertFalse(grants.access(for: branch).allowsCommands)
        }
        for workspace in workspaces {
            XCTAssertFalse(workspace.projects?.agentMutationHold ?? true)
            XCTAssertFalse(workspace.projects?.editors.isEditingSuspended ?? true)
            let quit = try XCTUnwrap(workspace.prepareForNativeQuit())
            quit.cancel()
        }
        grants.disconnectAll()
        for workspace in workspaces { _ = await workspace.finishNativeClose()?.value }
    }

    func testStopReviewCancelsExactPendingCommandBeforeLaunch() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = NativeAgentWorkspaceAccessStore()
        store.acquireCommandLease = { _ in XCTFail("A stopped review must not acquire execution access"); throw NativeRuntimeError.cancelled }
        await store.replaceHost(f.host, selection: f.selected, commands: f.commands)
        store.requireApprovalForSession()
        let binding = try XCTUnwrap(store.binding(selection: f.selected, isCurrent: { true }))
        let task = Task { await binding.handler(call(f), .init(beginApproval: {}, endApproval: {})) }
        for _ in 0..<300 {
            if store.pendingCommandReview != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let review = try XCTUnwrap(store.pendingCommandReview)
        XCTAssertFalse(store.stopReview(id: UUID()) { _ in XCTFail("Wrong review"); return true })
        XCTAssertTrue(store.stopReview(id: review.id) { fence in
            XCTAssertTrue(fence === binding.publicationFence)
            binding.cancellationIntent.cancel(); fence.revoke(); task.cancel()
            return true
        })
        XCTAssertNil(store.pendingCommandReview)
        store.resolveReview(id: review.id, approved: true)
        let result = await task.value
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("changed.txt").path))
        XCTAssertFalse(store.isApplying)
        store.disconnect()
    }

    private struct Fixture {
        let root: URL
        let host: NativeAgentWorkspaceHost
        let commands: NativeAgentCommandHost
        let selected: ProjectSelectionContext
    }

    private func fixture() throws -> Fixture {
        let root = URL(fileURLWithPath: "/private/tmp/FusionCommandSettlement-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let commands = try NativeAgentCommandHost(rootURL: root, grantID: host.grantID)
        let selected = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: host.rootIdentity,
            displayName: host.displayName, persistence: .sessionOnly)
        return .init(root: root, host: host, commands: commands, selected: selected)
    }

    private func call(_ fixture: Fixture, command: String = "printf settled > changed.txt; cat changed.txt") -> NativeWorkspaceToolCall {
        .init(callID: UUID().uuidString.lowercased(), grantID: fixture.host.grantID,
              toolName: "runCommand", arguments: .init(path: ".", command: command))
    }

    private func approve(_ store: NativeAgentWorkspaceAccessStore) async throws {
        for _ in 0..<300 {
            if let review = store.pendingCommandReview { store.resolveReview(id: review.id, approved: true); return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Native command review was not presented")
        throw NativeAgentCommandFailure.unavailable
    }

    func testExactProcessHandleDoesNotFollowLaterHostOperationAndRefusalConfirms() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let fence = try NativeWorkspacePublicationFence(grantID: f.host.grantID)
        let firstReview = try await f.commands.prepare(command: "printf first")
        let first = await f.commands.executeWithSettlement(reviewID: firstReview.id, authorization: fence)
        XCTAssertTrue(first.result.success)
        XCTAssertEqual(first.settlement.state, .confirmed)
        let control = NativeAgentCommandSettlementTestControl()
        await f.commands.setSettlementTestControl(control)
        let secondReview = try await f.commands.prepare(command: "printf second")
        let second = await f.commands.executeWithSettlement(reviewID: secondReview.id, authorization: fence)
        XCTAssertTrue(second.result.success, second.result.output)
        XCTAssertFalse(first.settlement === second.settlement)
        XCTAssertEqual(first.settlement.state, .confirmed)
        XCTAssertEqual(second.settlement.state, .pending)
        first.settlement.cancel()
        let firstConfirmed = await first.settlement.waitForSettlement()
        XCTAssertTrue(firstConfirmed)
        XCTAssertEqual(second.settlement.state, .pending)
        let refused = await f.commands.executeWithSettlement(reviewID: secondReview.id, authorization: fence)
        XCTAssertFalse(refused.result.success)
        XCTAssertEqual(refused.settlement.state, .confirmed)
        XCTAssertEqual(second.settlement.state, .pending)
        control.releaseNativeSettlement()
        let secondConfirmed = await second.settlement.waitForSettlement()
        XCTAssertTrue(secondConfirmed)
        let hostConfirmed = await f.commands.waitForSettlement()
        XCTAssertTrue(hostConfirmed)
        await f.commands.setSettlementTestControl(nil)
        let thirdReview = try await f.commands.prepare(command: "printf third")
        let third = await f.commands.execute(reviewID: thirdReview.id, authorization: fence)
        XCTAssertTrue(third.success, third.output)
        await f.commands.revoke(); await f.host.revoke()
    }

    func testConfirmedAccessRegistersOriginalCallAndFenceBeforeEndExecution() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = NativeAgentWorkspaceAccessStore(), recorder = CommandSettlementRecorder()
        var releases = 0
        store.acquireCommandLease = { _ in NativeAgentEditorMutationLease { releases += 1 } }
        await store.replaceHost(f.host, selection: f.selected, commands: f.commands)
        store.requireApprovalForSession()
        let binding = try XCTUnwrap(store.binding(selection: f.selected, isCurrent: { true }))
        let original = call(f)
        let foreignFence = try NativeWorkspacePublicationFence(grantID: f.host.grantID)
        let context = NativeWorkspaceToolExecutionContext(beginApproval: {}, endApproval: {}, endExecution: {
            XCTAssertEqual(recorder.handles.count, 1)
            XCTAssertEqual(recorder.handles.first?.state, .confirmed)
        }, publicationFence: foreignFence, registerCommandSettlement: { recorder.record($0) })
        let task = Task { await binding.handler(original, context) }
        try await approve(store)
        let result = await task.value
        XCTAssertTrue(result.success, result.output)
        let handle = try XCTUnwrap(recorder.handles.first)
        XCTAssertEqual(handle.call, original)
        XCTAssertTrue(handle.publicationFence === binding.publicationFence)
        XCTAssertFalse(handle.publicationFence === foreignFence)
        XCTAssertEqual(releases, 1)
        let confirmed = await handle.waitForSettlement()
        XCTAssertTrue(confirmed)
        XCTAssertFalse(store.isApplying)
        store.disconnect()
    }

    func testPendingAccessRetainsActualAllWindowLeaseAcrossOwnerDropUntilLateConfirmation() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let h = RecoveryHarness(), window = h.services.makeWindow(), other = h.services.makeWindow()
        try await h.open(window)
        let editorSelection = try XCTUnwrap(window.selection)
        let control = NativeAgentCommandSettlementTestControl(), recorder = CommandSettlementRecorder()
        await f.commands.setSettlementTestControl(control)
        var store: NativeAgentWorkspaceAccessStore? = NativeAgentWorkspaceAccessStore()
        weak var weakStore = store
        // RecoveryHarness supplies project selection fixtures; the lease and
        // all-window hold below are the actual NativeProjectServices contract.
        store?.acquireCommandLease = { _ in try h.services.acquireAgentCommand(selection: editorSelection) }
        await store?.replaceHost(f.host, selection: f.selected, commands: f.commands)
        store?.requireApprovalForSession()
        let binding = try XCTUnwrap(store?.binding(selection: f.selected, isCurrent: { true }))
        let task = Task { await binding.handler(call(f), .init(beginApproval: {}, endApproval: {},
            registerCommandSettlement: { recorder.record($0) })) }
        try await approve(try XCTUnwrap(store))
        let result = await task.value
        XCTAssertTrue(result.success, result.output) // Receipt cannot release the hold.
        XCTAssertTrue(control.hasNativeSettlement)
        var handle: NativeAgentCommandAccessSettlement? = try XCTUnwrap(recorder.handles.first)
        weak var weakHandle = handle
        XCTAssertEqual(handle?.state, .pending)
        XCTAssertTrue(window.agentMutationHold); XCTAssertTrue(other.agentMutationHold)
        XCTAssertFalse(window.canPrepareForQuit)
        let fresh = h.services.makeWindow()
        XCTAssertTrue(fresh.agentMutationHold); XCTAssertTrue(fresh.editors.isEditingSuspended)
        XCTAssertThrowsError(try h.services.acquireAgentCommand(selection: editorSelection))
        store?.disconnect(); store = nil
        XCTAssertNil(weakStore)
        recorder.removeAll(); handle = nil
        XCTAssertNotNil(weakHandle)
        XCTAssertTrue(window.agentMutationHold)
        control.releaseNativeSettlement()
        // Native confirmation alone is insufficient: this MainActor turn has
        // not yet run the actual editor release observer.
        XCTAssertEqual(weakHandle?.state, .pending)
        XCTAssertTrue(window.agentMutationHold)
        let confirmed = await weakHandle?.waitForSettlement()
        XCTAssertEqual(confirmed, true)
        for item in [window, other, fresh] {
            XCTAssertFalse(item.agentMutationHold); XCTAssertFalse(item.editors.isEditingSuspended)
        }
        // A stale completed handle/control cannot release a subsequent hold.
        let next = try h.services.acquireAgentCommand(selection: editorSelection)
        control.releaseNativeSettlement()
        XCTAssertTrue(window.agentMutationHold)
        next.release()
        await window.close(); await other.close(); await fresh.close()
    }

    func testSyntheticLostNativeOwnershipKeepsAccessLeaseAfterOwnersDrop() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let control = NativeAgentCommandSettlementTestControl(), recorder = CommandSettlementRecorder()
        await f.commands.setSettlementTestControl(control)
        var store: NativeAgentWorkspaceAccessStore? = NativeAgentWorkspaceAccessStore()
        let release = CommandLeaseReleaseProbe()
        store?.acquireCommandLease = { _ in NativeAgentEditorMutationLease { release.releases += 1 } }
        await store?.replaceHost(f.host, selection: f.selected, commands: f.commands)
        store?.requireApprovalForSession()
        let binding = try XCTUnwrap(store?.binding(selection: f.selected, isCurrent: { true }))
        let task = Task { await binding.handler(call(f), .init(beginApproval: {}, endApproval: {},
            registerCommandSettlement: { recorder.record($0) })) }
        try await approve(try XCTUnwrap(store))
        _ = await task.value
        var handle: NativeAgentCommandAccessSettlement? = try XCTUnwrap(recorder.handles.first)
        weak var weakHandle = handle
        control.releaseNativeSettlement(simulateLostOwnership: true)
        let confirmed = await handle?.waitForSettlement()
        XCTAssertEqual(confirmed, false)
        XCTAssertEqual(handle?.state, .lost)
        XCTAssertEqual(release.releases, 0)
        XCTAssertTrue(store?.isApplying == true)
        XCTAssertTrue(store?.mutationStatus?.contains("could not be verified") == true)
        store?.disconnect(); store = nil; recorder.removeAll(); handle = nil
        XCTAssertEqual(weakHandle?.state, .lost)
        XCTAssertEqual(release.releases, 0)
        // Native worker really finished; only the synthetic lost-state lease
        // stays quarantined for this test process. Never upgrade lost to true.
        control.releaseNativeSettlement()
        XCTAssertEqual(weakHandle?.state, .lost)
    }

    func testCancellationAfterSideEffectsStillRegistersBeforeFailingEndExecution() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = NativeAgentWorkspaceAccessStore(), recorder = CommandSettlementRecorder()
        var releases = 0
        store.acquireCommandLease = { _ in NativeAgentEditorMutationLease { releases += 1 } }
        await store.replaceHost(f.host, selection: f.selected, commands: f.commands)
        store.requireApprovalForSession()
        let binding = try XCTUnwrap(store.binding(selection: f.selected, isCurrent: { true }))
        let context = NativeWorkspaceToolExecutionContext(beginApproval: {}, endApproval: {}, endExecution: {
            XCTAssertEqual(recorder.handles.count, 1)
            throw NativeRuntimeError.cancelled
        }, registerCommandSettlement: { recorder.record($0) })
        let original = call(f, command: "printf side-effect > changed.txt; printf native-output; sleep 30")
        let task = Task { await binding.handler(original, context) }
        try await approve(store)
        for _ in 0..<300 {
            if FileManager.default.fileExists(atPath: f.root.appendingPathComponent("changed.txt").path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("changed.txt").path))
        binding.publicationFence.revoke(); task.cancel()
        let result = await task.value
        XCTAssertFalse(result.success)
        let evidence = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any],
            "Cancellation after native execution must retain the host receipt, not generic prose."
        )
        XCTAssertEqual(evidence["launched"] as? Bool, true)
        XCTAssertEqual(evidence["status"] as? String, "cancelled")
        XCTAssertEqual(recorder.handles.count, 1)
        XCTAssertEqual(recorder.handles.first?.call, original)
        XCTAssertEqual(recorder.handles.first?.state, .confirmed)
        XCTAssertEqual(try String(contentsOf: f.root.appendingPathComponent("changed.txt"), encoding: .utf8), "side-effect")
        XCTAssertEqual(store.lastCommandOutput, "native-output")
        XCTAssertEqual(releases, 1)
        store.disconnect()
    }

    func testRevocationAtExecutionEntryRegistersNativeConfirmedRefusedLaunch() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = NativeAgentWorkspaceAccessStore(), recorder = CommandSettlementRecorder()
        var releases = 0
        store.acquireCommandLease = { _ in NativeAgentEditorMutationLease { releases += 1 } }
        await store.replaceHost(f.host, selection: f.selected, commands: f.commands)
        store.requireApprovalForSession()
        let binding = try XCTUnwrap(store.binding(selection: f.selected, isCurrent: { true }))
        let task = Task { await binding.handler(call(f), .init(beginApproval: {}, endApproval: {},
            beginExecution: { binding.publicationFence.revoke() }, endExecution: {
                XCTAssertEqual(recorder.handles.count, 1)
            }, registerCommandSettlement: { recorder.record($0) })) }
        try await approve(store)
        let result = await task.value
        XCTAssertFalse(result.success)
        XCTAssertEqual(recorder.handles.first?.state, .confirmed)
        XCTAssertEqual(releases, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("changed.txt").path))
        store.disconnect()
    }
}

private final class CommandSettlementRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [NativeAgentCommandAccessSettlement] = []
    var handles: [NativeAgentCommandAccessSettlement] { lock.withLock { values } }
    func record(_ value: NativeAgentCommandAccessSettlement) { lock.withLock { values.append(value) } }
    func removeAll() { lock.withLock { values.removeAll() } }
}

@MainActor private final class CommandLeaseReleaseProbe {
    var releases = 0
}
#endif
