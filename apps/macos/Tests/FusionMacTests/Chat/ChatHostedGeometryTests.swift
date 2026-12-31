import AppKit
import Darwin
import FusionCore
import SwiftUI
import Vision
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

    @MainActor
    func testM61OnlyOverflowingMarkdownTablesShowHorizontalScrollCue() async throws {
        let wide = """
        One | Two | Three | Four | Five
        --- | --- | --- | --- | ---
        Content in column one | Content in column two | Content in column three | Content in column four | Content in column five
        """
        let narrow = "Name | Status\n--- | ---\nBuild | Ready"
        let size = CGSize(width: 380, height: 185)
        for (source, showsCue) in [(wide, true), (narrow, false)] {
            let host = NSHostingView(rootView: ChatMessageContentView(source: source, isStreaming: false)
                .padding(12)
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .background(Color.white)
                .environment(\.colorScheme, .light))
            host.frame = CGRect(origin: .zero, size: size)
            host.appearance = NSAppearance(named: .aqua)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded()
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let recognition = VNRecognizeTextRequest()
            recognition.recognitionLevel = .accurate
            try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([recognition])
            let visible = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                .joined(separator: " ").lowercased()
            XCTAssertTrue(visible.contains(showsCue ? "column one" : "status"), visible)
            XCTAssertEqual(visible.contains("scroll sideways for more columns"), showsCue, visible)
        }
    }

    @MainActor
    func testHostedMarkdownTableShowsAllWrappedLinesBeforeTheNextRow() async throws {
        let words = "Garden marker. The paths follow the orchard and continue past the shed. " +
            "The quiet pond is behind the fence, at the end of the trail. Final marker."
        let source = """
        Description | Count | Next step
        --- | ---: | ---
        \(words) | 3 | Wait
        Next row marker | 1 | Ready
        """
        let size = CGSize(width: 520, height: 240)
        let host = NSHostingView(rootView: ChatMessageContentView(source: source, isStreaming: false, isRavenReply: true)
            .padding(12)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color.white)
            .environment(\.colorScheme, .light))
        host.frame = CGRect(origin: .zero, size: size)
        host.appearance = NSAppearance(named: .aqua)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let recognition = VNRecognizeTextRequest()
        recognition.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([recognition])
        let visible = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: " ").lowercased()
        XCTAssertTrue(visible.contains("description"), visible)
        XCTAssertTrue(visible.contains("garden marker"), visible)
        XCTAssertTrue(visible.contains("final marker"), "The last wrapped line should be visible: \(visible)")
        XCTAssertTrue(visible.contains("next row marker"), "The next row should appear separately: \(visible)")
        if let path = ProcessInfo.processInfo.environment["FUSION_534_TABLE_CAPTURE"] {
            let bytes = try XCTUnwrap(image.representation(using: .png, properties: [:]))
            try bytes.write(to: URL(fileURLWithPath: path))
        }

        func line(_ marker: String) throws -> CGRect {
            try XCTUnwrap(recognition.results?.first {
                $0.topCandidates(1).first?.string.localizedCaseInsensitiveContains(marker) == true
            }).boundingBox
        }
        let followingRow = try line("next row marker")
        let lastLine = try line("final marker")
        let gap = (lastLine.minY - followingRow.maxY) * size.height
        XCTAssertGreaterThanOrEqual(gap, 6,
            "The wrapped line and following row need their own vertical space")
        let headerToBody = (try line("description").midY - line("garden marker").midY) * size.height
        XCTAssertLessThan(headerToBody, 44, "Short rows should not inherit the taller row's height")
    }

    @MainActor
    func testNumberedReplyShowsTheEndOfLongInlineCodeAtBothWindowWidths() async throws {
        let words = String(repeating: "workspace configuration ", count: 13)
        let tag = "<title-" + String(repeating: "configuration", count: 20) + "</title> "
        let cases = [words, tag].flatMap { code in [CGFloat(900), CGFloat(440)].map { (code, $0) } }
        for (code, width) in cases {
            let source = "1. **Sample heading** `\(code)final checkpoint`\n2. Next item"
            let content = ChatMessageContentView(source: source, isStreaming: false, isRavenReply: true)
                .frame(width: width - 24, alignment: .topLeading)
                .padding(12)
                .frame(width: width, height: 300, alignment: .topLeading)
                .background(Color.white)
                .environment(\.colorScheme, .light)
            let host = NSHostingView(rootView: content)
            host.frame = CGRect(x: 0, y: 0, width: width, height: 300)
            host.appearance = NSAppearance(named: .aqua)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let recognize = VNRecognizeTextRequest()
            recognize.recognitionLevel = .accurate
            try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage)).perform([recognize])
            let visible = (recognize.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                .joined(separator: " ").lowercased()
            XCTAssertTrue(visible.replacingOccurrences(of: " ", with: "").contains("sampleheading"), "Drawing and recognition control at \(width): \(visible)")
            XCTAssertTrue(visible.contains("next item"), "The next list item stays visible at \(width): \(visible)")
            XCTAssertTrue(visible.contains("final checkpoint"), "The inline code must wrap to show its end at \(width): \(visible)")
        }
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

    @MainActor func testStreamingReplyHidesOnlyTheMarkedInternalHandoff() async throws {
        let samples = [
            ("Answer stays visible.\n\n<fusion-task-handoff>\nInternal planning text", false),
            ("Answer stays visible.\n\n## Task handoff\nInternal planning text", true),
        ]
        for (source, showsOrdinaryText) in samples {
            let owner = LocalProfileID()
            let library = NativeChatLibraryService(ownerID: owner, profile: GeometryProfile(owner),
                storage: NativeChatThreadMemoryStorage())
            await library.load()
            let thread = try await library.createThread()
            let runtime = Native73SHeldRuntime()
            let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
                library: library)
            pane.select(threadID: thread.id)
            pane.draft = "A synthetic question"
            XCTAssertTrue(pane.send())
            let active = await runtime.waitForRequestID()
            let requestID = try XCTUnwrap(active)
            defer { pane.cancel() }
            await runtime.emitDelta(source, requestID: requestID)
            let deadline = ContinuousClock.now + .seconds(3)
            while pane.streamingResponse != source, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(pane.streamingResponse, source)
            let view = StreamingChatMessage(message: pane.streamingMessage, proseSize: 16, didUpdate: {})
                .frame(width: 600, height: 220, alignment: .topLeading)
                .padding(14)
                .background(Color.white)
                .environment(\.colorScheme, .light)
                .environment(\.fusionMotionDisabled, true)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 628, height: 248),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            host.appearance = NSAppearance(named: .aqua)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let recognize = VNRecognizeTextRequest()
            try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([recognize])
            let text = (recognize.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                .joined(separator: " ").lowercased()
            XCTAssertTrue(text.contains("answer stays visible"), text)
            XCTAssertEqual(text.contains("internal planning text"), showsOrdinaryText, text)
        }
    }

    @MainActor func testNarrowChatGivesSoleEmptyCodePaneSpaceBackWithoutChangingWorkspaceLayout() throws {
        let workspace = WorkspaceStore(makeChatRuntime: { GeometryRuntime() })
        workspace.requestPreset(.chatCode)
        let chatID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let codeID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
        XCTAssertNil(workspace.projects?.editors.pane(paneID: codeID)?.selectedBuffer)
        let original = workspace.layout
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 620),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(workspace.layout, original, "The fold is presentation only")
        XCTAssertTrue(container.visiblePaneIDs.contains(chatID))
        XCTAssertFalse(container.visiblePaneIDs.contains(codeID),
            "An empty sole Code pane should fold before squeezing the chat and composer")
        XCTAssertGreaterThan(try XCTUnwrap(container.paneHost(for: chatID)).frame.width, 760)
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    @MainActor func testStopStaysInPlaceAsDraftShowsTheSendHint() async throws {
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: GeometryProfile(owner),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let runtime = Native73SHeldRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: thread.id)
        let paneID = workspace.layout.focusedPaneID
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        let suite = "FusionStopGeometry-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = NSHostingView(rootView: WorkspaceCanvasView(workspace: workspace)
            .environment(library).environment(NativeModelConnectionStore())
            .environment(NativeChatModelSelectionStore(defaults: defaults, synchronize: { true }))
            .environment(NativeCodexSubscriptionStore()).environment(NativeClaudeSubscriptionStore())
            .defaultAppStorage(defaults)
            .environment(\.fusionMotionDisabled, true))
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 850, height: 650),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close(); _ = workspace.finishNativeClose() }
        var position: CGRect?
        let previous = ChatPaneView.primaryActionFrameDidChange
        ChatPaneView.primaryActionFrameDidChange = { id, frame in if id == paneID { position = frame } }
        defer { ChatPaneView.primaryActionFrameDidChange = previous }

        chat.draft = "Check the garden notes"
        XCTAssertTrue(chat.send())
        let request = await runtime.waitForRequestID()
        XCTAssertNotNil(request)
        defer { chat.cancel() }
        XCTAssertTrue(chat.isRunning)
        workspace.nativeCompositionIsClear = { false }
        defer { workspace.nativeCompositionIsClear = { true } }
        XCTAssertNil(workspace.chatSendUnavailableReason(from: paneID))
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        let before = try XCTUnwrap(position)
        chat.draft = "The next garden question"
        XCTAssertNotNil(workspace.chatSendUnavailableReason(from: paneID))
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        let after = try XCTUnwrap(position)
        XCTAssertEqual(before.midY, after.midY, accuracy: 1)
    }
#endif

    @MainActor func testChangedFileFooterUsesAMacSystemSymbol() {
        XCTAssertNotNil(NSImage(systemSymbolName: ChatToolMutationResultPresentation.symbolName,
                               accessibilityDescription: nil))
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
