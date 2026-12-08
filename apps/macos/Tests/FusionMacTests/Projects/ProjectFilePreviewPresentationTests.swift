import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class ProjectFilePreviewPresentationTests: XCTestCase {
    func testOnlyOriginatingPaneShowsReadProgressPreviewAndFailure() {
        let pane = UUID()
        for state in [ProjectFilePreviewStore.State.reading, .cancelling, .preview, .failed] {
            XCTAssertTrue(ProjectFilePreviewPresentation.showsSurface(state: state, ownerPaneID: pane, paneID: pane))
            XCTAssertFalse(ProjectFilePreviewPresentation.showsSurface(state: state, ownerPaneID: pane, paneID: UUID()))
        }
    }

    func testPendingConsentNeverPretendsContentIsAvailable() {
        let pane = UUID()
        for state in [ProjectFilePreviewStore.State.idle, .awaitingConsent, .closed] {
            XCTAssertFalse(ProjectFilePreviewPresentation.showsSurface(state: state, ownerPaneID: pane, paneID: pane))
        }
    }

    func testConsentCopyNamesOneReadLimitAndExplicitNonPermissions() {
        let copy = ProjectFilePreviewPresentation.consentMessage
        for phrase in ["once", "read-only", "1 MiB", "not edit or save", "upload", "AI agent"] {
            XCTAssertTrue(copy.contains(phrase))
        }
    }
}
