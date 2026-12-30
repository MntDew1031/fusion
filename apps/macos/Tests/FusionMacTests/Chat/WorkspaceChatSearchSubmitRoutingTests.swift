import AppKit
import Foundation
import SwiftUI
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceChatSearchSubmitRoutingTests: XCTestCase {
    private func makeWorkspace(synchronize: (() -> Bool)? = { true }) async throws -> (WorkspaceStore, PerChatSelectionFixture) {
        let fixture = try await PerChatSelectionFixture.make(synchronize: synchronize)
        try fixture.selection.initializeLibrary(fixture.library)
        let first = try XCTUnwrap(fixture.library.thread(id: fixture.a))
        let second = try XCTUnwrap(fixture.library.thread(id: fixture.b))
        _ = try await fixture.library.rename(threadID: first.id, expectedRevision: first.revision,
                                             title: "Keyboard source")
        _ = try await fixture.library.rename(threadID: second.id, expectedRevision: second.revision,
                                             title: "Keyboard prerequisites")
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(fixture.library)
        workspace.selectChat(threadID: fixture.a)
        return (workspace, fixture)
    }

    func testClosingTheRealSidebarSearchRestoresTheUnfilteredChats() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let (workspace, fixture) = try await makeWorkspace(synchronize: { true })
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                 openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                   openBrowser: { _ in false })
        var searchFrame: CGRect?
        let view = HStack(spacing: 0) {
            SidebarView(workspace: workspace).frame(width: 300)
            Color.clear.frame(width: 400)
        }
        .frame(height: 600)
        .environment(NativeConnectionStore())
        .environment(fixture.library)
        .environment(codex)
        .environment(claude)
        .overlayPreferenceValue(SidebarLayoutBounds.self) { anchors in
            GeometryReader { proxy in
                let frame = anchors["headerSearch"].map { proxy[$0] }
                Color.clear.onChange(of: frame, initial: true) { _, value in searchFrame = value }
            }
            .allowsHitTesting(false)
        }
        let window = NSWindow(contentRect: .init(x: 100, y: 100, width: 700, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Sidebar search \(UUID())"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }

        func searchField(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.placeholderString == "Search chats" { return field }
            return view.subviews.lazy.compactMap { searchField(in: $0) }.first
        }

        func visibleSearchField() -> NSTextField? {
            // This separate hosted test process owns all of its windows.
            for candidate in NSApp.windows where candidate.isVisible {
                guard let content = candidate.contentView else { continue }
                if let field = searchField(in: content) { return field }
            }
            return nil
        }

        func awaitCondition(_ message: String, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !condition() {
                guard ContinuousClock.now < deadline else {
                    XCTFail(message)
                    throw CocoaError(.userCancelled)
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        func click(_ point: NSPoint) throws {
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: point,
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0))
                NSApp.sendEvent(event)
            }
        }

        func clickSearchButton() async throws {
            try await awaitCondition("The sidebar search button has a measured frame") { searchFrame?.isEmpty == false }
            let frame = try XCTUnwrap(searchFrame)
            XCTAssertTrue((0..<300).contains(frame.midX))
            let height = try XCTUnwrap(window.contentView).bounds.height
            try click(.init(x: frame.midX, y: height - frame.midY))
        }

        func openAndFilter() async throws -> NSTextField {
            try await clickSearchButton()
            try await awaitCondition("The Search chats popover must open") { visibleSearchField() != nil }
            workspace.chatSearchQuery = "prerequisites"
            XCTAssertEqual(workspace.recentChats.map(\.id), [fixture.b])
            return try XCTUnwrap(visibleSearchField())
        }

        let field = try await openAndFilter()
        let fieldWindow = try XCTUnwrap(field.window)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: fieldWindow.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        NSApp.sendEvent(escape)
        try await awaitCondition("Escape must dismiss the actual search popover") { visibleSearchField() == nil }
        try await awaitCondition("Dismissing the search field must clear its filter") { workspace.chatSearchQuery.isEmpty }
        XCTAssertEqual(Set(workspace.recentChats.map(\.id)), [fixture.a, fixture.b])

        _ = try await openAndFilter()
        try await clickSearchButton()
        try await awaitCondition("Clicking the sidebar search button again must dismiss its popover") { visibleSearchField() == nil }
        try await awaitCondition("Dismissing the search field must clear its filter") { workspace.chatSearchQuery.isEmpty }
        XCTAssertEqual(Set(workspace.recentChats.map(\.id)), [fixture.a, fixture.b])
        _ = await workspace.finishNativeClose()?.value
    }

    func testReturnOpensOnlyUniqueCurrentResultThroughExistingSelection() async throws {
        let (workspace, fixture) = try await makeWorkspace()
        let paneID = workspace.layout.focusedPaneID
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.draft = "Retained draft 👩‍💻"
        let threads = fixture.library.threads
        let firstChoice = fixture.selection.choices(for: fixture.key(fixture.a))
        let secondChoice = fixture.selection.choices(for: fixture.key(fixture.b))

        workspace.chatSearchQuery = "  prerequisites  "
        XCTAssertEqual(workspace.recentChats.map(\.id), [fixture.b])
        workspace.openUniqueChatSearchResult()
        XCTAssertEqual(workspace.focusedChatThreadID, fixture.b)
        XCTAssertEqual(chat.draft, "", "The destination must not borrow the source draft")
        chat.draft = "Destination draft 日本語"
        workspace.chatSearchQuery = "source"
        workspace.openUniqueChatSearchResult()
        XCTAssertEqual(workspace.focusedChatThreadID, fixture.a)
        XCTAssertEqual(chat.draft, "Retained draft 👩‍💻")
        workspace.chatSearchQuery = "  prerequisites  "
        workspace.openUniqueChatSearchResult()
        XCTAssertEqual(workspace.focusedChatThreadID, fixture.b)
        XCTAssertEqual(chat.draft, "Destination draft 日本語")
        XCTAssertEqual(workspace.chatSearchQuery, "  prerequisites  ")
        XCTAssertEqual(fixture.library.threads, threads, "Search activation must not edit messages or titles")
        XCTAssertEqual(fixture.selection.choices(for: fixture.key(fixture.a)), firstChoice)
        XCTAssertEqual(fixture.selection.choices(for: fixture.key(fixture.b)), secondChoice)
        _ = await workspace.finishNativeClose()?.value
    }

    func testEmptyMultipleMissingAndChangedResultsNeverSelect() async throws {
        let (workspace, fixture) = try await makeWorkspace()
        for query in ["", "   ", "Keyboard", "never present"] {
            workspace.chatSearchQuery = query
            workspace.openUniqueChatSearchResult()
            XCTAssertEqual(workspace.focusedChatThreadID, fixture.a, "Query \(query) must not select")
        }
        workspace.chatSearchQuery = "prerequisites"
        let current = try XCTUnwrap(fixture.library.thread(id: fixture.b))
        _ = try await fixture.library.rename(threadID: current.id, expectedRevision: current.revision,
                                             title: "Renamed after search")
        workspace.openUniqueChatSearchResult()
        XCTAssertEqual(workspace.focusedChatThreadID, fixture.a, "Return must recompute current results")
        _ = await workspace.finishNativeClose()?.value
    }

    func testModalQuickOpenCompositionAndClosedWorkspaceRefuseSelection() async throws {
        let (workspace, fixture) = try await makeWorkspace()
        workspace.chatSearchQuery = "prerequisites"
        workspace.nativeCompositionIsClear = { false }
        workspace.openUniqueChatSearchResult()
        XCTAssertEqual(workspace.focusedChatThreadID, fixture.a)
        workspace.nativeCompositionIsClear = { true }
        workspace.quickOpen.isPresented = true
        workspace.openUniqueChatSearchResult()
        XCTAssertEqual(workspace.focusedChatThreadID, fixture.a)
        workspace.quickOpen.isPresented = false
        workspace.requestChatDelete(threadID: fixture.a)
        XCTAssertTrue(workspace.hasPendingConfirmation)
        workspace.openUniqueChatSearchResult()
        XCTAssertEqual(workspace.focusedChatThreadID, fixture.a)
        workspace.cancelChatDelete()
        _ = await workspace.finishNativeClose()?.value
        workspace.openUniqueChatSearchResult()
        XCTAssertNotEqual(workspace.focusedChatThreadID, fixture.b)
    }
}
