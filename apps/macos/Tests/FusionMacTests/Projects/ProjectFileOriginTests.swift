import XCTest
@testable import FusionMac

final class ProjectFileOriginTests: XCTestCase {
    func testOriginLabelsAndIconsAreDistinctAndExplainPersistence() {
        let origins: [ProjectFileOrigin] = [.thisMac, .browserImport, .hosted, .ssh("fixture"),
                                          .container("Docker · fixture")]
        XCTAssertEqual(origins.map(\.title), ["This Mac", "Browser import", "Cloud",
                                               "SSH · fixture", "Container · Docker · fixture"])
        XCTAssertEqual(Set(origins.map(\.icon)).count, origins.count)
        XCTAssertTrue(ProjectFileOrigin.thisMac.detail.contains("Application Support"))
        XCTAssertTrue(ProjectFileOrigin.browserImport.detail.contains("never write back"))
        XCTAssertEqual(ProjectFileOrigin.hosted.title, "Cloud")
        XCTAssertTrue(ProjectFileOrigin.hosted.detail.contains("Cloud server"))
        XCTAssertTrue(origins[3].detail.contains("SSH host"))
        XCTAssertTrue(origins[4].detail.contains("container’s approved folder"))
    }
}
