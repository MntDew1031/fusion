import Foundation
import XCTest
@testable import FusionProjectAccessFixture

final class FixtureSafetyTests: XCTestCase {
    private let id = UUID(uuidString: "ABCDEF01-2345-6789-ABCD-EF0123456789")!
    private var path: String {
        "/Users/synthetic/checkout/apps/macos/.build/project-access-fixture-inputs/FusionProjectAccessFixture-\(id.uuidString)/selected"
    }
    private func input(_ override: String? = nil) throws -> FixtureInput {
        try FixtureInput(fixtureID: id, selectedPath: override ?? path, selectedDevice: 1, selectedInode: 2)
    }

    func testAcceptsOnlyExactMintedSelection() throws {
        let value = try input()
        XCTAssertNoThrow(try value.validateSelection(URL(fileURLWithPath: path, isDirectory: true)))
        XCTAssertThrowsError(try value.validateSelection(URL(fileURLWithPath: value.siblingPath)))
        XCTAssertThrowsError(try value.validateSelection(URL(fileURLWithPath: String(path.dropLast(9)))))
        XCTAssertThrowsError(try value.validateSelection(URL(fileURLWithPath: "/other/selected")))
        XCTAssertEqual(value.redactedSelection, "FusionProjectAccessFixture-\(id.uuidString)/selected")
        XCTAssertFalse(value.redactedSelection.contains("Users"))
    }

    func testRejectsWrongUUIDNonSyntheticAndImplicitLocations() throws {
        for invalid in [path.replacingOccurrences(of: id.uuidString, with: UUID().uuidString),
                        path.replacingOccurrences(of: "/.build/", with: "/real-project/"),
                        path + "/", path + "/child", path.replacingOccurrences(of: "/checkout/", with: "/../"),
                        "/tmp" + path, "/private/tmp" + path, "/private/var/folders" + path,
                        "/Library/Containers/test" + path, "/Library/Group Containers/test" + path,
                        path.replacingOccurrences(of: "selected", with: "unselected")] {
            XCTAssertThrowsError(try input(invalid), invalid)
        }
    }

    func testRejectsURLAuthorityQueryAndFragment() throws {
        let value = try input()
        for bad in [URL(string: "https://example.invalid/selected")!,
                    URL(string: "file://remote" + path)!, URL(string: "file://" + path + "?query=1")!,
                    URL(string: "file://" + path + "#fragment")!] {
            XCTAssertThrowsError(try value.validateSelection(bad))
        }
    }

    func testManifestMustHaveExactKeysBoundedDataAndNonzeroIdentity() throws {
        let values = ["fixtureID": id.uuidString, "selectedPath": path, "selectedDevice": "1", "selectedInode": "2"]
        func encode(_ value: [String: String]) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
        }
        XCTAssertEqual(try FixtureInput(data: encode(values)), try input())
        var extra = values; extra["bookmark"] = "forbidden"
        XCTAssertThrowsError(try FixtureInput(data: encode(extra)))
        var missing = values; missing.removeValue(forKey: "selectedInode")
        XCTAssertThrowsError(try FixtureInput(data: encode(missing)))
        XCTAssertThrowsError(try FixtureInput(data: Data(repeating: 32, count: 32_769)))
        XCTAssertThrowsError(try FixtureInput(fixtureID: id, selectedPath: path, selectedDevice: 0, selectedInode: 2))
        XCTAssertThrowsError(try FixtureInput(fixtureID: id, selectedPath: path, selectedDevice: 1, selectedInode: 0))
    }

    func testOnlySuccessfulScopeStartsCanBeStoppedAndDuplicateCloseIsHarmless() {
        let bookmarks = FakeBookmarks(results: [false, true, true])
        let scopes = FixtureScopeTracker(bookmarks: bookmarks)
        let url = URL(fileURLWithPath: path)
        XCTAssertNil(scopes.start(url))
        let first = scopes.start(url)!, second = scopes.start(url)!
        XCTAssertNotEqual(first, second)
        scopes.stop(first); scopes.stop(first); scopes.stop(UUID())
        XCTAssertEqual(scopes.counters, FixtureCounters(attempts: 3, starts: 2, failedStarts: 1, stops: 1))
        scopes.stopAll(); scopes.stopAll()
        XCTAssertEqual(scopes.counters.active, 0)
        XCTAssertEqual(bookmarks.stopCount, 2)
    }

    func testUnconfiguredSessionNeverInvokesPlatformAndCloseIsIdempotent() async {
        let bookmarks = FakeBookmarks(results: [true])
        let session = FixtureSession(input: nil, bookmarks: bookmarks)
        for action in [FixtureAction.readSelected, .readSibling, .probeReadOnly, .bookmarkRoundTrip,
                       .select(URL(fileURLWithPath: path)), .close, .close] {
            let snapshot = await session.perform(action)
            XCTAssertNil(snapshot.selection); XCTAssertEqual(snapshot.counters.active, 0)
        }
        XCTAssertEqual(bookmarks.startCount, 0); XCTAssertEqual(bookmarks.stopCount, 0)
    }

    func testWrongSelectionNeverStartsOrProbesEvenWithValidManifest() async throws {
        let bookmarks = FakeBookmarks(results: [true])
        let session = FixtureSession(input: try input(), bookmarks: bookmarks)
        let wrong = await session.perform(.select(URL(fileURLWithPath: "/synthetic/not-selected")))
        XCTAssertNil(wrong.selection)
        let probe = await session.perform(.probeReadOnly)
        XCTAssertNil(probe.selection); XCTAssertEqual(bookmarks.startCount, 0)
    }

    func testFailedScopeStartDoesNotAttemptOpenOrStop() async throws {
        let bookmarks = FakeBookmarks(results: [false])
        let session = FixtureSession(input: try input(), bookmarks: bookmarks)
        let result = await session.perform(.select(URL(fileURLWithPath: path)))
        XCTAssertEqual(result.counters, FixtureCounters(attempts: 1, starts: 0, failedStarts: 1, stops: 0))
        XCTAssertNil(result.selection); XCTAssertTrue(result.events.last!.contains("startAccessing failed"))
    }
}

private final class FakeBookmarks: FixtureBookmarking {
    private var results: [Bool]
    private(set) var startCount = 0
    private(set) var stopCount = 0
    init(results: [Bool]) { self.results = results }
    func start(_ url: URL) -> Bool { startCount += 1; return results.isEmpty ? false : results.removeFirst() }
    func stop(_ url: URL) { stopCount += 1 }
    func create(_ url: URL) throws -> Data { throw FixtureFailure.invalidSetup }
    func resolve(_ data: Data) throws -> (URL, Bool) { throw FixtureFailure.invalidSetup }
}
