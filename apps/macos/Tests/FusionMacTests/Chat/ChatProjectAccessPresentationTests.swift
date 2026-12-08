import Foundation
import XCTest
@testable import FusionMac

final class ChatProjectAccessPresentationTests: XCTestCase {
    func testNoProjectAndUnconnectedProjectNeverImplyFileAccess() {
        let none = make()
        XCTAssertEqual(none.title, "No project access")
        XCTAssertTrue(none.detail.contains("does not grant access"))
        XCTAssertNil(none.notice)
        let unconnected = make(project: "Example")
        XCTAssertEqual(unconnected.title, "No project access")
        XCTAssertFalse(unconnected.detail.contains("Browse only"))
        XCTAssertNil(unconnected.notice)
    }

    func testGenuineFolderLossHasOneHonestRecoveryTitle() {
        let unavailable = make(project: "Example", folderUnavailable: true)
        XCTAssertEqual(unavailable.title, "Folder unavailable")
        XCTAssertEqual(unavailable.detail, "Example is unavailable. Reconnect its folder to continue.")
        XCTAssertEqual(unavailable.notice, unavailable.detail)
        XCTAssertEqual(make(project: "Example", enabled: true, attached: true,
                            folderUnavailable: true).title, "Folder unavailable")
    }

    func testEffectiveGrantLabelAndProjectRemainInspectable() {
        for label in ["Project tools limited", "Project editing unavailable", "Ask · edits",
                      "Ask · edits and commands", "Full Access · edits"] {
            let value = make(project: "A long project name", enabled: true, label: label)
            XCTAssertEqual(value.title, label)
            XCTAssertEqual(value.detail, "\(label) · A long project name")
            XCTAssertNil(value.notice)
        }
    }

    func testMismatchAndPreparationStayVisibleAndDoNotAdvertiseGrant() {
        let mismatch = make(project: "Other", matches: false, enabled: true)
        XCTAssertEqual(mismatch.title, "Project disconnected")
        XCTAssertEqual(mismatch.notice, mismatch.detail)
        XCTAssertEqual(mismatch.detail, "Other is disconnected. Choose its folder to reconnect.")
        XCTAssertEqual(make(matches: false).detail, "This chat’s project is disconnected. Choose its folder to reconnect.")
        let preparing = make(project: "Example", enabled: true, preparing: true)
        XCTAssertEqual(preparing.title, "Preparing access…")
        XCTAssertEqual(preparing.notice, "Preparing project tools…")
    }

    func testAttachedContextNeverClaimsProjectToolsAreActive() {
        for enabled in [false, true] {
            let attached = make(project: "Example", enabled: enabled, attached: true)
            XCTAssertEqual(attached.title, "Attached file only")
            XCTAssertTrue(attached.detail.contains("Project tools are paused"))
        }
        let mismatch = make(project: "Other", matches: false, enabled: true, attached: true)
        XCTAssertEqual(mismatch.title, "Attached file only")
        XCTAssertNotNil(mismatch.notice)
    }

    func testProjectConsentAndComposerSourceHaveNoBrowseOnlyState() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FusionMac/Views")
        for relativePath in ["ChatProjectAccessPresentation.swift", "Projects/ProjectPickerPresenter.swift",
                             "FusionSettingsView.swift"] {
            let source = try String(contentsOf: views.appendingPathComponent(relativePath), encoding: .utf8)
            XCTAssertFalse(source.localizedCaseInsensitiveContains("browse only"), relativePath)
        }
    }

    private func make(project: String? = nil, matches: Bool = true, enabled: Bool = false,
                      preparing: Bool = false, attached: Bool = false,
                      label: String = "Ask · edits and commands", folderUnavailable: Bool = false) -> ChatProjectAccessPresentation {
        .init(projectName: project, matches: matches, enabled: enabled, preparing: preparing,
              hasFileContext: attached, effectiveAccessLabel: label, folderUnavailable: folderUnavailable)
    }
}
