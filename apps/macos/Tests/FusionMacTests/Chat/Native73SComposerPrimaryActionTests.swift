import AppKit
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

private actor Native73SHeldRuntime: LegacyPreparedTestRuntime {
    private var continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?
    nonisolated func events(for request: NativeRuntimeGenerateRequest)
        -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.start(continuation) }
        }
    }
    private func start(_ next: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        continuation = next
        next.yield(.accepted)
    }
    func cancel(requestID: String) {
        continuation?.finish(throwing: NativeRuntimeError.cancelled)
        continuation = nil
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
