import Foundation
import FusionCore
import Observation
import XCTest
@testable import FusionMac

final class ChatBranchPresentationTests: XCTestCase {
    func testEditSessionKeepsExactOwnerAndOriginalContentAndAppliesMessageBounds() throws {
        let confirmation = makePaneConfirmation(content: "  Keep\nthis exact text  ")
        var session = ChatEditBranchSession(confirmation: confirmation)

        XCTAssertEqual(session.id, confirmation.id)
        XCTAssertEqual(session.paneID, confirmation.paneID)
        XCTAssertEqual(session.sourceThreadID, confirmation.sourceThreadID)
        XCTAssertEqual(session.targetMessageID, confirmation.targetMessageID)
        XCTAssertEqual(session.originalContent, "  Keep\nthis exact text  ")
        XCTAssertEqual(session.editedPrompt, "  Keep\nthis exact text  ")
        XCTAssertTrue(session.isOwned(paneID: confirmation.paneID, threadID: confirmation.sourceThreadID))
        XCTAssertFalse(session.isOwned(paneID: UUID(), threadID: confirmation.sourceThreadID))
        XCTAssertFalse(session.isOwned(paneID: confirmation.paneID, threadID: UUID()))

        session.editedPrompt = " \n\t "
        XCTAssertFalse(session.canSubmit)
        session.editedPrompt = String(repeating: "a", count: NativeChatLibraryLimits.maximumMessageBytes)
        XCTAssertTrue(session.canSubmit)
        session.editedPrompt += "a"
        XCTAssertFalse(session.canSubmit)

        let exactWithTrailingWhitespace =
            String(repeating: "b", count: NativeChatLibraryLimits.maximumMessageBytes) + " \n"
        let exactValidation = ChatEditBranchPromptValidation(exactWithTrailingWhitespace)
        XCTAssertTrue(exactValidation.canSubmit)
        XCTAssertFalse(exactValidation.isOverLimit)
        XCTAssertEqual(exactValidation.normalizedPrompt.utf8.count, NativeChatLibraryLimits.maximumMessageBytes)

        let overWithTrailingWhitespace =
            String(repeating: "c", count: NativeChatLibraryLimits.maximumMessageBytes + 1) + " \n"
        let overValidation = ChatEditBranchPromptValidation(overWithTrailingWhitespace)
        XCTAssertFalse(overValidation.canSubmit)
        XCTAssertTrue(overValidation.isOverLimit)
    }

    func testPresentationStateRejectsForeignCallbacksAndCancelRestoresExactMessageMenuFocus() throws {
        let confirmation = makePaneConfirmation(content: "Original")
        var presentation = ChatBranchPresentationState()
        XCTAssertNil(presentation.presentEdit(confirmation))

        presentation.updateEditedPrompt("Foreign", sessionID: UUID())
        XCTAssertEqual(presentation.editSession?.editedPrompt, "Original")
        XCTAssertNil(presentation.cancelEdit(sessionID: UUID()))
        XCTAssertEqual(presentation.editSession?.id, confirmation.id)
        XCTAssertNil(presentation.invalidateIfNotOwned(
            paneID: confirmation.paneID,
            threadID: confirmation.sourceThreadID
        ))

        XCTAssertEqual(presentation.cancelEdit(sessionID: confirmation.id), confirmation)
        XCTAssertNil(presentation.editSession)
        XCTAssertEqual(
            presentation.presentationDidDisappear(sessionID: confirmation.id).focusMessageID,
            confirmation.targetMessageID
        )
        XCTAssertNil(
            presentation.presentationDidDisappear(sessionID: confirmation.id).focusMessageID,
            "Focus restoration was not single-use"
        )
    }

    func testSwitchAndDisappearInvalidationConsumeOnlyTheOwnedConfirmationWithoutRestoringFocus() throws {
        let first = makePaneConfirmation(content: "First")
        let second = makePaneConfirmation(content: "Second")
        var presentation = ChatBranchPresentationState()
        XCTAssertNil(presentation.presentEdit(first))
        XCTAssertEqual(presentation.presentEdit(second), first, "Replacing a sheet did not return its stale token")

        XCTAssertEqual(
            presentation.invalidateIfNotOwned(paneID: second.paneID, threadID: UUID()),
            second
        )
        XCTAssertNil(presentation.editSession)
        XCTAssertNil(presentation.focusRestoration)

        XCTAssertNil(presentation.presentEdit(first))
        XCTAssertEqual(presentation.invalidate(), first)
        XCTAssertNil(presentation.editSession)
        XCTAssertNil(presentation.focusRestoration)
    }

    func testLateDismissalFromReplacedSessionCannotCancelNewSessionOrConsumeItsFocus() throws {
        let first = makePaneConfirmation(content: "First")
        let second = makePaneConfirmation(content: "Second")
        var presentation = ChatBranchPresentationState()
        _ = presentation.presentEdit(first)
        XCTAssertEqual(presentation.presentEdit(second), first)

        let lateFirst = presentation.presentationDidDisappear(sessionID: first.id)
        XCTAssertNil(lateFirst.confirmation)
        XCTAssertNil(lateFirst.focusMessageID)
        XCTAssertEqual(presentation.editSession?.id, second.id)

        XCTAssertEqual(presentation.cancelEdit(sessionID: second.id), second)
        XCTAssertEqual(presentation.focusRestoration?.sessionID, second.id)
        let repeatedLateFirst = presentation.presentationDidDisappear(sessionID: first.id)
        XCTAssertNil(repeatedLateFirst.confirmation)
        XCTAssertNil(repeatedLateFirst.focusMessageID)
        XCTAssertEqual(presentation.focusRestoration?.sessionID, second.id)

        let exactSecond = presentation.presentationDidDisappear(sessionID: second.id)
        XCTAssertNil(exactSecond.confirmation)
        XCTAssertEqual(exactSecond.focusMessageID, second.targetMessageID)
        XCTAssertNil(presentation.focusRestoration)
    }

    func testSubmissionKeepsExactUntrimmedDraftForTheAtomicBranchAdmission() throws {
        let confirmation = makePaneConfirmation(content: "Original")
        var presentation = ChatBranchPresentationState()
        _ = presentation.presentEdit(confirmation)
        presentation.updateEditedPrompt("  \n", sessionID: confirmation.id)
        XCTAssertNil(presentation.takeSubmission(sessionID: confirmation.id))
        XCTAssertEqual(presentation.editSession?.id, confirmation.id, "Invalid input consumed the confirmation")
        presentation.updateEditedPrompt("  Better prompt\n", sessionID: confirmation.id)
        XCTAssertNil(presentation.takeSubmission(sessionID: UUID()))
        XCTAssertEqual(presentation.editSession?.id, confirmation.id, "Foreign submit consumed the confirmation")

        let submission = try XCTUnwrap(presentation.takeSubmission(sessionID: confirmation.id))
        XCTAssertEqual(submission.confirmation, confirmation)
        XCTAssertEqual(submission.editedPrompt, "  Better prompt\n")
        XCTAssertNil(presentation.editSession)
        XCTAssertNil(presentation.takeSubmission(sessionID: confirmation.id), "Confirmation was reusable")
    }

    func testLineagePresentationNamesPresentParentAndAnnouncesMissingParentExactly() throws {
        let parentID = UUID(), parentMessageID = UUID()
        let parent = try makeThread(id: parentID, title: "Design the API")
        let retry = try makeThread(
            title: "Try again",
            lineage: .init(kind: .retry, parentThreadID: parentID, parentMessageID: parentMessageID)
        )
        let edit = try makeThread(
            title: "Better prompt",
            lineage: .init(kind: .edit, parentThreadID: parentID, parentMessageID: parentMessageID)
        )

        let retryPresentation = try XCTUnwrap(ChatLineagePresentation(thread: retry, parent: parent))
        XCTAssertEqual(retryPresentation.text, "Branched from Design the API")
        XCTAssertEqual(retryPresentation.systemImage, "arrow.clockwise")
        XCTAssertEqual(
            retryPresentation.chatAccessibilityLabel(title: retry.title),
            "Chat: Try again. Branched from Design the API"
        )

        let editPresentation = try XCTUnwrap(ChatLineagePresentation(thread: edit, parent: nil))
        XCTAssertEqual(editPresentation.text, "Original chat no longer available")
        XCTAssertEqual(editPresentation.systemImage, "arrow.triangle.branch")
        XCTAssertEqual(
            editPresentation.chatAccessibilityLabel(title: edit.title),
            "Chat: Better prompt. Original chat no longer available"
        )
        XCTAssertEqual(
            ChatLineagePresentation(thread: edit, parent: try makeThread(title: "Wrong parent"))?.text,
            "Original chat no longer available",
            "Lineage attached a same-title lookup result without matching the durable parent ID"
        )
        XCTAssertNil(ChatLineagePresentation(thread: parent, parent: nil))
    }

    func testBranchBannerOffersDismissalWithoutRemovingLineageFromChatActions() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FusionMac/Views")
        let pane = try String(contentsOf: views.appendingPathComponent("ChatPaneView.swift"), encoding: .utf8)
        let actions = try String(contentsOf: views.appendingPathComponent("WorkspaceChatControls.swift"), encoding: .utf8)
        let bannerStart = try XCTUnwrap(pane.range(of: "} else if let lineage, showsLineageNotice"))
        let bannerEnd = try XCTUnwrap(pane.range(of: "if let reason = chats.recoveryReason",
            range: bannerStart.upperBound..<pane.endIndex))
        let banner = pane[bannerStart.lowerBound..<bannerEnd.lowerBound]

        XCTAssertTrue(banner.contains("ChatBranchAccessibility.provenanceNotice"))
        XCTAssertEqual(ChatBranchAccessibility.provenanceNotice,
            "This is a copy. The original chat stays as it is.")
        XCTAssertTrue(banner.contains("Button(\"Dismiss\", systemImage: \"xmark\")"),
            "The top branch banner needs a visible close control")
        XCTAssertTrue(actions.contains("ChatLineagePresentation("),
            "Dismissal must leave the parent chat discoverable from Chat actions")
    }

    @MainActor
    func testParentLinkNavigatesItsOwningChatPaneWhenAnotherPaneIsFocused() async throws {
        let owner = LocalProfileID()
        let parent = try makeThread(title: "Original")
        let branch = try makeThread(title: "Branch", lineage: .init(kind: .edit,
            parentThreadID: parent.id, parentMessageID: UUID()))
        let other = try makeThread(title: "Other")
        let document = try NativeChatLibraryDocument(ownerID: owner, threads: [parent, branch, other])
        let library = NativeChatLibraryService(ownerID: owner, profile: PresentationProfile(owner: owner),
            storage: NativeChatThreadMemoryStorage(document: document))
        await library.load()
        let workspace = WorkspaceStore(makeChatRuntime: { PresentationRuntime() })
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: other.id)
        let primaryID = workspace.layout.focusedPaneID
        let primary = try XCTUnwrap(workspace.chatStore(for: primaryID))
        workspace.add(.chat)
        workspace.selectChat(threadID: branch.id)
        let branchPaneID = workspace.layout.focusedPaneID
        let branchPane = try XCTUnwrap(workspace.chatStore(for: branchPaneID))
        XCTAssertNotEqual(primaryID, branchPaneID)
        workspace.focus(primaryID)
        XCTAssertEqual(workspace.layout.focusedPaneID, primaryID)
        XCTAssertEqual(primary.selectedThreadID, other.id)

        requestWorkspaceChatParent(workspace: workspace, paneID: branchPaneID, chat: branchPane,
            library: library, branchID: branch.id, parentID: parent.id)
        XCTAssertEqual(workspace.layout.focusedPaneID, branchPaneID)
        XCTAssertEqual(workspace.chatStore(for: branchPaneID)?.selectedThreadID, parent.id)
        XCTAssertEqual(primary.selectedThreadID, other.id)
    }

    func testRequiredNativeControlAndAccessibilityTextRemainsExact() {
        XCTAssertEqual(ChatBranchAccessibility.messageActions, "Message actions")
        XCTAssertEqual(ChatBranchAccessibility.editAndBranch, "Edit and Branch…")
        XCTAssertEqual(ChatBranchAccessibility.retryLastResponse, "Retry Last Response")
        XCTAssertEqual(ChatBranchAccessibility.editSheetTitle, "Edit and Branch")
        XCTAssertEqual(ChatBranchAccessibility.editedMessage, "Edited message")
        XCTAssertEqual(ChatBranchAccessibility.createBranchAndSend, "Create Branch & Send")
        XCTAssertEqual(ChatBranchAccessibility.missingParent, "Original chat no longer available")
        XCTAssertTrue(ChatBranchAccessibility.preservationNotice.contains("original chat and message will be preserved"))
    }

    func testLiveCommandOutputRequiresTheExactReplyPublication() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FusionMac/Views")
        let pane = try String(contentsOf: views.appendingPathComponent("ChatPaneView.swift"), encoding: .utf8)
        let start = try XCTUnwrap(pane.range(of: ".hasCommandOutput(for:"))
        let card = try XCTUnwrap(pane.range(of: "ChatCommandOutputCard(",
            range: start.upperBound..<pane.endIndex))
        XCTAssertTrue(pane[start.lowerBound..<card.lowerBound].contains("publication: chat.displayedWorkspacePublication"),
            "A command output card must require the reply that executed it, not just the open folder")
    }

    func testCompletedCommandOutputCardIsInsideItsExactMessageRowAndLiveCardRequiresRunning() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FusionMac/Views")
        let pane = try String(contentsOf: views.appendingPathComponent("ChatPaneView.swift"), encoding: .utf8)
        let start = try XCTUnwrap(pane.range(of: "private func transcriptItemView("))
        let next = try XCTUnwrap(pane.range(of: "case .toolHistory", range: start.upperBound..<pane.endIndex))
        let row = pane[start.lowerBound..<next.lowerBound]
        XCTAssertTrue(row.contains("access.hasCommandOutput(for: workspace.projects?.selection)"))
        XCTAssertTrue(row.contains("commandOutputMessageID == message.id"))
        XCTAssertTrue(row.contains("ChatCommandOutputCard(output: output"))
        XCTAssertTrue(pane.contains("if chat.isRunning, completedCommandOutputMessageID == nil,"))
    }

    @MainActor
    func testPaneKeepsEligibleRetryVisibleWhileRunningAndClosingStatesDisableBranchActions() async throws {
        let owner = LocalProfileID(), profile = PresentationProfile(owner: owner)
        let firstMessage = try NativeChatMessageRecord(
            id: UUID(), role: .user, content: "Question", createdAtMilliseconds: 1
        )
        let secondMessage = try NativeChatMessageRecord(
            id: UUID(), role: .assistant, content: "Answer", createdAtMilliseconds: 2
        )
        let thread = try NativeChatThreadRecord(
            id: UUID(), revision: 1, title: "Answered", titleIsUserDefined: false,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 2,
            messages: [firstMessage, secondMessage]
        )
        let document = try NativeChatLibraryDocument(ownerID: owner, threads: [thread])
        let library = NativeChatLibraryService(
            ownerID: owner,
            profile: profile,
            storage: NativeChatThreadMemoryStorage(document: document)
        )
        await library.load()
        let pane = NativeChatPaneStore(
            paneID: UUID(),
            runtime: PresentationRuntime(),
            provider: .developerDefault,
            library: library
        )
        pane.select(threadID: thread.id)

        XCTAssertTrue(pane.isRetryLastResponseAvailable)
        XCTAssertTrue(pane.canRetryLastResponse)
        XCTAssertTrue(pane.canEditAndBranch(messageID: firstMessage.id))
        XCTAssertFalse(pane.canEditAndBranch(messageID: secondMessage.id))

        let runStarted = PresentationObservationFlag()
        withObservationTracking {
            _ = pane.canRetryLastResponse
            _ = pane.canEditAndBranch(messageID: firstMessage.id)
        } onChange: {
            runStarted.markChanged()
        }
        let otherOwner = NativeChatRunOwner(
            paneID: UUID(), threadID: thread.id,
            selectionGeneration: 0, requestID: "other-pane-run"
        )
        try library.reserveRun(otherOwner)
        XCTAssertTrue(runStarted.didChange, "A cross-pane run start did not invalidate observed branch admission")
        XCTAssertTrue(pane.isRetryLastResponseAvailable, "Running state hid the structurally eligible action")
        XCTAssertFalse(pane.canRetryLastResponse)
        XCTAssertFalse(pane.canEditAndBranch(messageID: firstMessage.id))

        let runStopped = PresentationObservationFlag()
        withObservationTracking {
            _ = pane.canRetryLastResponse
            _ = pane.canEditAndBranch(messageID: firstMessage.id)
        } onChange: {
            runStopped.markChanged()
        }
        library.releaseRun(otherOwner)
        XCTAssertTrue(runStopped.didChange, "A cross-pane run stop did not invalidate observed branch admission")
        XCTAssertTrue(pane.canRetryLastResponse)
        XCTAssertTrue(pane.canEditAndBranch(messageID: firstMessage.id))

        library.beginShutdown()
        XCTAssertTrue(pane.isRetryLastResponseAvailable, "Closing state hid the structurally eligible action")
        XCTAssertFalse(pane.canRetryLastResponse)
        XCTAssertFalse(pane.canEditAndBranch(messageID: firstMessage.id))
    }

    private func makePaneConfirmation(content: String) -> NativeChatPaneBranchConfirmation {
        let sourceThreadID = UUID(), targetMessageID = UUID()
        return NativeChatPaneBranchConfirmation(
            confirmation: NativeChatBranchConfirmation(
                id: UUID(),
                kind: .edit,
                sourceThreadID: sourceThreadID,
                sourceThreadRevision: 4,
                targetMessageID: targetMessageID,
                targetMessageContent: content,
                targetMessageCreatedAtMilliseconds: 12
            ),
            paneID: UUID(),
            sourceThreadID: sourceThreadID,
            selectionGeneration: 7
        )
    }

    private func makeThread(
        id: UUID = UUID(),
        title: String,
        lineage: NativeChatThreadLineage? = nil
    ) throws -> NativeChatThreadRecord {
        try NativeChatThreadRecord(
            id: id,
            revision: 1,
            title: title,
            titleIsUserDefined: false,
            createdAtMilliseconds: 0,
            updatedAtMilliseconds: 0,
            messages: [],
            lineage: lineage
        )
    }
}

private actor PresentationProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0

    init(owner: LocalProfileID) { self.owner = owner }

    func bootstrap() -> LocalProfileID { owner }

    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private struct PresentationRuntime: NativeChatRuntime {
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in continuation.finish() }
    }

    func cancel(requestID: String) async {}
}

private final class PresentationObservationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var changed = false

    var didChange: Bool { lock.withLock { changed } }

    func markChanged() { lock.withLock { changed = true } }
}
