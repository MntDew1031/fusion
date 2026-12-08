import AppKit
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceAgentAccessPickerTests: XCTestCase {
    func testCompleteRightsWrapWithoutClippingAtCompactAndNormalPanelWidths() throws {
        for mode in NativeAgentApprovalMode.allCases {
            for width in [CGFloat(640), CGFloat(900)] {
                let panel = NSOpenPanel()
                panel.setContentSize(NSSize(width: width, height: 500))
                WorkspaceAgentAccessPicker.configure(panel, projectName: "Project", allowEditing: true,
                                                     allowCommands: true, approvalMode: mode)
                defer { panel.orderOut(nil) }
                let accessory = try XCTUnwrap(panel.accessoryView)
                accessory.layoutSubtreeIfNeeded()
                let stack = try XCTUnwrap(accessory.subviews.first as? NSStackView)
                let rights = try XCTUnwrap(stack.arrangedSubviews.last as? NSTextField)
                XCTAssertEqual(accessory.frame.width, 360)
                XCTAssertLessThan(accessory.frame.width, width - 160)
                XCTAssertGreaterThan(accessory.frame.height, 100)
                XCTAssertLessThan(accessory.frame.height, 240)
                XCTAssertEqual(rights.maximumNumberOfLines, 0)
                XCTAssertEqual(rights.lineBreakMode, .byWordWrapping)
                let needed = try XCTUnwrap(rights.cell).cellSize(forBounds: NSRect(
                    x: 0,
                    y: 0,
                    width: rights.frame.width,
                    height: 10_000
                ))
                XCTAssertGreaterThanOrEqual(rights.frame.height + 1, needed.height)
                XCTAssertLessThanOrEqual(stack.frame.height, accessory.frame.height + 1)
                XCTAssertTrue(panel.isAccessoryViewDisclosed)
                XCTAssertEqual(panel.prompt, "Allow Access")
                XCTAssertEqual(panel.message, "Select the currently open project folder.")
                // The real native button is hosted by the panel service only after
                // presentation. Its visible position is checked in packaged UI QA;
                // this test bounds the sizing inputs that caused the overflow.
                let promptSize = NSButton(title: panel.prompt!, target: nil, action: nil).fittingSize
                XCTAssertLessThan(promptSize.width, 140)
            }
        }
    }

    func testLongProjectNameCannotExpandAccessoryAndRemainsAccessible() throws {
        let name = String(repeating: "long-project-name-", count: 100)
        let short = WorkspaceAgentAccessPicker.makeAccessory(projectName: "short", allowEditing: true, allowCommands: true)
        let long = WorkspaceAgentAccessPicker.makeAccessory(projectName: name, allowEditing: true, allowCommands: true)
        XCTAssertEqual(long.frame.size, short.frame.size)
        let stack = try XCTUnwrap(long.subviews.first as? NSStackView)
        let project = try XCTUnwrap(stack.arrangedSubviews.first as? NSTextField)
        XCTAssertEqual(project.stringValue, "Project: " + name)
        XCTAssertEqual(project.toolTip, name)
        XCTAssertEqual(project.maximumNumberOfLines, 1)
        XCTAssertEqual(project.lineBreakMode, .byTruncatingMiddle)
        // Auto Layout sizes NSTextField's alignment rectangle. AppKit adds
        // two points of non-content cell padding on either side of its frame;
        // check the actual aligned content bounds, not that padded frame.
        let content = project.convert(project.alignmentRect(forFrame: project.bounds), to: long)
        XCTAssertEqual(content.width, 360)
        XCTAssertGreaterThanOrEqual(content.minX, long.bounds.minX)
        XCTAssertLessThanOrEqual(content.maxX, long.bounds.maxX)
    }

    func testDisclosureMatchesEffectiveRightsIncludingCommandImpliedEdits() {
        let read = WorkspaceAgentAccessPicker.disclosure(allowEditing: false, allowCommands: false)
        let edit = WorkspaceAgentAccessPicker.disclosure(allowEditing: true, allowCommands: false)
        let command = WorkspaceAgentAccessPicker.disclosure(allowEditing: false, allowCommands: true)
        for text in [read, edit, command] {
            XCTAssertTrue(text.contains("send relevant content to the selected model"))
            XCTAssertTrue(text.contains("disconnect, change projects, or close this window"))
        }
        XCTAssertFalse(read.contains("file edits"))
        XCTAssertFalse(read.contains("commands"))
        XCTAssertTrue(edit.contains("move, or rename project files"))
        XCTAssertTrue(edit.contains("without per-action approval"))
        XCTAssertFalse(edit.contains("commands"))
        XCTAssertTrue(command.contains("move, or rename project files"))
        XCTAssertTrue(command.contains("create, modify, or delete project files"))
        XCTAssertTrue(command.contains("Ordinary commands can run without per-command approval"))
        XCTAssertTrue(command.contains("asks before other commands run"))
        XCTAssertTrue(command.contains("limited Docker builds or port-mapped containers"))
        XCTAssertTrue(command.contains("asks before each external Docker action runs"))
    }

    func testFullAccessDisclosureSkipsPromptsWithoutBroadeningScope() {
        let read = WorkspaceAgentAccessPicker.disclosure(
            allowEditing: false,
            allowCommands: false,
            approvalMode: .fullAccess
        )
        let edit = WorkspaceAgentAccessPicker.disclosure(
            allowEditing: true,
            allowCommands: false,
            approvalMode: .fullAccess
        )
        let command = WorkspaceAgentAccessPicker.disclosure(
            allowEditing: true,
            allowCommands: true,
            approvalMode: .fullAccess
        )
        XCTAssertFalse(read.contains("Full Access"))
        XCTAssertFalse(read.contains("per-action approval"))
        XCTAssertTrue(edit.contains("without per-action approval"))
        XCTAssertFalse(edit.contains("Offline commands"))
        XCTAssertTrue(command.contains("without per-command approval"))
        XCTAssertTrue(command.contains("build project images and start limited port-mapped Docker containers"))
        XCTAssertTrue(command.contains("keep its selected local port open until it stops"))
        for text in [edit, command] {
            XCTAssertTrue(text.contains("changes prompts only"))
            XCTAssertTrue(text.contains("macOS"))
            XCTAssertTrue(text.contains("provider limits"))
            XCTAssertTrue(text.contains("disconnect, change projects, or close this window"))
            XCTAssertFalse(text.contains("You review each"))
        }
    }

    func testApproveForMeDisclosesAutomaticEditsAndOrdinaryCommandsAndKeepsOtherReview() {
        let edit = WorkspaceAgentAccessPicker.disclosure(
            allowEditing: true,
            allowCommands: false,
            approvalMode: .approveForMe
        )
        let command = WorkspaceAgentAccessPicker.disclosure(
            allowEditing: true,
            allowCommands: true,
            approvalMode: .approveForMe
        )
        XCTAssertTrue(edit.contains("without per-action approval"))
        XCTAssertTrue(command.contains("without per-action approval"))
        XCTAssertTrue(command.contains("Ordinary commands can run without per-command approval"))
        XCTAssertTrue(command.contains("asks before other commands run"))
        XCTAssertTrue(command.contains("asks before each external Docker action runs"))
        XCTAssertFalse(edit.contains("without per-command approval"))
    }

    func testRememberedProjectDisclosureExplainsGrantRestoration() {
        let read = WorkspaceAgentAccessPicker.disclosure(
            allowEditing: false,
            allowCommands: false,
            remembersAgentReading: true
        )
        let full = WorkspaceAgentAccessPicker.disclosure(
            allowEditing: true,
            allowCommands: true,
            approvalMode: .fullAccess,
            remembersAgentReading: true
        )
        for text in [read, full] {
            XCTAssertTrue(text.contains("remembers agent read access"))
            XCTAssertFalse(text.contains("Access ends when you disconnect"))
        }
        XCTAssertTrue(full.contains("reopen the permissions granted here when you return"))
        XCTAssertTrue(full.contains("without per-action approval"))
        XCTAssertTrue(full.contains("without per-command approval"))
    }
}
