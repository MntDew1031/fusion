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

    func testStageAllAndActualRefreshTimeArePresentInChanges() throws {
        let view = try viewSource()
        XCTAssertTrue(view.contains("Button(\"Stage all\""), "The Changes pane needs a staging-only action")
        XCTAssertTrue(view.contains("session?.lastStatusRefreshAt"), "The Changes pane needs the actual status-read time")
    }

    func testCommitExposesRepositoryHookDisclosureBeforeItRuns() throws {
        let view = try viewSource()
        XCTAssertTrue(view.contains("Commit the staged files. Repository hooks can run when you commit."))
        let button = try XCTUnwrap(view.range(of: "Button(count == 0 ? \"Commit all\" : \"Commit\")"))
        let withIdentifier = try XCTUnwrap(view.range(of: ".accessibilityIdentifier(\"fusion.git.commit\")",
                                                      range: button.upperBound..<view.endIndex))
        let actions = view[button.upperBound..<withIdentifier.lowerBound]
        XCTAssertTrue(actions.contains(".help(commitHelp)"))
        XCTAssertTrue(actions.contains(".accessibilityHint(commitHelp)"))
    }

    func testShowRecoveryFolderUsesDisplayedInventoryInsteadOfTheInternalDefault() throws {
        let sheet = try viewSource(named: "NativeGitRecoverySheet.swift")
        XCTAssertTrue(sheet.contains("request: .locateFolder(snapshot)"))
        XCTAssertFalse(sheet.contains("NativeGitIndexRecoveryLocation.rootURL"))
    }

    func testMutationFeedbackDoesNotSitAboveTheChangesList() throws {
        // Until the hosted window can run, protect the order of these view children.
        let view = try viewSource()
        let body = try XCTUnwrap(view.range(of: "    var body: some View {"))
        let content = try XCTUnwrap(view.range(of: "private var content:", range: body.upperBound..<view.endIndex))
        let bodyText = view[body.upperBound..<content.lowerBound]
        let changeRows = try XCTUnwrap(bodyText.range(of: "content.frame"))
        let feedback = try XCTUnwrap(bodyText.range(of: "mutationBanner(mutation)"))
        XCTAssertGreaterThan(feedback.lowerBound, changeRows.lowerBound,
            "Feedback can reduce space beneath the rows without shifting their top edge.")
    }

    func testRestoredChangesReadinessChangeIsWiredToRead() throws {
        // Structural guard while the full mounted SwiftUI lifecycle case is held.
        let view = try viewSource()
        XCTAssertTrue(view.contains(".onChange(of: canRead"),
            "A mounted Changes view must react when project read authorization arrives")
    }

    func testNoSessionOffersRetryWithoutClaimingAnActiveRead() throws {
        let view = try viewSource()
        let introduction = try XCTUnwrap(view.components(separatedBy: "private var introduction: some View {")
            .dropFirst().first?.components(separatedBy: "private var stale: some View {").first)
        XCTAssertTrue(introduction.contains("Button(\"Try Again\", action: onRead)"))
        XCTAssertFalse(introduction.contains("ProgressView(\"Reading changes…\")"),
            "Only a session with an active read should show the reading spinner")
    }

    private func viewSource(named name: String = "NativeGitChangesView.swift") throws -> String {
        let macOS = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: macOS.appendingPathComponent(
            "Sources/FusionMac/Views/Git/" + name), encoding: .utf8)
    }
}
