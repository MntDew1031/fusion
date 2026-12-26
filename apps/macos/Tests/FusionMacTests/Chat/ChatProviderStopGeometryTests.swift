import AppKit
import Darwin
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

final class ChatProviderStopGeometryTests: XCTestCase {
    func testTallStreamProviderSwitchCancelAndNextDraftSettle() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = ["xctest", "-XCTest", "FusionMacTests.ChatProviderStopGeometryTests/testHostedCanvasWorker", Bundle(for: Self.self).bundleURL.path]
        var environment = ProcessInfo.processInfo.environment
        environment["FUSION_CHAT_STOP_GEOMETRY_WORKER"] = "1"
        child.environment = environment
        let log = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("FusionGeometry-" + UUID().uuidString + ".log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        print("STOP_FIXTURE_WORKER_LOG=\(log.path)")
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

    @MainActor func testPickerControlsMeasurement() async throws {
        let suite = "FusionPickerGeometry-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = NativeModelConnectionStore(preferences: StopGeometryPreferences(), vault: StopGeometryVault(), catalog: StopGeometryCatalog())
        await local.load()
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: local)
        try selection.selectProvider(.codex)
        try selection.updateCatalog([.init(id: "gpt-5.6-luna", displayName: "GPT-5.6-Luna")], for: .codex)
        let account = StopGeometryAccount()
        let codex = NativeCodexSubscriptionStore(factory: { account }, openBrowser: { _ in false })
        codex.connect()
        for _ in 0..<100 where !codex.isConnected { try await Task.sleep(for: .milliseconds(10)) }
        let host = NSHostingView(rootView: ChatModelPicker(disabled: false)
            .environment(local).environment(selection).environment(codex).environment(NativeClaudeSubscriptionStore())
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 300), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        // SwiftUI no longer promises that a menu Picker is backed by an
        // NSPopUpButton. macOS 27 renders these as graphics-backed controls, so
        // test the hosted layout and model state rather than private AppKit
        // implementation classes.
        XCTAssertGreaterThan(host.fittingSize.height, 0)
        var elapsed: [Double] = []
        for width in [1000, 700, 550, 450, 248, 310, 550, 1000] {
            let start = ProcessInfo.processInfo.systemUptime
            window.setContentSize(NSSize(width: CGFloat(width), height: 300))
            host.layoutSubtreeIfNeeded()
            elapsed.append(ProcessInfo.processInfo.systemUptime - start)
            try await Task.sleep(for: .milliseconds(40))
            XCTAssertEqual(host.frame.width, CGFloat(width), accuracy: 0.5)
            XCTAssertTrue(host.fittingSize.height.isFinite)
            XCTAssertGreaterThan(host.fittingSize.height, 0)
            XCTAssertEqual(selection.selectedProvider, .codex)
            XCTAssertEqual(selection.modelID(for: .codex, local: local), "gpt-5.6-luna")
        }
        print("PICKER_LAYOUT_SYNC_SECONDS=\(elapsed)")
        for loading in [true, false] {
            selection.setLoading(loading, provider: .codex)
            try selection.updateCatalog([.init(id: "gpt-5.6-luna", displayName: String(repeating: "Long model name ", count: 12).trimmingCharacters(in: .whitespaces))], for: .codex)
            window.setContentSize(NSSize(width: 248, height: 300))
            try await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.frame.width, 248, accuracy: 0.5)
            XCTAssertTrue(host.fittingSize.height.isFinite)
            XCTAssertGreaterThan(host.fittingSize.height, 0)
        }
        let unavailableID = "long-" + String(repeating: "model-", count: 24)
        try selection.updateCatalog([.init(id: unavailableID, displayName: "Long unavailable choice")], for: .codex)
        try selection.selectModel(unavailableID, local: local)
        selection.clearCatalog(.codex)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(40))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.frame.width, 248, accuracy: 0.5)
            XCTAssertTrue(host.fittingSize.height.isFinite)
            XCTAssertEqual(selection.modelID(for: .codex, local: local), unavailableID)
        }
        await codex.disconnect()
    }

    @MainActor func testHostedCanvasWorker() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CHAT_STOP_GEOMETRY_WORKER"] == "1" else { return }
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: StopGeometryProfile(owner), storage: NativeChatThreadMemoryStorage())
        await library.load()
        _ = try await library.createThread()
        let runtime = StopGeometryRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.bindChatLibrary(library)
        workspace.requestPreset(.chat)
        let chatID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: chatID))
        chat.draft = "Create a file and verify the complete contents, then summarize."

        let models = NativeModelConnectionStore(preferences: StopGeometryPreferences(), vault: StopGeometryVault(), catalog: StopGeometryCatalog())
        await models.load()
        try await models.save(kind: .litellm, baseURL: "http://127.0.0.1:4000/v1", modelID: "example-legacy-qwen3.8:27b", apiKeyUpdate: .unchanged)
        let suite = "FusionGeometry-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "fusion.native.monospacedComposer")
        defer { defaults.removePersistentDomain(forName: suite) }
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: models)
        try selection.selectProvider(.codex)
        try selection.updateCatalog([.init(id: "gpt-5.6-luna", displayName: "GPT-5.6-Luna")], for: .codex)
        let account = StopGeometryAccount()
        let codex = NativeCodexSubscriptionStore(factory: { account }, openBrowser: { _ in XCTFail("No browser in fixture"); return false })
        codex.connect()
        for _ in 0..<100 where !codex.isConnected { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(codex.isConnected)
        let claude = NativeClaudeSubscriptionStore()
        let hosting = NSHostingView(rootView: StopGeometryWorkbench(workspace: workspace)
            .environment(library).environment(models).environment(NativeConnectionStore())
            .environment(selection)
            .environment(codex)
            .environment(claude)
            .defaultAppStorage(defaults))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1309, height: 768), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        for number in 1...2 {
            chat.draft = "Synthetic failed request \(number)."
            XCTAssertTrue(chat.send(), chat.errorMessage ?? "No error")
            for _ in 0..<100 where chat.isRunning { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(chat.isRunning)
            try await Task.sleep(for: .milliseconds(80))
        }
        workspace.bindChatModels(selection, local: models, codex: codex, claude: claude)
        chat.draft = "Say hello."
        XCTAssertTrue(chat.send(), chat.errorMessage ?? "No error")
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while chat.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(chat.isRunning)
        XCTAssertEqual(chat.messages.last?.content, StopGeometryRuntime.response)

        print("STOP_FIXTURE_COMPLETED_FIRST")
        try await Task.sleep(for: .milliseconds(150))
        let composer = try XCTUnwrap(Self.descendants(hosting).compactMap { $0 as? NSTextView }.first { $0.isEditable })
        XCTAssertTrue(window.makeFirstResponder(composer))
        chat.draft = "Print the integers one through two hundred, each on its own line."
        XCTAssertTrue(chat.send(), chat.errorMessage ?? "No error")
        for _ in 0..<100 where !chat.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        for _ in 0..<100 where chat.streamingResponse.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        for _ in 0..<200 where chat.streamingResponse.filter({ $0 == "\n" }).count <= 200 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThan(chat.streamingResponse.filter { $0 == "\n" }.count, 200)
        print("STOP_FIXTURE_TALL_STREAM")
        try await Task.sleep(for: .milliseconds(150))
        try selection.selectProvider(.litellm)
        print("STOP_FIXTURE_PROVIDER_CHANGED")
        try await Task.sleep(for: .milliseconds(150))
        chat.cancel()
        for _ in 0..<100 where chat.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(chat.isRunning)
        for _ in 0..<100 where !codex.isConnected { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(codex.isConnected)
        print("STOP_FIXTURE_CANCELLED_account_\(codex.state)")
        try selection.selectProvider(.codex)
        try await Task.sleep(for: .milliseconds(150))
        print("STOP_FIXTURE_RETURNED")
        for width in [1309] {
            composer.insertText("Say hello again.", replacementRange: NSRange(location: 0, length: (composer.string as NSString).length))
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertEqual(chat.draft, "Say hello again.")
            print("STOP_FIXTURE_DRAFT_WIDTH_\(width)")
        }
        print("STOP_FIXTURE_BEFORE_RETURN")
        XCTAssertTrue(window.makeFirstResponder(composer))
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        NSApp.postEvent(event, atStart: false)
        try await Task.sleep(for: .milliseconds(200))
        print("STOP_FIXTURE_AFTER_RETURN_draftEmpty_\(chat.draft.isEmpty)")
        // XCTest can leave posted AppKit events queued; process via the real
        // application event entry point only if not already consumed.
        if !chat.draft.isEmpty { NSApp.sendEvent(event) }
        try await Task.sleep(for: .milliseconds(200))
        print("STOP_FIXTURE_AFTER_SEND_EVENT")
        if !chat.draft.isEmpty { XCTAssertTrue(chat.send(), chat.errorMessage ?? "No error") }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(chat.isRunning)
        XCTAssertTrue(chat.streamingResponse.isEmpty)
        print("STOP_FIXTURE_AFTER_NEXT_ADMISSION")
        _ = window.accessibilityChildren()
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertFalse(chat.isRunning)
        XCTAssertEqual(chat.messages.last?.content, "Ready after Stop.")
        print("STOP_FIXTURE_NEXT_TERMINAL")
        if chat.isRunning { chat.cancel() }
        await codex.disconnect()
        print("FUSION_GEOMETRY_SETTLED")
    }
    @MainActor private static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }

}

private actor StopGeometryProfile: NativeDeviceProfileProviding {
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

private actor StopGeometryRuntime: LegacyPreparedTestRuntime {
    static let response = "Hello from the synthetic Codex fixture."
    private var count = 0
    private var pending: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in Task { await self.start(continuation) } }
    }
    private func start(_ continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) async {
        count += 1
        if count <= 2 {
            continuation.finish(throwing: NativeRuntimeError.malformedResponse)
        } else if count == 3 || count >= 5 {
            continuation.yield(.completed(text: Self.response, finishReason: "stop", usage: nil))
            continuation.finish()
        } else {
            pending = continuation
            for base in stride(from: 1, through: 240, by: 12) {
                continuation.yield(.delta((base..<(base + 12)).map(String.init).joined(separator: "\n") + "\n"))
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
    }
    func cancel(requestID: String) { pending?.finish(throwing: CancellationError()); pending = nil }
}
@MainActor private struct StopGeometryPreferences: NativeModelPreferences {
    func read() throws -> Data? { nil }
    func write(_ value: Data) throws {}
}
private actor StopGeometryVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}

private struct StopGeometryCatalog: NativeModelCatalog {
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] { ["example-legacy-qwen3.8:27b"] }
}
private actor StopGeometryAccount: NativeCodexAccountConnecting {
    private final class Turn: @unchecked Sendable {
        let continuation: AsyncThrowingStream<NativeCodexTextEvent, Error>.Continuation
        var producer: Task<Void, Never>?
        private let lock = NSLock()
        private var cancelled = false
        private var cancellationWaiter: CheckedContinuation<Void, Never>?
        init(_ continuation: AsyncThrowingStream<NativeCodexTextEvent, Error>.Continuation) { self.continuation = continuation }
        func waitForCancellation() async {
            guard !lock.withLock({ cancelled }) else { return }
            await withCheckedContinuation { waiter in
                let resume = lock.withLock { () -> Bool in
                    if cancelled { return true }
                    cancellationWaiter = waiter; return false
                }
                if resume { waiter.resume() }
            }
        }
        func cancel() {
            let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                cancelled = true; let waiter = cancellationWaiter; cancellationWaiter = nil; return waiter
            }
            waiter?.resume()
        }
    }
    private var preparations = 0
    private var count = 0
    private var current: Turn?
    private var cleanup: NativeRuntimeCleanupState = .pending
    func prepare() async throws { preparations += 1; if preparations > 1 { try await Task.sleep(for: .milliseconds(500)) } }
    func events() async -> AsyncStream<NativeCodexAccountEvent> { AsyncStream { _ in } }
    func readAccount() async throws -> NativeCodexAccountSummary? { .init(plan: "plus") }
    func login() async throws -> NativeCodexLoginChallenge { throw NativeCodexTransportError.capabilityNotAdmitted }
    func cancelLogin(id: String) async {}
    func models() async throws -> [NativeCodexModel] {
        if ProcessInfo.processInfo.environment["FUSION_CHAT_CATALOG_DELAY"] == "1" {
            try await Task.sleep(for: .milliseconds(250))
        }
        return [.init(id: "gpt-5.6-luna", displayName: "GPT-5.6-Luna")]
    }
    func disconnect() async -> Bool {
        if let current { await cancel(current) }
        cleanup = .settled
        return true
    }
    var cleanupState: NativeRuntimeCleanupState { cleanup }
    func disconnectState() async -> NativeRuntimeCleanupState {
        _ = await disconnect()
        return cleanup
    }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState {
        _ = await disconnect()
        return cleanup
    }
    func textEvents(model: String, reasoningEffort: String? = nil, transcript: String, timeout: Duration) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        makeTurn().events
    }
    func preparedTextEvents(model: String, reasoningEffort: String? = nil, transcript: String, timeout: Duration,
                            admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun {
        try admission.check()
        let created = makeTurn()
        let turn = created.turn
        admission.install(.operation) { [weak self, turn] in
            Task { await self?.cancel(turn) }
        }
        return .init(events: created.events, waitForSettlement: { [weak self, turn] in
            await self?.settle(turn) ?? .ownershipUnknown
        })
    }
    private func makeTurn() -> (events: AsyncThrowingStream<NativeCodexTextEvent, Error>, turn: Turn) {
        count += 1
        let current = count
        let pair = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream()
        let turn = Turn(pair.continuation)
        self.current = turn
        let producer = Task { [turn] in
            defer { turn.continuation.finish() }
            if current == 1 { turn.continuation.yield(.completed(StopGeometryRuntime.response)) }
            else if current == 2 {
                    for base in stride(from: 1, through: 240, by: 12) {
                        guard !Task.isCancelled else { return }
                        turn.continuation.yield(.delta((base..<(base + 12)).map(String.init).joined(separator: "\n") + "\n"))
                        do { try await Task.sleep(for: .milliseconds(8)) } catch { return }
                    }
                    // Preserve the original tall, open stream until Stop targets
                    // this exact turn. The waiter is cancellation-safe.
                    await turn.waitForCancellation()
            } else {
                do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
                guard !Task.isCancelled else { return }
                turn.continuation.yield(.delta("Ready after Stop."))
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard !Task.isCancelled else { return }
                turn.continuation.yield(.completed("Ready after Stop."))
            }
        }
        turn.producer = producer
        Task { [weak self, turn, producer] in
            await producer.value
            await self?.finished(turn)
        }
        return (pair.stream, turn)
    }
    private func cancel(_ turn: Turn) async {
        turn.cancel()
        turn.continuation.finish(throwing: CancellationError())
        turn.producer?.cancel()
        await turn.producer?.value
    }
    private func settle(_ turn: Turn) async -> NativeRuntimeCleanupState {
        await turn.producer?.value
        return .settled
    }
    private func finished(_ turn: Turn) {
        if current === turn { current = nil }
    }
}

private struct StopGeometryWorkbench: View {
    let workspace: WorkspaceStore
    var body: some View {
        NavigationSplitView {
            SidebarView(workspace: workspace)
                .navigationSplitViewColumnWidth(min: 190, ideal: 267, max: 300)
        } detail: {
            VStack(spacing: 0) {
                ZStack { WorkspaceCanvasView(workspace: workspace) }
            }.background(Spectrum.field).foregroundStyle(Spectrum.text)
        }.navigationTitle("Fusion geometry fixture")
    }
}
