import XCTest
@testable import FusionMac

final class NativeGitChangesViewTests: XCTestCase {
    func testRecoveryRowsStartCollapsedResetAcrossSessionsAndStayOpenAcrossRefresh() {
        let first = UUID(), second = UUID()
        var expansion = NativeGitRecoveryListExpansion()

        XCTAssertFalse(expansion.isOpen(first))
        expansion.toggle(first)
        XCTAssertTrue(expansion.isOpen(first))
        expansion.adopt(first) // A refresh keeps the same session.
        XCTAssertTrue(expansion.isOpen(first))

        expansion.adopt(second)
        XCTAssertFalse(expansion.isOpen(second))
        expansion.adopt(first)
        XCTAssertFalse(expansion.isOpen(first))
        expansion.toggle(first)
        expansion.toggle(first)
        XCTAssertFalse(expansion.isOpen(first))
    }

    func testRecoveryRowsDoNotOpenWithoutASession() {
        var expansion = NativeGitRecoveryListExpansion()
        expansion.toggle(nil)
        XCTAssertFalse(expansion.isOpen(nil))
    }

    func testLinkedWorktreeGuidanceDoesNotDiscloseGitfileTarget() {
        let message = NativeGitChangesView.failureMessage(.linkedWorktreeGitfile)

        XCTAssertEqual(message, "Choose this worktree’s primary checkout to allow Fusion to read shared Git metadata and update it only when you request a Git action. This access lasts for the current project selection.")
        XCTAssertFalse(message.contains("outside-the-project"))
        XCTAssertFalse(message.contains("shared-metadata"))
    }

    func testConflictRowOffersResolutionAction() {
        XCTAssertEqual(NativeGitMutationPresentation.Action(group: .conflicts)?.title, "Mark Resolved")
    }
}
