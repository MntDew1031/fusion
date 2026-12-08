import FusionCore
import XCTest
@testable import FusionMac

/// These tests create presentation intents only; no folder grant or storage IO.
@MainActor
final class WorkspaceProjectConfirmationTests: XCTestCase {
    func testForgetIntentRequiresExactWindowAndUnchangedRecoveryGenerationAfterUnlock() throws {
        let windowID = UUID(), generation = UUID()
        let intent = WorkspaceStore.PendingProjectForget(project: try record(), windowID: windowID,
            profileRecoveryGeneration: generation)
        XCTAssertTrue(intent.isCurrent(windowID: windowID, generation: generation, canChooseFolder: true))
        XCTAssertFalse(intent.isCurrent(windowID: UUID(), generation: generation, canChooseFolder: true))
        XCTAssertFalse(intent.isCurrent(windowID: windowID, generation: generation, canChooseFolder: false))
        XCTAssertFalse(intent.isCurrent(windowID: windowID, generation: UUID(), canChooseFolder: true),
                       "Returning to idle after recovery must not revive an old Forget confirmation")
    }

    func testLateForgetCallbacksCannotConsumeANewerIntent() throws {
        let services = NativeProjectServices(profileID: LocalProfileID()), workspace = WorkspaceStore()
        workspace.projects = services.makeWindow()
        workspace.requestProjectForget(try record())
        let first = try XCTUnwrap(workspace.pendingProjectForget)
        workspace.cancelProjectForget(first.id)
        workspace.requestProjectForget(try record())
        let second = try XCTUnwrap(workspace.pendingProjectForget)
        workspace.cancelProjectForget(first.id)
        XCTAssertNil(workspace.confirmProjectForget(first.id))
        XCTAssertEqual(workspace.pendingProjectForget?.id, second.id)
        XCTAssertTrue(workspace.isConfirmingProjectForget)
        workspace.cancelProjectForget(second.id)
    }

    func testPassiveForgetDialogDismissalDoesNotEraseIntentOrAdmitAnotherModal() throws {
        let services = NativeProjectServices(profileID: LocalProfileID()), workspace = WorkspaceStore()
        workspace.projects = services.makeWindow()
        workspace.requestProjectForget(try record())
        let intent = try XCTUnwrap(workspace.pendingProjectForget)
        workspace.isConfirmingProjectForget = false
        XCTAssertTrue(workspace.hasPendingConfirmation)
        workspace.openProject()
        workspace.requestProfileRecovery(using: services)
        XCTAssertNil(services.recoveryConfirmation)
        XCTAssertEqual(workspace.projects?.phase, .idle)
        XCTAssertNil(workspace.projects?.requestID)
        XCTAssertEqual(workspace.pendingProjectForget?.id, intent.id)
        workspace.cancelProjectForget(intent.id)
        XCTAssertFalse(workspace.hasPendingConfirmation)
    }

    func testPendingDraftConfirmationCannotBeCoveredByFolderOrForgetDialog() throws {
        let services = NativeProjectServices(profileID: LocalProfileID()), workspace = WorkspaceStore()
        workspace.projects = services.makeWindow()
        workspace.requestPreset(.twoChats)
        let pane = workspace.layout.panes[0].id
        workspace.drafts[pane] = "Keep synthetic unsent draft"
        workspace.requestClose(pane)
        workspace.isConfirmingChange = false
        XCTAssertTrue(workspace.hasPendingConfirmation, "Use the pending intent, not the presentation Boolean")
        workspace.openProject()
        workspace.requestProjectForget(try record())
        workspace.requestProfileRecovery(using: services)
        XCTAssertNil(services.recoveryConfirmation)
        XCTAssertEqual(workspace.projects?.phase, .idle)
        XCTAssertNil(workspace.pendingProjectForget)
        XCTAssertEqual(workspace.drafts[pane], "Keep synthetic unsent draft")
        workspace.cancelPendingChange()
    }

    func testOwnerRecoveryConfirmationDoesNotCreateCompetingDraftDialog() throws {
        let services = NativeProjectServices(profileID: LocalProfileID()), workspace = WorkspaceStore()
        workspace.projects = services.makeWindow()
        let projects = try XCTUnwrap(workspace.projects)
        workspace.requestPreset(.twoChats)
        let pane = workspace.layout.panes[0].id
        workspace.drafts[pane] = "Keep synthetic unsent draft"
        let layout = workspace.layout
        let token = try XCTUnwrap(services.requestProfileRecovery(from: projects.windowID))
        workspace.requestClose(pane)
        workspace.requestPreset(.code)
        XCTAssertNil(workspace.pendingChange)
        XCTAssertFalse(workspace.isConfirmingChange)
        XCTAssertEqual(workspace.layout, layout)
        XCTAssertEqual(workspace.drafts[pane], "Keep synthetic unsent draft")
        XCTAssertTrue(services.cancelProfileRecoveryConfirmation(token))
        workspace.requestClose(pane)
        XCTAssertNotNil(workspace.pendingChange)
        workspace.cancelPendingChange()
    }

    private func record() throws -> ProjectGrantRecord {
        try ProjectGrantRecord(ownerID: LocalProfileID(), revision: 1, bookmark: Data([1]),
                               displayName: "Synthetic saved folder", createdAt: .distantFuture, updatedAt: .distantFuture)
    }
}
