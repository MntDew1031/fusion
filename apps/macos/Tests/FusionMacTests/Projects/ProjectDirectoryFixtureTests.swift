import Foundation
import XCTest

final class ProjectDirectoryFixtureTests: XCTestCase {
    func testRealFlatAndNestedFixturesHaveTenThousandEmptyFiles() throws {
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let flat = try fixture.flat()
        let flatNames = try FileManager.default.contentsOfDirectory(atPath: flat.path)
        XCTAssertEqual(flatNames.count, 10_000)
        XCTAssertEqual(Set(flatNames).count, 10_000)

        let nested = try fixture.nested()
        let groups = try FileManager.default.contentsOfDirectory(at: nested, includingPropertiesForKeys: nil)
        XCTAssertEqual(groups.count, 100)
        var count = 0
        for group in groups {
            let children = try FileManager.default.contentsOfDirectory(at: group, includingPropertiesForKeys: [.fileSizeKey])
            XCTAssertEqual(children.count, 100)
            count += children.count
            for file in children {
                XCTAssertEqual(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, 0)
            }
        }
        XCTAssertEqual(count, 10_000)
    }

    func testHiddenFixtureHasExplicitVisibleEntryAndCleanupIsScoped() throws {
        let first = try ProjectDirectoryFixture()
        let second = try ProjectDirectoryFixture()
        defer { try? second.remove() }
        let hidden = try first.flat(count: 100, hidden: true, visibleTail: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: hidden.path)
        XCTAssertEqual(names.filter { $0.hasPrefix(".") }.count, 100)
        XCTAssertTrue(names.contains("visible-tail.swift"))
        try first.remove()
        try first.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.root.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.root.path))
    }

    func testFixtureRejectsPathsOutsideItsOwnRoot() throws {
        let fixture = try ProjectDirectoryFixture()
        for component in ["", ".", "..", "../outside", "/tmp", "invalid\0name"] {
            XCTAssertThrowsError(try fixture.makeDirectory(component))
        }
        XCTAssertThrowsError(try fixture.flat(count: -1))
        XCTAssertThrowsError(try fixture.flat(count: 20_001))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path), [])
    }
}
