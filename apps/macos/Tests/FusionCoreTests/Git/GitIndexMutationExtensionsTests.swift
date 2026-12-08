import CryptoKit
import Foundation
import XCTest
@testable import FusionCore

final class GitIndexMutationExtensionsTests: XCTestCase {
    func testAllKnownCachesDropWhileUndoBytesAndEntriesSurvive() throws {
        let undo = Data("TREE\0nested-signatures-are-payload\0REUC".utf8)
        let original = try fixture(extensions: [("TREE", Data([1])), ("REUC", undo),
                                               ("UNTR", Data([2])), ("FSMN", Data([3])),
                                               ("EOIE", Data([4])), ("IEOT", Data([5]))])
        let prepared = try GitIndexMutationExtensions.prepare(original)
        let before = try GitIndexValidation.project(original)
        let after = try GitIndexValidation.project(prepared)
        XCTAssertEqual(before.entries, after.entries)
        XCTAssertEqual(after.extensions.map(\.signature), [Data("REUC".utf8)])
        XCTAssertEqual(prepared, try fixture(extensions: [("REUC", undo)]))
        try GitIndexMutationExtensions.validate(original: original, candidate: prepared)
    }

    func testCapturedVersionTwoThreeFourEntriesRemainIdentical() throws {
        for name in ["version2", "version3_intent", "version4_intent"] {
            let source = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(GitIndexCapturedFixtures.values[name])))
            let prepared = try GitIndexMutationExtensions.prepare(source)
            XCTAssertEqual(try GitIndexValidation.project(source).entries, try GitIndexValidation.project(prepared).entries)
            XCTAssertEqual(try GitIndexValidation.validate(source), try GitIndexValidation.validate(prepared))
            XCTAssertEqual(try GitIndexMutationExtensions.prepare(prepared), prepared)
        }
        // Preservation here does not authorize mutating an intent-to-add index;
        // the separate entry-domain validator refuses that initial subset.
    }

    func testUnknownOptionalAndRequiredExtensionsNeverPassPreparation() throws {
        for signature in ["TEST", "ABCD", "link", "sdir", "next"] {
            XCTAssertThrowsError(try GitIndexMutationExtensions.prepare(fixture(extensions: [(signature, Data())])))
        }
    }

    func testCandidateCannotLoseChangeOrInventUndo() throws {
        let original = try fixture(extensions: [("REUC", Data([1, 2]))])
        let empty = try fixture(extensions: [])
        let changed = try fixture(extensions: [("REUC", Data([1, 3]))])
        for candidate in [empty, changed] {
            XCTAssertThrowsError(try GitIndexMutationExtensions.validate(original: original, candidate: candidate)) {
                XCTAssertEqual($0 as? GitIndexMutationExtensions.Rejection, .changed)
            }
        }
        XCTAssertThrowsError(try GitIndexMutationExtensions.validate(original: nil, candidate: original))
        try GitIndexMutationExtensions.validate(original: nil, candidate: empty)
    }

    func testCandidateMustNotRegenerateCachesOrUnknownExtension() throws {
        for signature in ["TREE", "UNTR", "FSMN", "EOIE", "IEOT", "TEST"] {
            let candidate = try fixture(extensions: [(signature, Data([9]))])
            XCTAssertThrowsError(try GitIndexMutationExtensions.validate(original: nil, candidate: candidate)) {
                XCTAssertEqual($0 as? GitIndexMutationExtensions.Rejection, .unsupported)
            }
        }
    }

    func testSlicedDataChecksumAndTruncation() throws {
        let original = try fixture(extensions: [("TREE", Data(repeating: 3, count: 100))])
        let prefixed = Data([98, 99]) + original
        XCTAssertEqual(try GitIndexMutationExtensions.prepare(prefixed.dropFirst(2)),
                       try fixture(extensions: []))
        let undo = try fixture(extensions: [("REUC", Data([8, 9]))])
        let sliced = (Data([42]) + undo).dropFirst()
        try GitIndexMutationExtensions.validate(original: sliced, candidate: sliced)
        XCTAssertThrowsError(try GitIndexMutationExtensions.prepare(original.dropLast()))
        var corrupt = original; corrupt[20] ^= 1
        XCTAssertThrowsError(try GitIndexMutationExtensions.prepare(corrupt))
    }

    func testCancellationDuringExactUndoComparison() throws {
        enum Cancelled: Error { case stopped }
        let original = try fixture(extensions: [("REUC", Data(repeating: 7, count: 200_000))])
        var parserChecks = 0
        _ = try GitIndexValidation.project(original) { parserChecks += 1 }
        var calls = 0
        XCTAssertThrowsError(try GitIndexMutationExtensions.validate(original: original, candidate: original) {
            calls += 1
            if calls == parserChecks * 2 + 5 { throw Cancelled.stopped }
        }) { XCTAssertTrue($0 is Cancelled) }
        XCTAssertEqual(calls, parserChecks * 2 + 5)
    }

    func testCancellationDuringRetainedPayloadCopyReturnsNoPartialIndex() throws {
        enum Cancelled: Error { case stopped }
        let original = try fixture(extensions: [("REUC", Data(repeating: 7, count: 200_000))])
        var parserChecks = 0
        _ = try GitIndexValidation.project(original) { parserChecks += 1 }
        var calls = 0
        XCTAssertThrowsError(try GitIndexMutationExtensions.prepare(original) {
            calls += 1
            if calls == parserChecks + 5 { throw Cancelled.stopped }
        }) { XCTAssertTrue($0 is Cancelled) }
        XCTAssertEqual(calls, parserChecks + 5)
    }

    private func fixture(extensions: [(String, Data)]) throws -> Data {
        let captured = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(GitIndexCapturedFixtures.values["version2"])))
        let projection = try GitIndexValidation.project(captured)
        let entryEnd = captured.count - 20 - projection.extensions.reduce(0) { $0 + 8 + $1.byteCount }
        var body = Data(captured.prefix(entryEnd))
        for (signature, payload) in extensions {
            body.append(contentsOf: signature.utf8)
            let count = UInt32(payload.count)
            body.append(contentsOf: [UInt8(truncatingIfNeeded: count >> 24), UInt8(truncatingIfNeeded: count >> 16),
                                     UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count)])
            body.append(payload)
        }
        return body + Data(Insecure.SHA1.hash(data: body))
    }
}
