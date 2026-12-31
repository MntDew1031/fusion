import AppKit
import Foundation
import SwiftUI
import Vision
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceSideChatCloseRetentionTests: XCTestCase {
    func testSideChatShowsWaitingBeforeReplyAndRemovesItWhenTextArrives() async throws {
        let f = try await fixture(held: true)
        defer { f.runtime.settle() }
        await f.workspace.openSideChat(from: f.parent)?.value
        let side = try XCTUnwrap(f.workspace.sideChat)
        let pane = side.pane
        let host = NSHostingView(rootView: NativeSideChatView(workspace: f.workspace, chat: pane,
            modelKey: side.modelKey)
            .frame(width: 400, height: 620)
            .environment(\.colorScheme, .light)
            .environment(\.fusionMotionDisabled, true))
        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 400, height: 620),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        func visible() async throws -> String {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let request = VNRecognizeTextRequest()
            try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        }

        pane.draft = "What grows in the orchard?"
        XCTAssertTrue(pane.send())
        try await eventually { f.runtime.didStart }
        XCTAssertNil(pane.connectionQueueMessage, "The test needs a running model that isn't queued")
        let waiting = try await visible()
        XCTAssertTrue(waiting.contains("Side Chat"), waiting)
        XCTAssertTrue(waiting.localizedCaseInsensitiveContains("Waiting for the model"), waiting)

        f.runtime.emit(.delta("A pear tree grows in the orchard."))
        try await eventually { pane.displayedStreamingResponse == "A pear tree grows in the orchard." }
        let streaming = try await visible()
        XCTAssertTrue(streaming.localizedCaseInsensitiveContains("A pear tree grows in the orchard"), streaming)
        XCTAssertFalse(streaming.localizedCaseInsensitiveContains("Waiting for the model"), streaming)
        f.runtime.settle()
        await f.workspace.closeSideChat()?.value
    }

    func testCloseAfterParentRenameRetainsExactAnswerDraftAndRoute() async throws {
        let f = try await fixture()
        await f.workspace.openSideChat(from: f.parent)?.value
        let original = try XCTUnwrap(f.workspace.sideChat)
        original.pane.draft = "Side question"
        XCTAssertTrue(original.pane.send())
        try await eventually { original.pane.sideChatCanKeep }
        let messages = original.pane.messages
        original.pane.draft = "Unsent follow-up"
        let source = try XCTUnwrap(f.library.thread(id: f.thread))
        _ = try await f.library.rename(threadID: source.id, expectedRevision: source.revision, title: "Renamed parent")
        await f.workspace.requestCloseSideChat()?.value
        XCTAssertNil(f.workspace.sideChat)
        XCTAssertTrue(f.workspace.canReopenLastSideChat, "A metadata rename cannot silently discard Side Chat")
        await f.workspace.reopenLastSideChat()?.value
        XCTAssertTrue(f.workspace.sideChat?.pane === original.pane)
        XCTAssertEqual(f.workspace.sideChat?.pane.messages, messages)
        XCTAssertEqual(f.workspace.sideChat?.pane.draft, "Unsent follow-up")
        XCTAssertEqual(f.workspace.sideChat?.modelKey, original.modelKey)
        XCTAssertEqual(f.workspace.sideChat?.revision, original.revision, "Reopen does not renew Keep authority")
        XCTAssertEqual(f.runtime.prepareCount, 1)
        await f.workspace.closeSideChat()?.value
    }

    func testCloseRunningSideChatKeepsPartialOnceAndRejectsLateEventsUntilDrained() async throws {
        let f = try await fixture(held: true)
        defer { f.runtime.settle() }
        await f.workspace.openSideChat(from: f.parent)?.value
        let original = try XCTUnwrap(f.workspace.sideChat)
        let pane = original.pane
        pane.draft = "Side question"
        XCTAssertTrue(pane.send())
        try await eventually { f.runtime.didStart }
        let route = try XCTUnwrap(f.runtime.requests.first?.provider)
        f.runtime.emit(.delta("The visible partial answer."))
        try await eventually { pane.displayedStreamingResponse == "The visible partial answer." }
        pane.draft = "Draft typed while the model runs"
        let run = try XCTUnwrap(pane.sideChatRuntimeOwner)
        await f.workspace.requestCloseSideChat()?.value
        XCTAssertNil(f.workspace.sideChat)
        XCTAssertTrue(f.runtime.cancelled)
        XCTAssertFalse(f.workspace.canReopenLastSideChat, "A retained run must settle before Reopen")
        XCTAssertNil(f.workspace.reopenLastSideChat())
        f.runtime.emit(.delta("LATE DELTA MUST NOT APPEAR"))
        f.runtime.emit(.completed(text: "LATE COMPLETION MUST NOT APPEAR", finishReason: "stop", usage: nil))
        f.runtime.settle()
        try await eventually { run.isReleased && f.workspace.canReopenLastSideChat }
        await f.workspace.reopenLastSideChat()?.value
        XCTAssertTrue(f.workspace.sideChat?.pane === pane)
        XCTAssertEqual(pane.messages.filter { $0.role == .assistant }.map(\.content), ["The visible partial answer."],
            "Close must retain one copy of the already-visible partial")
        XCTAssertEqual(pane.streamingResponse, "")
        XCTAssertEqual(pane.draft, "Draft typed while the model runs")
        XCTAssertEqual(f.workspace.sideChat?.modelKey, original.modelKey)
        XCTAssertEqual(f.runtime.requests.map(\.provider), [route])
        XCTAssertEqual(f.runtime.prepareCount, 1)
        XCTAssertFalse(pane.isRunning)
        XCTAssertNil(pane.sideChatRuntimeOwner)
        XCTAssertEqual(pane.errorMessage, NativeRuntimeFailurePresentation.userStopped)
        await f.workspace.requestCloseSideChat()?.value
        await f.workspace.reopenLastSideChat()?.value
        XCTAssertEqual(pane.messages.filter { $0.role == .assistant }.map(\.content), ["The visible partial answer."])
        XCTAssertEqual(f.runtime.prepareCount, 1, "Close/Reopen never sends automatically")
        pane.draft = ""
        let keep = try XCTUnwrap(f.workspace.keepSideChat())
        await keep.value
        let child = try XCTUnwrap(f.library.threads.first { $0.id != f.thread })
        XCTAssertEqual(child.messages.filter { $0.role == .assistant }.map(\.content),
                       ["Original source answer", "The visible partial answer."])
        XCTAssertEqual(f.runtime.prepareCount, 1)
    }

    func testCloseAndKeepNeverPublishAHiddenReasoningPrefix() async throws {
        let qwen = NativeLocalModelProvider(kind: .litellm, providerId: "litellm",
            modelId: "example-legacy-qwen3.8:27b", baseUrl: "http://127.0.0.1:1")
        let variants: [(NativeLocalModelProvider?, String)] = [
            (nil, "<thi"), (qwen, "Unfinished private consideration.")
        ]
        for (provider, hidden) in variants {
            let f = try await fixture(held: true, provider: provider)
            defer { f.runtime.settle() }
            await f.workspace.openSideChat(from: f.parent)?.value
            let pane = try XCTUnwrap(f.workspace.sideChat?.pane)
            pane.draft = "Side question"
            XCTAssertTrue(pane.send())
            try await eventually { f.runtime.didStart }
            if let provider { XCTAssertEqual(f.runtime.requests.first?.provider, provider) }
            f.runtime.emit(.delta(hidden))
            f.runtime.emit(.toolActivity(toolName: "listDirectory", path: "."))
            try await eventually { pane.toolActivity != nil }
            XCTAssertEqual(pane.streamingResponse, hidden)
            XCTAssertEqual(pane.streamingMessage.text, "")
            XCTAssertFalse(pane.hasDisplayedStreamingResponse)

            await f.workspace.requestCloseSideChat()?.value
            f.runtime.settle()
            try await eventually { f.workspace.canReopenLastSideChat }
            await f.workspace.reopenLastSideChat()?.value
            XCTAssertTrue(f.workspace.sideChat?.pane === pane)
            XCTAssertEqual(pane.messages.map(\.content), ["Side question"])
            let keep = try XCTUnwrap(f.workspace.keepSideChat())
            await keep.value
            let child = try XCTUnwrap(f.library.threads.first { $0.id != f.thread })
            XCTAssertEqual(child.messages.map(\.content), ["Original question", "Original source answer", "Side question"])
            XCTAssertEqual(f.runtime.prepareCount, 1)
        }
    }

    func testKeepOfRetriedSideChatKeepsReasoningSeparateFromItsPublicAnswer() async throws {
        let f = try await fixture(held: true)
        defer { f.runtime.settle() }
        await f.workspace.openSideChat(from: f.parent)?.value
        let pane = try XCTUnwrap(f.workspace.sideChat?.pane)
        pane.draft = "Side question"
        XCTAssertTrue(pane.send())
        try await eventually { f.runtime.didStart }
        f.runtime.emit(.reasoningDelta("Structured thought. "))
        f.runtime.emit(.delta("<think>Tagged thought.</think>Visible partial."))
        try await eventually { pane.streamingMessage.text == "Visible partial." }
        f.runtime.fail()
        try await eventually { pane.canRetryLastResponse && pane.sideChatRuntimeOwner == nil }

        pane.requestRetry()
        try await eventually { f.runtime.startCount == 2 }
        let prompt = try XCTUnwrap(pane.messages.last)
        let previous = try XCTUnwrap(pane.sideChatPreviousAttempts(for: prompt.id).first)
        XCTAssertEqual(previous.text, "Visible partial.")
        XCTAssertEqual(previous.reasoning, "Structured thought. Tagged thought.")
        f.runtime.emit(.completed(text: "Replacement answer.", finishReason: "stop", usage: nil))
        f.runtime.settle()
        try await eventually { pane.sideChatCanKeep }
        let keep = try XCTUnwrap(f.workspace.keepSideChat())
        await keep.value
        let child = try XCTUnwrap(f.library.threads.first { $0.id != f.thread })
        XCTAssertEqual(child.messages.filter { $0.role == .assistant }.map(\.content),
                       ["Original source answer", "Visible partial.", "Replacement answer."])
        XCTAssertEqual(child.messages.first { $0.content == "Visible partial." }?.reasoning,
                       "Structured thought. Tagged thought.")
        XCTAssertEqual(f.runtime.prepareCount, 2)
    }

    func testReopenDoesNotRebindKeepToChangedSourceContent() async throws {
        let f = try await fixture()
        await f.workspace.openSideChat(from: f.parent)?.value
        let original = try XCTUnwrap(f.workspace.sideChat)
        original.pane.draft = "Side question"
        XCTAssertTrue(original.pane.send())
        try await eventually { original.pane.sideChatCanKeep }
        try await addSourceTurn(library: f.library, thread: f.thread, pane: f.parent, text: "Changed source content")
        await f.workspace.requestCloseSideChat()?.value
        XCTAssertTrue(f.workspace.canReopenLastSideChat)
        await f.workspace.reopenLastSideChat()?.value
        XCTAssertTrue(f.workspace.sideChat?.pane === original.pane)
        XCTAssertEqual(f.workspace.sideChat?.revision, original.revision)
        XCTAssertEqual(f.workspace.sideChat?.boundary, original.boundary)
        await f.workspace.keepSideChat()?.value
        XCTAssertEqual(f.library.threads.count, 1, "Stale captured content cannot authorize a new branch")
        XCTAssertTrue(f.workspace.sideChat?.pane === original.pane)
        XCTAssertNotNil(f.workspace.errorMessage)
        XCTAssertEqual(f.runtime.prepareCount, 1)
        await f.workspace.closeSideChat()?.value
    }

    func testClosedSideChatCannotReturnAfterSourceDeletionOrLibraryReplacement() async throws {
        for replaceLibrary in [false, true] {
            let f = try await fixture()
            await f.workspace.openSideChat(from: f.parent)?.value
            await f.workspace.requestCloseSideChat()?.value
            XCTAssertTrue(f.workspace.canReopenLastSideChat)
            if replaceLibrary {
                let replacement = NativeChatLibraryService(ownerID: f.library.ownerID,
                    profile: CloseRetentionProfile(f.library.ownerID),
                    storage: NativeChatFolderThreadStorage(rootURL: f.root, owner: f.library.ownerID))
                await replacement.load()
                f.workspace.bindChatLibrary(replacement)
            } else {
                let confirmation = try XCTUnwrap(f.library.makeDeleteConfirmation(threadID: f.thread))
                try await f.library.delete(confirmation)
            }
            XCTAssertFalse(f.workspace.canReopenLastSideChat)
            XCTAssertNil(f.workspace.reopenLastSideChat())
            await f.workspace.closeSideChat()?.value
        }
    }

    private func fixture(held: Bool = false, provider: NativeLocalModelProvider? = nil) async throws -> (workspace: WorkspaceStore,
        library: NativeChatLibraryService, runtime: CloseRetentionRuntime, parent: UUID, thread: UUID, root: URL) {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-side-close-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: CloseRetentionProfile(owner),
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner))
        await library.load()
        let thread = try await library.createThread()
        let runtime = CloseRetentionRuntime(held: held)
        let provider = provider ?? NativeLocalModelProvider(kind: .ollama, providerId: "ollama",
            modelId: "synthetic-side-route", baseUrl: "http://127.0.0.1:1")
        let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatProvider: provider)
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: thread.id)
        let parent = workspace.layout.focusedPaneID
        try await addSourceTurn(library: library, thread: thread.id, pane: parent, text: "Original source answer")
        try await eventually { workspace.canOpenSideChat(from: parent) }
        return (workspace, library, runtime, parent, thread.id, root)
    }

    private func addSourceTurn(library: NativeChatLibraryService, thread: UUID, pane: UUID, text: String) async throws {
        let owner = NativeChatRunOwner(paneID: pane, threadID: thread, selectionGeneration: 1, requestID: UUID().uuidString)
        try library.reserveRun(owner)
        _ = try await library.beginExecution(prompt: "Original question", userMessageID: UUID(), assistantMessageID: UUID(),
            provider: .developerDefault, owner: owner)
        _ = try await library.completeExecution(text: text, finishReason: "stop", usage: nil, owner: owner)
        library.releaseRun(owner)
    }

    private func eventually(_ predicate: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.cancelled }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor CloseRetentionProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private final class CloseRetentionRuntime: NativeChatRuntime, @unchecked Sendable {
    private let lock = NSLock()
    private let held: Bool
    private var captured: [NativeRuntimeGenerateRequest] = []
    private var stream: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?
    private var started = 0
    private var wasCancelled = false
    private var settled: Bool
    init(held: Bool) { self.held = held; settled = !held }
    var requests: [NativeRuntimeGenerateRequest] { lock.withLock { captured } }
    var prepareCount: Int { lock.withLock { captured.count } }
    var startCount: Int { lock.withLock { started } }
    var didStart: Bool { startCount > 0 }
    var cancelled: Bool { lock.withLock { wasCancelled } }
    func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool { true }
    func prepareRun(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                    subscriptionBinding: NativeSubscriptionRunBinding?, workspaceBinding: NativeWorkspaceRunBinding?) throws -> NativePreparedRuntimeRun {
        lock.withLock { captured.append(request) }
        return .init(requestID: request.requestID, start: { [self] in
            AsyncThrowingStream { continuation in
                lock.withLock { stream = continuation; started += 1 }
                if !held {
                    continuation.yield(.completed(text: "Synthetic side answer", finishReason: "stop", usage: nil))
                    continuation.finish()
                }
            }
        }, cancel: { [self] in lock.withLock { wasCancelled = true } },
        cleanup: { [self] _ in lock.withLock { settled ? .settled : .pending } },
        acknowledge: { [self] in lock.withLock { settled } })
    }
    func emit(_ event: NativeRuntimeEvent) { lock.withLock { stream }?.yield(event) }
    func fail() {
        let continuation = lock.withLock { settled = true; return stream }
        continuation?.finish(throwing: NativeRuntimeError.runtimeFailure(code: "provider-stream-disconnected", message: "fixture"))
    }
    func settle() {
        let continuation = lock.withLock { settled = true; return stream }
        continuation?.finish()
    }
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        XCTFail("Prepared-only synthetic fixture must not use a provider")
        return AsyncThrowingStream { $0.finish() }
    }
    func cancel(requestID: String) async { XCTFail("Prepared owner must handle cancellation") }
}
