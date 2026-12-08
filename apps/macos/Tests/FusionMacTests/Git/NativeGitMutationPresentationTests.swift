import XCTest
@testable import FusionMac

final class NativeGitMutationPresentationTests: XCTestCase {
    typealias Presentation = NativeGitMutationPresentation
    typealias Failure = NativeGitIndexMutationOperation.Failure

    func testCommittedResultRemainsCommittedWhenCancellationAndInspectionFollow() throws {
        let model = try XCTUnwrap(Presentation(isMutating: false, action: .stage, indexKind: .committed,
            failure: .cancelled, needsInspection: true, isSettled: true))

        XCTAssertEqual(model.title, "File staged; review needed")
        XCTAssertTrue(model.detail.contains("index changed"))
        XCTAssertFalse(model.detail.localizedCaseInsensitiveContains("cancel"))
        XCTAssertEqual(model.tone, .warning)
    }

    func testOrdinaryFailureSaysIndexWasNotUpdated() throws {
        let model = try XCTUnwrap(Presentation(isMutating: false, action: .unstage, indexKind: .notCommitted,
            failure: .commandFailed, needsInspection: false, isSettled: true, installedBlob: true))

        XCTAssertEqual(model.title, "Git index was not updated")
        XCTAssertTrue(model.detail.contains("Refresh"))
        XCTAssertTrue(model.detail.contains("verified Git object may remain"))
        XCTAssertEqual(model.tone, .failure)
    }

    func testCancellationNamesActionAndNoIndexChange() throws {
        let model = try XCTUnwrap(Presentation(isMutating: false, action: .unstage, indexKind: .notCommitted,
            failure: .cancelled, needsInspection: false, isSettled: true))

        XCTAssertEqual(model.title, "Unstage cancelled")
        XCTAssertEqual(model.detail, "The Git index was not changed.")
        XCTAssertEqual(model.tone, .warning)
    }

    func testPublicationUnknownRequiresInspectionAndRejectsRollbackClaim() throws {
        let model = try XCTUnwrap(Presentation(isMutating: false, action: .stage, indexKind: .publicationUnknown,
            failure: .cancelled, needsInspection: true, isSettled: true))

        XCTAssertEqual(model.title, "Git index needs inspection")
        XCTAssertTrue(model.detail.contains("could not confirm whether the Git index changed"))
        XCTAssertTrue(model.detail.contains("Refresh and inspect"))
        XCTAssertTrue(model.detail.contains("did not roll it back automatically"))
        XCTAssertFalse(model.detail.contains("was not changed"))
    }

    func testCleanupPendingKeepsCommittedDispositionTruthful() throws {
        let model = try XCTUnwrap(Presentation(isMutating: false, action: .unstage, indexKind: .committed,
            failure: .cleanupIncomplete, needsInspection: false, isSettled: false))

        XCTAssertEqual(model.title, "File unstaged; review needed")
        XCTAssertTrue(model.detail.contains("index changed"))
        XCTAssertTrue(model.detail.contains("cleanup"))
        XCTAssertFalse(model.detail.contains("not changed"))
    }

    func testCompletedOutcomeWinsWhileMutationOwnerFinishesCleanup() throws {
        let model = try XCTUnwrap(Presentation(isMutating: true, action: .stage, indexKind: .committed,
            failure: .cleanupIncomplete, needsInspection: false, isSettled: false))

        XCTAssertEqual(model.title, "File staged; review needed")
        XCTAssertTrue(model.detail.contains("index changed"))
        XCTAssertFalse(model.title.contains("Updating"))
    }

    func testWorkingCopyExplainsSavedDiskSemantics() throws {
        let model = try XCTUnwrap(Presentation(isMutating: true, action: nil, indexKind: nil,
            failure: nil, needsInspection: false, isSettled: false))

        XCTAssertEqual(model.title, "Updating Git index…")
        XCTAssertTrue(model.detail.contains("saved file on disk"))
        XCTAssertTrue(model.detail.contains("Unsaved edits stay in the editor"))
        XCTAssertEqual(model.tone, .working)
    }

    func testActionsFollowStatusGroupAndConflictOnlyOffersResolution() throws {
        XCTAssertEqual(try XCTUnwrap(Presentation.Action(group: .staged)).title, "Unstage File")
        XCTAssertEqual(try XCTUnwrap(Presentation.Action(group: .unstaged)).title, "Stage File")
        XCTAssertEqual(try XCTUnwrap(Presentation.Action(group: .untracked)).title, "Stage File")
        let conflict = try XCTUnwrap(Presentation.Action(group: .conflicts))
        XCTAssertEqual(conflict.title, "Mark Resolved")
        XCTAssertFalse(conflict.title.contains("Stage"))
        XCTAssertNil(Presentation.Action(group: .recoveryMetadata))
    }

    func testProtectedRecoveryFormatExplainsWhyStageWasRefused() throws {
        let model = try XCTUnwrap(Presentation(isMutating: false, action: .stage, indexKind: .notCommitted,
            failure: .recoveryMetadataProtected, needsInspection: false, isSettled: true))
        XCTAssertEqual(model.title, "Recovery file was not staged")
        XCTAssertTrue(model.detail.contains("origin is not known"))
        XCTAssertTrue(model.detail.contains("excludes it from staging"))
        XCTAssertEqual(model.tone, .warning)
    }

    func testStorageAndRecoveryFailuresExplainNextAction() throws {
        let full = try XCTUnwrap(Presentation(isMutating: false, action: .stage, indexKind: .notCommitted,
            failure: .storageFull, needsInspection: false, isSettled: true))
        XCTAssertEqual(full.title, "Git recovery storage limit reached")
        XCTAssertTrue(full.detail.contains("retained Git recovery records"))

        let unsupported = try XCTUnwrap(Presentation(isMutating: false, action: .stage, indexKind: .notCommitted,
            failure: .unsupportedStorage, needsInspection: false, isSettled: true))
        XCTAssertTrue(unsupported.detail.contains("supported local storage"))

        let recovery = try XCTUnwrap(Presentation(isMutating: false, action: .stage, indexKind: .notCommitted,
            failure: .recoveryRequired, needsInspection: true, isSettled: true))
        XCTAssertEqual(recovery.title, "Git recovery needs attention")
        XCTAssertTrue(recovery.detail.contains("Refresh and inspect"))
    }
}
