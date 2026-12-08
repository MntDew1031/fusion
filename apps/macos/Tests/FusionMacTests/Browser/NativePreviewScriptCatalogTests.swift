import Foundation
import XCTest
@testable import FusionMac

final class NativePreviewScriptCatalogTests: XCTestCase {
    func testOnlyEligiblePackageScriptsProduceFixedReviewedCommands() throws {
        let data = Data("""
            {"packageManager":"pnpm@9.12.3","scripts":{"dev":"app","preview:docs":"server",
             "test":"checks","start;other":"unsafe name","serve-qa":"serve","start:":"bad suffix"}}
            """.utf8)
        let scripts = try NativePreviewScriptCatalog.parse(data)
        XCTAssertEqual(scripts.map(\.name), ["dev", "preview:docs", "serve-qa"])
        XCTAssertEqual(scripts.map(\.command), ["pnpm run dev", "pnpm run preview:docs", "pnpm run serve-qa"])
    }

    func testMalformedAndOversizedManifestsAreRejected() throws {
        XCTAssertThrowsError(try NativePreviewScriptCatalog.parse(Data(#"{"scripts":{"dev":1}}"#.utf8)))
        XCTAssertThrowsError(try NativePreviewScriptCatalog.parse(Data(repeating: 32, count: 262_145)))
        let scripts = try NativePreviewScriptCatalog.parse(Data(#"{"scripts":{"start":"app"}}"#.utf8))
        XCTAssertEqual(scripts.map(\.command), ["npm run start"])
    }

    func testCapsPreviewMenuAtTwelve() throws {
        let values = Dictionary(uniqueKeysWithValues: (1...20).map { ("dev:\($0)", "true") })
        let data = try JSONSerialization.data(withJSONObject: ["scripts": values])
        XCTAssertEqual(try NativePreviewScriptCatalog.parse(data).count, 12)
    }
}
