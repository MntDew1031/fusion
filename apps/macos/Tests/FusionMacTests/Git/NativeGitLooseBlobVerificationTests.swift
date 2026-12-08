import CryptoKit
import Foundation
import XCTest
import zlib
@testable import FusionMac

final class NativeGitLooseBlobVerificationTests: XCTestCase {
    private typealias Verifier = NativeGitLooseBlobVerification

    func testEmptyBlobMatchesKnownGitObjectID() throws {
        let bytes = Data(), compressed = try compress(frame(bytes))
        let result = try verify(compressed, bytes)
        XCTAssertEqual(result.gitSHA1.map { String(format: "%02x", $0) }.joined(), "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391")
        XCTAssertEqual(result.byteCount, 0)
        XCTAssertEqual(result.nativeSHA256, Data(SHA256.hash(data: bytes)))
        XCTAssertEqual(result.compressedByteCount, compressed.count)
        XCTAssertEqual(result.compressedSHA256, Data(SHA256.hash(data: compressed)))
    }

    func testBinaryContentAndNonzeroDataSlicesRemainByteExact() throws {
        let content = Data([0, 255, 13, 10, 9, 27, 0, 128])
        let compressed = try compress(frame(content))
        let contentSlice = (Data([7, 8]) + content).dropFirst(2)
        let compressedSlice = (Data([1, 2, 3]) + compressed).dropFirst(3)
        let oidSlice = (Data([9]) + oid(content)).dropFirst()
        let shaSlice = (Data([9]) + Data(SHA256.hash(data: content))).dropFirst()
        XCTAssertEqual(contentSlice.startIndex, 2)
        XCTAssertEqual(compressedSlice.startIndex, 3)
        let result = try Verifier.verify(compressed: compressedSlice, capturedBytes: contentSlice,
                                         expectedGitSHA1: oidSlice, expectedNativeSHA256: shaSlice)
        XCTAssertEqual(result, try verify(compressed, content))
    }

    func testMaximumContentStreamsAcrossInputAndOutputChunks() throws {
        // Deterministic synthetic bytes exercise incompressible input chunking.
        var state: UInt32 = 0x12345678
        let bytes = Data((0..<Verifier.maximumContentBytes).map { _ -> UInt8 in
            state ^= state << 13; state ^= state >> 17; state ^= state << 5
            return UInt8(truncatingIfNeeded: state)
        })
        let compressed = try compress(frame(bytes))
        XCTAssertGreaterThan(compressed.count, Verifier.chunkBytes * 2)
        XCTAssertLessThanOrEqual(compressed.count, Verifier.maximumCompressedBytes)
        var checks = 0
        let result = try verify(compressed, bytes) { checks += 1 }
        XCTAssertEqual(result.byteCount, Verifier.maximumContentBytes)
        XCTAssertGreaterThan(checks, 60)
        let repeated = Data(repeating: 42, count: Verifier.maximumContentBytes)
        XCTAssertEqual(try verify(compress(frame(repeated)), repeated).byteCount, repeated.count)
    }

    func testNoncanonicalSizeAndHeaderAreRejectedEvenWithValidZlibChecksum() throws {
        let content = Data("abc".utf8)
        let headers = ["blob 03\0", "blob +3\0", "blob -3\0", "blob  3\0", "blob 3 \0",
                       "blob 3\n", "blob 999999999999999999999999999999\0", "blob 0\0"]
        for header in headers {
            assertFailure(try compress(Data(header.utf8) + content), content, .contentMismatch)
        }
        assertFailure(try compress(Data("blob 00\0".utf8)), Data(), .contentMismatch)
    }

    func testOtherGitObjectTypesAndEmbeddedHeaderAreRejected() throws {
        let content = Data("abc".utf8)
        for name in ["tree", "commit", "tag", "Blob"] {
            assertFailure(try compress(Data("\(name) 3\0".utf8) + content), content, .contentMismatch)
        }
        assertFailure(try compress(frame(content) + frame(Data())), content, .contentMismatch)
    }

    func testWrongCapturedBytesOrDeclaredBodyLengthCannotVerify() throws {
        let content = Data("abc".utf8)
        assertFailure(try compress(frame(Data("abd".utf8))), content, .contentMismatch)
        assertFailure(try compress(Data("blob 3\0ab".utf8)), content, .invalidStream)
        assertFailure(try compress(Data("blob 3\0abcd".utf8)), content, .contentMismatch)
    }

    func testEveryTruncatedPrefixAndCorruptChecksumIsRejected() throws {
        let content = Data("complete zlib stream including checksum".utf8)
        let compressed = try compress(frame(content))
        for count in 0..<compressed.count {
            assertFailure(Data(compressed.prefix(count)), content, .invalidStream)
        }
        var corrupt = compressed
        corrupt[corrupt.count - 1] ^= 1
        assertFailure(corrupt, content, .invalidStream)
    }

    func testTrailingBytesAndConcatenatedStreamsAreRejected() throws {
        let content = Data("abc".utf8), compressed = try compress(frame(Data("abc".utf8)))
        assertFailure(compressed + Data([0]), content, .invalidStream)
        assertFailure(try compressed + compress(Data()), content, .invalidStream)
        assertFailure(compressed + compressed, content, .invalidStream)
        // Also cross the input chunk boundary; no partially supplied tail wins.
        assertFailure(compressed + Data(repeating: 0, count: Verifier.chunkBytes * 2), content, .invalidStream)
    }

    func testRawDeflateGzipAndPresetDictionaryAreNotLooseZlibObjects() throws {
        let content = Data("dictionary dictionary dictionary".utf8)
        assertFailure(try compress(frame(content), windowBits: -15), content, .invalidStream)
        assertFailure(try compress(frame(content), windowBits: 31), content, .invalidStream)
        assertFailure(try compress(frame(content), dictionary: Data("dictionary".utf8)), content, .invalidStream)
    }

    func testBothExpectedDigestsAndTheirLengthsAreRequired() throws {
        let content = Data("abc".utf8), compressed = try compress(frame(Data("abc".utf8)))
        for wrongSHA1 in [true, false] {
            XCTAssertThrowsError(try Verifier.verify(compressed: compressed, capturedBytes: content,
                expectedGitSHA1: wrongSHA1 ? Data(repeating: 0, count: 20) : oid(content),
                expectedNativeSHA256: wrongSHA1 ? Data(SHA256.hash(data: content)) : Data(repeating: 0, count: 32))) {
                XCTAssertEqual($0 as? Verifier.Failure, .digestMismatch)
            }
        }
        for lengths in [(19, 32), (21, 32), (20, 31), (20, 33)] {
            XCTAssertThrowsError(try Verifier.verify(compressed: compressed, capturedBytes: content,
                expectedGitSHA1: Data(repeating: 0, count: lengths.0),
                expectedNativeSHA256: Data(repeating: 0, count: lengths.1))) {
                XCTAssertEqual($0 as? Verifier.Failure, .invalidExpectedDigest)
            }
        }
    }

    func testInputBoundsRefuseBeforeAnyInflation() throws {
        assertFailure(Data(repeating: 0, count: Verifier.maximumCompressedBytes + 1), Data(), .tooLarge)
        let oversized = Data(repeating: 0, count: Verifier.maximumContentBytes + 1)
        // No valid compressed data is needed: input admission wins first.
        XCTAssertThrowsError(try Verifier.verify(compressed: Data(), capturedBytes: oversized,
            expectedGitSHA1: Data(), expectedNativeSHA256: Data())) {
            XCTAssertEqual($0 as? Verifier.Failure, .tooLarge)
        }
    }

    func testCompressedExpansionCannotExceedCapturedFrame() throws {
        let captured = Data(repeating: 65, count: Verifier.maximumContentBytes)
        let bomb = Data("blob \(captured.count)\0".utf8) + captured + captured
        let compressed = try compress(bomb)
        XCTAssertLessThan(compressed.count, Verifier.chunkBytes)
        assertFailure(compressed, captured, .contentMismatch)
    }

    func testCancellationBeforeDuringAndAfterInflationPreservesBodyError() throws {
        enum Marker: Error, Equatable { case cancelled }
        let content = Data(repeating: 42, count: Verifier.maximumContentBytes)
        let compressed = try compress(frame(content))
        var totalChecks = 0
        _ = try verify(compressed, content) { totalChecks += 1 }
        for stop in [1, 5, totalChecks] {
            var checks = 0
            XCTAssertThrowsError(try verify(compressed, content) {
                checks += 1; if checks == stop { throw Marker.cancelled }
            }) { XCTAssertEqual($0 as? Marker, .cancelled) }
            XCTAssertEqual(checks, stop)
        }
        XCTAssertEqual(try verify(compressed, content).byteCount, content.count)
    }

    private func frame(_ content: Data) -> Data { Data("blob \(content.count)\0".utf8) + content }
    private func oid(_ content: Data) -> Data { Data(Insecure.SHA1.hash(data: frame(content))) }
    private func verify(_ compressed: Data, _ content: Data, check: () throws -> Void = {}) throws -> Verifier.Verified {
        try Verifier.verify(compressed: compressed, capturedBytes: content, expectedGitSHA1: oid(content),
                            expectedNativeSHA256: Data(SHA256.hash(data: content)), check: check)
    }
    private func assertFailure(_ compressed: Data, _ content: Data, _ expected: Verifier.Failure,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try verify(compressed, content), file: file, line: line) {
            XCTAssertEqual($0 as? Verifier.Failure, expected, file: file, line: line)
        }
    }

    /// Actual SDK compressor creates fresh fixtures. Nonstandard wrappers and
    /// dictionaries exist only here to challenge the production zlib-only gate.
    private func compress(_ bytes: Data, windowBits: Int32 = 15, dictionary: Data? = nil) throws -> Data {
        var stream = z_stream()
        guard deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, windowBits, 8,
                            Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw Verifier.Failure.decompressionFailed
        }
        defer { deflateEnd(&stream) }
        if let dictionary {
            let status = dictionary.withUnsafeBytes {
                deflateSetDictionary(&stream, $0.bindMemory(to: UInt8.self).baseAddress, uInt(dictionary.count))
            }
            guard status == Z_OK else { throw Verifier.Failure.decompressionFailed }
        }
        var output = Data(count: Int(compressBound(uLong(bytes.count))) + 64)
        let status = bytes.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { buffer in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
                stream.avail_in = uInt(bytes.count)
                stream.next_out = buffer.bindMemory(to: UInt8.self).baseAddress
                stream.avail_out = uInt(buffer.count)
                return deflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END else { throw Verifier.Failure.decompressionFailed }
        return Data(output.prefix(Int(stream.total_out)))
    }
}
