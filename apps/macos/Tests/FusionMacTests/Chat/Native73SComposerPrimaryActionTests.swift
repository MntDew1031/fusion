import AppKit
import ApplicationServices
import CoreGraphics
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

/// Exercises the production primary action and a hosted synthetic chat pane.
@MainActor final class Native73SComposerPrimaryActionTests: XCTestCase {
    private final class Calls {
        var stop = 0
        var continuation = 0
        var send = 0
    }

    private func action(running: Bool = false, canContinue: Bool = false,
                        draftIsEmpty: Bool = true, canSend: Bool = false,
                        calls: Calls) -> ChatComposerPrimaryAction {
        ChatComposerPrimaryAction(isRunning: running, canContinue: canContinue,
            draftIsEmpty: draftIsEmpty, canSend: canSend,
            stop: { calls.stop += 1 }, continueResponse: { calls.continuation += 1 },
            send: { calls.send += 1 })
    }

    func testRunningAlwaysShowsStopAndCallsOnlyCancel() {
        let calls = Calls()
        let button = action(running: true, canContinue: true, draftIsEmpty: true,
                            canSend: true, calls: calls)
        XCTAssertEqual(button.mode, .stop)
        XCTAssertEqual(button.systemImage, "stop.fill")
        XCTAssertEqual(button.accessibilityTitle, "Stop")
        XCTAssertEqual(button.helpText, "Stop this response")
        XCTAssertTrue(button.isEnabled)
        button.activate()
        XCTAssertEqual([calls.stop, calls.continuation, calls.send], [1, 0, 0])
    }

    func testEmptyInterruptedComposerShowsContinueAndCallsOnlyContinue() {
        let calls = Calls()
        let button = action(canContinue: true, draftIsEmpty: true, canSend: false, calls: calls)
        XCTAssertEqual(button.mode, .continueResponse)
        XCTAssertEqual(button.systemImage, "play.fill")
        XCTAssertEqual(button.accessibilityTitle, "Continue")
        XCTAssertEqual(button.helpText, "Continue this response")
        XCTAssertTrue(button.isEnabled)
        button.activate()
        XCTAssertEqual([calls.stop, calls.continuation, calls.send], [0, 1, 0])
    }

    func testNonemptyDraftKeepsSendEvenWhenContinuationWasAdvertised() {
        let calls = Calls()
        let button = action(canContinue: true, draftIsEmpty: false, canSend: true, calls: calls)
        XCTAssertEqual(button.mode, .send)
        XCTAssertEqual(button.systemImage, "arrow.up")
        XCTAssertEqual(button.accessibilityTitle, "Send")
        XCTAssertEqual(button.helpText, "Return to send · Shift-Return for a new line")
        XCTAssertTrue(button.isEnabled)
        button.activate()
        XCTAssertEqual([calls.stop, calls.continuation, calls.send], [0, 0, 1])
    }

    func testNoContinuationUsesExistingSendEnabledAndDisabledStates() {
        let calls = Calls()
        let enabled = action(canContinue: false, draftIsEmpty: false, canSend: true, calls: calls)
        XCTAssertEqual(enabled.mode, .send)
        XCTAssertEqual(enabled.systemImage, "arrow.up")
        enabled.activate()
        XCTAssertEqual(calls.send, 1)
        let disabled = action(canContinue: false, draftIsEmpty: true, canSend: false, calls: calls)
        XCTAssertEqual(disabled.mode, .send)
        XCTAssertFalse(disabled.isEnabled)
        disabled.activate()
        XCTAssertEqual(calls.send, 1)
        XCTAssertEqual(calls.continuation, 0)
    }

    func testWhitespaceDraftCannotBecomeContinue() {
        let calls = Calls()
        let button = action(canContinue: true, draftIsEmpty: false, canSend: false, calls: calls)
        XCTAssertEqual(button.mode, .send)
        XCTAssertFalse(button.isEnabled)
        button.activate()
        XCTAssertEqual([calls.stop, calls.continuation, calls.send], [0, 0, 0])
    }

    func testFrozenInterruptedComposerKeepsContinueVisibleButDisabled() {
        let calls = Calls()
        let button = ChatComposerPrimaryAction(isRunning: false, canContinue: true,
            draftIsEmpty: true, canSend: false, continueIsEnabled: false,
            stop: { calls.stop += 1 }, continueResponse: { calls.continuation += 1 },
            send: { calls.send += 1 })
        XCTAssertEqual(button.mode, .continueResponse)
        XCTAssertFalse(button.isEnabled)
        button.activate()
        XCTAssertEqual([calls.stop, calls.continuation, calls.send], [0, 0, 0])
    }

    func testProductionButtonOccupiesExisting28PointSlotInBothAppearances() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        _ = NSApplication.shared
        for scheme: ColorScheme in [.light, .dark] {
            for mode in 0..<3 {
                let calls = Calls()
                let button = action(running: mode == 1, canContinue: mode == 2,
                                    draftIsEmpty: true, canSend: mode == 0, calls: calls)
                let host = NSHostingView(rootView: button.environment(\.colorScheme, scheme)
                    .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control))
                let window = NSWindow(contentRect: .init(x: 0, y: 0,
                    width: Spectrum.Metric.control, height: Spectrum.Metric.control),
                    styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                window.contentView = host
                window.makeKeyAndOrderFront(nil)
                defer { window.orderOut(nil); window.close() }
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(Spectrum.Metric.control, 28)
                XCTAssertEqual(host.fittingSize.width, 28, accuracy: 0.5)
                XCTAssertEqual(host.fittingSize.height, 28, accuracy: 0.5)
                XCTAssertEqual(host.bounds.width, 28, accuracy: 0.5)
                XCTAssertEqual(host.bounds.height, 28, accuracy: 0.5)
            }
        }
    }

    /// The chat pane next to Code can be 350 points wide. Anything wider is drawn under the Code pane.
    func testMessageBoxAndSendStayInsideANarrowPane() async throws {
        _ = NSApplication.shared
        let suite = "FusionNarrowComposer-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = try ChatTransferFolderFixture()
        defer { fixture.remove() }
        let library = NativeChatLibraryService(ownerID: fixture.owner, profile: fixture.profile, storage: fixture.storage)
        await library.load()
        let project = try XCTUnwrap(NativeChatProjectReference.forFolder(URL(fileURLWithPath: "/tmp/Sample"), displayName: "Sample"))
        // The Runbooks menu makes this row as full as it gets.
        let extensionsFolder = try ProjectDirectoryFixture()
        let extensions = NativeExtensionsStore(root: extensionsFolder.root, owner: fixture.owner, credentials: NarrowPaneCredentials())
        await extensions.load()
        try await extensions.save(NativeExtensionRunbook(name: "fixture", description: "Fixture",
            steps: [.init(title: "One", instructions: "Do it.")], enabledProjectKeys: [project.key]))
        library.extensions = extensions
        let models = NativeModelConnectionStore(preferences: Native73SPreferences(), vault: Native73SVault(), catalog: Native73SCatalog())
        await models.load()
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: models)
        try selection.initializeLibrary(library)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let workspace = WorkspaceStore(makeChatRuntime: { Native73SHeldRuntime() })
        workspace.nativeCloseIsProtected = { true }
        workspace.bindChatLibrary(library)
        addTeardownBlock { @MainActor in if let drain = workspace.finishNativeClose() { _ = await drain.value } }
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let captures = ProcessInfo.processInfo.environment["FUSION_NARROW_CAPTURES"]
        for thread in [try await library.createThread(), try await library.createThread(project: project)] {
            workspace.selectChat(threadID: thread.id)
            let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
            for _ in 0..<200 where chat.selectedThreadID != thread.id { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(chat.selectedThreadID, thread.id)
            chat.draft = "A synthetic message that is long enough to wrap in a narrow pane."
            for width in [CGFloat(350), 400, 460, 520, 700] {
                let view = Native73SChatPane(workspace: workspace, paneID: paneID)
                    .environment(library).environment(models).environment(selection)
                    .environment(codex).environment(claude).defaultAppStorage(defaults)
                    .background(Spectrum.surface)
                let controller = NSHostingController(rootView: view)
                let needed = controller.sizeThatFits(in: CGSize(width: width, height: 620)).width
                XCTAssertLessThanOrEqual(needed, width + 0.5, "The message box needs \(needed) points in a \(width) point pane")
                guard let captures, captures.hasPrefix("/Volumes/") else { continue }
                let host = NSHostingView(rootView: view.frame(width: width, height: 620))
                let window = NSWindow(contentRect: .init(x: 0, y: 0, width: width, height: 620), styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderFrontRegardless()
                defer { window.close() }
                for name in [NSAppearance.Name.aqua, .darkAqua] {
                    window.appearance = NSAppearance(named: name)
                    try await Task.sleep(for: .milliseconds(200))
                    host.layoutSubtreeIfNeeded()
                    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: captures)
                        .appendingPathComponent("composer-\(thread.project == nil ? "plain" : "project")-\(Int(width))-\(name == .aqua ? "light" : "dark").png"))
                }
            }
        }
    }

    /// In a narrow row the effort and a working route move to the tooltip, so the model name keeps the room.
    func testANarrowRowLeavesTheRoomToTheModelName() {
        var focus = FocusState<Bool>()
        func width(route: String?, detail: String?, narrow: Bool) -> CGFloat {
            let button = ChatModelPickerButton(title: "synthetic", route: route, detail: detail, isPresented: false,
                                               isEnabled: true, focus: focus.projectedValue) {}
                .environment(\.composerRowIsNarrow, narrow)
            return NSHostingController(rootView: button).sizeThatFits(in: CGSize(width: 600, height: 40)).width
        }
        let nameOnly = width(route: nil, detail: nil, narrow: true)
        XCTAssertEqual(nameOnly, width(route: nil, detail: nil, narrow: false), accuracy: 0.5)
        XCTAssertEqual(width(route: "Home", detail: "High", narrow: true), nameOnly, accuracy: 0.5)
        XCTAssertGreaterThan(width(route: "Home", detail: "High", narrow: false), nameOnly + 20)
        XCTAssertGreaterThan(width(route: "Unavailable", detail: nil, narrow: true), nameOnly + 8, "A route that does not work still shows")
        _ = focus
    }

    func testModelButtonShrinksAndNeverGrowsPastItsWords() {
        var focus = FocusState<Bool>()
        func button(_ title: String) -> some View {
            ChatModelPickerButton(title: title, isPresented: false, isEnabled: true, focus: focus.projectedValue) {}
        }
        func width(_ title: String, in offered: CGFloat) -> CGFloat {
            NSHostingController(rootView: button(title)).sizeThatFits(in: CGSize(width: offered, height: 40)).width
        }
        let long = "synthetic-model-with-a-very-long-name-that-never-ends"
        // The shortened name can end a few points before the edge.
        for (offered, limit) in [(CGFloat(600), CGFloat(200)), (120, 120)] {
            XCTAssertLessThanOrEqual(width(long, in: offered), limit)
            XCTAssertGreaterThan(width(long, in: offered), limit - 20)
        }
        XCTAssertLessThan(width("Small", in: 600), 100)
        // With no room for a readable name, every model shows the same icon. A name that fits stays.
        XCTAssertEqual(width(long, in: 60), width("another-model-with-a-long-name", in: 60), accuracy: 0.5)
        XCTAssertLessThan(width(long, in: 60), 50)
        XCTAssertGreaterThan(width(long, in: 90), ChatModelPickerButton.readableName + 20)
        XCTAssertEqual(width("o3", in: 60), width("o3", in: 600), accuracy: 0.5)
        _ = focus
    }

    /// A new local Send supersedes the scroll position from before that Send.
    /// A later manual departure still wins over incoming model output.
    func testReturnFromEarlierHistoryShowsTheDurablePromptAndFollowsOnlyUntilTheNextGesture() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let fixture = try ChatTransferFolderFixture()
        defer { fixture.remove() }
        let rows = try (0..<36).map { index in
            try NativeChatMessageRecord(role: index.isMultiple(of: 2) ? .user : .assistant,
                content: "Saved turn \(index). " + String(repeating: "Earlier conversation. ", count: 4),
                createdAt: Date(timeIntervalSince1970: Double(index + 1) / 1_000))
        }
        let thread = try NativeChatThreadRecord(id: UUID(), revision: 2, title: "Send follow fixture",
            titleIsUserDefined: true, createdAtMilliseconds: 0, updatedAtMilliseconds: 100,
            messages: rows)
        var metadata = NativeChatFolderMetadata(ownerID: fixture.owner, thread: thread)
        metadata.revision -= 1
        let records = stride(from: 0, to: rows.count, by: 2).map { start in
            NativeChatFolderTransaction(messages: Array(rows[start..<(start + 2)]),
                updatedAtMilliseconds: rows[start + 1].createdAtMilliseconds)
        }
        _ = try await NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner).create(
            metadata: metadata, initialRecords: records)
        let library = NativeChatLibraryService(ownerID: fixture.owner, profile: fixture.profile,
            storage: fixture.storage)
        await library.load()
        try await library.hydrateFolderThread(thread.id)
        let suite = "FusionSendFollow-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let models = NativeModelConnectionStore(preferences: Native73SPreferences(),
            vault: Native73SVault(), catalog: Native73SCatalog())
        await models.load()
        let selection = NativeChatModelSelectionStore(defaults: defaults, synchronize: { true })
        selection.load(local: models)
        try selection.initializeLibrary(library)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
            openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
            openBrowser: { _ in false })
        let runtime = Native73SHeldRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.nativeCloseIsProtected = { true }
        workspace.bindChatLibrary(library)
        addTeardownBlock { @MainActor in
            if let drain = workspace.finishNativeClose() { _ = await drain.value }
        }
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        workspace.selectChat(threadID: thread.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        let view = Native73SChatPane(workspace: workspace, paneID: paneID)
            .environment(library).environment(models).environment(selection)
            .environment(codex).environment(claude).defaultAppStorage(defaults)
            .frame(width: 700, height: 560)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 700, height: 560),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Send follow \(UUID())"
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }

        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            host.layoutSubtreeIfNeeded()
        }
        func until(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            while !condition() && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
                host.layoutSubtreeIfNeeded()
            }
            XCTAssertTrue(condition(), "The hosted control did not settle")
        }
        try await until { chat.selectedThreadID == thread.id && chat.folderThreadIsHydrated }
        try await settle()
        let transcript = try XCTUnwrap(descendants(host).compactMap { $0 as? NSScrollView }
            .filter(\.hasVerticalScroller).max {
                $0.contentView.bounds.width * $0.contentView.bounds.height <
                    $1.contentView.bounds.width * $1.contentView.bounds.height
            })
        transcript.scrollerStyle = .legacy
        transcript.autohidesScrollers = false
        try await settle()
        let document = try XCTUnwrap(transcript.documentView)
        XCTAssertGreaterThan(document.frame.height, transcript.contentView.bounds.height + 200,
            "The fixture must have enough saved rows to measure scroll position")
        func nearLatest() -> Bool {
            guard let scroller = transcript.verticalScroller,
                  let document = transcript.documentView else { return false }
            return ChatScrollPositionMetrics.isNearLatest(
                verticalScrollerValue: Double(scroller.floatValue),
                documentHeight: document.frame.height,
                viewportHeight: transcript.contentView.bounds.height)
        }
        func returnButton() throws -> AXUIElement? {
            try sidebarCleanupFindAX(window: window,
                label: "Return to latest chat message", role: kAXButtonRole)
        }
        func pageUpFromLatest() async throws {
            XCTAssertTrue(window.makeFirstResponder(transcript))
            let pageUp = String(UnicodeScalar(0xF72C)!)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: pageUp,
                charactersIgnoringModifiers: pageUp, isARepeat: false, keyCode: 116))
            NSApp.sendEvent(event)
            // Some hosted SwiftUI scroll views leave the AppKit command to
            // their responder chain. Exercise that same command if needed.
            try await settle()
            if nearLatest() { transcript.scrollPageUp(nil) }
            try await until { !nearLatest() && (try? returnButton()) != nil }
            XCTAssertFalse(nearLatest(), "Page Up must visibly move into history")
            XCTAssertNotNil(try returnButton(), "The gesture was not admitted as user scroll intent")
        }
        let bottom = max(0, document.frame.height - transcript.contentView.bounds.height)
        transcript.contentView.scroll(to: NSPoint(x: 0, y: bottom))
        transcript.reflectScrolledClipView(transcript.contentView)
        try await settle()
        XCTAssertTrue(nearLatest(), "Idle measurement must first prove the control reaches latest")
        try await pageUpFromLatest()

        let composer = try XCTUnwrap(descendants(host).compactMap { $0 as? NSTextView }.first { $0.isEditable })
        let marker = try XCTUnwrap(descendants(host).compactMap { $0 as? ChatComposerReturnMonitor.MarkerView }.first)
        workspace.focus(paneID)
        XCTAssertTrue(window.makeFirstResponder(composer))
        let prompt = "New local prompt after earlier-history reading."
        composer.insertText(prompt, replacementRange: NSRange(location: 0, length: (composer.string as NSString).length))
        try await until { chat.draft == prompt }
        XCTAssertTrue(workspace.canSubmitChat(from: paneID))
        let priorRevision = chat.transcriptRevision
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertNil(marker.handle(enter), "Return should use the actual composer Send path")
        try await until {
            chat.transcriptRevision > priorRevision && chat.messages.contains { $0.role == .user && $0.content == prompt }
        }
        try await until { nearLatest() }
        XCTAssertNil(try returnButton(), "A fresh local Send should supersede the earlier scroll-up")
        let observedRequestID = await runtime.waitForRequestID()
        let requestID = try XCTUnwrap(observedRequestID)
        let beforeReplyHeight = document.frame.height
        let reply = Array(repeating: "First synthetic reply.", count: 14).joined(separator: "\n\n")
        await runtime.emitDelta(reply, requestID: requestID)
        try await until { chat.streamingResponse.contains("First synthetic reply.") }
        try await until { document.frame.height > beforeReplyHeight + 80 }
        try await until { nearLatest() }

        try await pageUpFromLatest()
        let pinnedY = transcript.contentView.bounds.origin.y
        await runtime.emitDelta(" Second synthetic reply.", requestID: requestID)
        try await until { chat.streamingResponse.contains("Second synthetic reply.") }
        try await settle()
        XCTAssertFalse(nearLatest(), "A manual scroll after Send must suppress later deltas")
        XCTAssertEqual(transcript.contentView.bounds.origin.y, pinnedY, accuracy: 2)
        XCTAssertNotNil(try returnButton())
        chat.cancel()
    }

    func testSixHostedChatPaneCapturesAtPointOneScale() async throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_73S_CAPTURES"],
              DisposableTestRoot.isCapturePath(path, prefix: "fusion-73s-") else {
            throw XCTSkip("Set FUSION_73S_CAPTURES to a fresh physical fusion-73s-UUID directory")
        }
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let suite = "Fusion73SVisual-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = try ChatTransferFolderFixture()
        defer { fixture.remove() }
        let owner = fixture.owner
        let thread = try interruptedThread()
        var metadata = NativeChatFolderMetadata(ownerID: owner, thread: thread)
        metadata.revision -= 1
        _ = try await NativeChatFolderStore(rootURL: fixture.root, ownerID: owner).create(
            metadata: metadata, initialRecords: [
                .init(messages: thread.messages, executions: thread.executions,
                    responseStates: thread.responseStates,
                    updatedAtMilliseconds: thread.updatedAtMilliseconds)
            ])
        let library = NativeChatLibraryService(ownerID: owner,
            profile: fixture.profile, storage: fixture.storage)
        await library.load()
        try await library.hydrateFolderThread(thread.id)
        let models = NativeModelConnectionStore(preferences: Native73SPreferences(),
            vault: Native73SVault(), catalog: Native73SCatalog())
        await models.load()
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: models)
        try selection.initializeLibrary(library)
        let codex = NativeCodexSubscriptionStore(factory: {
            XCTFail("Hosted composer fixture must not connect an account")
            throw NativeModelConnectionError.notConfigured
        }, openBrowser: { _ in XCTFail("Hosted composer fixture must not open a browser"); return false })
        let claude = NativeClaudeSubscriptionStore(factory: {
            XCTFail("Hosted composer fixture must not connect an account")
            throw NativeModelConnectionError.notConfigured
        }, openBrowser: { _ in XCTFail("Hosted composer fixture must not open a browser"); return false })
        let runtime = Native73SHeldRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.nativeCloseIsProtected = { true }
        workspace.bindChatLibrary(library)
        workspace.requestPreset(.chatCode)
        addTeardownBlock { @MainActor in
            if let drain = workspace.finishNativeClose() { _ = await drain.value }
        }
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        workspace.selectChat(threadID: thread.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        for _ in 0..<100 where !chat.folderThreadIsHydrated {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(chat.folderThreadIsHydrated)

        let size = CGSize(width: 900, height: 620)
        func capture(_ name: String) async throws {
            for scheme: ColorScheme in [.light, .dark] {
                let suffix = scheme == .dark ? "dark" : "light"
                let view = Native73SChatPane(workspace: workspace, paneID: paneID)
                    .environment(library).environment(models).environment(selection)
                    .environment(codex).environment(claude)
                    .defaultAppStorage(defaults)
                    .environment(\.colorScheme, scheme)
                    .frame(width: size.width, height: size.height)
                    .background(Spectrum.surface)
                let host = NSHostingView(rootView: view)
                let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                    styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                window.contentView = host
                window.makeKeyAndOrderFront(nil)
                defer { window.orderOut(nil); window.close() }
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(100))
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let source = try XCTUnwrap(bitmap.cgImage)
                let width = max(Int((CGFloat(source.width) * 0.1).rounded()), 1)
                let height = max(Int((CGFloat(source.height) * 0.1).rounded()), 1)
                let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.interpolationQuality = .high
                context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
                let scaled = try XCTUnwrap(context.makeImage())
                let output = root.appendingPathComponent("composer-\(name)-\(suffix)-0.1.png")
                XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
                let rep = NSBitmapImageRep(cgImage: scaled)
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: output, options: .withoutOverwriting)
                XCTAssertEqual(scaled.width, width)
                XCTAssertEqual(scaled.height, height)
            }
        }

        chat.draft = "Synthetic question still in the composer."
        XCTAssertFalse(chat.canContinueInterruptedResponse)
        XCTAssertTrue(workspace.canSubmitChat(from: paneID))
        try await capture("send")

        chat.draft = ""
        XCTAssertTrue(chat.canContinueInterruptedResponse)
        try await capture("continue")

        chat.draft = "Synthetic held response."
        XCTAssertTrue(chat.send(), chat.errorMessage ?? "Synthetic runtime did not start")
        for _ in 0..<100 where !chat.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(chat.isRunning)
        try await capture("stop")
        chat.cancel()
    }

    private func interruptedThread() throws -> NativeChatThreadRecord {
        let threadID = UUID()
        let user = try NativeChatMessageRecord(role: .user, content: "Synthetic earlier question.",
            createdAt: Date(timeIntervalSince1970: 0.001))
        let execution = try NativeChatExecutionRecord(executionID: "synthetic-interrupted-run",
            userMessageID: user.id, startedAtMilliseconds: 1, completedAtMilliseconds: 3,
            providerKind: "codex", providerID: "synthetic", modelID: "fixture-model",
            status: .interrupted, failureCode: .appRestart)
        let receipt = try NativeChatMutationReceipt(mutationID: .init(sequence: 3),
            kind: .interruptExecution, threadID: threadID, resultingThreadRevision: 3,
            messageID: nil, executionID: execution.executionID,
            payloadDigest: Data(repeating: 7, count: 32), committedGeneration: 3,
            digestSchemaVersion: .currentV4)
        let response = try NativeChatResponseState(executionID: execution.executionID,
            sequence: 2, content: "Synthetic partial response.", isTruncated: false,
            lastMutationReceipt: receipt)
        return try NativeChatThreadRecord(id: threadID, revision: 3,
            title: "Synthetic interrupted response", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 3,
            messages: [user], executions: [execution], responseStates: [response])
    }
}

private struct Native73SChatPane: View {
    let workspace: WorkspaceStore
    let paneID: UUID
    @FocusState private var focus: PaneKeyboardTarget?
    var body: some View {
        ChatPaneView(workspace: workspace, paneID: paneID, keyboardFocus: $focus, localWorker: nil)
    }
}

actor Native73SHeldRuntime: LegacyPreparedTestRuntime {
    private var continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?
    private var activeRequestID: String?
    nonisolated func events(for request: NativeRuntimeGenerateRequest)
        -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.start(requestID: request.requestID, continuation: continuation) }
        }
    }
    private func start(requestID: String, continuation next: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        activeRequestID = requestID
        continuation = next
        next.yield(.accepted)
    }
    func waitForRequestID() async -> String? {
        let deadline = ContinuousClock.now + .seconds(4)
        while activeRequestID == nil && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return activeRequestID
    }
    func emitDelta(_ text: String, requestID: String) {
        guard activeRequestID == requestID else { return }
        continuation?.yield(.delta(text))
    }
    func cancel(requestID: String) {
        guard activeRequestID == requestID else { return }
        continuation?.finish(throwing: NativeRuntimeError.cancelled)
        continuation = nil
        activeRequestID = nil
    }
}

@MainActor private final class Native73SPreferences: NativeModelPreferences {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}

private struct Native73SVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}

private struct Native73SCatalog: NativeModelCatalog {
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] { [] }
}

private struct NarrowPaneCredentials: NativeMCPCredentialVault {
    func load(for server: NativeMCPServer) async throws -> String? { nil }
    func save(_ credential: String?, for server: NativeMCPServer) async throws {}
}
