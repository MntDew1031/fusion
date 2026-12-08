import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceFirstPromptSendTests: XCTestCase {
    func testAttachmentOnlyFirstPromptTransfersMarkerAndSendsOnce() async throws {
        let profile = FirstPromptProfile()
        let library = NativeChatLibraryService(ownerID: profile.owner, profile: profile,
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let workspace = WorkspaceStore(makeChatRuntime: { FirstPromptRuntime() })
        workspace.bindChatLibrary(library)
        defer { _ = workspace.finishNativeClose() }
        let paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        XCTAssertNil(chat.selectedThreadID)
        let attachment = try NativeComposerAttachment.admittingProjectText(name: "context.txt",
            bytes: Data("Attachment-only prompt".utf8), existing: [])
        chat.replaceComposerAttachments(attachment, generation: chat.selectionGeneration)

        workspace.sendChat(from: paneID)

        try await eventually { library.recentThreads.first?.messages.count == 2 }
        XCTAssertEqual(library.recentThreads.count, 1)
        XCTAssertTrue(library.recentThreads[0].messages[0].composerAttachmentsIncluded)
        XCTAssertTrue(chat.composerAttachments.isEmpty)
    }

    func testFirstPromptCreatesOneChatThenSendsTheExactDraft() async throws {
        let profile = FirstPromptProfile()
        let library = NativeChatLibraryService(
            ownerID: profile.owner,
            profile: profile,
            storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let runtime = FirstPromptRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        defer { _ = workspace.finishNativeClose() }

        let paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        XCTAssertNil(chat.selectedThreadID)
        chat.draft = "Create the calculator."

        XCTAssertTrue(workspace.canSubmitChat(from: paneID))
        workspace.sendChat(from: paneID)
        XCTAssertFalse(workspace.canSubmitChat(from: paneID), "A second Return cannot mint another first chat")

        try await eventually {
            !chat.isRunning && chat.messages.map(\.content) == ["Create the calculator.", "Completed"]
        }
        XCTAssertNotNil(chat.selectedThreadID)
        XCTAssertEqual(library.recentThreads.count, 1)
        XCTAssertEqual(library.recentThreads.first?.messages.map(\.content), ["Create the calculator.", "Completed"])
        XCTAssertFalse(
            workspace.layout.panes.contains { $0.kind == .localWorker },
            "A regular chat send must never silently create an isolated Local Task"
        )
    }

    private func eventually(_ condition: @escaping () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }
}

private actor FirstPromptProfile: NativeDeviceProfileProviding {
    let owner = LocalProfileID()
    private var sequence: UInt64 = 0

    func bootstrap() -> LocalProfileID { owner }

    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private actor FirstPromptRuntime: LegacyPreparedTestRuntime {
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.completed(text: "Completed", finishReason: "stop", usage: nil))
            continuation.finish()
        }
    }

    func cancel(requestID: String) {}
}
