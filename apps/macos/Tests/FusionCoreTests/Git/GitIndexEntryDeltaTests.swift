import CryptoKit
import Foundation
import XCTest
@testable import FusionCore

final class GitIndexEntryDeltaTests: XCTestCase {
    private let oid = Data(repeating: 7, count: 20)

    func testInsertReplaceAndRemoveAtEveryPositionPreserveOtherEntries() throws {
        for selected in ["a", "m", "z"] {
            let other = [entry("b", assumed: true), entry("n", mode: 0o120000)]
            let inserted = other + [entry(selected, object: oid)]
            try validate(other, inserted, selected, .file(mode: 0o100644, objectID: oid))
            try validate(other + [entry(selected, assumed: true)], inserted, selected,
                         .file(mode: 0o100644, objectID: oid))
            try validate(inserted, other, selected, .remove)
        }
    }

    func testAbsentAndEmptyOriginalIndexAndNoOpRemoval() throws {
        let candidate = try project([entry("new", object: oid)])
        try GitIndexEntryDelta.validate(original: nil, candidate: candidate, selectedPath: Data("new".utf8),
                                       replacement: .file(mode: 0o100644, objectID: oid))
        try validate([], [entry("new", object: oid)], "new", .file(mode: 0o100644, objectID: oid))
        try validate([], [], "absent", .remove)
        XCTAssertThrowsError(try GitIndexEntryDelta.validate(original: nil, candidate: candidate,
                                                           selectedPath: Data("other".utf8), replacement: .remove))
    }

    func testUnrelatedOIDModeFlagsAdditionAndDeletionAreRejected() throws {
        let original = [entry("a"), entry("selected")]
        for changed in [[entry("a", object: oid)], [entry("a", mode: 0o100755)],
                        [entry("a", assumed: true)], [], [entry("a"), entry("extra")]] {
            XCTAssertThrowsError(try validate(original, changed, "selected", .remove)) {
                XCTAssertEqual($0 as? GitIndexEntryDelta.Rejection, .unrelatedEntryChanged)
            }
        }
    }

    func testSelectedMustMatchExactExpectedEntryAndClearedFlags() throws {
        for changed in [[], [entry("file")], [entry("file", object: oid, mode: 0o100755)],
                        [entry("file", object: oid, assumed: true)]] {
            XCTAssertThrowsError(try validate([], changed, "file", .file(mode: 0o100644, objectID: oid))) {
                XCTAssertEqual($0 as? GitIndexEntryDelta.Rejection, .unexpectedSelectedEntry)
            }
        }
        XCTAssertThrowsError(try validate([], [entry("file")], "file", .remove))
    }

    func testConflictsIntentSelectedSymlinkAndNullOIDRefuse() throws {
        for value in [entry("a", stage: 2), entry("a", intent: true), entry("a", object: Data(repeating: 0, count: 20))] {
            XCTAssertThrowsError(try validate([value], [value], "elsewhere", .remove)) {
                XCTAssertEqual($0 as? GitIndexEntryDelta.Rejection, .unsupportedIndex)
            }
            XCTAssertThrowsError(try validate([], [value], "elsewhere", .remove))
        }
        XCTAssertThrowsError(try validate([entry("link", mode: 0o120000)], [], "link", .remove))
    }

    func testDirectoryFileCollisionWithInterveningSiblingIsRejected() throws {
        let collision = [entry("a"), entry("a.b"), entry("a/c")]
        XCTAssertThrowsError(try validate(collision, collision, "other", .remove)) {
            XCTAssertEqual($0 as? GitIndexEntryDelta.Rejection, .pathCollision)
        }
        XCTAssertThrowsError(try validate([entry("a.b"), entry("a/c")], collision, "a",
                                         .file(mode: 0o100644, objectID: Data(repeating: 1, count: 20))))
        try validate([entry("a.b"), entry("a/c")], [entry("a.b"), entry("a/c")], "other", .remove)
    }

    func testRawNamesAreNotNormalizedAndUnselectedNonUTF8Survives() throws {
        for name in ["comma,name", "tab\tname", "line\nname", "-dash", "é", "e\u{301}"] {
            let other = [entry(Data([0xff])), entry("stable")]
            try validate(other, other + [entry(name, object: oid)], name, .file(mode: 0o100644, objectID: oid))
        }
        XCTAssertThrowsError(try validate([entry("é")], [entry("e\u{301}")], "absent", .remove))
    }

    func testInvalidSelectionAndReplacementRefuseEvenForEmptyCandidate() throws {
        let empty = try project([])
        for path in [Data(), Data([0xff]), Data([0]), Data("../file".utf8), Data(".GiT/config".utf8),
                     Data("a//b".utf8), Data("/a".utf8), Data("a/".utf8), Data(repeating: 97, count: 4097)] {
            XCTAssertThrowsError(try GitIndexEntryDelta.validate(original: nil, candidate: empty,
                                                               selectedPath: path, replacement: .remove)) {
                XCTAssertEqual($0 as? GitIndexEntryDelta.Rejection, .invalidSelection)
            }
        }
        for replacement in [GitIndexEntryDelta.Replacement.file(mode: 0o120000, objectID: oid),
                            .file(mode: 0o100644, objectID: Data(repeating: 0, count: 20)),
                            .file(mode: 0o100644, objectID: Data([1]))] {
            XCTAssertThrowsError(try validate([], [], "a", replacement)) {
                XCTAssertEqual($0 as? GitIndexEntryDelta.Rejection, .invalidReplacement)
            }
        }
    }

    func testStatCacheAndVersionDifferencesDoNotChangeEntrySemantics() throws {
        let old = try project([entry("keep"), entry("remove")], version: 2)
        var cached = entry("keep")
        cached.bytes[3] = 99
        let new = try project([cached], version: 3)
        try GitIndexEntryDelta.validate(original: old, candidate: new, selectedPath: Data("remove".utf8), replacement: .remove)
    }

    func testCancellationPropagatesDuringComparison() throws {
        enum Stopped: Error { case cancelled }
        let values = try project((0..<50).map { entry(String(format: "%03d", $0)) })
        var checks = 0
        XCTAssertThrowsError(try GitIndexEntryDelta.validate(original: values, candidate: values,
                                                           selectedPath: Data("absent".utf8), replacement: .remove) {
            checks += 1
            if checks == 25 { throw Stopped.cancelled }
        }) { XCTAssertTrue($0 is Stopped) }
        XCTAssertEqual(checks, 25)
    }

    private struct EncodedEntry { let path: Data; var bytes: Data }
    private func entry(_ name: String, object: Data = Data(repeating: 1, count: 20), mode: UInt32 = 0o100644,
                       assumed: Bool = false, stage: UInt16 = 0, intent: Bool = false) -> EncodedEntry {
        entry(Data(name.utf8), object: object, mode: mode, assumed: assumed, stage: stage, intent: intent)
    }
    private func entry(_ name: Data, object: Data = Data(repeating: 1, count: 20), mode: UInt32 = 0o100644,
                       assumed: Bool = false, stage: UInt16 = 0, intent: Bool = false) -> EncodedEntry {
        var bytes = Data(repeating: 0, count: 24) + be32(mode) + Data(repeating: 0, count: 12) + object
        let flags = UInt16(min(name.count, 4095)) | (stage << 12) | (assumed ? 0x8000 : 0) | (intent ? 0x4000 : 0)
        bytes += Data([UInt8(flags >> 8), UInt8(truncatingIfNeeded: flags)])
        if intent { bytes += Data([0x20, 0]) }
        bytes += name; bytes.append(0)
        while bytes.count % 8 != 0 { bytes.append(0) }
        return EncodedEntry(path: name, bytes: bytes)
    }
    private func project(_ entries: [EncodedEntry], version: UInt32 = 3) throws -> GitIndexValidation.Projection {
        let body = Data("DIRC".utf8) + be32(version) + be32(UInt32(entries.count))
            + entries.sorted { $0.path.lexicographicallyPrecedes($1.path) }.reduce(Data()) { $0 + $1.bytes }
        return try GitIndexValidation.project(body + Data(Insecure.SHA1.hash(data: body)))
    }
    private func validate(_ before: [EncodedEntry], _ after: [EncodedEntry], _ path: String,
                          _ replacement: GitIndexEntryDelta.Replacement) throws {
        try GitIndexEntryDelta.validate(original: project(before), candidate: project(after),
                                       selectedPath: Data(path.utf8), replacement: replacement)
    }
    private func be32(_ value: UInt32) -> Data {
        Data([UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
              UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)])
    }
}
