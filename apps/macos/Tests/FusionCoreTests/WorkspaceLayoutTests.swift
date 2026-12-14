import Foundation
import XCTest
@testable import FusionCore

final class WorkspaceLayoutTests: XCTestCase {
    func testDefaultLayoutIsOneFocusedChat() {
        let layout = WorkspaceLayout()

        XCTAssertEqual(layout.panes.map(\.kind), [.chat])
        XCTAssertEqual(layout.focusedPaneID, layout.panes[0].id)
    }

    func testEveryPresetHasItsExpectedPaneKindsAndDistinctIdentities() {
        let expectations: [(LayoutPreset, [PaneKind])] = [
            (.chat, [.chat]),
            (.code, [.code]),
            (.browser, [.browser]),
            (.chatCode, [.chat, .code]),
            (.chatBrowser, [.chat, .browser]),
            (.codeBrowser, [.code, .browser]),
            (.allThree, [.chat, .code, .browser]),
            (.twoChats, [.chat, .chat]),
            (.twoEditors, [.code, .code]),
        ]

        XCTAssertEqual(Set(expectations.map(\.0)), Set(LayoutPreset.allCases))
        for (preset, kinds) in expectations {
            let layout = WorkspaceLayout(preset: preset)
            XCTAssertEqual(layout.panes.map(\.kind), kinds, preset.rawValue)
            XCTAssertEqual(Set(layout.panes.map(\.id)).count, kinds.count, preset.rawValue)
            XCTAssertEqual(layout.focusedPaneID, layout.panes[0].id, preset.rawValue)
        }
    }

    func testRestoringStaleSelectionKeepsTheBrowserPane() throws {
        let saved = WorkspaceLayout(preset: .chatBrowser)
        let chat = saved.panes[0].id
        let browser = saved.panes[1].id
        let stale = UUID().uuidString
        let encoded = try JSONEncoder().encode(saved)
        var snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var panel = try XCTUnwrap(snapshot["workPanel"] as? [String: Any])
        panel["selectedTabID"] = stale
        snapshot["workPanel"] = panel
        snapshot["focusedPaneID"] = stale
        let restored = try JSONDecoder().decode(WorkspaceLayout.self,
            from: JSONSerialization.data(withJSONObject: snapshot))

        XCTAssertEqual(restored.panes, saved.panes)
        XCTAssertEqual(restored.workPanel.selectedTabID, browser)
        XCTAssertEqual(restored.focusedPaneID, chat)
    }

    func testAddingDuplicatePaneCreatesIndependentIdentityAndFocusesIt() throws {
        var layout = WorkspaceLayout()
        let originalID = layout.panes[0].id

        let added = try layout.add(.chat)

        XCTAssertEqual(layout.panes.map(\.kind), [.chat, .chat])
        XCTAssertNotEqual(added.id, originalID)
        XCTAssertEqual(layout.panes[0].id, originalID)
        XCTAssertEqual(layout.focusedPaneID, added.id)
    }

    func testAddingAtLimitFailsWithoutChangingLayout() throws {
        var layout = WorkspaceLayout()
        for _ in 1..<WorkspaceLayout.maximumPaneCount {
            try layout.add(.code)
        }
        let before = layout

        XCTAssertThrowsError(try layout.add(.browser)) { error in
            XCTAssertEqual(error as? WorkspaceLayoutError, .paneLimitReached)
        }
        XCTAssertEqual(layout, before)
        XCTAssertEqual(layout.panes.count, 5)
    }

    func testClosingLastPaneFailsWithoutBlankingWindow() {
        var layout = WorkspaceLayout()
        let before = layout

        XCTAssertThrowsError(try layout.close(id: layout.panes[0].id)) { error in
            XCTAssertEqual(error as? WorkspaceLayoutError, .cannotCloseLastPane)
        }
        XCTAssertEqual(layout, before)
    }

    func testClosingFocusedPaneFocusesNextNeighbor() throws {
        var layout = WorkspaceLayout(preset: .allThree)
        let codeID = layout.panes[1].id
        let browserID = layout.panes[2].id
        try layout.focus(codeID)

        try layout.close(id: codeID)

        XCTAssertEqual(layout.panes.map(\.kind), [.chat, .browser])
        XCTAssertEqual(layout.focusedPaneID, browserID)
    }

    func testClosingFocusedLastPaneFocusesPreviousNeighbor() throws {
        var layout = WorkspaceLayout(preset: .allThree)
        let codeID = layout.panes[1].id
        let browserID = layout.panes[2].id
        try layout.focus(browserID)

        try layout.close(id: browserID)

        XCTAssertEqual(layout.focusedPaneID, codeID)
    }

    func testClosingUnfocusedPanePreservesFocusAndSurvivingIdentities() throws {
        var layout = WorkspaceLayout(preset: .allThree)
        let original = layout.panes

        try layout.close(id: original[1].id)

        XCTAssertEqual(layout.panes, [original[0], original[2]])
        XCTAssertEqual(layout.focusedPaneID, original[0].id)
    }

    func testCloseUnknownPaneFailsWithoutMutation() {
        var layout = WorkspaceLayout(preset: .chatCode)
        let before = layout
        let unknownID = UUID()

        XCTAssertThrowsError(try layout.close(id: unknownID)) { error in
            XCTAssertEqual(error as? WorkspaceLayoutError, .unknownPane(unknownID))
        }
        XCTAssertEqual(layout, before)
    }

    func testMoveUsesFinalIndexAndPreservesIdentityAndFocus() throws {
        var layout = WorkspaceLayout(preset: .allThree)
        let original = layout.panes

        try layout.move(id: original[0].id, to: 2)

        XCTAssertEqual(layout.panes, [original[1], original[2], original[0]])
        XCTAssertEqual(layout.focusedPaneID, original[0].id)

        try layout.move(id: original[0].id, to: 0)
        XCTAssertEqual(layout.panes, original)
    }

    func testMovingToCurrentIndexIsAnExactNoOp() throws {
        var layout = WorkspaceLayout(preset: .allThree)
        let before = layout

        try layout.move(id: layout.panes[1].id, to: 1)

        XCTAssertEqual(layout, before)
    }

    func testMoveRejectsOutOfRangeAndUnknownPaneWithoutMutation() {
        var layout = WorkspaceLayout(preset: .chatCode)
        let before = layout
        for index in [-1, layout.panes.count, Int.max] {
            XCTAssertThrowsError(try layout.move(id: layout.panes[0].id, to: index)) { error in
                XCTAssertEqual(error as? WorkspaceLayoutError, .invalidDestinationIndex(index))
            }
            XCTAssertEqual(layout, before)
        }

        let unknownID = UUID()
        XCTAssertThrowsError(try layout.move(id: unknownID, to: 0)) { error in
            XCTAssertEqual(error as? WorkspaceLayoutError, .unknownPane(unknownID))
        }
        XCTAssertEqual(layout, before)
    }

    func testFocusChangesOnlyFocusedID() throws {
        var layout = WorkspaceLayout(preset: .twoChats)
        let panes = layout.panes

        try layout.focus(panes[1].id)

        XCTAssertEqual(layout.panes, panes)
        XCTAssertEqual(layout.focusedPaneID, panes[1].id)
    }

    func testFocusRejectsUnknownPaneWithoutMutation() {
        var layout = WorkspaceLayout(preset: .allThree)
        let before = layout
        let unknownID = UUID()

        XCTAssertThrowsError(try layout.focus(unknownID)) { error in
            XCTAssertEqual(error as? WorkspaceLayoutError, .unknownPane(unknownID))
        }
        XCTAssertEqual(layout, before)
    }

    func testPresetRetainsMatchingPaneIdentitiesAndSurvivingFocus() throws {
        var layout = WorkspaceLayout(preset: .allThree)
        let original = layout.panes
        try layout.focus(original[2].id)

        layout.apply(preset: .chatBrowser)

        XCTAssertEqual(layout.panes, [original[0], original[2]])
        XCTAssertEqual(layout.focusedPaneID, original[2].id)
    }

    func testPresetRemovingFocusedPaneChoosesFirstAvailablePane() throws {
        var layout = WorkspaceLayout(preset: .allThree)
        let originalChatID = layout.panes[0].id
        try layout.focus(layout.panes[1].id)

        layout.apply(preset: .chatBrowser)

        XCTAssertEqual(layout.focusedPaneID, originalChatID)
    }

    func testDuplicatePresetRetainsBothInstancesInOrderAndIsIdempotent() throws {
        var layout = WorkspaceLayout(preset: .twoChats)
        let original = layout.panes
        try layout.focus(original[1].id)
        try layout.add(.browser)
        try layout.focus(original[1].id)

        layout.apply(preset: .twoChats)

        XCTAssertEqual(layout.panes, original)
        XCTAssertEqual(layout.focusedPaneID, original[1].id)
        let before = layout
        layout.apply(preset: .twoChats)
        XCTAssertEqual(layout, before)
    }

    func testPresetCreatesOnlyMissingInstances() {
        var layout = WorkspaceLayout()
        let firstChat = layout.panes[0]

        layout.apply(preset: .twoChats)

        XCTAssertEqual(layout.panes[0], firstChat)
        XCTAssertNotEqual(layout.panes[1].id, firstChat.id)
        XCTAssertEqual(layout.panes[1].kind, .chat)
    }

    func testReorderingDuplicatePanesDoesNotSwapTheirIdentitiesWhenPresetReapplies() throws {
        var layout = WorkspaceLayout(preset: .twoEditors)
        let original = layout.panes
        try layout.move(id: original[1].id, to: 0)
        try layout.focus(original[1].id)

        layout.apply(preset: .twoEditors)

        XCTAssertEqual(layout.panes, [original[1], original[0]])
        XCTAssertEqual(layout.focusedPaneID, original[1].id)
    }

    func testAllPresetTransitionsPreserveValidBoundsDistinctIDsAndKnownFocus() throws {
        for initialPreset in LayoutPreset.allCases {
            for nextPreset in LayoutPreset.allCases {
                var layout = WorkspaceLayout(preset: initialPreset)
                try layout.focus(layout.panes.last!.id)
                layout.apply(preset: nextPreset)

                XCTAssertEqual(layout.panes.map(\.kind), nextPreset.paneKinds)
                XCTAssertTrue((1...5).contains(layout.panes.count))
                XCTAssertEqual(Set(layout.panes.map(\.id)).count, layout.panes.count)
                XCTAssertTrue(layout.panes.contains(where: { $0.id == layout.focusedPaneID }))
            }
        }
    }

    func testFreshWindowLayoutsHaveIndependentPaneIdentities() throws {
        var firstWindow = WorkspaceLayout(preset: .chatCode)
        let secondWindow = WorkspaceLayout(preset: .chatCode)
        let secondBefore = secondWindow

        XCTAssertTrue(Set(firstWindow.panes.map(\.id)).isDisjoint(with: secondWindow.panes.map(\.id)))
        try firstWindow.add(.browser)
        try firstWindow.close(id: firstWindow.panes[0].id)

        XCTAssertEqual(secondWindow, secondBefore)
        XCTAssertEqual(secondWindow.panes.map(\.kind), [.chat, .code])
    }

    func testCopiedValueCanChangeWithoutMutatingOriginalWindow() throws {
        let original = WorkspaceLayout(preset: .chatCode)
        var separate = original

        try separate.move(id: separate.panes[0].id, to: 1)
        try separate.add(.browser)

        XCTAssertEqual(original.panes.map(\.kind), [.chat, .code])
        XCTAssertEqual(original.focusedPaneID, original.panes[0].id)
        XCTAssertEqual(separate.panes.map(\.kind), [.code, .chat, .browser])
    }

    func testExplicitInitializationRejectsInvalidCountDuplicateAndFocus() {
        let pane = PaneInstance(kind: .chat)
        XCTAssertThrowsError(try WorkspaceLayout(panes: [], focusedPaneID: pane.id))
        XCTAssertThrowsError(try WorkspaceLayout(
            panes: (0..<6).map { _ in PaneInstance(kind: .chat) },
            focusedPaneID: pane.id
        ))
        XCTAssertThrowsError(try WorkspaceLayout(panes: [pane, pane], focusedPaneID: pane.id)) { error in
            XCTAssertEqual(error as? WorkspaceLayoutError, .duplicatePaneID(pane.id))
        }
        let foreignID = UUID()
        XCTAssertThrowsError(try WorkspaceLayout(panes: [pane], focusedPaneID: foreignID)) { error in
            XCTAssertEqual(error as? WorkspaceLayoutError, .unknownPane(foreignID))
        }
    }
}
