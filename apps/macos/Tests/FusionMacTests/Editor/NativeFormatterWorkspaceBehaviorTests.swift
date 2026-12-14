import AppKit
import SwiftUI
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeFormatterWorkspaceBehaviorTests: XCTestCase {
    func testToolbarRepeatedSwiftAvailabilityReadsStayDisabledWhileChecking() throws {
        let workspace = WorkspaceStore()
        let probeGate = DispatchSemaphore(value: 0)
        defer { probeGate.signal() }
        let availability = NativeSwiftFormatAvailability(probe: {
            probeGate.wait()
            return true
        })
        workspace.swiftFormatAvailability = availability
        let harness = RecoveryHarness()
        workspace.projects = harness.services.makeWindow()
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.add(.code)
        let pane = try XCTUnwrap(workspace.projects?.editors.pane(paneID: workspace.layout.focusedPaneID))
        let buffer = try pane.insert(EditorDocument(baseline: EditorTextCodec.decode(Data("let x=1".utf8))),
                                     displayName: "probe.swift")
        defer { buffer.session.dispose() }
        availability.startIfNeeded()
        let host = NSHostingView(rootView: NativeEditorFileToolbarActions(workspace: workspace,
            pane: pane, buffer: buffer))
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 48)
        host.layoutSubtreeIfNeeded()
        for _ in 0..<3 {
            XCTAssertFalse(workspace.canFormatFocusedDocument)
            XCTAssertEqual(workspace.focusedDocumentFormatUnavailableReason,
                           "Checking for Swift formatter…")
        }
    }
}
