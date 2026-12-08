import AppKit
import SwiftUI
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class ChatComposerReturnTests: XCTestCase {
    func testNativeComposerInputRestoresStaleWorkspaceFocusBeforeFirstReturn() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: ComposerProfile(owner), storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let store = WorkspaceStore(makeChatRuntime: { ComposerRuntime() })
        store.bindChatLibrary(library)
        let paneID = store.layout.workPanel.primaryPaneID
        store.selectChat(threadID: thread.id)
        let chat = try XCTUnwrap(store.chatStore(for: paneID))
        chat.draft = "Continue after choosing a folder"
        store.add(.code)
        XCTAssertNotEqual(store.layout.focusedPaneID, paneID)
        XCTAssertFalse(store.canSubmitChat(from: paneID))
        var admittedSends = 0
        fixture.marker.configure(
            isActive: { store.layout.focusedPaneID == paneID },
            onFocus: { store.recordKeyboardFocus(paneID) },
            send: { if store.canSubmitChat(from: paneID) { admittedSends += 1 } }
        )
        XCTAssertNil(fixture.marker.handle(fixture.event()))
        XCTAssertEqual(store.layout.focusedPaneID, paneID)
        XCTAssertTrue(store.canSubmitChat(from: paneID))
        XCTAssertEqual(admittedSends, 1)
        XCTAssertTrue(library.thread(id: thread.id)?.executions.isEmpty == true,
                      "Focus reconciliation itself must never start a run")
        _ = store.finishNativeClose()
    }

    func testComposerMouseReleaseRestoresFocusWithoutSendingButOutsideClickDoesNot() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        var focusCount = 0
        fixture.marker.configure(isActive: { true }, onFocus: { focusCount += 1 }, send: { XCTFail("Mouse release must not send") })
        let scroll = try XCTUnwrap(fixture.editor.enclosingScrollView)
        let frame = scroll.convert(scroll.bounds, to: nil)
        func mouse(_ location: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [], timestamp: 0,
                               windowNumber: fixture.window.windowNumber, context: nil, eventNumber: 0,
                               clickCount: 1, pressure: 0)!
        }
        XCTAssertNotNil(fixture.marker.handle(mouse(NSPoint(x: frame.midX, y: frame.midY))))
        XCTAssertEqual(focusCount, 1)
        XCTAssertNotNil(fixture.marker.handle(mouse(NSPoint(x: frame.maxX + 20, y: frame.maxY + 20))))
        XCTAssertEqual(focusCount, 1, "A toolbar can leave the composer as first responder without owning its focus")
        fixture.marker.isHidden = true
        XCTAssertNotNil(fixture.marker.handle(mouse(NSPoint(x: frame.midX, y: frame.midY))))
        XCTAssertEqual(focusCount, 1)
    }

    func testForeignResponderAndMarkedTextCannotReconcileComposerFocus() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        var focusCount = 0
        fixture.marker.configure(isActive: { true }, onFocus: { focusCount += 1 }, send: { XCTFail("Foreign input must not send") })
        fixture.editor.setMarkedText("日本", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertNotNil(fixture.marker.handle(fixture.event()))
        fixture.editor.unmarkText()
        let foreign = NSTextView(frame: NSRect(x: 500, y: 0, width: 50, height: 50))
        fixture.host.addSubview(foreign)
        fixture.window.makeFirstResponder(foreign)
        XCTAssertNotNil(fixture.marker.handle(fixture.event()))
        XCTAssertEqual(focusCount, 0)
    }

    func testTypingPreservesLiteralCommandPunctuationOnlyInActiveComposer() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        fixture.editor.isAutomaticDashSubstitutionEnabled = true
        fixture.editor.isAutomaticQuoteSubstitutionEnabled = true
        let dash = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                   windowNumber: fixture.window.windowNumber, context: nil, characters: "-",
                                   charactersIgnoringModifiers: "-", isARepeat: false, keyCode: 27)!
        fixture.state.active = false
        XCTAssertNotNil(fixture.marker.handle(dash))
        XCTAssertTrue(fixture.editor.isAutomaticDashSubstitutionEnabled)
        XCTAssertTrue(fixture.editor.isAutomaticQuoteSubstitutionEnabled)
        fixture.state.active = true
        XCTAssertNotNil(fixture.marker.handle(dash))
        XCTAssertFalse(fixture.editor.isAutomaticDashSubstitutionEnabled)
        XCTAssertFalse(fixture.editor.isAutomaticQuoteSubstitutionEnabled)
        XCTAssertTrue(fixture.state.sent.isEmpty)
    }

    func testComposerAutoHidesIdleScrollerButKeepsLongDraftScrollable() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let scroll = try XCTUnwrap(fixture.editor.enclosingScrollView)
        scroll.autohidesScrollers = false
        fixture.marker.applyScrollerPolicy()
        XCTAssertTrue(scroll.autohidesScrollers)
        XCTAssertTrue(scroll.hasVerticalScroller)

        fixture.state.text = String(repeating: "Long draft line\n", count: 40)
        await fixture.settle()
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(document.frame.height, scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 80))
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
    }

    func testComposerScrollerPolicyIgnoresOverlappingHiddenEditorAndHiddenMarker() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let composerScroll = try XCTUnwrap(fixture.editor.enclosingScrollView)
        let hiddenScroll = NSScrollView(frame: fixture.marker.convert(fixture.marker.bounds, to: fixture.host))
        hiddenScroll.documentView = NSTextView(frame: hiddenScroll.bounds)
        hiddenScroll.hasVerticalScroller = true
        hiddenScroll.autohidesScrollers = false
        hiddenScroll.isHidden = true
        fixture.host.addSubview(hiddenScroll)
        defer { hiddenScroll.removeFromSuperview() }

        composerScroll.autohidesScrollers = false
        fixture.marker.applyScrollerPolicy()
        XCTAssertTrue(composerScroll.autohidesScrollers)
        XCTAssertFalse(hiddenScroll.autohidesScrollers)

        composerScroll.autohidesScrollers = false
        fixture.marker.isHidden = true
        fixture.marker.applyScrollerPolicy()
        XCTAssertFalse(composerScroll.autohidesScrollers)
    }

    func testReturnSendsOnceShiftReturnInsertsNewlineAndCommandReturnRemainsAlias() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        fixture.state.text = "Hello"
        await fixture.settle()
        XCTAssertNil(fixture.marker.handle(fixture.event()))
        XCTAssertEqual(fixture.state.sent, ["Hello"])
        XCTAssertNil(fixture.marker.handle(fixture.event(repeatKey: true)))
        XCTAssertEqual(fixture.state.sent.count, 1)
        fixture.state.text = "Two"
        await fixture.settle()
        let shifted = fixture.event(modifiers: .shift)
        XCTAssertNotNil(fixture.marker.handle(shifted))
        fixture.editor.setSelectedRange(NSRange(location: 3, length: 0))
        fixture.editor.keyDown(with: shifted)
        await fixture.settle()
        XCTAssertEqual(fixture.state.text, "Two\n")
        XCTAssertEqual(fixture.state.sent.count, 1)
        XCTAssertNil(fixture.marker.handle(fixture.event(modifiers: .command)))
        XCTAssertEqual(fixture.state.sent, ["Hello", "Two\n"])
    }

    func testMarkedTextAndForeignOrInactiveResponderAreNeverConsumed() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        fixture.editor.setMarkedText("日本", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(fixture.editor.hasMarkedText())
        XCTAssertNotNil(fixture.marker.handle(fixture.event()))
        XCTAssertTrue(fixture.state.sent.isEmpty)
        fixture.editor.unmarkText()
        fixture.state.active = false
        XCTAssertNotNil(fixture.marker.handle(fixture.event()))
        fixture.state.active = true
        let foreign = NSTextView(frame: NSRect(x: 500, y: 0, width: 50, height: 50))
        fixture.host.addSubview(foreign)
        fixture.window.makeFirstResponder(foreign)
        XCTAssertNotNil(fixture.marker.handle(fixture.event()))
        fixture.window.makeFirstResponder(fixture.editor)
        fixture.marker.isHidden = true
        XCTAssertNotNil(fixture.marker.handle(fixture.event()))
        XCTAssertTrue(fixture.state.sent.isEmpty)
    }

    func testBlockedEmptyAndModifiedReturnDoNotSendOrInsertUnexpectedNewline() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        fixture.state.text = " \n"
        await fixture.settle()
        XCTAssertNil(fixture.marker.handle(fixture.event()))
        fixture.state.text = "Keep draft"
        fixture.state.blocked = true
        await fixture.settle()
        XCTAssertNil(fixture.marker.handle(fixture.event()))
        XCTAssertTrue(fixture.state.sent.isEmpty)
        XCTAssertEqual(fixture.state.text, "Keep draft")
        let modifierCases: [NSEvent.ModifierFlags] = [.option, .control, [.command, .shift]]
        for modifiers in modifierCases {
            XCTAssertNotNil(fixture.marker.handle(fixture.event(modifiers: modifiers)))
        }
        fixture.marker.removeFromSuperview()
        XCTAssertNotNil(fixture.marker.handle(fixture.event()))
    }

    func testSharedCommandSendAdmissionRejectsActualMarkedTextBeforeAndAfterMenuValidation() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: ComposerProfile(owner), storage: NativeChatThreadMemoryStorage())
        await library.load()
        _ = try await library.createThread()
        let store = WorkspaceStore(makeChatRuntime: { ComposerRuntime() })
        store.bindChatLibrary(library)
        store.focus(store.layout.workPanel.primaryPaneID)
        let chat = try XCTUnwrap(store.chatStore(for: store.layout.focusedPaneID))
        NativeWindowCloseProxy.install(in: fixture.window, order: 1, ownerID: ObjectIdentifier(store), onShouldClose: { _ in false }, onClose: {}, onAttach: { attachment in
            store.bindNativeWindowCloseAttachment(attachment)
        })
        chat.draft = "Ready draft"
        XCTAssertTrue(store.canSendFocusedChat)
        fixture.editor.setMarkedText("日本", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(store.canSendFocusedChat)
        // Same entry point as the Command-Return menu, even if validation
        // previously saw an enabled item before composition began.
        store.sendFocusedChat()
        XCTAssertFalse(chat.isRunning)
        XCTAssertEqual(chat.draft, "Ready draft")
        XCTAssertTrue(chat.messages.isEmpty)
        fixture.editor.unmarkText()
        XCTAssertTrue(store.canSendFocusedChat)
        store.sendFocusedChat()
        for _ in 0..<200 {
            if chat.state == .idle && !chat.messages.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(chat.messages.first?.content, "Ready draft")
        _ = store.finishNativeClose()
    }

    @Observable final class State {
        var text = ""
        var active = true
        var blocked = false
        var sent: [String] = []
        func send() {
            guard !blocked, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            sent.append(text)
            text = ""
        }
    }

    private struct Harness: View {
        @Bindable var state: State
        var body: some View {
            TextEditor(text: $state.text)
                .background { ChatComposerReturnMonitor(isActive: { state.active }, send: { state.send() }) }
                .padding(8)
                .frame(width: 400, height: 160)
        }
    }

    @MainActor private final class Fixture {
        let state = State()
        let window: NSWindow
        let host: NSHostingView<Harness>
        var editor: NSTextView!
        var marker: ChatComposerReturnMonitor.MarkerView!
        init() async throws {
            _ = NSApplication.shared
            host = NSHostingView(rootView: Harness(state: state))
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 160), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            await settle()
            editor = try XCTUnwrap(descendants(host).compactMap { $0 as? NSTextView }.first)
            marker = try XCTUnwrap(descendants(host).compactMap { $0 as? ChatComposerReturnMonitor.MarkerView }.first)
            XCTAssertTrue(window.makeFirstResponder(editor))
        }
        func settle() async {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(60))
            host.layoutSubtreeIfNeeded()
        }
        func event(modifiers: NSEvent.ModifierFlags = [], repeatKey: Bool = false) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                            windowNumber: window.windowNumber, context: nil, characters: "\r",
                            charactersIgnoringModifiers: "\r", isARepeat: repeatKey, keyCode: 36)!
        }
        func close() { marker?.detach(); window.orderOut(nil); window.contentView = nil }
        private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
    }
}

private actor ComposerProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}
private actor ComposerRuntime: LegacyPreparedTestRuntime {
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.yield(.completed(text: "Fixture response", finishReason: "stop", usage: nil)); $0.finish() }
    }
    func cancel(requestID: String) {}
}
