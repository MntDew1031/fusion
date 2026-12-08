import AppKit
import Observation
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class NativeExplorerSplitViewTests: XCTestCase {
    private struct RoleProbe: NSViewRepresentable {
        @Environment(\.workspacePaneRole) private var role
        func makeNSView(context: Context) -> NSTextField { NSTextField(string: "Unsaved input") }
        func updateNSView(_ view: NSTextField, context: Context) { view.backgroundColor = NSColor(role.background) }
    }

    func testRoleChangesKeepHostedInputAndSavedDivider() throws {
        let split = NativeExplorerSplitView.Container(explorer: AnyView(RoleProbe()), editor: AnyView(RoleProbe()))
        split.updatePaneRole(.contextual)
        var saved: [Double] = []
        split.configure(preferredWidth: 300) { saved.append($0) }
        let window = makeWindow(split, width: 1000)
        defer { window.orderOut(nil) }
        split.layoutSubtreeIfNeeded()
        func fields(_ view: NSView) -> [NSTextField] {
            (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields)
        }
        let original = fields(split)
        XCTAssertEqual(original.count, 2)
        original.forEach { $0.stringValue = "Retained draft" }
        for role in [WorkspacePaneRole.primary, .contextual, .contextual] {
            split.updatePaneRole(role)
            split.layoutSubtreeIfNeeded()
            let current = fields(split)
            XCTAssertEqual(current.map(ObjectIdentifier.init), original.map(ObjectIdentifier.init))
            XCTAssertTrue(current.allSatisfy { $0.stringValue == "Retained draft" })
            XCTAssertEqual(split.explorerWidthForTesting, 300, accuracy: 1)
        }
        XCTAssertTrue(saved.isEmpty)
    }

    @Observable final class ExplorerPhase {
        var showsTree = false
    }

    private struct ExplorerContent: View {
        let phase: ExplorerPhase

        var body: some View {
            if phase.showsTree {
                List(0..<20, id: \.self) { Text("A file with a long name \($0)") }
            } else {
                Text("Opening folder…").frame(maxWidth: .infinity)
            }
        }
    }

    func testInitialWidthSurvivesOperationToTreeWithoutSavingIncidentalLayout() async {
        let phase = ExplorerPhase()
        let split = NativeExplorerSplitView.Container(
            explorer: AnyView(ExplorerContent(phase: phase)), editor: AnyView(Text("Editor")))
        var saved: [Double] = []
        split.configure(preferredWidth: 0) { saved.append($0) }
        let window = makeWindow(split, width: 1000)
        defer { window.orderOut(nil) }

        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(split.explorerWidthForTesting, 260, accuracy: 1)
        phase.showsTree = true
        window.contentView?.layoutSubtreeIfNeeded()
        await Task.yield()
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(split.explorerWidthForTesting, 260, accuracy: 1)
        XCTAssertTrue(saved.isEmpty)
    }

    func testSavedWidthSurvivesNarrowWindowAndReopen() {
        let split = NativeExplorerSplitView.Container(
            explorer: AnyView(Text("Explorer")), editor: AnyView(Text("Editor")))
        var saved: [Double] = []
        split.configure(preferredWidth: 340) { saved.append($0) }
        let window = makeWindow(split, width: 1000)
        defer { window.orderOut(nil) }

        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(split.explorerWidthForTesting, 340, accuracy: 1)
        window.setContentSize(NSSize(width: 620, height: 500))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(split.explorerWidthForTesting, 219, accuracy: 1)
        window.setContentSize(NSSize(width: 1000, height: 500))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(split.explorerWidthForTesting, 340, accuracy: 1)
        XCTAssertTrue(saved.isEmpty)

        let reopened = NativeExplorerSplitView.Container(
            explorer: AnyView(Text("Explorer")), editor: AnyView(Text("Editor")))
        reopened.configure(preferredWidth: 160) { saved.append($0) }
        let reopenedWindow = makeWindow(reopened, width: 1000)
        defer { reopenedWindow.orderOut(nil) }
        reopenedWindow.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(reopened.explorerWidthForTesting, 160, accuracy: 1)
    }

    func testDividerResizeWritesOnlyUserChosenWidth() async {
        let split = NativeExplorerSplitView.Container(
            explorer: AnyView(Text("Explorer")), editor: AnyView(Text("Editor")))
        let resized = expectation(description: "Divider width persisted")
        var saved = 0.0
        split.configure(preferredWidth: 0) { width in saved = width; resized.fulfill() }
        let window = makeWindow(split, width: 1000)
        defer { window.orderOut(nil) }
        window.contentView?.layoutSubtreeIfNeeded()

        split.setPosition(180, ofDividerAt: 0)
        await fulfillment(of: [resized], timeout: 1)
        XCTAssertEqual(saved, 180, accuracy: 1)
        split.configure(preferredWidth: saved) { _ in XCTFail("Binding update is not another resize") }
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(split.explorerWidthForTesting, 180, accuracy: 1)
    }

    private func makeWindow(_ split: NSSplitView, width: CGFloat) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 500),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = split
        return window
    }
}
