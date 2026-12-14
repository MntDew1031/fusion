import Foundation
import XCTest
@testable import FusionCore

final class WorkspaceLayoutPersistenceTests: XCTestCase {
    func testLegacyTaskPaneRestoresAsChatWithoutChangingPresentationIdentity() throws {
        var original = WorkspaceLayout(preset: .chatCode)
        let task = try original.add(.localWorker)
        XCTAssertEqual(original.workPanel.selectedTabID, task.id)
        let saved = try JSONDecoder().decode(WorkspaceLayout.self, from: JSONEncoder().encode(original))

        XCTAssertEqual(saved, original)
        let restored = saved.restoringLegacyTaskPanesAsChats()
        XCTAssertEqual(restored.panes.map(\.id), original.panes.map(\.id))
        XCTAssertEqual(restored.panes.map(\.kind), [.chat, .code, .chat])
        XCTAssertEqual(restored.focusedPaneID, task.id)
        XCTAssertEqual(restored.workPanel, original.workPanel)
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceLayout.self, from: JSONEncoder().encode(restored)), restored)

        try original.setWorkPanelCollapsed(true)
        let collapsed = original.restoringLegacyTaskPanesAsChats()
        XCTAssertTrue(collapsed.workPanel.isPanelCollapsed)
        XCTAssertEqual(collapsed.workPanel.selectedTabID, task.id)
        XCTAssertEqual(collapsed.focusedPaneID, original.focusedPaneID)
    }

    func testRoundtripPreservesEveryIdentityOrderKindAndFocus() throws {
        var original = WorkspaceLayout(preset: .twoChats)
        try original.add(.browser)
        try original.add(.code)
        try original.move(id: original.panes[0].id, to: 3)
        try original.focus(original.panes[1].id)

        let data = try JSONEncoder().encode(original)
        let restored = try JSONDecoder().decode(WorkspaceLayout.self, from: data)

        XCTAssertEqual(restored, original)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["schemaVersion"] as? Int, 3)
        XCTAssertEqual(Set(object.keys), ["schemaVersion", "panes", "focusedPaneID", "workPanel"])
    }

    func testAllPresetRoundtripsPreserveDuplicateIdentities() throws {
        for preset in LayoutPreset.allCases {
            let original = WorkspaceLayout(preset: preset)
            let restored = try JSONDecoder().decode(
                WorkspaceLayout.self,
                from: JSONEncoder().encode(original)
            )
            XCTAssertEqual(restored, original, preset.rawValue)
        }
    }

    func testMaximumPaneCountCanBeRestoredWithoutDroppingAnyPane() throws {
        var original = WorkspaceLayout(preset: .allThree)
        try original.add(.chat)
        try original.add(.code)

        let restored = try JSONDecoder().decode(
            WorkspaceLayout.self,
            from: JSONEncoder().encode(original)
        )

        XCTAssertEqual(restored, original)
        XCTAssertEqual(restored.panes.count, WorkspaceLayout.maximumPaneCount)
    }

    func testSplitTracksIdentityAcrossFocusReorderAndRoundTrip() throws {
        var layout = WorkspaceLayout(preset: .chatCode)
        let codeSelection = layout.workPanel.selectedTabID
        try layout.add(.terminal)
        try layout.focus(try XCTUnwrap(codeSelection))
        let primary = layout.workPanel.primaryPaneID
        let code = try XCTUnwrap(layout.panes.first { $0.kind == .code }?.id)
        let terminal = try XCTUnwrap(layout.panes.first { $0.kind == .terminal }?.id)
        try layout.setSplitPane(terminal)
        XCTAssertEqual(layout.workPanel.selectedTabID, code)
        XCTAssertEqual(layout.focusedPaneID, terminal)
        try layout.focus(code)
        try layout.focus(terminal)
        XCTAssertEqual(layout.workPanel.selectedTabID, code)
        try layout.move(id: terminal, to: 0)
        XCTAssertEqual(layout.panes.first?.id, terminal)
        XCTAssertEqual(layout.workPanel.primaryPaneID, primary)
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceLayout.self, from: JSONEncoder().encode(layout)), layout)
        try layout.close(id: code)
        XCTAssertNil(layout.splitPaneID)
        XCTAssertEqual(layout.workPanel.selectedTabID, terminal)
        XCTAssertEqual(layout.focusedPaneID, terminal)
        XCTAssertThrowsError(try layout.setSplitPane(primary))
    }

    func testPoppedPaneFrameRoundTripsAndCannotNameAnotherWindowsPane() throws {
        var original = WorkspaceLayout(preset: .twoEditors)
        let pane = original.panes[1].id
        let frame = try XCTUnwrap(WorkspacePaneFrame(x: -240, y: 140, width: 640, height: 460))
        try original.focus(pane)
        try original.setPoppedPane(pane, frame: frame)
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceLayout.self, from: JSONEncoder().encode(original)), original)
        XCTAssertThrowsError(try original.setPoppedPane(UUID(), frame: frame))
        XCTAssertNil(WorkspacePaneFrame(x: .infinity, y: 0, width: 640, height: 460))
        try original.close(id: pane)
        XCTAssertTrue(original.poppedPanes.isEmpty)
    }

    func testVersionTwoMigratesWithoutLosingPaneIdentity() throws {
        let original = WorkspaceLayout(preset: .allThree)
        let data = try JSONEncoder().encode(original)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["schemaVersion"] = 2
        let versionTwo = try JSONSerialization.data(withJSONObject: object)
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceLayout.self, from: versionTwo), original)
    }

    func testUnknownOrMissingSchemaVersionFailsInsteadOfReplacingState() throws {
        for version in [0, 4, -1, Int.max] {
            try assertMalformed { $0["schemaVersion"] = version }
        }
        try assertMalformed { $0.removeValue(forKey: "schemaVersion") }
        try assertMalformed { $0["schemaVersion"] = "1" }
        try assertMalformed { $0["schemaVersion"] = true }
    }

    func testStaleFocusRestoresAndMissingOrMalformedFocusFails() throws {
        let layout = WorkspaceLayout(preset: .chatCode)
        let encoded = try JSONEncoder().encode(layout)
        var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        wire["focusedPaneID"] = UUID().uuidString
        let restored = try JSONDecoder().decode(WorkspaceLayout.self, from: JSONSerialization.data(withJSONObject: wire))
        XCTAssertEqual(restored, layout)

        try assertMalformed { $0.removeValue(forKey: "focusedPaneID") }
        try assertMalformed { $0["focusedPaneID"] = "not-an-id" }
        try assertMalformed { $0["focusedPaneID"] = NSNull() }
    }

    func testEmptyOversizedOrMissingPaneListFails() throws {
        try assertMalformed { $0["panes"] = [] }
        try assertMalformed { object in
            object["panes"] = (0..<6).map { _ in
                ["id": UUID().uuidString, "kind": "chat"]
            }
        }
        try assertMalformed { $0.removeValue(forKey: "panes") }
        try assertMalformed { $0["panes"] = "chat" }
    }

    func testDuplicatePaneIDsFailRatherThanCollapsingThem() throws {
        try assertMalformed { object in
            let panes = object["panes"] as! [[String: Any]]
            object["panes"] = [panes[0], panes[0]]
        }
    }

    func testUnknownKindOrMissingPaneIdentityFails() throws {
        try assertMalformed { object in
            var panes = object["panes"] as! [[String: Any]]
            panes[0]["kind"] = "future-pane"
            object["panes"] = panes
        }
        try assertMalformed { object in
            var panes = object["panes"] as! [[String: Any]]
            panes[0].removeValue(forKey: "id")
            object["panes"] = panes
        }
        try assertMalformed { object in
            var panes = object["panes"] as! [[String: Any]]
            panes[0]["id"] = "invalid"
            object["panes"] = panes
        }
    }

    func testUnknownRestoreFieldsFailInsteadOfSilentlyDiscardingData() throws {
        try assertMalformed { $0["credential"] = "must-not-be-restored" }
        try assertMalformed { object in
            var panes = object["panes"] as! [[String: Any]]
            panes[0]["threadID"] = "unimplemented-state"
            object["panes"] = panes
        }
    }

    func testMalformedJSONAndWrongTopLevelFail() {
        for source in ["{", "null", "[]", "{}", "\"chat\""] {
            XCTAssertThrowsError(try JSONDecoder().decode(WorkspaceLayout.self, from: Data(source.utf8)))
        }
    }

    private func assertMalformed(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ mutate: (inout [String: Any]) -> Void
    ) throws {
        let data = try JSONEncoder().encode(WorkspaceLayout(preset: .chatCode))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        mutate(&object)
        let malformed = try JSONSerialization.data(withJSONObject: object)
        XCTAssertThrowsError(
            try JSONDecoder().decode(WorkspaceLayout.self, from: malformed),
            file: file,
            line: line
        )
    }
}
