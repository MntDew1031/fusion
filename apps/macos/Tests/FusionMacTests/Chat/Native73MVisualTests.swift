import AppKit
import ApplicationServices
import FusionCore
import Observation
import SwiftUI
import Vision
import XCTest
@testable import FusionMac

/// Opt-in actual SwiftUI views with synthetic in-memory chats and inert account factories.
/// No Fusion application bootstrap, account files, providers or network are used.
@MainActor final class Native73MVisualTests: XCTestCase {
    func testStopAllProductionRouteIsOnlyInWorkspaceMenu() throws {
        // Commands cannot be mounted in an NSHostingView. Bind the hosted item
        // evidence below to its one production command-menu placement explicitly.
        let macOS = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: macOS.appendingPathComponent("Sources/FusionMac/App/WorkspaceCommands.swift"), encoding: .utf8)
        let workspace = try XCTUnwrap(source.range(of: "CommandMenu(\"Workspace\")"))
        let chat = try XCTUnwrap(source.range(of: "CommandMenu(\"Chat\")"))
        let call = "NativeAgentRunStopMenuItem(coordinator:"
        XCTAssertEqual(source.components(separatedBy: call).count - 1, 1)
        XCTAssertTrue(source[workspace.lowerBound..<chat.lowerBound].contains(call))
        XCTAssertTrue(source[chat.lowerBound...].contains("Button(\"Stop Response\")"),
            "The individual chat stop command remains available")
    }

    func testHostedWorkspaceRootHasNoStopAllRowWhileIdleOrRunning() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let suite = "Fusion73MStopRoot-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data(#"{"version":1,"provider":"codex","models":{}}"#.utf8),
            forKey: NativeChatModelSelectionStore.preferencesKey)
        let owner = LocalProfileID(), root = try disposablePath("stop-root")
        let library = NativeChatLibraryService(ownerID: owner, profile: Visual73MProfile(owner),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        _ = try await library.createThread()
        let workspace = WorkspaceStore(agentApprovalSettings: NativeAgentApprovalSettings(defaults: defaults))
        workspace.bindChatLibrary(library)
        let projects = NativeProjectServices(profileID: owner,
            projectStorage: ProjectGrantStorage(rootURL: root, budget: ProjectResourceBudget()))
        let models = NativeModelConnectionStore(preferences: Visual73MPreferences(),
            vault: Visual73MVault(), catalog: Visual73MCatalog())
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let quit = NativeQuitCoordinator(present: { _, decide in decide(.cancel) })
        let stop = NativeAgentRunStopCoordinator(), activity = Visual73MStopState()
        stop.register(id: UUID(), owner: activity, isActive: { activity.running },
            begin: {}, drain: { true }, end: {})
        let host = NSHostingView(rootView: WorkspaceRootView(workspace: workspace,
            memoryVaults: NativeMemoryGalaxyBookmarks(defaults: defaults))
            .environment(projects).environment(library).environment(models).environment(selection)
            .environment(codex).environment(claude).environment(NativeConnectionStore())
            .environment(NativeDeviceServices(rootURL: root)).environment(quit)
            .environment(\.agentRunStopCoordinator, stop).defaultAppStorage(defaults))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1100, height: 700),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.delegate = nil; window.close() }
        addTeardownBlock { @MainActor in
            if let drain = workspace.finishNativeClose() { _ = await drain.value }
            await workspace.finishClosedWindowCleanup()
        }
        for running in [false, true] {
            activity.running = running
            try await Task.sleep(for: .milliseconds(250))
            host.layoutSubtreeIfNeeded()
            _ = window.accessibilityChildren()
            XCTAssertEqual(workspace.destination, .chat)
            XCTAssertNotNil(try sidebarCleanupFindAX(window: window, label: nil, role: kAXWindowRole),
                "Absence checks require the actual hosted root to be reachable")
            XCTAssertNil(try sidebarCleanupFindAX(window: window, label: "chat.stopAllAgentRuns"))
            XCTAssertNil(try sidebarCleanupFindAX(window: window, label: "Stop all agent runs"))
            XCTAssertNil(try sidebarCleanupFindAX(window: window, label: "Retry stop"))
        }
    }

    func testHostedStopAllMenuActionTracksIdleRunningAndQuittingWithoutCaptures() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let coordinator = NativeAgentRunStopCoordinator(), state = Visual73MStopState()
        coordinator.register(id: UUID(), owner: state, isActive: { state.running },
            begin: { state.running = false }, drain: { true }, end: {})
        let host = NSHostingView(rootView: Visual73MStopMenu(coordinator: coordinator, state: state))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 360, height: 100),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Stop All menu admission \(UUID())"
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }
        for (running, quitting, enabled) in [(false, false, false), (true, false, true),
                                              (true, true, false), (false, false, false)] {
            state.running = running; state.quitting = quitting
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            _ = window.accessibilityChildren()
            let action = try XCTUnwrap(sidebarCleanupFindAX(window: window,
                label: "Stop All Agent Runs", role: kAXButtonRole))
            var observed: CFTypeRef?
            XCTAssertEqual(AXUIElementCopyAttributeValue(action, kAXEnabledAttribute as CFString, &observed), .success)
            XCTAssertEqual(observed as? Bool, enabled)
            var identifier: CFTypeRef?
            XCTAssertEqual(AXUIElementCopyAttributeValue(action, kAXIdentifierAttribute as CFString, &identifier), .success)
            XCTAssertEqual(identifier as? String, "workspace.stopAllAgentRuns")
            XCTAssertNotEqual(identifier as? String, "chat.stopAllAgentRuns")
        }
    }

    func testHostedReplyShowsVerifiedRenameAndTrashBelowTheAnswer() async throws {
        _ = NSApplication.shared
        let fixture = try DisposableTestRoot()
        let owner = LocalProfileID()
        let reply = "I finished the requested project changes."
        let user = try NativeChatMessageRecord(id: UUID(), role: .user,
            content: "Please make the three reviewed file changes.", createdAtMilliseconds: 1)
        let assistant = try NativeChatMessageRecord(id: UUID(), role: .assistant,
            content: reply, createdAtMilliseconds: 3)
        let execution = try NativeChatExecutionRecord(executionID: "synthetic-reply-receipts",
            userMessageID: user.id, assistantMessageID: assistant.id, startedAtMilliseconds: 1,
            completedAtMilliseconds: 3, providerKind: "litellm", providerID: "synthetic",
            modelID: "fixture-model", status: .complete, finishReason: "stop")
        let records = try verifiedFileReceipts(executionID: execution.executionID)
        let thread = try NativeChatThreadRecord(id: UUID(), revision: 1, title: "Reviewed file changes",
            titleIsUserDefined: true, createdAtMilliseconds: 1, updatedAtMilliseconds: 3,
            messages: [user, assistant], executions: [execution], toolHistory: .init(records: records))
        let folder = NativeChatFolderStore(rootURL: fixture.url, ownerID: owner)
        _ = try await folder.create(metadata: .init(ownerID: owner, thread: thread),
            initialRecords: [.init(messages: thread.messages, executions: thread.executions,
                toolRecords: records, updatedAtMilliseconds: 3)])
        let library = NativeChatLibraryService(ownerID: owner, profile: Visual73MProfile(owner),
            storage: NativeChatFolderThreadStorage(rootURL: fixture.url, owner: owner))
        await library.load()

        let suite = "Fusion531ReplyVisual-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = WorkspaceStore(makeChatRuntime: { Visual73MRuntime() },
            agentApprovalSettings: NativeAgentApprovalSettings(defaults: defaults))
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: thread.id)
        addTeardownBlock { @MainActor in
            if let drain = workspace.finishNativeClose() { _ = await drain.value }
            await workspace.finishClosedWindowCleanup()
            try fixture.remove()
        }
        let paneID = workspace.layout.focusedPaneID
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        let deadline = ContinuousClock.now + .seconds(5)
        while chat.transcriptItems.count < 3, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThanOrEqual(chat.transcriptItems.count, 3, "Saved reply and its tool history loaded")

        let local = NativeModelConnectionStore(preferences: Visual73MPreferences(),
            vault: Visual73MVault(), catalog: Visual73MCatalog())
        await local.load()
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: local)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let view = Visual73MChatPane(workspace: workspace, paneID: paneID)
            .environment(library).environment(local).environment(selection).environment(codex).environment(claude)
            .defaultAppStorage(defaults).environment(\.colorScheme, .light).environment(\.fusionMotionDisabled, true)
            .frame(width: 950, height: 700).background(Spectrum.surface)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 950, height: 700),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil); window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        if let path = ProcessInfo.processInfo.environment["FUSION_531_REPLY_CAPTURES"] {
            guard DisposableTestRoot.isCapturePath(path, prefix: "fusion-531-reply-") else {
                return XCTFail("Capture destination must be a dedicated disposable reply fixture")
            }
            let image = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try image.write(to: URL(fileURLWithPath: path).appendingPathComponent("verified-file-results.png"),
                options: .withoutOverwriting)
        }

        let recognition = VNRecognizeTextRequest()
        recognition.recognitionLevel = .accurate
        recognition.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage)).perform([recognition])
        let lines = (recognition.results ?? []).compactMap { observation in
            observation.topCandidates(1).first.map { (text: $0.string, box: observation.boundingBox) }
        }
        func compact(_ text: String) -> String { text.lowercased().filter { !$0.isWhitespace } }
        let details = lines.map { $0.text }.joined(separator: " | ")
        let expected = [reply, "new.txt created", "from.txt renamed to to.txt", "original.txt moved to Trash"]
        let boxes = try expected.map { text in
            try XCTUnwrap(lines.first { compact($0.text).contains(compact(text)) }?.box,
                "Expected the hosted pane to render '\(text)'. Visible lines: \(details)")
        }
        for (above, below) in zip(boxes, boxes.dropFirst()) {
            XCTAssertGreaterThan(above.midY, below.midY, "The verified file lines must appear below the answer in review order")
        }
    }

    private func verifiedFileReceipts(executionID: String) throws -> [NativeChatToolRecord] {
        let recovery = ".fusion-agent-recovery-00000000-0000-0000-0000-000000000000"
        let emptyDigest = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        let actions: [(String, NativeWorkspaceToolArguments, [String: Any])] = [
            ("createFile", .init(path: "new.txt", text: ""), [
                "path": "new.txt", "byteCount": 0, "sha256": emptyDigest,
                "recoveryPath": recovery, "status": "written-and-verified",
            ]),
            ("movePath", .init(path: "from.txt", destination: "to.txt"), [
                "operation": "moveFile", "path": "from.txt", "destination": "to.txt", "byteCount": 0,
                "sha256": emptyDigest, "recoveryPath": recovery, "status": "verified",
                "identity": ["device": "1", "inode": "2", "kind": "file", "mode": 0o100644, "owner": 501, "group": 20],
            ]),
            ("trashPath", .init(path: "original.txt"), [
                "operation": "trashPath", "path": "original.txt", "fileCount": 1, "directoryCount": 0,
                "byteCount": 0, "recoveryPath": recovery, "status": "verified",
            ]),
        ]
        return try actions.enumerated().map { index, action in
            let (tool, arguments, receipt) = action
            let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: UUID().uuidString.lowercased(),
                toolName: tool, arguments: arguments)
            let output = String(decoding: try JSONSerialization.data(withJSONObject: receipt), as: UTF8.self)
            let outcome = try NativeChatToolHistoryCapture.validatedOutcome(call: call,
                result: .init(success: true, output: output), commandExecuted: false, observedAtMilliseconds: 2)
            return try NativeChatToolRecord(executionID: executionID, callID: call.callID, sequence: index + 1,
                toolName: tool, relativePath: arguments.path, requestedAtMilliseconds: 1, outcome: outcome, delivery: .delivered)
        }
    }

    func testSyntheticLightAndDarkComponents() async throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_73M_CAPTURES"],
              DisposableTestRoot.isCapturePath(path, prefix: "fusion-73m-") else {
            throw XCTSkip("Set FUSION_73M_CAPTURES to a dedicated disposable capture directory")
        }
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: path)
        let suite = "Fusion73MVisual-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: Visual73MProfile(owner),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        _ = try await library.rename(threadID: thread.id, expectedRevision: thread.revision, title: "Synthetic release review")
        let workspace = WorkspaceStore(makeChatRuntime: { Visual73MRuntime() })
        workspace.nativeCloseIsProtected = { true }
        workspace.bindChatLibrary(library)
        workspace.requestPreset(.chatCode)
        addTeardownBlock { @MainActor in
            if let drain = workspace.finishNativeClose() { _ = await drain.value }
        }
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        workspace.selectChat(threadID: thread.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.draft = "Synthetic visual fixture: summarize the supplied text."
        XCTAssertTrue(chat.send(), chat.errorMessage ?? "Synthetic runtime did not start")
        for _ in 0..<100 where chat.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(chat.isRunning)

        let local = NativeModelConnectionStore(preferences: Visual73MPreferences(),
            vault: Visual73MVault(), catalog: Visual73MCatalog())
        await local.load()
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: local)
        try selection.initializeLibrary(library)
        try selection.selectProvider(.codex, for: .init(ownerID: owner, threadID: thread.id))
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })

        let copied = try NativeComposerAttachment.admittingProjectText(name: "release-notes.md",
            bytes: Data("# Synthetic release note\nExplain these copied lines; no file tools are granted.\n".utf8), existing: [])
        let imageURL = root.appendingPathComponent("synthetic-diagram.png")
        // A valid tiny fixture image, created without reading any user file.
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        for x in 0..<8 { for y in 0..<8 { image.setColor(.systemBlue, atX: x, y: y) } }
        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: imageURL)
        let withImage = try NativeComposerAttachment.admittingPickerSelection([imageURL], existing: copied)
        chat.draft = "Review this copied context."

        let usageRoot = root.appendingPathComponent("synthetic-usage", isDirectory: true)
        let usage = NativeModelUsageStore(rootURL: usageRoot, ownerID: owner)
        await usage.load()
        try await usage.setPolicy(.init(requestLimit: 100, inputTokenLimit: 10_000,
            dailyRequestLimit: 10, dailyInputTokenLimit: 1_000))
        let reservation = try usage.reserve(modelID: "synthetic-reported-model", route: "openrouter", estimatedInputTokens: 850)
        await usage.settle(reservation, reportedInputTokens: 850, reportedOutputTokens: 25,
            reportedTotalTokens: 875, reportedCostMicros: 1_234)
        library.modelUsage = usage

        let automatic = NativeChatModelOption(id: "openrouter/auto", displayName: "Provider auto route")
        let manual = NativeChatModelOption(id: "synthetic/manual-model", displayName: "Synthetic manual model")
        let models = [automatic, manual]
        let presentation = ChatModelChooserPresentation(provider: .openrouter,
            connection: .init(kind: .openrouter, baseURL: "https://openrouter.ai/api/v1", modelID: automatic.id),
            chosen: automatic.id, catalog: models, loading: false, error: nil,
            connected: true, credentialPending: false, credentialFailed: false)
        let panel = ChatModelChooserPanel(provider: .constant(.openrouter),
            destinations: [.openrouter: presentation.destination], chosen: automatic.id, models: models,
            catalogIDs: Set(models.map(\.wireID)), presentation: presentation,
            canChoose: true, canRefresh: true, choose: { _ in }, refresh: {}, settings: {})
        let policy = try NativeChatContextBudgetPolicy.resolve(nil, purpose: .conversation)
        let preview = NativeComposerContextPreview(prompt: chat.draft, attachments: copied,
            history: .init([.init(role: .user, content: "Synthetic earlier context.")]), policy: policy)
        let compact = NativeComposerContextPreview(prompt: chat.draft, attachments: copied,
            history: .init([], requiresPreparation: true), policy: policy)

        for scheme: ColorScheme in [.light, .dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            try await capture(panel, name: "automatic-picker-" + suffix, size: .init(width: 380, height: 560),
                scheme: scheme, root: root, defaults: defaults)
            try await capture(VStack(alignment: .leading, spacing: 22) {
                Text("Synthetic composer context states").font(.headline)
                NativeComposerContextPreviewRow(preview: preview, compact: nil)
                NativeComposerContextPreviewRow(preview: compact, compact: {})
                NativeModelLimitNotice(chat: chat, estimatedInputTokens: 200)
            }.padding(20), name: "context-and-usage-warning-" + suffix,
                size: .init(width: 780, height: 380), scheme: scheme, root: root, defaults: defaults)
            chat.replaceComposerAttachments(copied, generation: chat.selectionGeneration)
            try await capture(NativeComposerContextInspector(chat: chat, preview: preview).padding(20),
                name: "selected-context-inspector-" + suffix, size: .init(width: 520, height: 420),
                scheme: scheme, root: root, defaults: defaults)
            try await capture(NativeUsageSettingsView(store: usage), name: "usage-settings-" + suffix,
                size: .init(width: 800, height: 920), scheme: scheme, root: root, defaults: defaults)
            try await capture(NativeAgentRunHistoryView(library: library, defaults: defaults), name: "execution-history-" + suffix,
                size: .init(width: 1_000, height: 620), scheme: scheme, root: root, defaults: defaults)
            for provider in [NativeLocalProviderKind.codex, .claude] {
                try selection.selectProvider(provider, for: .init(ownerID: owner, threadID: thread.id))
                for (label, attachments) in [("text", copied), ("blocked-image", withImage)] {
                    chat.replaceComposerAttachments(attachments, generation: chat.selectionGeneration)
                    let pane = Visual73MChatPane(workspace: workspace, paneID: paneID)
                        .environment(library).environment(local).environment(selection)
                        .environment(codex).environment(claude)
                    try await capture(pane, name: "subscription-composer-\(provider.rawValue)-\(label)-\(suffix)",
                        size: .init(width: 900, height: 680), scheme: scheme, root: root, defaults: defaults)
                }
            }
        }
        await usage.flush()
    }

    private func capture<V: View>(_ view: V, name: String, size: CGSize, scheme: ColorScheme,
                                  root: URL, defaults: UserDefaults) async throws {
        let host = NSHostingView(rootView: view.defaultAppStorage(defaults).environment(\.colorScheme, scheme)
            .frame(width: size.width, height: size.height).background(Spectrum.surface))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "73M synthetic component evidence — " + name
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }
        try await Task.sleep(for: .milliseconds(250))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.bounds.size, size)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: max(1, Int(size.width * 0.1)), pixelsHigh: max(1, Int(size.height * 0.1)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let target = root.appendingPathComponent(name + ".png")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path), "Use a fresh evidence directory")
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: target, options: .withoutOverwriting)
    }
}

@MainActor @Observable private final class Visual73MStopState {
    var running = false
    var quitting = false
}

private struct Visual73MStopMenu: View {
    let coordinator: NativeAgentRunStopCoordinator
    let state: Visual73MStopState
    var body: some View {
        NativeAgentRunStopMenuItem(coordinator: coordinator, isQuitting: state.quitting)
    }
}

private struct Visual73MChatPane: View {
    let workspace: WorkspaceStore
    let paneID: UUID
    @FocusState private var focus: PaneKeyboardTarget?
    var body: some View { ChatPaneView(workspace: workspace, paneID: paneID, keyboardFocus: $focus, localWorker: nil) }
}

private actor Visual73MProfile: NativeDeviceProfileProviding {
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
private actor Visual73MRuntime: LegacyPreparedTestRuntime {
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { stream in
            stream.yield(.completed(text: "Synthetic response: these are copied file contents, with no additional tool access.", finishReason: "stop", usage: nil))
            stream.finish()
        }
    }
    func cancel(requestID: String) {}
}
@MainActor private final class Visual73MPreferences: NativeModelPreferences {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}
private struct Visual73MVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}
private struct Visual73MCatalog: NativeModelCatalog {
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] { [] }
}
