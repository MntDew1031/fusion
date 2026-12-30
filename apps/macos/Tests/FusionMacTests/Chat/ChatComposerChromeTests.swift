import Foundation
import XCTest
@testable import FusionMac

final class ChatComposerChromeTests: XCTestCase {
    func testModelPickerIsInComposerInEveryLayout() throws {
        let composer = try bottomRow()
        XCTAssertTrue(composer.contains("WorkspaceChatModelPicker("))
        XCTAssertFalse(composer.contains("if !usesChatToolbar"))
        XCTAssertFalse(try viewSource("WorkspaceRootView").contains("WorkspaceChatModelPicker("))
    }

    func testPlusAttachmentStartsBottomRow() throws {
        let composer = try bottomRow()
        let first = try XCTUnwrap(composer.split(separator: "\n").dropFirst().first)
        XCTAssertTrue(first.trimmingCharacters(in: .whitespaces).hasPrefix("NativeComposerAttachmentPicker("))
        let attachments = try viewSource("ChatComposerAttachments")
        XCTAssertTrue(attachments.contains("Image(systemName: \"plus\")"))
        XCTAssertTrue(attachments.contains(".menuIndicator(.hidden)"))
    }

    func testComposerHasOneAttachmentControlAndNoPaperclip() throws {
        let pane = try viewSource("ChatPaneView")
        let attachments = try viewSource("ChatComposerAttachments")
        XCTAssertEqual(pane.components(separatedBy: "NativeComposerAttachmentPicker(").count - 1, 1)
        XCTAssertEqual(attachments.components(separatedBy: "chat.composer.attach").count - 1, 1)
        XCTAssertFalse(pane.contains("Attach file or create a file draft"))
        // Synced message metadata may display a paperclip on a read-only label.
        // The one-attach-control rule still applies everywhere else, including welcome.
        let metadataStart = try XCTUnwrap(pane.range(of: "if let presentation = message.hostedPresentation {"))
        let metadataEnd = try XCTUnwrap(pane.range(of: "if (localCitation == .removed",
            range: metadataStart.upperBound..<pane.endIndex))
        let metadata = pane[metadataStart.lowerBound..<metadataEnd.lowerBound]
        XCTAssertFalse(metadata.contains("Button"))
        XCTAssertFalse(metadata.contains("Menu"))
        XCTAssertFalse(metadata.contains("Toggle"))
        XCTAssertFalse(metadata.contains("Gesture"))
        XCTAssertFalse(pane[..<metadataStart.lowerBound].contains("paperclip"))
        XCTAssertFalse(pane[metadataEnd.lowerBound...].contains("paperclip"))
        XCTAssertFalse(attachments.contains("paperclip"))
    }

    func testAttachMenuOrdersGeneralActionsBeforeProjectActions() throws {
        let source = try viewSource("ChatComposerAttachments")
        let files = try XCTUnwrap(source.range(of: "Button(\"Attach Files or Images…\")"))
        let memory = try XCTUnwrap(source.range(of: "Button(\"Attach Memory Note…\")"))
        let project = try XCTUnwrap(source.range(of: "Section(\"Project\")"))
        let useFile = try XCTUnwrap(source.range(of: "Button(\"Use "))
        let newFile = try XCTUnwrap(source.range(of: "Menu(\"Ask for a New File\")"))
        XCTAssertLessThan(files.lowerBound, memory.lowerBound)
        XCTAssertLessThan(memory.lowerBound, project.lowerBound)
        XCTAssertLessThan(project.lowerBound, useFile.lowerBound)
        XCTAssertLessThan(useFile.lowerBound, newFile.lowerBound)
        XCTAssertTrue(source.contains("if chat.composerMemoryVaultAccess.available(ownerID)"))
        XCTAssertTrue(source.contains("let access = chat.composerMemoryVaultAccess"))
        XCTAssertTrue(source.contains("chat.composerMemoryVaultAccess.grant(selection.ownerID)?.id"))
        XCTAssertTrue(source.contains("if hasOpenProject {\n                Divider()\n                Section(\"Project\")"))
    }

    func testProjectAndGeneralAttachmentAvailabilityAreIndependent() throws {
        let source = try viewSource("ChatComposerAttachments")
        XCTAssertTrue(source.contains("workspace.projects?.selection != nil"))
        XCTAssertTrue(source.contains("disabled || workspace.hasPendingConfirmation || !canUseFileAssistance"))
        XCTAssertTrue(source.contains("chat.isRunning || workspace.isInputFrozen || chat.state == .closed"))
        XCTAssertTrue(source.contains(".disabled(disabled || loading)"))
        XCTAssertTrue(source.contains("let menuDisabled = disabled || (loading && (!hasOpenProject || projectItemsDisabled))"))
        XCTAssertTrue(source.contains(".disabled(menuDisabled)"))
        XCTAssertTrue(source.contains(".disabled(projectItemsDisabled)"))
    }

    func testActiveFileContextRemainsAStatusCard() throws {
        let pane = try viewSource("ChatPaneView")
        let entry = try XCTUnwrap(pane.range(of: "if let context = chat.fileAssistance?.contextPresentation"))
        let call = try XCTUnwrap(pane.range(of: "fileAssistanceStatusCard(context)"))
        XCTAssertLessThan(entry.lowerBound, call.lowerBound)
        let body = try XCTUnwrap(pane.components(separatedBy: "private func fileAssistanceStatusCard").last)
        let card = try XCTUnwrap(body.components(separatedBy: "\n    }").first)
        XCTAssertTrue(card.contains("New file · unsaved draft"))
        XCTAssertTrue(card.contains("Sending shares this captured file text"))
        XCTAssertTrue(card.contains("Single-file proposal mode · project tools paused until this context is removed."))
        XCTAssertFalse(card.contains("Button"))
        XCTAssertFalse(card.contains("Menu"))
    }

    func testModelPickerImmediatelyPrecedesSendOrStop() throws {
        let controls = try bottomRow().split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let action = try XCTUnwrap(controls.firstIndex(of: "primaryAction(chat)"))
        let modelPicker = try XCTUnwrap(controls[..<action].last)
        XCTAssertTrue(modelPicker.hasPrefix("WorkspaceChatModelPicker("))
        XCTAssertEqual(controls.filter { $0 == "primaryAction(chat)" }.count, 1)
        XCTAssertEqual(controls.last, "primaryAction(chat)")
    }

    func testComposerUsesOneCombinedApprovalAndProjectControl() throws {
        let composer = try bottomRow()
        XCTAssertEqual(composer.components(separatedBy: "composerAccessControl(chat").count - 1, 1)
        XCTAssertFalse(composer.contains("approvalModeChip(chat)"))
        XCTAssertFalse(composer.contains("agentAccessControls(chat"))
        let pane = try viewSource("ChatPaneView")
        XCTAssertFalse(pane.contains("ChatProjectAccessMenu("))
    }

    func testCombinedAccessPopoverKeepsProjectActionsAfterApprovalPicker() throws {
        let pane = try viewSource("ChatPaneView")
        let start = try XCTUnwrap(pane.range(of: "private func composerAccessControl("))
        let end = try XCTUnwrap(pane.range(of: "private func projectChatContextControls(",
            range: start.upperBound..<pane.endIndex))
        let control = pane[start.lowerBound..<end.lowerBound]
        let open = try XCTUnwrap(control.range(of: "chat.openProjectFolder"))
        let disconnect = try XCTUnwrap(control.range(of: "Disconnect", range: open.upperBound..<control.endIndex))
        XCTAssertLessThan(open.lowerBound, disconnect.lowerBound)
        XCTAssertTrue(control.contains("ChatComposerAccessPopover("))
        XCTAssertTrue(control.contains("chat.projectPermissions"))
        XCTAssertTrue(control.contains("threadID != nil && !workspace.isInputFrozen"))
        XCTAssertTrue(control.contains("!workspace.canOpenProject(from: chat, allowReopen: true)"))
        XCTAssertFalse(control.contains("Grant Full access again"))
        XCTAssertFalse(control.contains("Open Project Folder…"))
        XCTAssertTrue(pane.contains("Button(\"Reconnect\")"))
        XCTAssertTrue(pane.contains("chat.reconnectProjectAccess"))
        XCTAssertEqual(control.components(separatedBy: "Button(\"Change Project…\"").count - 1, 1)
        XCTAssertEqual(control.components(separatedBy: "Button(\"Disconnect\"").count - 1, 1)
        XCTAssertFalse(control.contains("ChatProjectAccessMenu("))
        let shared = try viewSource("ChatProjectAccessPresentation")
        let popover = try XCTUnwrap(shared.components(separatedBy: "struct ChatComposerAccessPopover<Actions: View>").last)
        let picker = try XCTUnwrap(popover.range(of: "NativeAgentApprovalPicker("))
        let divider = try XCTUnwrap(popover.range(of: "Divider()", range: picker.upperBound..<popover.endIndex))
        let section = try XCTUnwrap(popover.range(of: "Project folder", range: divider.upperBound..<popover.endIndex))
        let actions = try XCTUnwrap(popover.range(of: "actions()", range: section.upperBound..<popover.endIndex))
        XCTAssertLessThan(picker.lowerBound, divider.lowerBound)
        XCTAssertLessThan(divider.lowerBound, section.lowerBound)
        XCTAssertLessThan(section.lowerBound, actions.lowerBound)
        XCTAssertTrue(shared.contains("chat.approvalMode"))
    }

    func testProjectPopoverDoesNotRenderCombinedAccessAndFolderDetail() throws {
        let shared = try viewSource("ChatProjectAccessPresentation")
        let popover = try XCTUnwrap(shared.components(separatedBy: "struct ChatComposerAccessPopover<Actions: View>").last)
        XCTAssertTrue(popover.contains("ChatComposerAccessPopoverPresentation("))
        XCTAssertTrue(popover.contains("Text(presentation.folderName)"))
        XCTAssertFalse(popover.contains("Text(presentation.accessDetail)"))
        XCTAssertFalse(popover.contains("Text(projectDetail)"))
    }

    func testFullAccessPickerSubtitleUsesModeSummary() throws {
        let expected = "Full computer access (elevated risk)"
        XCTAssertEqual(NativeAgentApprovalMode.fullAccess.summary, expected)
        let picker = try viewSource("NativeAgentApprovalPicker")
        XCTAssertTrue(picker.contains("Text(option.summary)"))
        XCTAssertFalse(picker.contains("Unrestricted access to the internet"))
    }

    func testComposerAndAppDoNotExposePromptReactor() throws {
        XCTAssertFalse(try bottomRow().contains("PromptReactor"))
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FusionMac")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "swift" {
            let code = try String(contentsOf: file, encoding: .utf8)
            XCTAssertNil(code.range(of: #"prompt\s*reactor"#, options: [.regularExpression, .caseInsensitive]),
                         "Removed feature is still referenced by \(file.lastPathComponent)")
        }
    }

    func testEmptyChatPlacesDecorativeFusionGlyphAboveHeading() throws {
        let source = try viewSource("ChatPaneView")
        let start = try XCTUnwrap(source.range(of: "private func emptyState("))
        let end = try XCTUnwrap(source.range(of: "private func archiveHistoryPagingControl("))
        let welcome = source[start.upperBound..<end.lowerBound]
        let heading = try XCTUnwrap(welcome.range(of: "What would you like to work on?"))
        let glyph = try XCTUnwrap(welcome.range(of: "FusionGlyph()"))
        XCTAssertLessThan(glyph.lowerBound, heading.lowerBound)
        XCTAssertTrue(welcome.contains("spacing: Spectrum.Space.lg"))
        XCTAssertTrue(welcome.contains(".frame(width: 40, height: 40)"))
        let wordmark = try viewSource("FusionWordmark")
        let shared = try XCTUnwrap(wordmark.range(of: "struct FusionGlyph: View"))
        XCTAssertTrue(wordmark[..<shared.lowerBound].contains("FusionGlyph.draw(in: context)"))
        XCTAssertTrue(wordmark[shared.lowerBound...].contains(".accessibilityHidden(true)"))
    }

    func testThinkingStartsCollapsedWithTrailingChevron() throws {
        let thinking = try viewSource("ChatThinkingView")
        XCTAssertTrue(thinking.contains("expandsByDefault = false"))
        XCTAssertFalse(thinking.contains("DisclosureGroup("))
        let label = try XCTUnwrap(thinking.range(of: "Text(title)"))
        let chevron = try XCTUnwrap(thinking.range(of: "Image(systemName: \"chevron.right\")"))
        XCTAssertLessThan(label.lowerBound, chevron.lowerBound)
        XCTAssertTrue(thinking.contains("rotationEffect("))
    }

    func testComposerShowsDraftContextUsingTheInspectorProjection() throws {
        let pane = try viewSource("ChatPaneView")
        let preview = try XCTUnwrap(pane.range(of: "NativeComposerContextPreviewRow("))
        let next = try XCTUnwrap(pane.range(of: "unassignedChatScope(chat)", range: preview.upperBound..<pane.endIndex))
        let row = pane[preview.lowerBound..<next.lowerBound]
        XCTAssertTrue(row.contains("preview: composerContextPreview"))
        XCTAssertTrue(row.contains("compactionControls(chat, canCompact: canCompact)"))
        XCTAssertTrue(pane.contains("NativeComposerContextInspector(chat: chat, preview: composerContextPreview)"))

        let controlsStart = try XCTUnwrap(pane.range(of: "private func compactionControls("))
        let controlsEnd = try XCTUnwrap(pane.range(of: "private func send(", range: controlsStart.upperBound..<pane.endIndex))
        let controls = pane[controlsStart.lowerBound..<controlsEnd.lowerBound]
        XCTAssertTrue(controls.contains("workspace.canSubmitChat(from: paneID)"))
        XCTAssertTrue(controls.contains("Button(chat.hasComposerInput ? \"Compact and send\" : \"Compact\")"))
        XCTAssertTrue(controls.contains("chat.compaction.working"))
        XCTAssertTrue(controls.contains("chat.compaction.complete"))
        let compact = try XCTUnwrap(controls.range(of: "chat.compactAndContinue {"))
        XCTAssertFalse(controls[..<compact.lowerBound].contains("send(chat)"))
        XCTAssertTrue(controls[compact.upperBound...].contains("send(chat)"))
    }

    func testAutomaticSelectionAndReportedAnswerAreDistinct() throws {
        let picker = try viewSource("ChatModelPicker")
        let pane = try viewSource("ChatPaneView")
        XCTAssertTrue(picker.contains("NativeProviderAutomaticModel"))
        XCTAssertTrue(pane.contains("chat.reply.answeringModel"))
    }

    private func bottomRow() throws -> String {
        let source = try viewSource("ChatPaneView")
        let begin = try XCTUnwrap(source.range(of: "HStack(spacing:", range: try XCTUnwrap(
            source.range(of: "awayRoutePrompt(chat)")).upperBound..<source.endIndex))
        let action = try XCTUnwrap(source.range(of: "primaryAction(chat)", range: begin.upperBound..<source.endIndex))
        let startOfLine = try XCTUnwrap(source[..<begin.lowerBound].lastIndex(of: "\n"))
        let indentation = source[source.index(after: startOfLine)..<begin.lowerBound]
        let end = try XCTUnwrap(source.range(of: "\n\(indentation)}\n", range: action.upperBound..<source.endIndex))
        return String(source[begin.lowerBound..<end.lowerBound])
    }

    private func viewSource(_ name: String) throws -> String {
        let macOS = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: macOS.appendingPathComponent("Sources/FusionMac/Views/\(name).swift"), encoding: .utf8)
    }
}
