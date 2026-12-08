import CryptoKit
import Foundation
import XCTest
@testable import FusionCore

final class GitIndexValidationTests: XCTestCase {
    func testCapturedAppleGitVersionsAndIntentToAdd() throws {
        for (name, version, count, intent) in [("version2", 2, 3, false), ("version3_intent", 3, 4, true), ("version4_intent", 4, 4, true)] {
            let result = try GitIndexValidation.validate(fixture(name))
            XCTAssertEqual(result.version, UInt32(version)); XCTAssertEqual(result.entryCount, count)
            XCTAssertEqual(result.hasIntentToAdd, intent); XCTAssertFalse(result.hasConflicts)
            let projection = try GitIndexValidation.project(fixture(name))
            XCTAssertEqual(projection.summary, result)
            XCTAssertEqual(projection.entries.count, count)
            XCTAssertEqual(projection.entries.contains(where: \.intentToAdd), intent)
        }
    }

    func testProjectionPreservesExactObjectModeStageAndFlags() throws {
        var assumed = entry("a", version: 3, mode: 0o100755)
        assumed[60] |= 0x80 // CE_VALID / assume-unchanged bit.
        assumed.replaceSubrange(40..<60, with: Data(0..<20))
        let data = index(version: 3, entries: [assumed,
                         entry("b", version: 3, extended: 0x2000),
                         entry("c", version: 3, stage: 1), entry("c", version: 3, stage: 3)])
        let result = try GitIndexValidation.project(data)
        XCTAssertEqual(result.entries.map(\.rawPath), ["a", "b", "c", "c"].map { Data($0.utf8) })
        XCTAssertEqual(result.entries.map(\.stage), [0, 0, 1, 3])
        XCTAssertEqual(result.entries[0].mode, 0o100755)
        XCTAssertEqual(result.entries[0].objectID, Data(0..<20))
        XCTAssertTrue(result.entries[0].assumeValid)
        XCTAssertFalse(result.entries[1].assumeValid)
        XCTAssertTrue(result.entries[1].intentToAdd)
        XCTAssertTrue(result.summary.hasConflicts)
    }

    func testProjectionEqualityExcludesStatCacheButDetectsSemanticChanges() throws {
        let original = entry("a")
        var cacheOnly = original
        cacheOnly[3] = 9; cacheOnly[39] = 42 // ctime and cached size.
        let before = try GitIndexValidation.project(index(entries: [original]))
        XCTAssertEqual(before, try GitIndexValidation.project(index(entries: [cacheOnly])))
        for offset in [27, 40, 60] { // mode, object ID, semantic flags.
            var changed = original
            if offset == 27 { changed[27] = 0xed } // 100755
            else if offset == 60 { changed[60] |= 0x80 }
            else { changed[offset] ^= 1 }
            XCTAssertNotEqual(before.entries, try GitIndexValidation.project(index(entries: [changed])).entries)
        }
    }

    func testProjectionExpandsVersionFourPathsWithoutTextNormalization() throws {
        let prefix = entry("folder/one", version: 4, strip: [0])
        let suffix = entry("two", version: 4, strip: [3], fullLength: 10)
        let expanded = try GitIndexValidation.project(index(version: 4, entries: [prefix, suffix]))
        let plain = try GitIndexValidation.project(index(entries: [entry("folder/one"), entry("folder/two")]))
        XCTAssertEqual(expanded.entries, plain.entries)
        let opaque = [Data("a\nb".utf8), Data("e\u{301}".utf8), Data("é".utf8), Data([0xff])]
        XCTAssertEqual(try GitIndexValidation.project(index(entries: opaque.map { entry($0) })).entries.map(\.rawPath), opaque)
        let prefixed = Data([99]) + index(version: 4, entries: [prefix, suffix])
        XCTAssertEqual(try GitIndexValidation.project(prefixed.dropFirst()), expanded)
    }

    func testProjectionRetainsOpaqueExtensionIdentityWithoutTreatingItAsPermission() throws {
        let payload = Data("link\0sdir\0not-a-path".utf8)
        let result = try GitIndexValidation.project(index(entries: [], extensions: [ext("TEST", payload)]))
        XCTAssertEqual(result.extensions.count, 1)
        XCTAssertEqual(result.extensions[0].signature, Data("TEST".utf8))
        XCTAssertEqual(result.extensions[0].byteCount, payload.count)
        XCTAssertEqual(result.extensions[0].payloadSHA256, Data(SHA256.hash(data: payload)))
        let changed = try GitIndexValidation.project(index(entries: [], extensions: [ext("TEST", payload + Data([0]))]))
        XCTAssertNotEqual(result.extensions, changed.extensions)
        let empty = try GitIndexValidation.project(index(entries: [], extensions: [ext("TEST", Data())]))
        XCTAssertEqual(empty.extensions[0].payloadSHA256, Data(SHA256.hash(data: Data())))
    }

    func testCompressedPathProjectionHasIndependentAggregateBound() throws {
        let prefix = String(repeating: "a", count: 4090)
        let count = GitIndexValidation.maximumProjectedPathBytes / 4096 + 1
        var values = [entry(prefix + "000000", version: 4, strip: [0])]
        for number in 1..<count {
            values.append(entry(String(format: "%06d", number), version: 4, strip: [6], fullLength: 4096))
        }
        let compressed = index(version: 4, entries: values)
        XCTAssertLessThan(compressed.count, 1_048_576)
        XCTAssertEqual(try GitIndexValidation.validate(compressed).entryCount, count)
        XCTAssertThrowsError(try GitIndexValidation.project(compressed)) {
            XCTAssertEqual($0 as? GitIndexValidation.Rejection, .tooLarge)
        }
    }

    func testProjectionCancellationDuringExtensionHashNeverReturnsPartialResult() throws {
        let data = index(entries: [entry("a")], extensions: [ext("TEST", Data(repeating: 9, count: 200_000))])
        enum Cancelled: Error { case fixture }
        var validationChecks = 0
        _ = try GitIndexValidation.validate(data) { validationChecks += 1 }
        var projectionChecks = 0
        XCTAssertThrowsError(try GitIndexValidation.project(data) {
            projectionChecks += 1
            // Projection hashes the opaque extension after the normal entry walk.
            if projectionChecks == validationChecks + 1 { throw Cancelled.fixture }
        }) { XCTAssertTrue($0 is Cancelled) }
        XCTAssertEqual(projectionChecks, validationChecks + 1)
    }

    func testCapturedConflictStagesAndSplitSparseRefusal() throws {
        let result = try GitIndexValidation.validate(fixture("conflict"))
        XCTAssertTrue(result.hasConflicts); XCTAssertEqual(result.entryCount, 7)
        reject(try fixture("split"), .splitIndex)
        reject(try fixture("skip_worktree"), .sparseIndex)
    }

    func testEmptyIndexIsDifferentFromMissingOrTruncatedFile() throws {
        for version in 2...4 {
            let result = try GitIndexValidation.validate(index(version: version, entries: []))
            XCTAssertEqual(result.entryCount, 0)
            XCTAssertFalse(result.hasConflicts); XCTAssertFalse(result.hasIntentToAdd)
        }
        reject(Data(), .malformed)
        reject(Data(repeating: 0, count: 31), .malformed)
        reject(index(version: 1, entries: []), .unsupportedVersion)
        reject(index(version: 5, entries: []), .unsupportedVersion)
    }

    func testChecksumAndCompleteEnvelopeAreRequired() throws {
        var damaged = try fixture("version2")
        damaged[40] ^= 1
        reject(damaged, .checksum)
        reject(try fixture("version2").dropLast(), .checksum)
        var body = Data("BAD!".utf8) + be32(2) + be32(0)
        reject(seal(body), .malformed)
        body = Data("DIRC".utf8) + be32(2) + be32(1)
        reject(seal(body), .malformed)
        // Data slices need not start at zero; parsing uses the borrowed bytes.
        let valid = try fixture("version2")
        let prefixed = Data([99]) + valid
        XCTAssertEqual(try GitIndexValidation.validate(prefixed.dropFirst()).entryCount, 3)
    }

    func testOrdinaryModesAndGitlinkSparseModeRefusal() throws {
        for mode in [UInt32(0o100644), 0o100755, 0o120000] {
            XCTAssertNoThrow(try GitIndexValidation.validate(index(entries: [entry("file", mode: mode)])))
        }
        reject(index(entries: [entry("submodule", mode: 0o160000)]), .submodules)
        reject(index(entries: [entry("sparse/", mode: 0o040000)]), .sparseIndex)
        for mode in [UInt32(0), 0o100600, 0o020000, 0xffff81a4] {
            reject(index(entries: [entry("file", mode: mode)]), .malformed)
        }
    }

    func testOpaquePathsAndOnlyStructuralExtensionSignaturesDrivePolicy() throws {
        for name in [Data([0xff]), Data("line\nname".utf8), Data("link-sdir.txt".utf8), Data(":(glob)*".utf8)] {
            XCTAssertNoThrow(try GitIndexValidation.validate(index(entries: [entry(name)])))
        }
        let payload = Data("link\0sdir\0not-an-extension-header".utf8)
        XCTAssertNoThrow(try GitIndexValidation.validate(index(entries: [], extensions: [ext("TEST", payload)])))
        for name in ["", "/root", "a/", "a//b", "../a", "a/./b", "a/.GiT/config"] {
            reject(index(entries: [entry(name)]), .malformed)
        }
    }

    func testByteOrderingDuplicateStagesAndStageZeroMixing() throws {
        XCTAssertNoThrow(try GitIndexValidation.validate(index(entries: [entry("a", stage: 1), entry("a", stage: 3), entry("b") ])))
        for entries in [[entry("b"), entry("a")], [entry("a"), entry("a")],
                        [entry("a"), entry("a", stage: 1)], [entry("a", stage: 2), entry("a", stage: 1)]] {
            reject(index(entries: entries), .malformed)
        }
        XCTAssertNoThrow(try GitIndexValidation.validate(index(entries: [entry("Z"), entry("a")])))
    }

    func testExtendedFlagsAndMalformedPadding() throws {
        let intent = entry("file", version: 3, extended: 0x2000)
        XCTAssertTrue(try GitIndexValidation.validate(index(version: 3, entries: [intent])).hasIntentToAdd)
        reject(index(entries: [intent]), .malformed) // Extended flag in version 2.
        reject(index(version: 3, entries: [entry("file", version: 3, extended: 0x4000)]), .sparseIndex)
        reject(index(version: 3, entries: [entry("file", version: 3, extended: 0x8000)]), .malformed)
        reject(index(version: 3, entries: [entry("file", version: 3, stage: 1, extended: 0x2000)]), .malformed)
        var padded = entry("aa")
        padded[padded.count - 1] = 1 // This entry has seven padding bytes after its terminator.
        reject(index(entries: [padded]), .malformed)
    }

    func testVersionFourPrefixEncodingAndBoundedContinuation() throws {
        let previous = String(repeating: "a", count: 128)
        let first = entry(previous, version: 4, strip: [0])
        // Git offset encoding for 128 strips is 0x80,0x00, not plain LEB128.
        let next = entry("b", version: 4, strip: [0x80, 0])
        XCTAssertEqual(try GitIndexValidation.validate(index(version: 4, entries: [first, next])).entryCount, 2)
        reject(index(version: 4, entries: [entry("a", version: 4, strip: [1])]), .malformed)
        reject(index(version: 4, entries: [entry("a", version: 4, strip: Array(repeating: 0xff, count: 20))]), .malformed)
        let prefix = entry("folder/one", version: 4, strip: [0])
        let suffix = entry("two", version: 4, strip: [3], fullLength: 10)
        XCTAssertNoThrow(try GitIndexValidation.validate(index(version: 4, entries: [prefix, suffix])))
    }

    func testExtensionFramingAndRequiredExtensions() {
        reject(index(entries: [], extensions: [ext("link", Data())]), .splitIndex)
        reject(index(entries: [], extensions: [ext("sdir", Data())]), .sparseIndex)
        reject(index(entries: [], extensions: [ext("next", Data())]), .requiredExtension)
        reject(index(entries: [], extensions: [ext("TEST", Data()), ext("TEST", Data())]), .malformed)
        reject(index(entries: [], extensions: [Data("TEST".utf8) + be32(UInt32.max)]), .malformed)
        reject(index(entries: [], extensions: [Data([65])]), .malformed)
    }

    func testLimitsAndCancellationNeverReturnPartialSummary() throws {
        reject(Data(repeating: 0, count: GitIndexValidation.maximumBytes + 1), .tooLarge)
        let excessive = Data("DIRC".utf8) + be32(2) + be32(UInt32(GitIndexValidation.maximumEntries + 1))
        reject(seal(excessive), .tooLarge)
        XCTAssertNoThrow(try GitIndexValidation.validate(index(entries: [entry(String(repeating: "a", count: 4096))])))
        reject(index(entries: [entry(String(repeating: "a", count: 4097))]), .tooLarge)
        enum Cancelled: Error { case fixture }
        var calls = 0
        XCTAssertThrowsError(try GitIndexValidation.validate(try fixture("version2")) {
            calls += 1
            if calls == 5 { throw Cancelled.fixture }
        }) { XCTAssertTrue($0 is Cancelled) }
        XCTAssertEqual(calls, 5)
    }

    private func fixture(_ name: String) throws -> Data {
        try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(GitIndexCapturedFixtures.values[name])))
    }
    private func reject(_ data: Data, _ expected: GitIndexValidation.Rejection, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try GitIndexValidation.validate(data), file: file, line: line) {
            XCTAssertEqual($0 as? GitIndexValidation.Rejection, expected, file: file, line: line)
        }
        XCTAssertThrowsError(try GitIndexValidation.project(data), file: file, line: line) {
            XCTAssertEqual($0 as? GitIndexValidation.Rejection, expected, file: file, line: line)
        }
    }
    private func be32(_ value: UInt32) -> Data { Data([UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]) }
    private func be16(_ value: UInt16) -> Data { Data([UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]) }
    private func seal(_ body: Data) -> Data { body + Data(Insecure.SHA1.hash(data: body)) }
    private func index(version: Int = 2, entries: [Data], extensions: [Data] = []) -> Data {
        seal(Data("DIRC".utf8) + be32(UInt32(version)) + be32(UInt32(entries.count)) + entries.reduce(Data(), +) + extensions.reduce(Data(), +))
    }
    private func ext(_ signature: String, _ body: Data) -> Data { Data(signature.utf8) + be32(UInt32(body.count)) + body }
    private func entry(_ name: String, version: Int = 2, mode: UInt32 = 0o100644, stage: UInt16 = 0,
                       extended: UInt16? = nil, strip: [UInt8] = [], fullLength: Int? = nil) -> Data {
        entry(Data(name.utf8), version: version, mode: mode, stage: stage, extended: extended, strip: strip, fullLength: fullLength)
    }
    private func entry(_ name: Data, version: Int = 2, mode: UInt32 = 0o100644, stage: UInt16 = 0,
                       extended: UInt16? = nil, strip: [UInt8] = [], fullLength: Int? = nil) -> Data {
        var body = Data(repeating: 0, count: 24) + be32(mode) + Data(repeating: 0, count: 12) + Data(repeating: 1, count: 20)
        body += be16(UInt16(min(fullLength ?? name.count, 0xfff)) | (stage << 12) | (extended == nil ? 0 : 0x4000))
        if let extended { body += be16(extended) }
        if version == 4 { body.append(contentsOf: strip) }
        body += name; body.append(0)
        if version != 4 { while body.count % 8 != 0 { body.append(0) } }
        return body
    }
}
