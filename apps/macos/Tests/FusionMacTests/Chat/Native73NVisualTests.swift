import AppKit
import FusionCore
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import FusionMac

/// Hosted UI evidence uses a disposable vault and metadata ledger. The
/// subscription fakes supply only saved status and a catalog. No model runs.
@MainActor final class Native73NVisualTests: XCTestCase {
    func testSubscriptionAttachmentsAndSideChatHistoryInLightAndDark() async throws {
        let captureRoot = try ProcessInfo.processInfo.environment["FUSION_73N_CAPTURES"].map { path in
            try XCTUnwrap(DisposableTestRoot.isCapturePath(path, prefix: "fusion-73n-")
                ? URL(fileURLWithPath: path, isDirectory: true) : nil,
                "Use a dedicated physical fusion-73n UUID directory for capture output")
        }
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        _ = NSApplication.shared
        let scratch = try disposablePath("visual-73n")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        let suite = "Fusion73NVisual-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let owner = LocalProfileID()
        let access = NativeMemoryVaultAccess(bookmarks: NativeMemoryGalaxyBookmarks(defaults: defaults))
        let vaultURL = scratch.appendingPathComponent("synthetic-vault", isDirectory: true)
        try FileManager.default.createDirectory(at: vaultURL, withIntermediateDirectories: false)
        try await access.choose(vaultURL, profile: owner)
        let selectedVault = try XCTUnwrap(access.grant(owner))
        let vault = try await access.vault(owner, matching: selectedVault)
        try await vault.ensureScopes()
        let note = try await vault.save("shared/Release checklist.md", text: "# Synthetic release checklist\nReview the example diagram.", expectedHash: nil)

        let picture = scratch.appendingPathComponent("Release diagram.png")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 24, pixelsHigh: 24,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for x in 0..<24 {
            for y in 0..<24 {
                bitmap.setColor((x + y) % 8 < 4 ? .systemBlue : .white, atX: x, y: y)
            }
        }
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: picture, options: .withoutOverwriting)
        let image = try NativeComposerAttachment.admittingPickerSelection([picture])
        let attachments = try NativeComposerAttachment.admittingMemoryNote(note, ownerID: owner,
            vaultID: selectedVault.id, existing: image)

        let library = NativeChatLibraryService(ownerID: owner, profile: Visual73NProfile(owner),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        _ = try await library.rename(threadID: thread.id, expectedRevision: thread.revision, title: "Synthetic attachment review")

        let history = NativeAgentRunHistoryLedger(rootURL: scratch, ownerID: owner)
        try await history.load()
        library.agentRunHistory = history
        let local = try await history.beginSideChat(requestID: UUID().uuidString.lowercased(),
            provider: .init(kind: .ollama, providerId: "ollama", modelId: "synthetic-local-model",
                baseUrl: "http://127.0.0.1:11434"))
        try await history.finishSideChat(local, status: .complete,
            usage: NativeRuntimeTokenUsage(inputTokens: 20, outputTokens: 6, totalTokens: 26))
        let remote = try await history.beginSideChat(requestID: UUID().uuidString.lowercased(),
            provider: .init(kind: .openrouter, providerId: "openrouter", modelId: "synthetic-remote-model",
                baseUrl: "https://openrouter.ai/api/v1"))
        try await history.finishSideChat(remote, status: .cancelled, usage: nil)
        let rows = try await library.executionHistory()
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy(\.isSideChat))
        XCTAssertEqual(Set(rows.map(\.route.rawValue)), ["local", "remote"])

        let models = NativeModelConnectionStore(preferences: Visual73NPreferences(),
            vault: Visual73NNoCredentialVault(), catalog: Visual73NNoCatalog())
        await models.load()
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: models)
        try selection.initializeLibrary(library)
        let codex = NativeCodexSubscriptionStore(factory: { Visual73NCodexAccount() }, openBrowser: { _ in
            XCTFail("Hosted fixture must not open a sign-in page"); return false
        })
        let claude = NativeClaudeSubscriptionStore(factory: { Visual73NClaudeAccount() }, openBrowser: { _ in
            XCTFail("Hosted fixture must not open a sign-in page"); return false
        })
        addTeardownBlock { @MainActor in
            await codex.disconnect()
            await claude.disconnect()
        }
        codex.reconnectSavedAccount()
        claude.reconnectSavedAccount()
        for _ in 0..<200 {
            if codex.hasLoadedModels && claude.hasLoadedModels { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let codexModel = try XCTUnwrap(codex.models.first)
        let claudeModel = try XCTUnwrap(claude.models.first)
        let workspace = WorkspaceStore(makeChatRuntime: { Visual73NNoRuntime() },
            chatApprovalPreferences: NativeChatApprovalPreferences(defaults: defaults),
            composerMemoryVaultAccess: access)
        workspace.nativeCloseIsProtected = { true }
        workspace.bindChatLibrary(library)
        workspace.bindChatModels(selection, local: models, codex: codex, claude: claude)
        workspace.requestPreset(.chatCode)
        addTeardownBlock { @MainActor in
            if let drain = workspace.finishNativeClose() { _ = await drain.value }
        }
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        workspace.selectChat(threadID: thread.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.draft = "Review the selected diagram and checklist."
        chat.replaceComposerAttachments(attachments, generation: chat.selectionGeneration)
        let ownedChoice = NativeChatModelSelectionKey(ownerID: owner, threadID: thread.id)

        func captureComposer(provider: NativeLocalProviderKind, state: String, notice expectedNotice: String? = nil) async throws {
            try selection.selectProvider(provider, for: ownedChoice)
            let model = provider == .codex
                ? NativeChatModelOption(id: codexModel.id, displayName: codexModel.displayName,
                                        supportsVision: codexModel.supportsImageInput)
                : NativeChatModelOption(id: claudeModel.id, displayName: claudeModel.displayName,
                                        supportsVision: claudeModel.supportsImageInput)
            try selection.updateCatalog([model], for: provider, persistObservation: false)
            try selection.selectModel(model.id, local: models, chat: ownedChoice)
            XCTAssertEqual(workspace.subscriptionAttachmentNotice(paneID: paneID, chat: chat), expectedNotice)
            for scheme: ColorScheme in [.light, .dark] {
                let suffix = scheme == .dark ? "dark" : "light"
                let name = provider.rawValue + "-" + state + "-" + suffix
                let toolDefinitions = workspace.composerToolDefinitions(paneID: paneID, provider: provider)
                XCTAssertEqual(toolDefinitions, .serializedBytes(0))
                let preview = NativeComposerContextPreview(prompt: chat.draft,
                    attachments: chat.composerAttachments, history: .init([]), policy: nil,
                    toolDefinitions: toolDefinitions)
                let view = HStack(alignment: .top, spacing: 0) {
                    Visual73NChatPane(workspace: workspace, paneID: paneID)
                        .environment(library).environment(models).environment(selection)
                        .environment(codex).environment(claude)
                        .frame(width: 760)
                    Divider()
                    NativeComposerContextInspector(chat: chat, preview: preview)
                        .padding(22).frame(width: 330, alignment: .topLeading)
                }
                try await capture(view, name: name, size: .init(width: 1091, height: 600),
                    scheme: scheme, output: captureRoot, defaults: defaults)
            }
        }

        for provider in [NativeLocalProviderKind.codex, .claude] {
            try await captureComposer(provider: provider, state: "attachments")
        }
        let animation = scratch.appendingPathComponent("Animated diagram.gif")
        let gif = try XCTUnwrap(CGImageDestinationCreateWithURL(animation as CFURL, UTType.gif.identifier as CFString, 2, nil))
        let frameTiming = [kCGImagePropertyGIFDictionary as String: [kCGImagePropertyGIFDelayTime as String: 0.2]] as CFDictionary
        CGImageDestinationAddImage(gif, try XCTUnwrap(bitmap.cgImage), frameTiming)
        bitmap.setColor(.black, atX: 1, y: 1)
        CGImageDestinationAddImage(gif, try XCTUnwrap(bitmap.cgImage), frameTiming)
        XCTAssertTrue(CGImageDestinationFinalize(gif))
        let animated = try NativeComposerAttachment.admittingPickerSelection([animation], existing: attachments)
        chat.replaceComposerAttachments(animated, generation: chat.selectionGeneration)
        try await captureComposer(provider: .codex, state: "animated-gif-refusal",
            notice: "Codex only accepts still GIF images. Choose a PNG, JPEG, WebP or a still GIF.")
        chat.replaceComposerAttachments(attachments, generation: chat.selectionGeneration)

        access.bookmarks.forget(owner)
        XCTAssertNil(access.grant(owner))
        for provider in [NativeLocalProviderKind.codex, .claude] {
            XCTAssertEqual(chat.subscriptionAttachmentNotice(for: provider, supportsVision: true),
                NativeComposerAttachment.SendError.staleVault.localizedDescription)
        }
        chat.replaceComposerAttachments(image, generation: chat.selectionGeneration)
        XCTAssertEqual(chat.composerAttachments.map(\.name), ["Release diagram.png"])
        XCTAssertNil(workspace.subscriptionAttachmentNotice(paneID: paneID, chat: chat))
        for scheme: ColorScheme in [.light, .dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            try await capture(NativeAgentRunHistoryView(library: library, defaults: defaults),
                name: "side-chat-history-" + suffix, size: .init(width: 980, height: 590),
                scheme: scheme, output: captureRoot, defaults: defaults)
        }
    }

    private func capture<V: View>(_ view: V, name: String, size: CGSize, scheme: ColorScheme,
                                  output: URL?, defaults: UserDefaults) async throws {
        let host = NSHostingView(rootView: view.defaultAppStorage(defaults).environment(\.colorScheme, scheme)
            .frame(width: size.width, height: size.height).background(Spectrum.surface))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "73N synthetic evidence — " + name
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }
        try await Task.sleep(for: .milliseconds(250))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.bounds.size, size)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        if let output {
            try png.write(to: output.appendingPathComponent(name + ".png"), options: .withoutOverwriting)
        }
    }
}

private struct Visual73NChatPane: View {
    let workspace: WorkspaceStore
    let paneID: UUID
    @FocusState private var focus: PaneKeyboardTarget?
    var body: some View { ChatPaneView(workspace: workspace, paneID: paneID, keyboardFocus: $focus, localWorker: nil) }
}

private actor Visual73NProfile: NativeDeviceProfileProviding {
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

private actor Visual73NNoRuntime: LegacyPreparedTestRuntime {
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        XCTFail("Hosted screenshots must never invoke a model")
        return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.cancelled) }
    }
    func cancel(requestID: String) {}
}

@MainActor private final class Visual73NPreferences: NativeModelPreferences {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}
private struct Visual73NNoCredentialVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}
private struct Visual73NNoCatalog: NativeModelCatalog {
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] { [] }
}

private actor Visual73NCodexAccount: NativeCodexAccountConnecting {
    private let accountEvents = AsyncStream<NativeCodexAccountEvent>.makeStream()
    func prepare() async throws {}
    func events() async -> AsyncStream<NativeCodexAccountEvent> { accountEvents.stream }
    func readAccount() async throws -> NativeCodexAccountSummary? { .init(plan: nil) }
    func login() async throws -> NativeCodexLoginChallenge {
        XCTFail("Hosted fixture must not start a sign-in"); throw NativeRuntimeError.unsafeCapabilities
    }
    func cancelLogin(id: String) async {}
    func models() async throws -> [NativeCodexModel] {
        [.init(id: "synthetic-codex-model", displayName: "Synthetic Codex", supportsImageInput: true)]
    }
    func disconnect() async -> Bool { accountEvents.continuation.finish(); return true }
    func disconnectState() async -> NativeRuntimeCleanupState { _ = await disconnect(); return .settled }
}

private struct Visual73NClaudeAccount: NativeClaudeAccountConnecting {
    func readAccount() async throws -> NativeClaudeAccountSummary? { .init(authMethod: "claude.ai", subscriptionType: nil) }
    func models() async throws -> [NativeClaudeModel] { [.init(id: "sonnet", displayName: "Synthetic Claude Sonnet")] }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws {
        XCTFail("Hosted fixture must not start a sign-in"); throw NativeRuntimeError.unsafeCapabilities
    }
    func submitAuthorizationCode(_ value: String, loginID: UUID) async throws { throw NativeRuntimeError.unsafeCapabilities }
    func disconnect() async -> Bool { true }
    func disconnectState() async -> NativeRuntimeCleanupState { .settled }
}
