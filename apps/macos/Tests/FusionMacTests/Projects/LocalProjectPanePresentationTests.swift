import XCTest
@testable import FusionMac

@MainActor
final class LocalProjectPanePresentationTests: XCTestCase {
    func testMatchingOldTreeRemainsVisibleDuringPendingOperations() {
        for phase: ProjectWindowStore.Phase in [.opening, .closing, .forgetting] {
            XCTAssertEqual(LocalProjectPanePresentation.resolve(phase: phase,
                hasSelection: true, hasMatchingTree: true, isResetting: false), .tree)
            XCTAssertNotNil(LocalProjectPanePresentation.notice(for: phase))
        }
    }

    func testNewSelectionCannotExposeOldTreeDuringAcknowledgement() {
        XCTAssertEqual(LocalProjectPanePresentation.resolve(phase: .acknowledging,
            hasSelection: true, hasMatchingTree: false, isResetting: false), .operation)
        XCTAssertEqual(LocalProjectPanePresentation.resolve(phase: .acknowledging,
            hasSelection: true, hasMatchingTree: true, isResetting: true), .operation)
        XCTAssertEqual(LocalProjectPanePresentation.resolve(phase: .idle,
            hasSelection: true, hasMatchingTree: false, isResetting: false), .loading)
    }

    func testFirstOpenAndCancelledEmptySelectionHaveIntentionalStates() {
        XCTAssertEqual(LocalProjectPanePresentation.resolve(phase: .opening,
            hasSelection: false, hasMatchingTree: false, isResetting: false), .operation)
        XCTAssertEqual(LocalProjectPanePresentation.resolve(phase: .idle,
            hasSelection: false, hasMatchingTree: false, isResetting: false), .empty)
        XCTAssertEqual(LocalProjectPanePresentation.resolve(phase: .idle,
            hasSelection: true, hasMatchingTree: true, isResetting: false), .tree)
    }

    func testClosedWindowNeverShowsRetainedTreeDuringAsyncCleanup() {
        XCTAssertEqual(LocalProjectPanePresentation.resolve(phase: .closed,
            hasSelection: true, hasMatchingTree: true, isResetting: false), .empty)
    }

    func testGlobalRecoveryNeverShowsAnOldTreeOrAnEnabledEmptyFolderPrompt() {
        for phase: ProjectWindowStore.Phase in [.recoveringProfile, .profileRecoveryFailed] {
            XCTAssertEqual(LocalProjectPanePresentation.resolve(phase: phase,
                hasSelection: true, hasMatchingTree: true, isResetting: false), .operation)
            XCTAssertEqual(LocalProjectPanePresentation.resolve(phase: phase,
                hasSelection: false, hasMatchingTree: false, isResetting: false), .operation)
            XCTAssertNotNil(LocalProjectPanePresentation.notice(for: phase))
        }
    }
}
