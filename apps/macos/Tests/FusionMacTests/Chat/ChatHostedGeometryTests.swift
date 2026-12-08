import AppKit
import Darwin
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

final class ChatHostedGeometryTests: XCTestCase {
    func testCompletedMarkdownAndMultilineComposerSettleInHostedCanvas() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", "FusionMacTests.ChatHostedGeometryTests/testHostedCanvasWorker", Bundle(for: Self.self).bundleURL.path]
        var environment = ProcessInfo.processInfo.environment
        environment["FUSION_CHAT_GEOMETRY_WORKER"] = "1"
        child.environment = environment
        let log = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("FusionGeometry-" + UUID().uuidString + ".log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close(); try? FileManager.default.removeItem(at: log) }
        child.standardOutput = output; child.standardError = output
        try child.run()
        let deadline = Date().addingTimeInterval(20)
        while child.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        let timedOut = child.isRunning
        if timedOut { kill(child.processIdentifier, SIGKILL) }
        child.waitUntilExit()
        let text = (try? String(contentsOf: log)) ?? ""
        XCTAssertFalse(timedOut, "Hosted canvas failed to settle within20s: " + String(text.suffix(3000)))
        XCTAssertEqual(child.terminationStatus, 0, String(text.suffix(3000)))
        XCTAssertTrue(text.contains("FUSION_GEOMETRY_SETTLED"), String(text.suffix(3000)))
    }

    @MainActor
    func testHostedMarkdownTableBoundsLongCellsAndKeepsHorizontalScrolling() async throws {
        let longIdentifier = String(repeating: "workspaceConfigurationIdentifier", count: 80)
        let source = """
        Name | Status | Identifier
        --- | --- | ---:
        Build | ready | \(longIdentifier)
        """
        let host = NSHostingView(rootView: ChatMessageContentView(source: source, isStreaming: false))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.orderOut(nil) }

        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()

        let tableScroller = try XCTUnwrap(
            Self.descendants(host)
                .compactMap { $0 as? NSScrollView }
                .first { scrollView in
                    guard let document = scrollView.documentView else { return false }
                    return document.frame.width > scrollView.contentView.bounds.width
                },
            "A wide native table should retain its horizontal scroller"
        )
        let document = try XCTUnwrap(tableScroller.documentView)
        XCTAssertGreaterThan(document.frame.width, tableScroller.contentView.bounds.width)
        XCTAssertLessThanOrEqual(
            document.frame.width,
            1_120,
            "A single long cell must wrap within its bounded column instead of growing the document indefinitely"
        )
    }

    @MainActor func testUnchangedCanvasInputsDoNotInvalidateLayoutButPaneCountDoes() async throws {
        let workspace = WorkspaceStore(makeChatRuntime: { GeometryRuntime() })
        workspace.requestPreset(.code)
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1274, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        defer { window.orderOut(nil) }
        // Clear AppKit's real pending child/constraint work. Assigning
        // needsLayout=false alone cannot clear the subtree's initial layout.
        container.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        container.layoutSubtreeIfNeeded()
        XCTAssertFalse(container.needsLayout)
        container.configure(workspace: workspace)
        container.setFrameSize(container.frame.size)
        XCTAssertFalse(container.needsLayout)
        workspace.add(.code)
        container.configure(workspace: workspace)
        XCTAssertTrue(container.needsLayout)
        _ = workspace.finishNativeClose()
    }

    @MainActor func testHostedCanvasWorker() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CHAT_GEOMETRY_WORKER"] == "1" else { return }
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: GeometryProfile(owner), storage: NativeChatThreadMemoryStorage())
        await library.load()
        _ = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { GeometryRuntime() })
        workspace.bindChatLibrary(library)
        workspace.requestPreset(.chatCode)
        let chatID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: chatID))
        chat.draft = "Create a file and verify the complete contents, then summarize."

        let models = NativeModelConnectionStore()
        let suite = "FusionGeometry-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "fusion.native.monospacedComposer")
        defer { defaults.removePersistentDomain(forName: suite) }
        let hosting = NSHostingView(rootView: WorkspaceCanvasView(workspace: workspace)
            .environment(library).environment(models)
            .environment(NativeChatModelSelectionStore())
            .environment(NativeCodexSubscriptionStore())
            .environment(NativeClaudeSubscriptionStore())
            .defaultAppStorage(defaults))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1268, height: 840), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let welcomeComposer = try XCTUnwrap(Self.descendants(hosting).compactMap { $0 as? NSTextView }.first { $0.isEditable })
        let savedDraft = chat.draft
        XCTAssertTrue(window.makeFirstResponder(welcomeComposer))
        XCTAssertTrue(window.firstResponder === welcomeComposer)
        welcomeComposer.setSelectedRange(NSRange(location: (welcomeComposer.string as NSString).length, length: 0))
        welcomeComposer.insertText(" Synthetic unsaved addition.", replacementRange: welcomeComposer.selectedRange())
        XCTAssertTrue(chat.draft.hasSuffix(" Synthetic unsaved addition."))
        XCTAssertEqual(welcomeComposer.string, chat.draft)
        window.setContentSize(NSSize(width: 760, height: 540))
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        let composerBounds = welcomeComposer.convert(welcomeComposer.visibleRect, to: hosting)
        XCTAssertTrue(hosting.bounds.insetBy(dx: -1, dy: -1).contains(composerBounds), "Compact welcome composer must remain in the canvas")
        XCTAssertEqual(chat.draft, savedDraft + " Synthetic unsaved addition.", "Resizing the welcome canvas must not discard a draft")
        window.setContentSize(NSSize(width: 1268, height: 840))
        XCTAssertTrue(chat.send())
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while chat.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(chat.isRunning)
        XCTAssertEqual(chat.messages.last?.content, GeometryRuntime.response)

        try await Task.sleep(for: .milliseconds(150))
        let composer = try XCTUnwrap(Self.descendants(hosting).compactMap { $0 as? NSTextView }.first {
            $0.isEditable
        })
        XCTAssertTrue(composer === welcomeComposer, "Starting a conversation must not replace the editor or its Undo/focus owner")
        let inputScroll = try XCTUnwrap(composer.enclosingScrollView)
        XCTAssertTrue(chat.draft.isEmpty)
        let emptyHeight = inputScroll.frame.height
        XCTAssertLessThanOrEqual(emptyHeight, 45, "An empty composer should use one compact line")
        chat.draft = String(repeating: "Line of text\n", count: 5)
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        hosting.layoutSubtreeIfNeeded()
        let expandedHeight = inputScroll.frame.height
        XCTAssertGreaterThan(expandedHeight, emptyHeight + 30, "The editor should grow with a multiline draft")
        chat.draft = String(repeating: "Line of text\n", count: 20)
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(inputScroll.frame.height, 200, "A long draft should scroll inside a bounded editor")
        chat.draft = ""
        XCTAssertTrue(window.makeFirstResponder(composer))
        for width in [1268, 1100, 800, 1268] {
            window.setContentSize(NSSize(width: CGFloat(width), height: 840))
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            let nextPrompt = "Read existing.txt using your workspace tools. Change only its first line to Fusion agent edit. and preserve the second line and trailing newline exactly. Request native review, apply only after approval, and read back the result. Do not run commands or change other files."
            composer.insertText(nextPrompt, replacementRange: NSRange(location: 0, length: (composer.string as NSString).length))
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertTrue(hosting.frame.width.isFinite)
            XCTAssertTrue(chat.draft.hasPrefix("Read existing.txt"))
        }
        print("FUSION_GEOMETRY_SETTLED")
    }
    @MainActor private static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }

}

private actor GeometryProfile: NativeDeviceProfileProviding {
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

private actor GeometryRuntime: LegacyPreparedTestRuntime {
    static let response = """
    File created and verified by the native tool (21 bytes =20 characters +1 newline). Now I'll read it back to confirm the exact contents.

    Done. Summary of the completed task:

    1. **Checked the project root** — `agent.txt` did not exist (only `existing.txt`, `manual.txt`, and `unicode-crlf.txt` were present).
    2. **Created agent.txt** at the project root — the native file review ran as part of the `createFile` call and returned status `written-and-verified`.
    3. **Verified the saved file** by reading it back:
       - Exact contents: `Fusion agent create.` followed by one newline.
       - Byte count: **21**, matching the required UTF-8 content.
       - SHA256: `f114e4d61cad7c3c235fb9c6eb1ad98277dedf47a304640857cb55edf664f4d0` — identical between the write and read-back, confirming integrity.

    No commands were run and no other files were touched.
    """
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.completed(text: Self.response, finishReason: "stop", usage: nil))
            continuation.finish()
        }
    }
    func cancel(requestID: String) {}
}
