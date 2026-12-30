import FusionCore
import XCTest
@testable import FusionMac

final class WorkspaceStoreTests: XCTestCase {
    func testCancellingProjectPickerFromCatalogKeepsTheDestinationPaneAndDraft() async {
        await MainActor.run {
            let store = WorkspaceStore()
            store.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
            let chat = store.layout.panes[0].id
            store.drafts[chat] = "Keep this unsent draft"
            store.add(.code); store.add(.code)
            let layout = store.layout, focus = store.keyboardFocusRequest
            store.select(.memory)
            store.openProject()
            XCTAssertEqual(store.destination, .memory)
            XCTAssertEqual(store.layout, layout)
            XCTAssertEqual(store.keyboardFocusRequest, focus)
            XCTAssertEqual(store.drafts[chat], "Keep this unsent draft")
            XCTAssertEqual(store.projects?.phase, .picking)
            if let request = store.projects?.requestID {
                store.projects?.pickerCancelled(request: request)
            } else {
                XCTFail("The owner picker must have a request")
            }
            XCTAssertEqual(store.destination, .memory)
            XCTAssertEqual(store.layout, layout)
            XCTAssertEqual(store.keyboardFocusRequest, focus)
            XCTAssertEqual(store.drafts[chat], "Keep this unsent draft")
        }
    }

    func testOpenProjectKeepsInitiatingDuplicateCodePaneAndDrafts() async {
        await MainActor.run {
            let store = WorkspaceStore()
            store.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
            let chat = store.layout.panes[0].id
            store.drafts[chat] = "Unsent synthetic draft"
            store.add(.code); store.add(.code)
            let original = store.layout
            let originalFocus = store.keyboardFocusRequest
            store.openProject()
            XCTAssertEqual(store.layout, original)
            XCTAssertEqual(store.keyboardFocusRequest, originalFocus)
            XCTAssertEqual(store.drafts[chat], "Unsent synthetic draft")
            XCTAssertEqual(store.projects?.phase, .picking)
        }
    }

    func testNextPaneRequestsActualKeyboardTarget() async {
        await MainActor.run {
            let store = WorkspaceStore()
            store.requestPreset(.twoChats)
            let panes = store.layout.panes
            store.focus(panes[0].id)
            store.focusNextPane()
            XCTAssertEqual(store.layout.focusedPaneID, panes[1].id)
            XCTAssertEqual(store.keyboardFocusRequest?.paneID, panes[1].id)
            store.focusNextPane()
            XCTAssertEqual(store.keyboardFocusRequest?.paneID, panes[0].id)
        }
    }

    func testRefocusingSamePaneStillIssuesNewRequest() async {
        await MainActor.run {
            let store = WorkspaceStore()
            let pane = store.layout.panes[0]
            store.focus(pane.id)
            let firstRequest = store.keyboardFocusRequest
            store.focus(pane.id)
            XCTAssertNotEqual(store.keyboardFocusRequest, firstRequest)
            XCTAssertEqual(store.keyboardFocusRequest?.paneID, pane.id)
        }
    }

    func testNativeFocusUpdatesLogicalStateWithoutFeedbackRequest() async {
        await MainActor.run {
            let store = WorkspaceStore()
            store.requestPreset(.twoChats)
            let request = store.keyboardFocusRequest
            let second = store.layout.panes[1]
            store.recordKeyboardFocus(second.id)
            XCTAssertEqual(store.layout.focusedPaneID, second.id)
            XCTAssertEqual(store.keyboardFocusRequest, request)
        }
    }

    func testFocusFromMemoryReturnsToVisibleWorkbench() async {
        await MainActor.run {
            let store = WorkspaceStore()
            store.add(.code)
            store.select(.memory)
            store.focusNextPane()
            XCTAssertEqual(store.destination, .chat)
            XCTAssertEqual(store.keyboardFocusRequest?.paneID, store.layout.focusedPaneID)
        }
    }

    func testCloseDraftCancelPreservesIdentityAndContent() async {
        await MainActor.run {
            let store = WorkspaceStore()
            store.requestPreset(.twoChats)
            let original = store.layout
            let pane = original.panes[0]
            store.drafts[pane.id] = "Keep this draft"
            store.requestClose(pane.id)
            XCTAssertTrue(store.isConfirmingChange)
            XCTAssertEqual(store.layout, original)
            store.cancelPendingChange()
            store.confirmPendingChange()
            XCTAssertEqual(store.layout, original)
            XCTAssertEqual(store.drafts[pane.id], "Keep this draft")
            XCTAssertNil(store.pendingChange)
        }
    }

    func testCloseDraftDiscardWorksAfterPresentationDismisses() async {
        await MainActor.run {
            let store = WorkspaceStore()
            store.requestPreset(.twoChats)
            let pane = store.layout.panes[0]
            let remaining = store.layout.panes[1]
            store.drafts[pane.id] = "Discard this draft"
            store.drafts[remaining.id] = "Keep sibling draft"
            store.requestClose(pane.id)
            store.isConfirmingChange = false // SwiftUI may dismiss before action.
            store.confirmPendingChange()
            XCTAssertEqual(store.layout.panes, [remaining])
            XCTAssertNil(store.drafts[pane.id])
            XCTAssertEqual(store.drafts[remaining.id], "Keep sibling draft")
            XCTAssertNil(store.pendingChange)
            XCTAssertEqual(store.keyboardFocusRequest?.paneID, remaining.id)
        }
    }

    func testPresetDraftCancelPreservesAllPanes() async {
        await MainActor.run {
            let store = WorkspaceStore()
            store.requestPreset(.twoChats)
            let original = store.layout
            for pane in original.panes { store.drafts[pane.id] = "Draft \(pane.id)" }
            let drafts = store.drafts
            store.requestPreset(.code)
            XCTAssertTrue(store.isConfirmingChange)
            store.cancelPendingChange()
            store.confirmPendingChange()
            XCTAssertEqual(store.layout, original)
            XCTAssertEqual(store.drafts, drafts)
        }
    }

    func testPresetDiscardOnlyRemovesDepartingDrafts() async {
        await MainActor.run {
            let store = WorkspaceStore()
            store.requestPreset(.twoChats)
            let retained = store.layout.panes[0]
            let departing = store.layout.panes[1]
            store.drafts[retained.id] = "Retain"
            store.drafts[departing.id] = "Discard"
            store.requestPreset(.chatCode)
            store.isConfirmingChange = false
            store.confirmPendingChange()
            XCTAssertEqual(store.layout.panes.map(\.kind), [.chat, .code])
            XCTAssertEqual(store.layout.panes[0].id, retained.id)
            XCTAssertEqual(store.drafts[retained.id], "Retain")
            XCTAssertNil(store.drafts[departing.id])
        }
    }

    func testSeparateWindowsNeverShareDraftsSelectionOrFocus() async {
        await MainActor.run {
            let first = WorkspaceStore()
            let second = WorkspaceStore()
            let secondLayout = second.layout
            first.add(.chat)
            first.drafts[first.layout.focusedPaneID] = "Window one only"
            first.select(.memory)
            XCTAssertEqual(second.layout, secondLayout)
            XCTAssertTrue(second.drafts.isEmpty)
            XCTAssertNil(second.projects)
            XCTAssertEqual(second.projectName, "No project selected")
            XCTAssertNil(second.keyboardFocusRequest)
            XCTAssertEqual(second.destination, .chat)
        }
    }
}
