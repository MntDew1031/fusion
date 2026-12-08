import Foundation
import FusionCore
import SwiftUI

enum ChatBranchAccessibility {
    static let messageActions = "Message actions"
    static let editAndBranch = "Edit and Branch…"
    static let retryLastResponse = "Retry Last Response"
    static let editSheetTitle = "Edit and Branch"
    static let editedMessage = "Edited message"
    static let preservationNotice =
        "The original chat and message will be preserved. Fusion will create a new branch with this edited prompt. Earlier tool effects are not undone; sending may repeat file changes or commands. Review the original saved results before sending."
    static let provenanceNotice =
        "Copied conversation only. Earlier tool results and usage are not copied to this branch."
    static let createBranchAndSend = "Create Branch & Send"
    static let missingParent = "Original chat no longer available"
}

struct ChatLineagePresentation: Equatable {
    let text: String
    let systemImage: String

    init?(thread: NativeChatThreadRecord, parent: NativeChatThreadRecord?) {
        guard let lineage = thread.lineage else { return nil }
        text = parent.flatMap { $0.id == lineage.parentThreadID ? "Branched from \($0.title)" : nil }
            ?? ChatBranchAccessibility.missingParent
        systemImage = lineage.kind == .retry ? "arrow.clockwise" : "arrow.triangle.branch"
    }

    func chatAccessibilityLabel(title: String) -> String {
        "Chat: \(title). \(text)"
    }
}

struct ChatEditBranchSession: Identifiable, Equatable {
    let confirmation: NativeChatPaneBranchConfirmation
    var editedPrompt: String

    var id: UUID { confirmation.id }
    var paneID: UUID { confirmation.paneID }
    var sourceThreadID: UUID { confirmation.sourceThreadID }
    var targetMessageID: UUID { confirmation.targetMessageID }
    var originalContent: String { confirmation.targetMessageContent }

    init(confirmation: NativeChatPaneBranchConfirmation) {
        self.confirmation = confirmation
        editedPrompt = confirmation.targetMessageContent
    }

    var canSubmit: Bool {
        ChatEditBranchPromptValidation(editedPrompt).canSubmit
    }

    func isOwned(paneID: UUID, threadID: UUID?) -> Bool {
        self.paneID == paneID && sourceThreadID == threadID
    }
}

struct ChatBranchPresentationState: Equatable {
    private(set) var editSession: ChatEditBranchSession?
    private(set) var focusRestoration: ChatMessageFocusRestoration?

    mutating func presentEdit(
        _ confirmation: NativeChatPaneBranchConfirmation
    ) -> NativeChatPaneBranchConfirmation? {
        let displaced = editSession?.confirmation
        editSession = ChatEditBranchSession(confirmation: confirmation)
        focusRestoration = nil
        return displaced
    }

    mutating func updateEditedPrompt(_ prompt: String, sessionID: UUID) {
        guard editSession?.id == sessionID else { return }
        editSession?.editedPrompt = prompt
    }

    mutating func cancelEdit(sessionID: UUID? = nil) -> NativeChatPaneBranchConfirmation? {
        guard let session = editSession, sessionID == nil || session.id == sessionID else { return nil }
        editSession = nil
        focusRestoration = ChatMessageFocusRestoration(
            sessionID: session.id,
            messageID: session.targetMessageID
        )
        return session.confirmation
    }

    mutating func takeSubmission(
        sessionID: UUID
    ) -> (confirmation: NativeChatPaneBranchConfirmation, editedPrompt: String)? {
        guard let session = editSession, session.id == sessionID, session.canSubmit else { return nil }
        editSession = nil
        focusRestoration = nil
        return (session.confirmation, session.editedPrompt)
    }

    mutating func invalidateIfNotOwned(
        paneID: UUID,
        threadID: UUID?
    ) -> NativeChatPaneBranchConfirmation? {
        guard let session = editSession, !session.isOwned(paneID: paneID, threadID: threadID) else {
            return nil
        }
        editSession = nil
        focusRestoration = nil
        return session.confirmation
    }

    mutating func invalidate() -> NativeChatPaneBranchConfirmation? {
        guard let session = editSession else { return nil }
        editSession = nil
        focusRestoration = nil
        return session.confirmation
    }

    mutating func presentationDidDisappear(
        sessionID: UUID
    ) -> (confirmation: NativeChatPaneBranchConfirmation?, focusMessageID: UUID?) {
        let confirmation = cancelEdit(sessionID: sessionID)
        guard focusRestoration?.sessionID == sessionID else { return (confirmation, nil) }
        let messageID = focusRestoration?.messageID
        focusRestoration = nil
        return (confirmation, messageID)
    }
}

struct ChatMessageFocusRestoration: Equatable {
    let sessionID: UUID
    let messageID: UUID
}

struct ChatEditBranchPromptValidation: Equatable {
    let normalizedPrompt: String

    init(_ prompt: String) {
        normalizedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isOverLimit: Bool {
        normalizedPrompt.utf8.count > NativeChatLibraryLimits.maximumMessageBytes
    }

    var canSubmit: Bool {
        !normalizedPrompt.isEmpty && !isOverLimit
    }
}

struct ChatEditBranchSheet: View {
    let session: ChatEditBranchSession
    @Binding var editedPrompt: String
    let actionIsEnabled: Bool
    let cancel: () -> Void
    let confirm: () -> Void
    @FocusState private var editorIsFocused: Bool

    private var validation: ChatEditBranchPromptValidation {
        ChatEditBranchPromptValidation(editedPrompt)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(ChatBranchAccessibility.editSheetTitle, systemImage: "arrow.triangle.branch")
                .font(.title2.weight(.semibold))

            Text(ChatBranchAccessibility.preservationNotice)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextEditor(text: $editedPrompt)
                .font(.body)
                .frame(minHeight: 140, idealHeight: 190, maxHeight: 260)
                .focused($editorIsFocused)
                .accessibilityLabel(ChatBranchAccessibility.editedMessage)

            if validation.isOverLimit {
                Label("This message is too long.", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Divider()

            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button(ChatBranchAccessibility.createBranchAndSend, action: confirm)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!actionIsEnabled || !validation.canSubmit)
            }
        }
        .padding(24)
        .frame(width: 480)
        .interactiveDismissDisabled()
        .onAppear { editorIsFocused = true }
        .id(session.id)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(ChatBranchAccessibility.editSheetTitle)
    }
}
