import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class ProjectDisplayPathTests: XCTestCase {
    func testCapturedPathEscapesRootAndLeafWithoutFilesystemLookup() throws {
        let root = URL(fileURLWithPath: "/nonexistent/root\n\u{202E}\\literal")
        let display = try XCTUnwrap(ProjectDisplayPath.capture(root))
        XCTAssertEqual(display, "/nonexistent/root\\x0A\\u{202E}\\\\literal")
        var selection = try selection()
        selection.capturedRootDisplayPath = display
        let leaf = try ProjectRelativePath(components: [ProjectRawName(bytes: Data([0xff]))])
        XCTAssertEqual(selection.capturedDisplayPath(for: leaf), display + "/\\xFF")
        XCTAssertFalse(String(describing: selection).contains("nonexistent"))
        XCTAssertFalse(String(reflecting: selection).contains("nonexistent"))
        XCTAssertNil(ProjectDisplayPath.capture(URL(string: "https://example.com/project")!))
    }

    func testPresentationDoesNotChangeSelectionIdentityButEveryOriginalFieldDoes() throws {
        let original = try selection()
        var displayOnly = original
        displayOnly.capturedRootDisplayPath = "/display/only"
        XCTAssertEqual(original, displayOnly)
        func changed(request: UUID? = nil, window: UUID? = nil, profile: LocalProfileID? = nil,
                     grant: ProjectGrantID? = nil, revision: UInt64? = nil,
                     root: ProjectFileIdentity? = nil, name: String? = nil,
                     persistence: ProjectGrantPersistence? = nil) -> ProjectSelectionContext {
            ProjectSelectionContext(requestID: request ?? original.requestID,
                windowID: window ?? original.windowID, profileID: profile ?? original.profileID,
                grantID: grant ?? original.grantID, grantRevision: revision ?? original.grantRevision,
                rootIdentity: root ?? original.rootIdentity, displayName: name ?? original.displayName,
                persistence: persistence ?? original.persistence)
        }
        for value in [changed(request: UUID()), changed(window: UUID()), changed(profile: LocalProfileID()),
                      changed(grant: ProjectGrantID()), changed(revision: 2),
                      changed(root: try ProjectFileIdentity(bytes: Data([2]))),
                      changed(name: "Different"), changed(persistence: .remembered)] {
            XCTAssertNotEqual(original, value)
        }
        XCTAssertNil(original.capturedDisplayPath(for: .root))
    }

    private func selection() throws -> ProjectSelectionContext {
        ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1,
            rootIdentity: try ProjectFileIdentity(bytes: Data([1])), displayName: "Project", persistence: .sessionOnly)
    }
}
