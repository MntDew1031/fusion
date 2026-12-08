import Darwin
import XCTest
@testable import FusionMac

final class NativeCodexProjectCatalogTests: XCTestCase {
    func testPinnedProjectCatalogLoadsWithoutAccountOrNetworkWhenExplicitlyEnabled() async throws {
        guard getenv("FUSION_TEST_PINNED_PROJECT_CATALOG") != nil else {
            throw XCTSkip("Select the isolated pinned project catalog test with FUSION_TEST_PINNED_PROJECT_CATALOG present.")
        }
        let version = try NativeVendorPrograms.chooseCodex().program.version
        let models = try await NativeCodexProjectCatalog.load()
        if version == "0.169.0" {
            XCTAssertEqual(models.map(\.id), ["gpt-6.1-sol", "gpt-6-astra", "gpt-6-sol", "gpt-6-luna",
                                         "gpt-5.6-sol", "gpt-6.1-terra", "gpt-5.6-terra", "gpt-5.6-luna", "gpt-5.5"])
        } else if version == "0.174.0" {
            XCTAssertEqual(models.map(\.id), try NativeCodexModel.parse(NativeCodex174CatalogFixture.data).filter { !$0.isHidden }.map(\.id))
        }
        XCTAssertFalse(models.isEmpty)
        XCTAssertTrue(models.allSatisfy { !$0.isHidden })
    }
}
