import AppKit
import Foundation
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceModelKeyboardRoutingTests: XCTestCase {
    private func makeWorkspace() async throws -> (WorkspaceStore, PerChatSelectionFixture) {
        let fixture = try await PerChatSelectionFixture.make()
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        let codex = NativeCodexSubscriptionStore(
            factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(
            factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        workspace.bindChatModels(fixture.selection, local: fixture.local, codex: codex, claude: claude)
        workspace.bindChatLibrary(fixture.library)
        return (workspace, fixture)
    }

    func testAnchoredChooserKeepsSendClosedAfterKeyboardRequestRetires() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let (workspace, fixture) = try await makeWorkspace()
        defer { _ = workspace.finishNativeClose() }
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: fixture.a)
        workspace.focus(paneID)
        chat.draft = "Synthetic message stays in the composer."
        XCTAssertTrue(workspace.canSubmitChat(from: paneID))
        let codex = NativeCodexSubscriptionStore(
            factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(
            factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let hosted = NSHostingView(rootView: WorkspaceChatModelPicker(workspace: workspace, paneID: paneID, chat: chat)
            .environment(fixture.library).environment(fixture.local).environment(fixture.selection)
            .environment(codex).environment(claude))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 420, height: 240),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Synthetic model chooser send fence"
        window.contentView = hosted
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }
        let beforeWindows = NSApp.windows.count
        workspace.requestFocusedChatModelChooser()
        let request = try XCTUnwrap(workspace.chatModelChooserRequest)
        let deadline = ContinuousClock.now + .seconds(2)
        while window.attachedSheet == nil && NSApp.windows.count == beforeWindows && ContinuousClock.now < deadline {
            hosted.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(window.attachedSheet != nil || NSApp.windows.count > beforeWindows,
            "A chooser must be presented before the request retires")
        XCTAssertNil(window.attachedSheet, "The compact chooser belongs to an anchored popover")
        workspace.retireChatModelChooserRequest(request.requestID)
        XCTAssertNil(workspace.chatModelChooserRequest)
        XCTAssertFalse(workspace.canSubmitChat(from: paneID),
            "The visible chooser still owns Return and Send after the keyboard request retires")
        XCTAssertEqual(chat.draft, "Synthetic message stays in the composer.")
    }

    func testPopoverOwnerIsUniqueScopedAndOnlyItsDismissalReopensSend() async throws {
        let (workspace, fixture) = try await makeWorkspace()
        defer { _ = workspace.finishNativeClose() }
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: fixture.a)
        workspace.focus(paneID)
        chat.draft = "Keep this message unsent."
        let key = fixture.key(fixture.a)
        let selectedRevision = fixture.selection.choices(for: key)?.revision
        XCTAssertTrue(workspace.canSubmitChat(from: paneID), "Ordinary Send remains direct")

        let first = UUID(), other = UUID()
        XCTAssertTrue(workspace.beginChatModelChooserPresentation(first, paneID: paneID, chat: chat, modelKey: key))
        XCTAssertTrue(workspace.isChatModelChooserPresentationCurrent(first, paneID: paneID, chat: chat, modelKey: key))
        XCTAssertFalse(workspace.canSubmitChat(from: paneID))
        workspace.requestFocusedChatModelChooser()
        if let request = workspace.chatModelChooserRequest { workspace.retireChatModelChooserRequest(request.requestID) }
        XCTAssertFalse(workspace.canSubmitChat(from: paneID), "Retiring a keyboard request cannot retire the popover")
        XCTAssertFalse(workspace.beginChatModelChooserPresentation(other, paneID: paneID, chat: chat, modelKey: key))
        workspace.retireChatModelChooserPresentation(other)
        XCTAssertFalse(workspace.canSubmitChat(from: paneID), "A different presentation cannot clear the owner")
        XCTAssertFalse(workspace.isChatModelChooserPresentationCurrent(first, paneID: paneID, chat: chat,
            modelKey: fixture.key(fixture.b)))
        XCTAssertEqual(fixture.selection.choices(for: key)?.revision, selectedRevision)
        workspace.retireChatModelChooserPresentation(first)
        XCTAssertTrue(workspace.canSubmitChat(from: paneID), "Cancel or dismissal restores ordinary Send")

        let next = UUID()
        XCTAssertTrue(workspace.beginChatModelChooserPresentation(next, paneID: paneID, chat: chat, modelKey: key))
        chat.select(threadID: fixture.b)
        XCTAssertNil(workspace.chatModelChooserPresentation, "Selection loss retires only its owner")
        XCTAssertFalse(workspace.isChatModelChooserPresentationCurrent(next, paneID: paneID, chat: chat, modelKey: key))
    }

    func testRequestTargetsOnlyFocusedVisibleChatAndDoesNotChangeModelChoice() async throws {
        let (workspace, fixture) = try await makeWorkspace()
        let firstID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let first = try XCTUnwrap(workspace.chatStore(for: firstID))
        first.select(threadID: fixture.a)
        workspace.add(.chat)
        let secondID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat && $0.id != firstID }?.id)
        let second = try XCTUnwrap(workspace.chatStore(for: secondID))
        second.select(threadID: fixture.b)
        workspace.focus(secondID)
        let beforeA = fixture.selection.choices(for: fixture.key(fixture.a))?.revision
        let beforeB = fixture.selection.choices(for: fixture.key(fixture.b))?.revision

        XCTAssertTrue(workspace.canChooseFocusedChatModel)
        workspace.requestFocusedChatModelChooser()
        let request = try XCTUnwrap(workspace.chatModelChooserRequest)
        XCTAssertEqual(request.paneID, secondID)
        XCTAssertEqual(request.threadID, fixture.b)
        XCTAssertEqual(request.selectionGeneration, second.selectionGeneration)
        XCTAssertTrue(workspace.admitsChatModelChooserRequest(request, paneID: secondID, chat: second))
        XCTAssertFalse(workspace.admitsChatModelChooserRequest(request, paneID: firstID, chat: first))
        XCTAssertEqual(fixture.selection.choices(for: fixture.key(fixture.a))?.revision, beforeA)
        XCTAssertEqual(fixture.selection.choices(for: fixture.key(fixture.b))?.revision, beforeB)

        workspace.requestFocusedChatModelChooser()
        let newer = try XCTUnwrap(workspace.chatModelChooserRequest)
        XCTAssertNotEqual(newer.requestID, request.requestID)
        workspace.retireChatModelChooserRequest(request.requestID)
        XCTAssertEqual(workspace.chatModelChooserRequest, newer)
        workspace.retireChatModelChooserRequest(newer.requestID)
        XCTAssertNil(workspace.chatModelChooserRequest)
        _ = await workspace.finishNativeClose()?.value
    }

    func testFocusAndThreadTransitionsRetireRequestWithoutReplayingOldOwner() async throws {
        let (workspace, fixture) = try await makeWorkspace()
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: fixture.a)
        workspace.focus(paneID)
        workspace.requestFocusedChatModelChooser()
        let old = try XCTUnwrap(workspace.chatModelChooserRequest)

        chat.select(threadID: fixture.b)
        XCTAssertNil(workspace.chatModelChooserRequest)
        XCTAssertFalse(workspace.admitsChatModelChooserRequest(old, paneID: paneID, chat: chat))
        chat.select(threadID: fixture.a)
        XCTAssertFalse(workspace.admitsChatModelChooserRequest(old, paneID: paneID, chat: chat),
                       "Returning to the same chat cannot revive a previous keyboard request")

        workspace.requestFocusedChatModelChooser()
        XCTAssertNotNil(workspace.chatModelChooserRequest)
        workspace.add(.code)
        XCTAssertNil(workspace.chatModelChooserRequest)
        XCTAssertFalse(workspace.canChooseFocusedChatModel)
        workspace.requestFocusedChatModelChooser()
        XCTAssertNil(workspace.chatModelChooserRequest)

        workspace.focus(paneID)
        workspace.requestFocusedChatModelChooser()
        let beforeMemory = try XCTUnwrap(workspace.chatModelChooserRequest)
        workspace.select(.memory)
        XCTAssertNil(workspace.chatModelChooserRequest)
        workspace.select(.chat)
        XCTAssertFalse(workspace.admitsChatModelChooserRequest(beforeMemory, paneID: paneID, chat: chat))

        workspace.requestFocusedChatModelChooser()
        XCTAssertNotNil(workspace.chatModelChooserRequest)
        workspace.setWorkPanelCompactMode(true)
        XCTAssertNil(workspace.chatModelChooserRequest)
        _ = await workspace.finishNativeClose()?.value
    }

    func testModalCompositionAndClosedWorkspaceRefuseKeyboardChooser() async throws {
        let (workspace, fixture) = try await makeWorkspace()
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: fixture.a)
        workspace.focus(paneID)

        workspace.nativeCompositionIsClear = { false }
        XCTAssertFalse(workspace.canChooseFocusedChatModel)
        workspace.requestFocusedChatModelChooser()
        XCTAssertNil(workspace.chatModelChooserRequest)
        workspace.nativeCompositionIsClear = { true }

        workspace.requestFocusedChatModelChooser()
        XCTAssertNotNil(workspace.chatModelChooserRequest)
        workspace.requestChatDelete(threadID: fixture.a)
        XCTAssertTrue(workspace.hasPendingConfirmation)
        XCTAssertNil(workspace.chatModelChooserRequest)
        XCTAssertFalse(workspace.canChooseFocusedChatModel)
        workspace.requestFocusedChatModelChooser()
        XCTAssertNil(workspace.chatModelChooserRequest)
        workspace.cancelChatDelete()

        workspace.quickOpen.isPresented = true
        XCTAssertFalse(workspace.canChooseFocusedChatModel)
        workspace.requestFocusedChatModelChooser()
        XCTAssertNil(workspace.chatModelChooserRequest)
        workspace.quickOpen.isPresented = false

        _ = await workspace.finishNativeClose()?.value
        XCTAssertFalse(workspace.canChooseFocusedChatModel)
        workspace.requestFocusedChatModelChooser()
        XCTAssertNil(workspace.chatModelChooserRequest)
    }

    func testUnboundModelSelectionCannotLeaveADeferredOpenRequest() async throws {
        let fixture = try await PerChatSelectionFixture.make()
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(fixture.library)
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        workspace.chatStore(for: paneID)?.select(threadID: fixture.a)
        workspace.focus(paneID)

        XCTAssertFalse(workspace.canChooseFocusedChatModel)
        workspace.requestFocusedChatModelChooser()
        XCTAssertNil(workspace.chatModelChooserRequest)
        _ = await workspace.finishNativeClose()?.value
    }
}
