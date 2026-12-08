import FusionLanguageServiceProtocol
import Foundation
import XCTest
@testable import FusionMac

final class NativeLanguageServiceFrameCodecTests: XCTestCase {
    func testMaximumPayloadAcrossBoundedReadsWithFollowingFrame() throws {
        // A document-sized frame must span many pipe reads. Use an independent
        // header so this also checks the most significant length byte.
        let payload = Data(repeating: 0xA7, count: 16 * 1024 * 1024)
        let wire = Data([1, 0, 0, 0]) + payload + Data([0, 0, 0, 1, 0x42])
        var decoder = try XCTUnwrap(NativeLanguageServiceFrameCodec())
        var output: [Data] = []
        for start in stride(from: 0, to: wire.count, by: 64 * 1024) {
            let end = min(start + 64 * 1024, wire.count)
            output.append(contentsOf: try decoder.append(wire[start..<end]))
            if end < payload.count + 4 {
                XCTAssertTrue(output.isEmpty)
            }
        }
        XCTAssertEqual(output, [payload, Data([0x42])])
        XCTAssertNoThrow(try decoder.finish())
    }

    func testRoundTripAndEverySplitPointIncludingSingleBytes() throws {
        let encoder = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 32))
        let payload = Data([0x00, 0xFF, 0x41, 0x42])
        let frame = try encoder.encode(payload)

        for split in 0...frame.count {
            var decoder = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 32))
            let firstOutput = try decoder.append(Data(frame.prefix(split)))
            let secondOutput = try decoder.append(Data(frame.dropFirst(split)))
            XCTAssertEqual(firstOutput + secondOutput, [payload])
            XCTAssertNoThrow(try decoder.finish())
        }

        var byteByByte = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 32))
        var decoded: [Data] = []
        for byte in frame {
            decoded += try byteByByte.append(Data([byte]))
        }
        XCTAssertEqual(decoded, [payload])
        XCTAssertNoThrow(try byteByByte.finish())
    }

    func testUsesIndependentBigEndianGoldenVectorsForLengths256And257() throws {
        let encoder = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 300))
        let payload256 = Data((0..<256).map { UInt8($0) })
        var payload257 = payload256
        payload257.append(0xA5)
        let frame256 = Data([0, 0, 1, 0]) + payload256
        let frame257 = Data([0, 0, 1, 1]) + payload257

        XCTAssertEqual(try encoder.encode(payload256), frame256)
        XCTAssertEqual(try encoder.encode(payload257), frame257)

        var decoder = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 300))
        XCTAssertEqual(try decoder.append(frame256 + frame257), [payload256, payload257])
        XCTAssertNoThrow(try decoder.finish())
    }

    func testDecodesCoalescedFramesAndDataWithNonzeroStartIndex() throws {
        let encoder = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 32))
        let first = Data([0x01])
        let second = Data([0x02, 0x03])
        let firstFrame = try encoder.encode(first)
        let secondFrame = try encoder.encode(second)

        var coalesced = Data()
        coalesced.append(firstFrame)
        coalesced.append(secondFrame)
        var decoder = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 32))
        XCTAssertEqual(try decoder.append(coalesced), [first, second])
        XCTAssertNoThrow(try decoder.finish())

        var padded = Data([0xAA])
        padded.append(secondFrame)
        padded.append(0xBB)
        let start = padded.index(after: padded.startIndex)
        let end = padded.index(before: padded.endIndex)
        let nonzeroSlice = padded[start..<end]
        XCTAssertNotEqual(nonzeroSlice.startIndex, 0)

        var slicedDecoder = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 32))
        XCTAssertEqual(try slicedDecoder.append(nonzeroSlice), [second])
        XCTAssertNoThrow(try slicedDecoder.finish())
    }

    func testRejectsInvalidPayloadsAndFixtureMaximum() throws {
        XCTAssertNil(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 0))
        XCTAssertNil(NativeLanguageServiceFrameCodec(maximumPayloadBytes: -1))
        XCTAssertNil(NativeLanguageServiceFrameCodec(
            maximumPayloadBytes: NativeLanguageServiceFrameCodec.maximumPayloadBytes + 1
        ))

        let codec = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 4))
        XCTAssertEqual(try codec.encode(Data([1, 2, 3, 4])).count, 8)
        XCTAssertThrowsError(try codec.encode(Data())) { error in
            XCTAssertEqual(error as? NativeLanguageServiceFrameCodec.Failure, .emptyPayload)
        }
        XCTAssertThrowsError(try codec.encode(Data(repeating: 0, count: 5))) { error in
            XCTAssertEqual(error as? NativeLanguageServiceFrameCodec.Failure, .payloadTooLarge)
        }
    }

    func testRejectsZeroOversizedAndUnsignedMaximumHeaders() throws {
        var zeroLength = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 3))
        XCTAssertThrowsError(try zeroLength.append(Data([0, 0, 0, 0]))) { error in
            XCTAssertEqual(error as? NativeLanguageServiceFrameCodec.Failure, .invalidFrameLength)
        }

        var oversized = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 3))
        XCTAssertThrowsError(try oversized.append(Data([0, 0, 0, 4]))) { error in
            XCTAssertEqual(error as? NativeLanguageServiceFrameCodec.Failure, .payloadTooLarge)
        }

        var unsignedMaximum = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 3))
        XCTAssertThrowsError(try unsignedMaximum.append(Data([0xFF, 0xFF, 0xFF, 0xFF]))) { error in
            XCTAssertEqual(error as? NativeLanguageServiceFrameCodec.Failure, .payloadTooLarge)
        }
    }

    func testEnforcesInputAndPerAppendFrameLimits() throws {
        var chunkLimited = try XCTUnwrap(NativeLanguageServiceFrameCodec())
        XCTAssertThrowsError(try chunkLimited.append(Data(
            repeating: 0,
            count: NativeLanguageServiceFrameCodec.maximumInputChunkBytes + 1
        ))) { error in
            XCTAssertEqual(error as? NativeLanguageServiceFrameCodec.Failure, .inputChunkTooLarge)
        }
        XCTAssertThrowsError(try chunkLimited.finish()) { error in
            XCTAssertEqual(error as? NativeLanguageServiceFrameCodec.Failure, .inputChunkTooLarge)
        }

        let encoder = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 1))
        let frame = try encoder.encode(Data([0x7F]))
        var exactlyMaximumFrames = Data()
        for _ in 0..<NativeLanguageServiceFrameCodec.maximumFramesPerAppend {
            exactlyMaximumFrames.append(frame)
        }
        var exactFrameLimit = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 1))
        XCTAssertEqual(
            try exactFrameLimit.append(exactlyMaximumFrames),
            Array(repeating: Data([0x7F]), count: NativeLanguageServiceFrameCodec.maximumFramesPerAppend)
        )
        XCTAssertNoThrow(try exactFrameLimit.finish())

        var partialNextFrame = Data()
        partialNextFrame.append(exactlyMaximumFrames)
        partialNextFrame.append(contentsOf: frame.prefix(2))
        var partialAfterLimit = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 1))
        XCTAssertEqual(
            try partialAfterLimit.append(partialNextFrame),
            Array(repeating: Data([0x7F]), count: NativeLanguageServiceFrameCodec.maximumFramesPerAppend)
        )
        XCTAssertEqual(try partialAfterLimit.append(Data(frame.dropFirst(2))), [Data([0x7F])])
        XCTAssertNoThrow(try partialAfterLimit.finish())

        var tooManyFrames = Data()
        for _ in 0...NativeLanguageServiceFrameCodec.maximumFramesPerAppend {
            tooManyFrames.append(frame)
        }
        var frameLimited = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 1))
        XCTAssertThrowsError(try frameLimited.append(tooManyFrames)) { error in
            XCTAssertEqual(error as? NativeLanguageServiceFrameCodec.Failure, .frameLimitExceeded)
        }
        XCTAssertThrowsError(try frameLimited.append(Data())) { error in
            XCTAssertEqual(error as? NativeLanguageServiceFrameCodec.Failure, .frameLimitExceeded)
        }
    }

    func testEOFFinishIsIdempotentAndTerminalErrorsStaySticky() throws {
        var complete = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 8))
        XCTAssertNoThrow(try complete.finish())
        XCTAssertNoThrow(try complete.finish())
        XCTAssertThrowsError(try complete.append(Data())) { error in
            XCTAssertEqual(error as? NativeLanguageServiceFrameCodec.Failure, .finished)
        }
        XCTAssertNoThrow(try complete.finish())

        var partialHeader = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 8))
        XCTAssertEqual(try partialHeader.append(Data([0, 0])), [])
        XCTAssertThrowsError(try partialHeader.finish()) { error in
            XCTAssertEqual(error as? NativeLanguageServiceFrameCodec.Failure, .truncatedFrame)
        }
        XCTAssertThrowsError(try partialHeader.append(Data([0]))) { error in
            XCTAssertEqual(error as? NativeLanguageServiceFrameCodec.Failure, .truncatedFrame)
        }
        XCTAssertThrowsError(try partialHeader.finish()) { error in
            XCTAssertEqual(error as? NativeLanguageServiceFrameCodec.Failure, .truncatedFrame)
        }

        var partialBody = try XCTUnwrap(NativeLanguageServiceFrameCodec(maximumPayloadBytes: 8))
        XCTAssertEqual(try partialBody.append(Data([0, 0, 0, 2, 0x41])), [])
        XCTAssertThrowsError(try partialBody.finish()) { error in
            XCTAssertEqual(error as? NativeLanguageServiceFrameCodec.Failure, .truncatedFrame)
        }
    }
}
