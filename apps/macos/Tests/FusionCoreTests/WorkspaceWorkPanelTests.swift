import Foundation
import XCTest
@testable import FusionCore

final class WorkspaceWorkPanelTests: XCTestCase {
    func testEveryLegacyPresetMigratesWithoutLosingIDsOrderOrFocus() throws {
        for preset in LayoutPreset.allCases {
            let initial = WorkspaceLayout(preset: preset)
            for pane in initial.panes {
                let wire: [String: Any] = ["schemaVersion": 1, "panes": initial.panes.map {
                    ["id": $0.id.uuidString, "kind": $0.kind.rawValue]
                }, "focusedPaneID": pane.id.uuidString]
                let migrated = try JSONDecoder().decode(WorkspaceLayout.self, from: JSONSerialization.data(withJSONObject: wire))
                XCTAssertEqual(migrated.panes, initial.panes)
                XCTAssertEqual(migrated.focusedPaneID, pane.id)
                let primary = initial.panes.first { $0.kind == .chat } ?? initial.panes[0]
                XCTAssertEqual(migrated.workPanel.primaryPaneID, primary.id)
                if pane.id != primary.id { XCTAssertEqual(migrated.workPanel.selectedTabID, pane.id) }
                XCTAssertEqual(try roundTrip(migrated), migrated)
            }
        }
    }

    func testHiddenTabsCountTowardLimitAndFocusRevealsOnlyExistingIDs() throws {
        var layout = WorkspaceLayout()
        let main = layout.panes[0]
        let code = try layout.add(.code)
        _ = try layout.add(.chat); _ = try layout.add(.code); _ = try layout.add(.browser)
        try layout.setWorkPanelCollapsed(true)
        XCTAssertFalse(layout.isWorkPanelVisible)
        XCTAssertEqual(layout.focusedPaneID, main.id)
        let before = layout
        XCTAssertThrowsError(try layout.add(.chat))
        XCTAssertThrowsError(try layout.selectWorkTab(UUID()))
        XCTAssertThrowsError(try layout.selectWorkTab(main.id))
        XCTAssertEqual(layout, before)
        try layout.focus(code.id)
        XCTAssertTrue(layout.isWorkPanelVisible)
        XCTAssertEqual(layout.workPanel.selectedTabID, code.id)
        XCTAssertEqual(layout.panes, before.panes)
        XCTAssertEqual(try roundTrip(layout), layout)
    }

    func testRoleExchangeAndReorderKeepRegistryAndSelection() throws {
        var layout = WorkspaceLayout(preset: .allThree)
        let original = layout.panes
        try layout.useAsPrimary(original[1].id)
        XCTAssertEqual(layout.panes, original)
        XCTAssertEqual(layout.workPanel.primaryPaneID, original[1].id)
        XCTAssertEqual(layout.workPanel.selectedTabID, original[0].id)
        XCTAssertEqual(layout.focusedPaneID, original[1].id)
        try layout.move(id: original[2].id, to: 0)
        XCTAssertEqual(layout.workPanel.selectedTabID, original[0].id)
        XCTAssertEqual(Set(layout.panes.map(\.id)), Set(original.map(\.id)))
        XCTAssertEqual(try roundTrip(layout), layout)
    }

    func testCloseSelectsAdjacentTabAndLastTabCollapsesWithoutRemovingMain() throws {
        var layout = WorkspaceLayout(preset: .chat)
        let main = layout.panes[0].id
        let a = try layout.add(.code), b = try layout.add(.chat), c = try layout.add(.code)
        try layout.selectWorkTab(b.id)
        try layout.close(id: b.id)
        XCTAssertEqual(layout.workPanel.selectedTabID, c.id)
        XCTAssertEqual(layout.focusedPaneID, c.id)
        try layout.close(id: c.id)
        XCTAssertEqual(layout.workPanel.selectedTabID, a.id)
        try layout.close(id: a.id)
        XCTAssertEqual(layout.panes.map(\.id), [main])
        XCTAssertNil(layout.workPanel.selectedTabID)
        XCTAssertFalse(layout.isWorkPanelVisible)
        XCTAssertEqual(layout.focusedPaneID, main)
        XCTAssertThrowsError(try layout.close(id: main))
        XCTAssertEqual(try roundTrip(layout), layout)
    }

    func testClosingPrimaryPromotesSelectedExistingPaneAndPresetsRetainMatchingIDs() throws {
        var layout = WorkspaceLayout(preset: .allThree)
        let main = layout.panes[0].id, code = layout.panes[1].id, browser = layout.panes[2].id
        try layout.selectWorkTab(code)
        try layout.close(id: main)
        XCTAssertEqual(layout.workPanel.primaryPaneID, code)
        XCTAssertEqual(layout.workPanel.selectedTabID, browser)
        XCTAssertEqual(layout.focusedPaneID, code)
        layout.apply(preset: .code)
        XCTAssertEqual(layout.panes.map(\.id), [code])
        XCTAssertEqual(layout.workPanel.primaryPaneID, code)
        XCTAssertNil(layout.workPanel.selectedTabID)
        XCTAssertEqual(try roundTrip(layout), layout)
    }

    func testClosingPrimaryKeepsFocusOnPromotedPaneFromEveryPriorFocusState() throws {
        for prior in ["primary", "selected", "collapsed"] {
            var layout = WorkspaceLayout(preset: .allThree)
            let main = layout.panes[0].id, code = layout.panes[1].id, browser = layout.panes[2].id
            try layout.selectWorkTab(code)
            if prior == "primary" { try layout.focus(main) }
            if prior == "collapsed" { try layout.setWorkPanelCollapsed(true) }
            try layout.close(id: main)
            XCTAssertEqual(layout.workPanel.primaryPaneID, code, prior)
            XCTAssertEqual(layout.workPanel.selectedTabID, browser, prior)
            XCTAssertEqual(layout.focusedPaneID, code, prior)
            XCTAssertEqual(layout.workPanel.isPanelCollapsed, prior == "collapsed", prior)
            XCTAssertEqual(try roundTrip(layout), layout)
        }
    }

    func testCurrentSchemaRejectsForeignDuplicateMissingAndInconsistentPresentation() throws {
        let layout = WorkspaceLayout(preset: .chatCode)
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(layout)) as? [String: Any])
        let panel = try XCTUnwrap(original["workPanel"] as? [String: Any])
        var variants: [[String: Any]] = []
        var missing = original; missing.removeValue(forKey: "workPanel"); variants.append(missing)
        var future = original; future["schemaVersion"] = WorkspaceLayout.currentSchemaVersion + 1; variants.append(future)
        var unknown = original; unknown["newAuthority"] = true; variants.append(unknown)
        for (key, value) in [("primaryPaneID", UUID().uuidString), ("selectedTabID", layout.panes[0].id.uuidString)] {
            var bad = original, changed = panel; changed[key] = value; bad["workPanel"] = changed; variants.append(bad)
        }
        var noSelection = original, omitted = panel; omitted.removeValue(forKey: "selectedTabID")
        noSelection["workPanel"] = omitted; variants.append(noSelection)
        var hiddenFocus = original, hidden = panel; hidden["isPanelCollapsed"] = true
        hiddenFocus["workPanel"] = hidden; hiddenFocus["focusedPaneID"] = layout.panes[1].id.uuidString; variants.append(hiddenFocus)
        let originalPanes = try XCTUnwrap(original["panes"] as? [[String: Any]])
        var duplicate = original; duplicate["panes"] = originalPanes + [originalPanes[0]]
        variants.append(duplicate)
        var staleSelection = original
        var stalePanel = panel
        stalePanel["selectedTabID"] = UUID().uuidString
        staleSelection["workPanel"] = stalePanel
        let restored = try JSONDecoder().decode(WorkspaceLayout.self,
            from: JSONSerialization.data(withJSONObject: staleSelection))
        XCTAssertEqual(restored, layout)

        for wire in variants {
            XCTAssertThrowsError(try JSONDecoder().decode(WorkspaceLayout.self, from: JSONSerialization.data(withJSONObject: wire)))
        }
    }

    func testLegacyCannotSmuggleNewPresentationAndFivePaneBoundaryRemainsBounded() throws {
        var layout = WorkspaceLayout(preset: .allThree)
        _ = try layout.add(.chat); _ = try layout.add(.code)
        var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(layout)) as? [String: Any])
        wire["schemaVersion"] = 1
        XCTAssertThrowsError(try JSONDecoder().decode(WorkspaceLayout.self, from: JSONSerialization.data(withJSONObject: wire)))
        wire.removeValue(forKey: "workPanel")
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceLayout.self, from: JSONSerialization.data(withJSONObject: wire)).panes, layout.panes)
        var panes = wire["panes"] as! [[String: Any]]
        panes.append(["id": UUID().uuidString, "kind": "code"]); wire["panes"] = panes
        XCTAssertThrowsError(try JSONDecoder().decode(WorkspaceLayout.self, from: JSONSerialization.data(withJSONObject: wire)))
    }

    func testMixedMutationSequencesAlwaysEncodeAValidStateAndFailuresAreAtomic() throws {
        for preset in LayoutPreset.allCases {
            var layout = WorkspaceLayout(preset: preset)
            var random: UInt64 = 0x12345678
            for _ in 0..<500 {
                random = random &* 6364136223846793005 &+ 1
                let choice = Int((random >> 32) % 8)
                let pane = layout.panes[Int(random % UInt64(layout.panes.count))]
                let before = layout
                do {
                    switch choice {
                    case 0: _ = try layout.add(PaneKind.allCases[Int(random % 3)])
                    case 1: try layout.close(id: pane.id)
                    case 2: try layout.focus(pane.id)
                    case 3: try layout.selectWorkTab(pane.id)
                    case 4: try layout.useAsPrimary(pane.id)
                    case 5: try layout.setWorkPanelCollapsed(random.isMultiple(of: 2))
                    case 6: try layout.move(id: pane.id, to: Int((random >> 16) % UInt64(layout.panes.count)))
                    default: layout.apply(preset: LayoutPreset.allCases[Int(random % UInt64(LayoutPreset.allCases.count))])
                    }
                } catch { XCTAssertEqual(layout, before, "Failed mutation must not partially change registry/presentation") }
                XCTAssertEqual(try roundTrip(layout), layout)
            }
        }
    }

    private func roundTrip(_ layout: WorkspaceLayout) throws -> WorkspaceLayout {
        try JSONDecoder().decode(WorkspaceLayout.self, from: JSONEncoder().encode(layout))
    }
}
