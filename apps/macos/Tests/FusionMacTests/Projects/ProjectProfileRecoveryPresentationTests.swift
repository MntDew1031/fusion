import XCTest
@testable import FusionMac

@MainActor
final class ProjectProfileRecoveryPresentationTests: XCTestCase {
    func testOnlyLiveIdleWindowCanRequestWhenNoGlobalRecoveryExists() {
        XCTAssertTrue(ProjectProfileRecoveryPresentation.canRequest(state: .idle, windowPhase: .idle))
        XCTAssertFalse(ProjectProfileRecoveryPresentation.canRequest(state: .idle, windowPhase: .idle, hasPendingDialog: true))
        for phase: ProjectWindowStore.Phase? in [nil, .picking, .awaitingConsent, .opening, .acknowledging,
                                               .forgetting, .closing, .closed, .recoveringProfile, .profileRecoveryFailed] {
            XCTAssertFalse(ProjectProfileRecoveryPresentation.canRequest(state: .idle, windowPhase: phase))
        }
        let pending = NativeProjectServices.ProfileRecoveryConfirmation(id: UUID(), ownerWindowID: UUID())
        for state: NativeProjectServices.ProfileRecoveryState in [.awaitingConfirmation(pending),
            .recovering(recoveryID: UUID()), .failed(.init(recoveryID: UUID(), retryID: UUID(), message: "Unreadable profile"))] {
            XCTAssertFalse(ProjectProfileRecoveryPresentation.canRequest(state: state, windowPhase: .idle))
        }
    }

    func testOnlyOwningWindowPresentsExactConfirmation() {
        let pending = NativeProjectServices.ProfileRecoveryConfirmation(id: UUID(), ownerWindowID: UUID())
        let state = NativeProjectServices.ProfileRecoveryState.awaitingConfirmation(pending)
        XCTAssertEqual(ProjectProfileRecoveryPresentation.confirmation(state: state,
            windowID: pending.ownerWindowID), pending)
        XCTAssertNil(ProjectProfileRecoveryPresentation.confirmation(state: state, windowID: UUID()))
        XCTAssertNil(ProjectProfileRecoveryPresentation.confirmation(state: state, windowID: nil))
        XCTAssertNil(ProjectProfileRecoveryPresentation.confirmation(state: .idle, windowID: pending.ownerWindowID))
        XCTAssertNil(ProjectProfileRecoveryPresentation.confirmation(state: .recovering(recoveryID: UUID()),
            windowID: pending.ownerWindowID))
    }

    func testNonOwningWindowExplainsConfirmationWithoutAnotherDialog() {
        let pending = NativeProjectServices.ProfileRecoveryConfirmation(id: UUID(), ownerWindowID: UUID())
        XCTAssertEqual(ProjectProfileRecoveryPresentation.banner(state: .awaitingConfirmation(pending),
            hasConflict: true, windowID: pending.ownerWindowID), .awaitingConfirmation(isOwner: true))
        XCTAssertEqual(ProjectProfileRecoveryPresentation.banner(state: .awaitingConfirmation(pending),
            hasConflict: true, windowID: UUID()), .awaitingConfirmation(isOwner: false))
    }

    func testWorkingAndFailedStateOverrideConflictAndPreserveExactRetryToken() {
        XCTAssertEqual(ProjectProfileRecoveryPresentation.banner(state: .idle, hasConflict: false, windowID: nil), .none)
        XCTAssertEqual(ProjectProfileRecoveryPresentation.banner(state: .idle, hasConflict: true, windowID: nil), .conflict)
        XCTAssertEqual(ProjectProfileRecoveryPresentation.banner(state: .recovering(recoveryID: UUID()),
            hasConflict: true, windowID: nil), .recovering)
        let failure = NativeProjectServices.ProfileRecoveryFailure(recoveryID: UUID(), retryID: UUID(), message: "Unreadable profile")
        XCTAssertEqual(ProjectProfileRecoveryPresentation.banner(state: .failed(failure), hasConflict: true,
            windowID: nil), .failed(retryID: failure.retryID, message: failure.message))
    }
}
