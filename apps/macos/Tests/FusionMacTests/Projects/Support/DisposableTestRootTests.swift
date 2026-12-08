import Foundation
import XCTest

final class DisposableTestRootTests: XCTestCase {
    func testFixtureNamesCannotEscapeTheTemporaryRoot() throws {
        let path = try disposablePath("synthetic")
        XCTAssertNotNil(DisposableTestRoot.validatedTemporaryDirectory(path.deletingLastPathComponent()))
        XCTAssertThrowsError(try disposablePath("../outside"))
        XCTAssertThrowsError(try disposablePath("../../../../Documents/test"))
        XCTAssertThrowsError(try disposablePath("/outside/temp"))
    }

    func testFixtureBaseRejectsHomeDocumentsAndALinkOutOfTheTemporaryRoot() throws {
        let fs = FileManager.default
        let owner = try DisposableTestRoot()
        let home = fs.homeDirectoryForCurrentUser
        let documents = home.appendingPathComponent("Documents", isDirectory: true)
        let homeLink = owner.url.appendingPathComponent("outside", isDirectory: true)
        try fs.createSymbolicLink(at: homeLink, withDestinationURL: home)
        XCTAssertNotNil(DisposableTestRoot.validatedTemporaryDirectory(owner.url))
        XCTAssertNil(DisposableTestRoot.validatedTemporaryDirectory(home))
        XCTAssertNil(DisposableTestRoot.validatedTemporaryDirectory(documents))
        XCTAssertNil(DisposableTestRoot.validatedTemporaryDirectory(homeLink))
    }
}
