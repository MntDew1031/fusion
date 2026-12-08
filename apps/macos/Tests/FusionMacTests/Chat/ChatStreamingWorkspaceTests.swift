import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

/// Synthetic hosted workspace coverage; no app bootstrap, account, grant, or network.
@MainActor final class ChatStreamingWorkspaceTests: XCTestCase {
    func testHostedCodeAndTableStreamRetainsDirtyEditorDraftAndStopState() async throws {
        try await exerciseWorkspace(lineEnding: "\n", capturePrefix: "")
    }

    func testHostedCRLFStreamRetainsDirtyEditorDraftAndStopState() async throws {
        try await exerciseWorkspace(lineEnding: "\r\n", capturePrefix: "crlf-")
    }

    private func exerciseWorkspace(lineEnding: String, capturePrefix: String) async throws {
        _ = NSApplication.shared
        let scenes: [(name: String, width: CGFloat, stops: Bool)] = [
            (capturePrefix + "wide-complete", 1512, false), (capturePrefix + "narrow-stop", 900, true)
        ]
        for (name, width, stops) in scenes {
            let owner = LocalProfileID()
            let fixture = try ProjectDirectoryFixture()
            defer { try? fixture.remove() }
            let storage = NativeChatFolderThreadStorage(rootURL: fixture.root, owner: owner)
            let library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner),
                storage: storage, now: { Date() }, uuid: { UUID() })
            await library.load()
            XCTAssertTrue(library.supportsResponseCheckpoints)
            let thread = try await library.createThread()
            let runtime = StreamingWorkspaceRuntime()
            let workspace = WorkspaceStore(makeChatRuntime: { runtime })
            let gates = RecoveryTestGates()
            workspace.projects = ProjectWindowStore(access: RecoveryAccessStub(gates: gates),
                reader: RecoveryReaderStub(label: "streaming", gates: gates), budget: ProjectResourceBudget())
            workspace.nativeCloseIsProtected = { true }
            workspace.bindChatLibrary(library)
            workspace.requestPreset(.chatCode)
            addTeardownBlock { @MainActor in
                if let drain = workspace.finishNativeClose() { _ = await drain.value }
            }
            let chatID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
            let codeID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .code }?.id)
            workspace.selectChat(threadID: thread.id)
            workspace.createNewFile(paneID: codeID)
            let buffer = try XCTUnwrap(workspace.projects?.editors.pane(paneID: codeID)?.selectedBuffer)
            try buffer.session.replaceText("let value = 0\n")
            try buffer.session.replaceText("let value = 1\n")
            XCTAssertTrue(buffer.isModified)

            let suite = "FusionStreamingWorkspace-" + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let models = NativeModelConnectionStore(preferences: StreamingWorkspacePreferences(),
                vault: StreamingWorkspaceVault(), catalog: StreamingWorkspaceCatalog())
            await models.load()
            try await models.save(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1",
                modelID: "Synthetic-coder", customContextLimit: 131_072, apiKeyUpdate: .unchanged)
            let selection = NativeChatModelSelectionStore(defaults: defaults)
            selection.load(local: models)
            try selection.selectProvider(.litellm)
            try selection.initializeLibrary(library)
            let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
            let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
            workspace.bindChatModels(selection, local: models, codex: codex, claude: claude)
            let host = NSHostingView(rootView: WorkspaceCanvasView(workspace: workspace)
                .frame(width: width, height: 700)
                .environment(library).environment(models).environment(selection)
                .environment(codex).environment(claude).environment(NativeConnectionStore())
                .defaultAppStorage(defaults))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 700),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.close() }
            try await settle(host)
            let pane = try XCTUnwrap(descendants(host).compactMap { $0 as? NativePaneScrollView.PaneScrollContainer }.first)
            let chatHost = try XCTUnwrap(pane.paneHost(for: chatID))
            let codeHost = try XCTUnwrap(pane.paneHost(for: codeID))
            let nativeEditor = try XCTUnwrap(descendants(codeHost).compactMap { $0 as? NativeEditorTextView }.first)
            let composer = try XCTUnwrap(descendants(chatHost).compactMap { $0 as? NSTextView }.first { $0.isEditable })
            let chat = try XCTUnwrap(workspace.chatStore(for: chatID))
            chat.draft = "Explain this source"
            try await wait { chat.canSend }
            XCTAssertTrue(chat.send(), chat.errorMessage ?? "Synthetic chat did not start")
            let request = try await runtime.nextRequest()
            XCTAssertEqual(request.provider.kind, .litellm)
            XCTAssertEqual(request.provider.modelId, "Synthetic-coder")
            chat.draft = "Keep this unsent follow-up"
            workspace.selectWorkTab(id: codeID)
            workspace.focus(codeID)
            try await settle(host)
            XCTAssertTrue(window.makeFirstResponder(nativeEditor))

            let code = "```swift\(lineEnding)let value = 1"
            await runtime.emit(.delta(code), id: request.requestID)
            try await wait { chat.streamingResponse == code }
            try await settle(host)
            try capture(host, name: "\(name)-code")
            let scrollCountWithCode = descendants(chatHost).compactMap { $0 as? NSScrollView }.count
            assertRetained(workspace: workspace, pane: pane, chat: chat, buffer: buffer,
                chatID: chatID, codeID: codeID, codeHost: codeHost, nativeEditor: nativeEditor,
                composer: composer, window: window)

            let table = "\(lineEnding)```\(lineEnding)\(lineEnding)| Name | Status |\(lineEnding)| --- | --- |\(lineEnding)| Build | rea"
            await runtime.emit(.delta(table), id: request.requestID)
            let partial = code + table
            try await wait { chat.streamingResponse == partial }
            try await settle(host)
            try capture(host, name: "\(name)-table")
            XCTAssertGreaterThan(descendants(chatHost).compactMap { $0 as? NSScrollView }.count,
                scrollCountWithCode, "A completed table header should mount its native horizontal scroll view")
            assertRetained(workspace: workspace, pane: pane, chat: chat, buffer: buffer,
                chatID: chatID, codeID: codeID, codeHost: codeHost, nativeEditor: nativeEditor,
                composer: composer, window: window)

            if stops {
                chat.cancel()
                try await wait { library.thread(id: thread.id)?.executions.last?.status == .cancelled }
                try await wait { await runtime.cancelledIDs().contains(request.requestID) }
                await chat.drain().value
                try await wait { await library.drain(threadID: thread.id) }
                let drained = await library.drain(threadID: thread.id)
                XCTAssertTrue(drained, "Stop must join the exact runtime and release its run owner")
                XCTAssertNil(library.runtimeCleanupState(threadID: thread.id))
                XCTAssertTrue(library.canStartRun(threadID: thread.id))
                XCTAssertEqual(library.thread(id: thread.id)?.responseStates.last?.content, partial)
                XCTAssertFalse(chat.isRunning)
            } else {
                let final = partial + "dy |\(lineEnding)\(lineEnding)Done"
                await runtime.emit(.delta("dy |\(lineEnding)\(lineEnding)Done"), id: request.requestID)
                try await wait { chat.streamingResponse == final }
                await runtime.emit(.completed(text: final, finishReason: "stop", usage: nil), id: request.requestID)
                try await wait { !chat.isRunning }
                XCTAssertEqual(chat.messages.last?.content, final)
            }
            try await settle(host)
            try capture(host, name: "\(name)-\(stops ? "stopped" : "final")")
            assertRetained(workspace: workspace, pane: pane, chat: chat, buffer: buffer,
                chatID: chatID, codeID: codeID, codeHost: codeHost, nativeEditor: nativeEditor,
                composer: composer, window: window)
            XCTAssertTrue(buffer.session.undo())
            XCTAssertEqual(buffer.document.text, "let value = 0\n")
            if let drain = workspace.finishNativeClose() { _ = await drain.value }
        }
    }

    private func assertRetained(workspace: WorkspaceStore, pane: NativePaneScrollView.PaneScrollContainer,
        chat: NativeChatPaneStore, buffer: EditorBufferStore, chatID: UUID, codeID: UUID,
        codeHost: NSView, nativeEditor: NativeEditorTextView, composer: NSTextView, window: NSWindow) {
        XCTAssertTrue(pane.paneHost(for: codeID) === codeHost)
        XCTAssertTrue(descendants(codeHost).contains { $0 === nativeEditor })
        XCTAssertTrue(window.firstResponder === nativeEditor)
        XCTAssertTrue(buffer.isModified)
        XCTAssertEqual(buffer.document.text, "let value = 1\n")
        XCTAssertEqual(chat.draft, "Keep this unsent follow-up")
        XCTAssertTrue(pane.paneHost(for: chatID).map { descendants($0).contains { $0 === composer } } == true)
        XCTAssertEqual(composer.string, chat.draft)
        XCTAssertTrue(workspace.chatStore(for: chatID) === chat)
    }

    private func wait(_ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func settle<Content: View>(_ host: NSHostingView<Content>) async throws {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
    }

    private func capture<Content: View>(_ host: NSHostingView<Content>, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_STREAMING_WORKSPACE_CAPTURES"] else { return }
        let root = URL(fileURLWithPath: path).standardizedFileURL
        guard DisposableTestRoot.isCapturePath(root.path, prefix: "fusion-streaming-workspace-") else {
            throw XCTSkip("Captures require a dedicated disposable fusion-streaming-workspace directory")
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: root.appendingPathComponent(name + ".png"))
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}

private actor StreamingWorkspaceRuntime: LegacyPreparedTestRuntime {
    private var requests: [NativeRuntimeGenerateRequest] = []
    private var streams: [String: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation] = [:]
    private var cancellations: [String] = []

    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.register(request, continuation: continuation) }
        }
    }
    private func register(_ request: NativeRuntimeGenerateRequest,
        continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        requests.append(request)
        streams[request.requestID] = continuation
        continuation.yield(.accepted)
    }
    func nextRequest() async throws -> NativeRuntimeGenerateRequest {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while requests.isEmpty {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
        return requests[0]
    }
    func emit(_ event: NativeRuntimeEvent, id: String) {
        streams[id]?.yield(event)
        if case .completed = event { streams.removeValue(forKey: id)?.finish() }
    }
    func cancel(requestID: String) {
        cancellations.append(requestID)
        streams.removeValue(forKey: requestID)?.finish(throwing: NativeRuntimeError.cancelled)
    }
    func cancelledIDs() -> [String] { cancellations }
}

@MainActor private final class StreamingWorkspacePreferences: NativeModelPreferences {
    private var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}
private struct StreamingWorkspaceVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}
private struct StreamingWorkspaceCatalog: NativeModelCatalog {
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] { ["Synthetic-coder"] }
}
