import AppKit
import FusionCore
import QuartzCore
import SwiftUI
import WebKit
import XCTest
@testable import FusionMac

@MainActor
final class ChatStreamingBenchmarkTests: XCTestCase {
    func testHostedMixedReplay() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_STREAM_BENCHMARK"] == "1" else {
            throw XCTSkip("Opt-in, one-minute hosted timing replay")
        }
        let fixture = try await Fixture()
        defer { fixture.close() }
        let chat = fixture.chat
        chat.draft = "Synthetic streaming benchmark."
        XCTAssertTrue(chat.send(), chat.errorMessage ?? "Could not start fixture")
        let clock = ContinuousClock()
        let started = clock.now
        var samples: [Double] = []
        var growth: [Int] = []
        for sample in 0..<80 {
            try await clock.sleep(until: started.advanced(by: .milliseconds(9_000 + sample * 575)))
            XCTAssertTrue(chat.isRunning)
            growth.append(chat.streamingResponse.count)
            let composer = fixture.composer
            XCTAssertTrue(fixture.window.makeFirstResponder(composer))
            let expected = composer.string + "x"
            composer.setSelectedRange(NSRange(location: (composer.string as NSString).length, length: 0))
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: fixture.window.windowNumber, context: nil, characters: "x",
                charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
            let sent = CACurrentMediaTime()
            let committed = await withCheckedContinuation { (continuation: CheckedContinuation<CFTimeInterval, Never>) in
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                CATransaction.setCompletionBlock { continuation.resume(returning: CACurrentMediaTime()) }
                fixture.window.sendEvent(event)
                CATransaction.commit()
            }
            XCTAssertEqual(composer.string, expected, "Key must reach the actual chat composer")
            XCTAssertEqual(chat.draft, expected, "Key must update the actual chat draft")
            samples.append((committed - sent) * 1_000)
            if sample.isMultiple(of: 4) {
                let view = fixture.editor
                view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
                view.insertText("// fixture\n", replacementRange: view.selectedRange())
                _ = try await fixture.browser.webView.evaluateJavaScript("window.scrollBy(0, 57)")
            }
        }
        XCTAssertGreaterThan(growth.last ?? 0, (growth.first ?? 0) + 4_000)
        let deadline = started.advanced(by: .seconds(66))
        while chat.isRunning && clock.now < deadline { try await clock.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(chat.isRunning)
        XCTAssertEqual(chat.messages.last?.content, ReplayRuntime.reply)
        let sorted = samples.sorted()
        let percentiles = [0.50, 0.95, 0.99].map { sorted[Int(ceil($0 * Double(sorted.count))) - 1] }
        print("FUSION_STREAM_BENCHMARK_COMMIT_MS=\(percentiles) SAMPLES=\(samples) GROWTH=\(growth)")
    }

    func testAnAppliedStreamBatchDoesNotReevaluateOtherChatContent() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let chat = fixture.chat
        chat.draft = "Synthetic stream isolation."
        XCTAssertTrue(chat.send(), chat.errorMessage ?? "Could not start fixture")
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while chat.displayedStreamingResponse.count < 50 && clock.now < deadline {
            try await clock.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(chat.displayedStreamingResponse.count, 50)
        var bodies: [String: Int] = [:]
        ChatStreamingPerformance.bodyEvaluated = { bodies[$0, default: 0] += 1 }
        defer { ChatStreamingPerformance.bodyEvaluated = nil }
        let first = chat.displayedStreamingResponse.count
        try await clock.sleep(for: .milliseconds(450))
        XCTAssertGreaterThan(chat.displayedStreamingResponse.count, first + 20)
        XCTAssertGreaterThan(bodies["streaming", default: 0], 0)
        for part in ["pane", "header", "transcript", "composer", "finished"] {
            XCTAssertEqual(bodies[part, default: 0], 0, "\(part) evaluated during a text-only update")
        }
        print("FUSION_STREAM_BODY_EVALUATIONS=\(bodies)")
        chat.cancel()
    }

    private final class Fixture {
        let workspace: WorkspaceStore
        let browser: LocalPreviewSession
        let chat: NativeChatPaneStore
        let window: NSWindow
        let composer: NSTextView
        let editor: NativeEditorTextView
        let defaults: UserDefaults
        let defaultsName: String

        @MainActor init() async throws {
            let owner = LocalProfileID()
            let library = NativeChatLibraryService(ownerID: owner, profile: ReplayProfile(owner),
                storage: NativeChatThreadMemoryStorage())
            await library.load()
            _ = try await library.createThread()
            let runtime = ReplayRuntime()
            let workspace = WorkspaceStore(makeChatRuntime: { runtime },
                agentApprovalSettings: NativeAgentApprovalSettings())
            workspace.nativeCloseIsProtected = { true }
            workspace.projects = NativeProjectServices(profileID: owner).makeWindow()
            workspace.requestPreset(.allThree)
            let chatID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
            let codeID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .code }?.id)
            let browserID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .browser }?.id)
            let browser = try XCTUnwrap(workspace.browsers.session(for: browserID))
            let editors = try XCTUnwrap(workspace.projects?.editors)
            _ = try editors.createUntitledDraft(paneID: codeID)
            workspace.bindChatLibrary(library)
            let chat = try XCTUnwrap(workspace.chatStore(for: chatID))
            let defaultsName = "FusionStreamingReplay-" + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
            let models = NativeModelConnectionStore(preferences: EphemeralNativeContextProofPreferences(),
                vault: ReplayModelVault())
            let host = NSHostingView(rootView: ReplayWorkbench(workspace: workspace,
                chatID: chatID, codeID: codeID, browserID: browserID)
                .environment(library).environment(models)
                .environment(NativeChatModelSelectionStore(defaults: defaults))
                .environment(NativeCodexSubscriptionStore())
                .environment(NativeClaudeSubscriptionStore())
                .defaultAppStorage(defaults))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1450, height: 830),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            browser.webView.loadHTMLString("""
                <style>body{font:18px system-ui}div{height:6500px;background:linear-gradient(#ddd,#aaa)}</style>
                <h1>Synthetic browser load</h1><div></div>
                <script>setInterval(() => document.body.style.opacity = Date.now() % 2 ? 0.99 : 1, 100)</script>
                """, baseURL: nil)
            host.layoutSubtreeIfNeeded()
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            var inputs = Self.descendants(host).compactMap { $0 as? NSTextView }
            while (browser.webView.isLoading || !inputs.contains { $0 is NativeEditorTextView } ||
                !inputs.contains { $0.isEditable && !($0 is NativeEditorTextView) }) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
                inputs = Self.descendants(host).compactMap { $0 as? NSTextView }
            }
            self.workspace = workspace
            self.browser = browser
            self.chat = chat
            self.window = window
            self.composer = try XCTUnwrap(inputs.first { $0.isEditable && !($0 is NativeEditorTextView) })
            self.editor = try XCTUnwrap(inputs.compactMap { $0 as? NativeEditorTextView }.first)
            self.defaults = defaults
            self.defaultsName = defaultsName
        }

        @MainActor func close() {
            window.contentView = nil
            window.close()
            _ = workspace.finishNativeClose()
            defaults.removePersistentDomain(forName: defaultsName)
        }

        @MainActor static func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
    }
}

private struct ReplayWorkbench: View {
    let workspace: WorkspaceStore
    let chatID: UUID
    let codeID: UUID
    let browserID: UUID
    @FocusState private var focus: PaneKeyboardTarget?

    var body: some View {
        HStack(spacing: 0) {
            ChatPaneView(workspace: workspace, paneID: chatID, keyboardFocus: $focus, localWorker: nil)
                .frame(width: 700)
            LocalProjectPaneView(workspace: workspace, paneID: codeID)
                .frame(width: 350)
            LocalPreviewPaneView(workspace: workspace, paneID: browserID)
        }
    }
}

private actor ReplayProfile: NativeDeviceProfileProviding {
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

private actor ReplayModelVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}

private actor ReplayRuntime: LegacyPreparedTestRuntime {
    static let reply: String = {
        let paragraphs = (1...45).map {
            "Observation \($0). The fictional cedar research team records the temperature, checks the glass gauge, and places a fresh card in its notebook.\n\n"
        }
        let block = "- First synthetic reading\n- Second synthetic reading\n\n```swift\nlet reading = 23\nprint(reading)\n```\n\n"
        return String((paragraphs.prefix(8).joined() + block + paragraphs.dropFirst(8).joined()).prefix(6_000))
    }()

    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            let producer = Task.detached {
                let clock = ContinuousClock()
                let started = clock.now
                var remaining = Self.reply[...]
                for index in 0..<1_200 {
                    do { try await clock.sleep(until: started.advanced(by: .milliseconds(index * 50))) }
                    catch { continuation.finish(throwing: error); return }
                    continuation.yield(.delta(String(remaining.prefix(5))))
                    remaining = remaining.dropFirst(5)
                }
                continuation.yield(.completed(text: Self.reply, finishReason: "stop", usage: nil))
                continuation.finish()
            }
            continuation.onTermination = { _ in producer.cancel() }
        }
    }

    func cancel(requestID: String) {}
}
