import AppKit
import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeAgentOpenEditorMutationTests: XCTestCase {
    func testCleanEditorsAcrossWindowsAdvanceInPlaceAndUndoRestoresDirtyText() async throws {
        let f = try await OpenEditorMutationFixture()
        defer { f.remove() }
        let first = try await f.openEditor(in: f.owner)
        let second = try await f.openEditor(in: f.other)
        let oldIdentity = first.document.source?.fileIdentity
        let mount = NativeEditorMountView(); mount.bind(first.session)
        defer { mount.unbind() }
        // Existing history must survive the agent's new undo group.
        try first.session.replaceText("temporary")
        try first.session.replaceText("original\r\n")
        let review = try await f.prepare(text: "agent e\u{301} 🌍\r\n")
        let lease = try f.services.acquireAgentMutation(selection: XCTUnwrap(f.owner.selection), review: review)
        XCTAssertTrue(f.owner.agentMutationHold); XCTAssertTrue(f.other.agentMutationHold)
        XCTAssertThrowsError(try first.session.replaceText("blocked"))
        XCTAssertFalse(first.session.undo())
        let result = try await f.commit(review)
        XCTAssertTrue(result.toolResult.success, result.toolResult.output)
        lease.settle(result.disposition)
        for buffer in [first, second] {
            XCTAssertEqual(buffer.document.text, "agent e\u{301} 🌍\r\n")
            XCTAssertFalse(buffer.isModified)
            XCTAssertEqual(buffer.sourceStatus, .suppliedBytes)
            XCTAssertNotEqual(buffer.document.source?.fileIdentity, oldIdentity)
            XCTAssertTrue(buffer.session.isEditingSuspended)
        }
        lease.release()
        XCTAssertTrue(f.owner.isSourceSaveEligible(bufferID: first.id, paneID: try XCTUnwrap(first.document.source?.paneID)))
        XCTAssertTrue(f.other.isSourceSaveEligible(bufferID: second.id, paneID: try XCTUnwrap(second.document.source?.paneID)))
        XCTAssertTrue(first.session.undo()); XCTAssertEqual(first.document.text, "original\r\n"); XCTAssertTrue(first.isModified)
        XCTAssertTrue(first.session.undo()); XCTAssertEqual(first.document.text, "temporary")
        XCTAssertTrue(first.session.redo()); XCTAssertEqual(first.document.text, "original\r\n")
        XCTAssertTrue(first.session.redo()); XCTAssertFalse(first.isModified)
        XCTAssertEqual(try Data(contentsOf: f.file), Data("agent e\u{301} 🌍\r\n".utf8))
        await f.close()
    }

    func testDirtyEditorRetainsExactTextSelectionRevisionAndUndoButDetaches() async throws {
        let f = try await OpenEditorMutationFixture()
        defer { f.remove() }
        let buffer = try await f.openEditor(in: f.other)
        try buffer.session.replaceText("my unsaved e\u{301} work\r\n")
        try buffer.session.select(range: NSRange(location: 3, length: 7))
        let before = buffer.document, selection = buffer.session.selectedRange, undoBytes = buffer.session.logicalUndoBytes
        let review = try await f.prepare(text: "agent")
        let lease = try f.services.acquireAgentMutation(selection: XCTUnwrap(f.owner.selection), review: review)
        let result = try await f.commit(review)
        lease.settle(result.disposition); lease.release()
        XCTAssertEqual(buffer.document.bytesForExportedCopy(), before.bytesForExportedCopy())
        XCTAssertEqual(buffer.document.baseline, before.baseline)
        XCTAssertEqual(buffer.document.revision, before.revision)
        XCTAssertEqual(buffer.session.selectedRange, selection)
        XCTAssertEqual(buffer.session.logicalUndoBytes, undoBytes)
        XCTAssertEqual(buffer.sourceStatus, .detachedSnapshot)
        XCTAssertNotNil(buffer.session.statusMessage)
        XCTAssertFalse(f.other.isSourceSaveEligible(bufferID: buffer.id, paneID: try XCTUnwrap(before.source?.paneID)))
        XCTAssertTrue(buffer.session.undo()); XCTAssertEqual(buffer.document.text, "original\r\n")
        XCTAssertTrue(buffer.session.redo()); XCTAssertEqual(buffer.document.bytesForExportedCopy(), before.bytesForExportedCopy())
        XCTAssertEqual(try Data(contentsOf: f.file), Data("agent".utf8))
        await f.close()
    }

    func testDirtyDetachedCopyAdmitsCommandLeaseWithoutClosingAndPreservesUndo() async throws {
        let f = try await OpenEditorMutationFixture()
        defer { f.remove() }
        let mount = NativeEditorMountView()
        defer { mount.unbind() }
        var phase = "open editor"
        do {
            let selected = try XCTUnwrap(f.owner.selection)
            let buffer = try await f.openEditor(in: f.other)
            let paneID = try XCTUnwrap(buffer.document.source?.paneID)
            let pane = try XCTUnwrap(f.other.editors.pane(paneID: paneID))
            phase = "mount and edit"
            mount.bind(buffer.session)
            try buffer.session.replaceText("my unsaved e\u{301} 🌍 work\r\n")
            try buffer.session.select(range: NSRange(location: 3, length: 7))
            let before = buffer.document, selection = buffer.session.selectedRange
            let undoBytes = buffer.session.logicalUndoBytes
            phase = "prepare and commit replacement"
            let review = try await f.prepare(text: "reviewed disk replacement\r\n")
            let mutationLease = try f.services.acquireAgentMutation(selection: selected, review: review)
            defer { mutationLease.release() }
            let committed = try await f.commit(review)
            XCTAssertTrue(committed.toolResult.success, committed.toolResult.output)
            mutationLease.settle(committed.disposition)
            mutationLease.release()
            XCTAssertEqual(buffer.sourceStatus, .detachedSnapshot)
            XCTAssertFalse(pane.isAdmittedSourceEditor(buffer.id))
            XCTAssertNotNil(buffer.document.source, "Detachment retains origin metadata")

            phase = "acquire command lease after verified detachment"
            let commandLease: NativeAgentEditorMutationLease
            do {
                commandLease = try f.services.acquireAgentCommand(selection: selected)
            } catch {
                // Record the exact admission failure before asynchronous fixture teardown.
                if let refusal = error as? NativeAgentEditorMutationError, case .openCommandFiles = refusal {
                    XCTFail("Fully detached preserved copy incorrectly refused command admission: openCommandFiles")
                } else {
                    XCTFail("Command admission failed unexpectedly: \(type(of: error)): \(error)")
                }
                await f.close()
                return
            }
            defer { commandLease.release() }
            phase = "command hold and retained copy"
            for window in [f.owner, f.other] {
                XCTAssertTrue(window.agentMutationHold)
                XCTAssertTrue(window.editors.isEditingSuspended)
                XCTAssertFalse(window.canPrepareForQuit)
            }
            XCTAssertTrue(buffer.session.isEditingSuspended)
            XCTAssertThrowsError(try buffer.session.replaceText("blocked during command"))
            XCTAssertFalse(buffer.session.undo())
            XCTAssertFalse(buffer.session.redo())
            commandLease.release()
            XCTAssertTrue(pane.selectedBuffer === buffer)
            XCTAssertFalse(buffer.session.isClosed)
            XCTAssertEqual(buffer.document.bytesForExportedCopy(), before.bytesForExportedCopy())
            XCTAssertEqual(buffer.document.baseline, before.baseline)
            XCTAssertEqual(buffer.document.revision, before.revision)
            XCTAssertEqual(buffer.document.source, before.source)
            XCTAssertEqual(buffer.session.selectedRange, selection)
            XCTAssertEqual(buffer.session.logicalUndoBytes, undoBytes)
            XCTAssertFalse(pane.isAdmittedSourceEditor(buffer.id))
            XCTAssertTrue(buffer.session.undo())
            XCTAssertEqual(buffer.document.text, "original\r\n")
            XCTAssertTrue(buffer.session.redo())
            XCTAssertEqual(buffer.document.bytesForExportedCopy(), before.bytesForExportedCopy())
            XCTAssertEqual(try Data(contentsOf: f.file), Data("reviewed disk replacement\r\n".utf8))
            await f.close()
        } catch {
            XCTFail("Fixture failed during \(phase): \(type(of: error)): \(error)")
            await f.close()
        }
    }

    func testDetachedCopyWithMarkedTextRefusesCommandWithoutDiscardingComposition() async throws {
        let f = try await OpenEditorMutationFixture()
        defer { f.remove() }
        let buffer = try await f.openEditor(in: f.other)
        buffer.detachSource()
        let mount = NativeEditorMountView(); mount.bind(buffer.session)
        defer { mount.unbind() }
        let scroll = try XCTUnwrap(mount.subviews.first as? NSScrollView)
        let view = try XCTUnwrap(scroll.documentView as? NSTextView)
        view.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 1))
        let marked = view.markedRange(), selection = view.selectedRange(), text = view.string
        XCTAssertThrowsError(try f.services.acquireAgentCommand(selection: XCTUnwrap(f.owner.selection))) { error in
            guard let refusal = error as? NativeAgentEditorMutationError, case .busy = refusal else {
                return XCTFail("Composition must refuse before command admission: \(error)")
            }
        }
        for window in [f.owner, f.other] {
            XCTAssertFalse(window.agentMutationHold)
            XCTAssertFalse(window.editors.isEditingSuspended)
        }
        XCTAssertEqual(view.markedRange(), marked); XCTAssertEqual(view.selectedRange(), selection)
        XCTAssertEqual(view.string, text)
        XCTAssertEqual(buffer.sourceStatus, .detachedSnapshot)
        view.unmarkText()
        await f.close()
    }

    func testDirtyDetachedCopySurvivesUninterruptedReviewedCommandAndSettlement() async throws {
        let f = try await OpenEditorMutationFixture()
        defer { f.remove() }
        let access = NativeAgentWorkspaceAccessStore()
        defer { access.disconnect() }
        let mount = NativeEditorMountView()
        defer { mount.unbind() }
        var commandTask: Task<NativeWorkspaceToolResult, Never>?
        do {
            let selected = try XCTUnwrap(f.owner.selection)
            let buffer = try await f.openEditor(in: f.other)
            let paneID = try XCTUnwrap(buffer.document.source?.paneID)
            let pane = try XCTUnwrap(f.other.editors.pane(paneID: paneID))
            mount.bind(buffer.session)
            try buffer.session.replaceText("my unsaved e\u{301} work\r\n")
            try buffer.session.select(range: NSRange(location: 3, length: 7))
            let before = buffer.document
            let selection = buffer.session.selectedRange
            let undoBytes = buffer.session.logicalUndoBytes
            let diskBefore = try Data(contentsOf: f.file)
            let workspaces = [f.owner, f.other].map { window in
                let workspace = WorkspaceStore()
                workspace.nativeCloseIsProtected = { true }
                workspace.projects = window
                return workspace
            }
            func assertRetainedCopy() {
                XCTAssertTrue(pane.selectedBuffer === buffer)
                XCTAssertEqual(buffer.document.bytesForExportedCopy(), before.bytesForExportedCopy())
                XCTAssertEqual(buffer.document.baseline, before.baseline)
                XCTAssertEqual(buffer.document.revision, before.revision)
                XCTAssertEqual(buffer.document.source, before.source)
                XCTAssertEqual(buffer.session.selectedRange, selection)
                XCTAssertEqual(buffer.session.logicalUndoBytes, undoBytes)
                XCTAssertFalse(buffer.session.isClosed)
            }
            let review = try await f.prepare(text: "reviewed disk replacement\r\n")
            let lease = try f.services.acquireAgentMutation(selection: selected, review: review)
            defer { lease.release() }
            for (window, workspace) in zip([f.owner, f.other], workspaces) {
                XCTAssertTrue(window.agentMutationHold)
                XCTAssertTrue(window.editors.isEditingSuspended)
                XCTAssertNil(workspace.prepareForNativeQuit())
            }
            XCTAssertNil(f.services.requestProfileRecovery(from: f.owner.windowID))
            XCTAssertThrowsError(try buffer.session.replaceText("must not change"))
            XCTAssertFalse(buffer.session.undo())
            XCTAssertFalse(buffer.session.redo())
            XCTAssertEqual(try Data(contentsOf: f.file), diskBefore)
            let committed = try await f.commit(review)
            XCTAssertTrue(committed.toolResult.success, committed.toolResult.output)
            lease.settle(committed.disposition)
            XCTAssertTrue(buffer.session.isEditingSuspended)
            lease.release()
            assertRetainedCopy()
            XCTAssertEqual(buffer.sourceStatus, .detachedSnapshot)
            XCTAssertFalse(f.other.isSourceSaveEligible(bufferID: buffer.id, paneID: paneID))
            XCTAssertEqual(try Data(contentsOf: f.file), Data("reviewed disk replacement\r\n".utf8))

            let commands = try NativeAgentCommandHost(rootURL: f.root, grantID: f.host.grantID)
            XCTAssertEqual(commands.rootIdentity, selected.rootIdentity)
            access.acquireCommandLease = { selection in
                let commandLease = try f.services.acquireAgentCommand(selection: selection)
                for (window, workspace) in zip([f.owner, f.other], workspaces) {
                    XCTAssertTrue(window.agentMutationHold)
                    XCTAssertTrue(window.editors.isEditingSuspended)
                    XCTAssertNil(workspace.prepareForNativeQuit())
                }
                return commandLease
            }
            await access.replaceHost(f.host, selection: selected, commands: commands)
            access.requireApprovalForSession()
            XCTAssertEqual(access.approvalMode, .askForApproval)
            let binding = try XCTUnwrap(access.binding(selection: selected, isCurrent: { true }))
            let recorder = OpenEditorCommandSettlementRecorder()
            let command = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: f.host.grantID,
                toolName: "runCommand", arguments: .init(path: ".", command: "cat source.txt", timeoutSeconds: 10))
            let executing = Task { await binding.handler(command, .init(beginApproval: {}, endApproval: {},
                registerCommandSettlement: { recorder.record($0) })) }
            commandTask = executing
            defer { executing.cancel() }
            for _ in 0..<300 where access.pendingCommandReview == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            let commandReview = try XCTUnwrap(access.pendingCommandReview)
            XCTAssertTrue(recorder.handles.isEmpty)
            XCTAssertFalse(f.owner.agentMutationHold)
            access.resolveReview(id: commandReview.id, approved: true)
            let result = await executing.value
            XCTAssertTrue(result.success, result.output)
            XCTAssertEqual(recorder.handles.count, 1)
            let settlement = try XCTUnwrap(recorder.handles.first)
            let settled = await settlement.waitForSettlement()
            XCTAssertTrue(settled)
            XCTAssertEqual(settlement.state, .confirmed)
            XCTAssertFalse(access.isApplying)
            for (window, workspace) in zip([f.owner, f.other], workspaces) {
                XCTAssertFalse(window.agentMutationHold)
                XCTAssertFalse(window.editors.isEditingSuspended)
                let quit = try XCTUnwrap(workspace.prepareForNativeQuit())
                quit.cancel()
            }
            let recovery = try XCTUnwrap(f.services.requestProfileRecovery(from: f.owner.windowID))
            XCTAssertTrue(f.services.cancelProfileRecoveryConfirmation(recovery))
            assertRetainedCopy()
            XCTAssertFalse(pane.isAdmittedSourceEditor(buffer.id))
            XCTAssertTrue(buffer.session.undo())
            XCTAssertEqual(buffer.document.text, "original\r\n")
            XCTAssertTrue(buffer.session.redo())
            XCTAssertEqual(buffer.document.bytesForExportedCopy(), before.bytesForExportedCopy())
            XCTAssertEqual(try Data(contentsOf: f.file), Data("reviewed disk replacement\r\n".utf8))
            access.disconnect()
            await f.close()
        } catch {
            commandTask?.cancel()
            access.disconnect()
            if let commandTask { _ = await commandTask.value }
            await f.close()
            throw error
        }
    }

    func testChatCommandKeepsCleanTabAndInvalidatesOnlyChangedSourceObservation() async throws {
        let fixture = try await OpenEditorMutationFixture()
        defer {
            try? FileManager.default.trashItem(at: fixture.base, resultingItemURL: nil)
        }
        let buffer = try await fixture.openEditor(in: fixture.owner)
        let selected = try XCTUnwrap(fixture.owner.selection)
        let scope = NativeAgentCommandEditorScope.project(rootPath: fixture.root.path)
        let unchanged = try fixture.services.acquireChatAgentCommand(selection: selected, scope: scope)
        unchanged.release()
        XCTAssertEqual(buffer.sourceStatus, .suppliedBytes)
        XCTAssertFalse(buffer.session.isClosed)

        let changed = try fixture.services.acquireChatAgentCommand(selection: selected, scope: scope)
        try Data("Changed by a synthetic command".utf8).write(to: fixture.file, options: .atomic)
        changed.release()
        XCTAssertEqual(buffer.sourceStatus, .detachedSnapshot)
        XCTAssertFalse(buffer.session.isClosed)
        XCTAssertEqual(buffer.document.text, "original\r\n")
        await fixture.close()
    }

    func testStaleIdentityAndBaselineNeverRebaseCleanEditor() async throws {
        for atomic in [false, true] {
            let f = try await OpenEditorMutationFixture()
            defer { f.remove() }
            let buffer = try await f.openEditor(in: f.owner), before = buffer.document
            try Data("externally changed".utf8).write(to: f.file, options: atomic ? .atomic : [])
            let review = try await f.prepare(text: "agent")
            if atomic { XCTAssertNotEqual(review.sourceIdentity, before.source?.fileIdentity) }
            else { XCTAssertEqual(review.sourceIdentity, before.source?.fileIdentity) }
            let lease = try f.services.acquireAgentMutation(selection: XCTUnwrap(f.owner.selection), review: review)
            let result = try await f.commit(review)
            XCTAssertTrue(result.toolResult.success, result.toolResult.output)
            lease.settle(result.disposition); lease.release()
            XCTAssertEqual(buffer.document.baseline, before.baseline)
            XCTAssertEqual(buffer.document.revision, before.revision)
            XCTAssertEqual(buffer.document.text, before.text)
            XCTAssertEqual(buffer.sourceStatus, .detachedSnapshot)
            await f.close()
        }
    }

    func testSuppliedForeignOwnerCannotGainAdmissionFromVerifiedReceipt() async throws {
        let f = try await OpenEditorMutationFixture()
        defer { f.remove() }
        do {
            let admitted = try await f.openEditor(in: f.owner)
            let otherAdmitted = try await f.openEditor(in: f.other)
            let supplied = try XCTUnwrap(otherAdmitted.document.source)
            let paneID = supplied.paneID
            let pane = try XCTUnwrap(f.other.editors.pane(paneID: paneID))
            XCTAssertThrowsError(try pane.insert(EditorDocument(source: admitted.document.source,
                baseline: admitted.document.baseline), displayName: "wrong owner")) { error in
                XCTAssertEqual(error as? EditorPaneError, .wrongOwner)
            }
            // Matching owner fields alone do not confer native preview admission.
            let foreign = try pane.insert(EditorDocument(source: supplied,
                baseline: admitted.document.baseline), displayName: "unadmitted source")
            XCTAssertTrue(f.other.isSourceSaveEligible(bufferID: otherAdmitted.id, paneID: paneID))
            XCTAssertFalse(pane.isAdmittedSourceEditor(foreign.id))
            let review = try await f.prepare(text: "agent")
            let lease = try f.services.acquireAgentMutation(selection: XCTUnwrap(f.owner.selection), review: review)
            let result = try await f.commit(review)
            lease.settle(result.disposition); lease.release()
            XCTAssertEqual(admitted.document.text, "agent")
            XCTAssertEqual(otherAdmitted.document.text, "agent")
            XCTAssertEqual(foreign.document.text, "original\r\n")
            XCTAssertEqual(foreign.sourceStatus, .detachedSnapshot)
            XCTAssertFalse(f.other.isSourceSaveEligible(bufferID: foreign.id, paneID: paneID))
            await f.close()
        } catch {
            await f.close()
            throw error
        }
    }

    func testPrecommitCancellationPreservesAdmissionPostcommitUncertaintyDetaches() async throws {
        for afterCommit in [false, true] {
            let f = try await OpenEditorMutationFixture(checkpoint: { boundary in
                switch boundary {
                case .beforeCommit where !afterCommit, .afterCommit where afterCommit: throw CancellationError()
                default: break
                }
            })
            defer { f.remove() }
            let buffer = try await f.openEditor(in: f.owner), before = buffer.document
            let review = try await f.prepare(text: "agent")
            let lease = try f.services.acquireAgentMutation(selection: XCTUnwrap(f.owner.selection), review: review)
            let result = try await f.commit(review)
            XCTAssertFalse(result.toolResult.success)
            if afterCommit {
                guard case .mayHaveChanged = result.disposition else { return XCTFail("Missing uncertain commit") }
            } else {
                guard case .noCommit = result.disposition else { return XCTFail("Missing no-commit result") }
            }
            lease.settle(result.disposition); lease.release()
            XCTAssertEqual(buffer.document.baseline, before.baseline)
            XCTAssertEqual(buffer.document.revision, before.revision)
            XCTAssertEqual(buffer.document.text, before.text)
            XCTAssertEqual(buffer.sourceStatus, afterCommit ? .detachedSnapshot : .suppliedBytes)
            XCTAssertEqual(try Data(contentsOf: f.file), Data((afterCommit ? "agent" : "original\r\n").utf8))
            await f.close()
        }
    }

    func testBOMAndLeadingFEFFRetainExactEncoding() async throws {
        let original = Data([0xEF, 0xBB, 0xBF]) + Data("\u{FEFF}old\r\n".utf8)
        let replacement = "\u{FEFF}\u{FEFF}e\u{301}\r\n"
        let f = try await OpenEditorMutationFixture(bytes: original)
        defer { f.remove() }
        let buffer = try await f.openEditor(in: f.owner)
        let review = try await f.prepare(text: replacement)
        let lease = try f.services.acquireAgentMutation(selection: XCTUnwrap(f.owner.selection), review: review)
        let result = try await f.commit(review)
        lease.settle(result.disposition); lease.release()
        XCTAssertEqual(buffer.document.baseline.format, .utf8WithBOM)
        XCTAssertEqual(buffer.document.baseline.bytes, Data(replacement.utf8))
        XCTAssertEqual(buffer.document.text, "\u{FEFF}e\u{301}\r\n")
        XCTAssertFalse(buffer.isModified)
        XCTAssertTrue(buffer.session.undo())
        XCTAssertEqual(buffer.document.bytesForExportedCopy(), original)
        XCTAssertTrue(buffer.isModified)
        await f.close()
    }

    func testMarkedTextBlocksLeaseBeforeCommitAndPreservesComposition() async throws {
        let f = try await OpenEditorMutationFixture()
        defer { f.remove() }
        let buffer = try await f.openEditor(in: f.owner)
        let mount = NativeEditorMountView(); mount.bind(buffer.session)
        defer { mount.unbind() }
        let scroll = try XCTUnwrap(mount.subviews.first as? NSScrollView)
        let view = try XCTUnwrap(scroll.documentView as? NSTextView)
        view.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 1))
        let marked = view.markedRange(), selection = view.selectedRange(), text = view.string
        let review = try await f.prepare(text: "agent")
        XCTAssertThrowsError(try f.services.acquireAgentMutation(selection: XCTUnwrap(f.owner.selection), review: review))
        XCTAssertFalse(f.owner.agentMutationHold)
        XCTAssertEqual(view.markedRange(), marked); XCTAssertEqual(view.selectedRange(), selection)
        XCTAssertEqual(view.string, text)
        XCTAssertEqual(try Data(contentsOf: f.file), Data("original\r\n".utf8))
        view.unmarkText()
        await f.close()
    }

    func testReentrantReleaseWaitsForAllSettlementCallbacks() {
        var events: [String] = []
        var lease: NativeAgentEditorMutationLease!
        lease = NativeAgentEditorMutationLease(settlement: { _ in
            events.append("settling")
            lease.release()
            events.append("settled")
        }, finish: { events.append("released") })
        lease.settle(.noCommit)
        XCTAssertEqual(events, ["settling", "settled", "released"])
    }

    func testUnsettledLeaseFailsClosedAndRepeatedSettlementCannotRebase() async throws {
        let f = try await OpenEditorMutationFixture()
        defer { f.remove() }
        let buffer = try await f.openEditor(in: f.owner)
        let review = try await f.prepare(text: "agent")
        let lease = try f.services.acquireAgentMutation(selection: XCTUnwrap(f.owner.selection), review: review)
        let result = try await f.commit(review)
        lease.release()
        lease.settle(result.disposition)
        XCTAssertEqual(buffer.sourceStatus, .detachedSnapshot)
        XCTAssertEqual(buffer.document.text, "original\r\n")
        await f.close()
    }
}

final class OpenEditorCommandSettlementRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [NativeAgentCommandAccessSettlement] = []
    var handles: [NativeAgentCommandAccessSettlement] { lock.withLock { values } }
    func record(_ value: NativeAgentCommandAccessSettlement) { lock.withLock { values.append(value) } }
}

@MainActor
final class OpenEditorMutationFixture {
    let base: URL
    let root: URL
    var file: URL { root.appendingPathComponent("source.txt") }
    let services: NativeProjectServices
    let owner: ProjectWindowStore
    let other: ProjectWindowStore
    let host: NativeAgentWorkspaceHost

    init(profileID: LocalProfileID = LocalProfileID(), bytes: Data = Data("original\r\n".utf8),
         checkpoint: @escaping @Sendable (NativeAgentMutationBoundary) throws -> Void = { _ in }) async throws {
        base = URL(fileURLWithPath: "/private/tmp/FusionOpenEditorMutation-" + UUID().uuidString)
        root = base.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try bytes.write(to: root.appendingPathComponent("source.txt"))
        let budget = ProjectResourceBudget()
        services = NativeProjectServices(profileID: profileID, budget: budget,
            projectStorage: ProjectGrantStorage(rootURL: base.appendingPathComponent("metadata"), budget: budget))
        owner = services.makeWindow(); other = services.makeWindow()
        host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, mutationCheckpoint: checkpoint)
        for window in [owner, other] {
            let request = try XCTUnwrap(window.chooseFolder())
            window.pickerCompleted(.success([root]), request: request)
            window.confirmConsent()
            await window.waitForOpening()
            XCTAssertEqual(window.selection?.rootIdentity, host.rootIdentity)
        }
    }

    func openEditor(in window: ProjectWindowStore, paneID: UUID = UUID(), fileName: String = "source.txt") async throws -> EditorBufferStore {
        _ = try window.editors.ensurePane(paneID: paneID)
        await window.syncPanes([paneID])
        let tree = try XCTUnwrap(window.trees[paneID])
        tree.openRoot(); await tree.waitForPendingRequests()
        let entry = try XCTUnwrap(tree.directories[.root]?.entries.first { $0.name.bytes == Data(fileName.utf8) })
        XCTAssertTrue(window.requestFilePreview(entry, paneID: paneID))
        let preview = try XCTUnwrap(window.filePreview)
        XCTAssertTrue(preview.confirmConsent(id: try XCTUnwrap(preview.consent?.id)))
        await preview.drain()
        let buffer = try window.openPreviewInEditor(previewID: XCTUnwrap(preview.consent?.id),
            documentID: XCTUnwrap(preview.document?.id), paneID: paneID, isCurrent: { true })
        XCTAssertTrue(window.isSourceSaveEligible(bufferID: buffer.id, paneID: paneID))
        return buffer
    }

    func prepare(text: String) async throws -> NativeAgentMutationReview {
        let bytes = try Data(contentsOf: file)
        return try await host.prepareMutation(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "replaceFile", arguments: .init(path: "source.txt", text: text,
                expectedHash: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())))
    }

    func commit(_ review: NativeAgentMutationReview) async throws -> NativeAgentMutationCommitResult {
        await host.commitMutationWithSettlement(reviewID: review.id, authorization: try .init(grantID: host.grantID))
    }

    func close() async {
        await host.revoke()
        _ = await owner.close(); _ = await other.close()
    }
    func remove() { try? FileManager.default.removeItem(at: base) }
}
