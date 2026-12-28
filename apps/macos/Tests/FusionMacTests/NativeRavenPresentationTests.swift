import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeRavenPresentationTests: XCTestCase {
    func testNoRavenOffersNoSidebarDestination() {
        let account = NativeAccountRavenController()
        XCTAssertNil(NativeRavenSidebarDestination.visible(paired: nil, account: account, connection: nil))
    }

    func testHidingPairedRavenPreservesItsDraftAndLink() {
        let controller = NativeRavenController.preview()
        controller.draft = "A local draft"
        XCTAssertEqual(NativeRavenSidebarDestination.visible(paired: controller, account: nil, connection: nil), .paired)

        controller.ravenVisibilityEnabled = false
        XCTAssertNil(NativeRavenSidebarDestination.visible(paired: controller, account: nil, connection: nil))
        XCTAssertTrue(controller.isLinked)
        XCTAssertEqual(controller.draft, "A local draft")

        controller.ravenVisibilityEnabled = true
        XCTAssertEqual(NativeRavenSidebarDestination.visible(paired: controller, account: nil, connection: nil), .paired)
        XCTAssertEqual(controller.draft, "A local draft")
    }

    func testRavenLinksOnlyClaimTheirTwoExactRoutes() throws {
        let scheme = "com.obsidian-raven.fusion.mac.dev"
        func link(_ raw: String) throws -> NativeRavenDestinationLink? {
            NativeRavenDestinationLink(url: try XCTUnwrap(URL(string: raw)))
        }
        XCTAssertEqual(try link("\(scheme)://raven"), .raven)
        XCTAssertEqual(try link("\(scheme)://raven/home"), .home)
        XCTAssertNil(try link("\(scheme)://auth/callback"))
        XCTAssertNil(try link("\(scheme)://raven?destination=fixture"))
        XCTAssertNil(try link("https://example.invalid/raven"))
    }
}
