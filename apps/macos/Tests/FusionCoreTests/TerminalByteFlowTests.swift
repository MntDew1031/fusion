import Foundation
import XCTest
@testable import FusionCore

final class TerminalByteFlowTests: XCTestCase {
    private let limits = TerminalByteFlow.Limits(inputCapacityBytes: 16, maximumInputBytesPerAppend: 8,
        outputCapacityBytes: 24, outputLowWaterBytes: 6, maximumOutputBatchBytes: 5)

    func testRawUTF8AndANSIStayLosslessAcrossByteAppendsAndRingWrap() throws {
        let identity = TerminalSessionIdentity()
        var flow = try TerminalByteFlow(identity: identity, limits: limits)
        let payload = Data("\u{1b}[32mcafé e\u{301}🌱\u{1b}[0m\r\n\u{1b}]2;title\u{7}".utf8)
        var received = Data(), expectedSequence: UInt64 = 0
        // More bytes than backing capacity, one-byte fragments and small acks
        // force wraparound without storing one object per producer fragment.
        for byte in payload {
            if flow.remainingOutputCapacityBytes == 0 {
                let batch = try XCTUnwrap(flow.peekOutput(identity: identity))
                XCTAssertEqual(batch.sequence, expectedSequence); expectedSequence += 1
                received.append(batch.bytes)
                try flow.acknowledgeOutput(identity: identity, sequence: batch.sequence)
            }
            try flow.appendOutput(Data([byte]), identity: identity)
        }
        while let batch = try flow.peekOutput(identity: identity) {
            XCTAssertEqual(batch.sequence, expectedSequence); expectedSequence += 1
            XCTAssertLessThanOrEqual(batch.bytes.count, limits.maximumOutputBatchBytes)
            received.append(batch.bytes)
            try flow.acknowledgeOutput(identity: identity, sequence: batch.sequence)
        }
        XCTAssertEqual(received, payload)
        XCTAssertEqual(flow.pendingOutputBytes, 0)
    }

    func testOutputPeekIsStableAcrossAppendAndOnlyExactAckConsumes() throws {
        let identity = TerminalSessionIdentity()
        var flow = try TerminalByteFlow(identity: identity, limits: limits)
        try flow.appendOutput(Data([0, 1, 2]), identity: identity)
        let first = try XCTUnwrap(flow.peekOutput(identity: identity))
        XCTAssertEqual(first.bytes, Data([0, 1, 2]))
        try flow.appendOutput(Data([3, 4, 5, 6]), identity: identity)
        XCTAssertEqual(try flow.peekOutput(identity: identity), first)
        XCTAssertThrowsError(try flow.acknowledgeOutput(identity: identity, sequence: 1)) {
            XCTAssertEqual($0 as? TerminalByteFlow.Rejection, .outputSequence)
        }
        let foreign = TerminalSessionIdentity(session: identity.session, generation: UUID())
        XCTAssertThrowsError(try flow.acknowledgeOutput(identity: foreign, sequence: first.sequence))
        XCTAssertEqual(flow.pendingOutputBytes, 7)
        XCTAssertEqual(try flow.peekOutput(identity: identity), first)
        try flow.acknowledgeOutput(identity: identity, sequence: first.sequence)
        XCTAssertThrowsError(try flow.acknowledgeOutput(identity: identity, sequence: first.sequence))
        let second = try XCTUnwrap(flow.peekOutput(identity: identity))
        XCTAssertEqual(second.sequence, 1); XCTAssertEqual(second.bytes, Data([3, 4, 5, 6]))
        XCTAssertThrowsError(try flow.acknowledgeOutput(identity: identity, sequence: 0))
        XCTAssertEqual(try flow.peekOutput(identity: identity), second)
        try flow.acknowledgeOutput(identity: identity, sequence: 1)
        XCTAssertNil(try flow.peekOutput(identity: identity))
    }

    func testOutputCapacityRefusalAndBackpressureHysteresisDoNotDropBytes() throws {
        let identity = TerminalSessionIdentity()
        var flow = try TerminalByteFlow(identity: identity, limits: limits)
        let all = Data(0..<24)
        try flow.appendOutput(Data(all.prefix(23)), identity: identity)
        XCTAssertFalse(flow.isOutputPaused)
        XCTAssertThrowsError(try flow.appendOutput(Data([23, 24]), identity: identity))
        XCTAssertEqual(flow.pendingOutputBytes, 23); XCTAssertEqual(flow.remainingOutputCapacityBytes, 1)
        XCTAssertFalse(flow.isOutputPaused, "Rejected append cannot alter pressure state")
        try flow.appendOutput(Data([23]), identity: identity)
        XCTAssertTrue(flow.isOutputPaused)
        XCTAssertThrowsError(try flow.appendOutput(Data([24]), identity: identity))
        var received = Data()
        for index in 0..<4 {
            let batch = try XCTUnwrap(flow.peekOutput(identity: identity)); received.append(batch.bytes)
            try flow.acknowledgeOutput(identity: identity, sequence: batch.sequence)
            XCTAssertEqual(flow.isOutputPaused, index < 3, "Resume only at/below low water")
        }
        XCTAssertEqual(flow.pendingOutputBytes, 4)
        while let batch = try flow.peekOutput(identity: identity) {
            received.append(batch.bytes); try flow.acknowledgeOutput(identity: identity, sequence: batch.sequence)
        }
        XCTAssertEqual(received, all)
    }

    func testBackpressureResumesAtExactLowWaterAndCanPauseAgain() throws {
        let identity = TerminalSessionIdentity()
        var flow = try TerminalByteFlow(identity: identity, limits: .init(inputCapacityBytes: 4,
            maximumInputBytesPerAppend: 4, outputCapacityBytes: 12, outputLowWaterBytes: 4,
            maximumOutputBatchBytes: 4))
        try flow.appendOutput(Data(repeating: 1, count: 12), identity: identity)
        XCTAssertTrue(flow.isOutputPaused)
        for _ in 0..<2 {
            let batch = try XCTUnwrap(flow.peekOutput(identity: identity))
            try flow.acknowledgeOutput(identity: identity, sequence: batch.sequence)
        }
        XCTAssertEqual(flow.pendingOutputBytes, 4); XCTAssertFalse(flow.isOutputPaused)
        try flow.appendOutput(Data(repeating: 2, count: 7), identity: identity)
        XCTAssertFalse(flow.isOutputPaused)
        try flow.appendOutput(Data([2]), identity: identity)
        XCTAssertTrue(flow.isOutputPaused)
    }

    func testPartialInputWriteConsumesOnlyReportedPrefixAndPreservesWrappedFIFO() throws {
        let identity = TerminalSessionIdentity()
        var flow = try TerminalByteFlow(identity: identity, limits: limits)
        let first = Data("café🌱".utf8) // Nine bytes, deliberately split mid scalar below.
        try flow.appendInput(Data(first.prefix(8)), identity: identity)
        try flow.appendInput(Data(first.suffix(1)), identity: identity)
        XCTAssertThrowsError(try flow.consumeInput(writtenBytes: 1, identity: identity))
        XCTAssertEqual(try flow.peekInput(maximumBytes: 4, identity: identity), Data(first.prefix(4)))
        XCTAssertThrowsError(try flow.consumeInput(writtenBytes: 5, identity: identity))
        XCTAssertEqual(flow.pendingInputBytes, 9)
        try flow.consumeInput(writtenBytes: 0, identity: identity)
        try flow.consumeInput(writtenBytes: 3, identity: identity)
        XCTAssertThrowsError(try flow.consumeInput(writtenBytes: 1, identity: identity), "A new peek follows each partial write")
        try flow.appendInput(Data([10, 11, 12, 13, 14, 15, 16, 17]), identity: identity)
        var written = Data(first.prefix(3))
        while let bytes = try flow.peekInput(maximumBytes: 3, identity: identity) {
            written.append(bytes.prefix(1))
            try flow.consumeInput(writtenBytes: 1, identity: identity)
        }
        XCTAssertEqual(written, first + Data([10, 11, 12, 13, 14, 15, 16, 17]))
        XCTAssertEqual(flow.pendingInputBytes, 0)
    }

    func testInputCapacityChunkLimitAndForeignGenerationRejectWithoutMutation() throws {
        let identity = TerminalSessionIdentity()
        let wrongGeneration = TerminalSessionIdentity(session: identity.session, generation: UUID())
        let wrongSession = TerminalSessionIdentity(session: UUID(), generation: identity.generation)
        var flow = try TerminalByteFlow(identity: identity, limits: limits)
        try flow.appendInput(Data(0..<8), identity: identity)
        let peek = try flow.peekInput(maximumBytes: Int.max, identity: identity)
        XCTAssertEqual(peek, Data(0..<8))
        for foreign in [wrongGeneration, wrongSession] {
            XCTAssertThrowsError(try flow.appendInput(Data([9]), identity: foreign))
            XCTAssertThrowsError(try flow.peekInput(maximumBytes: 1, identity: foreign))
            XCTAssertThrowsError(try flow.consumeInput(writtenBytes: 1, identity: foreign))
            XCTAssertThrowsError(try flow.freezeInput(identity: foreign))
            XCTAssertThrowsError(try flow.appendOutput(Data([9]), identity: foreign))
            XCTAssertThrowsError(try flow.peekOutput(identity: foreign))
        }
        XCTAssertFalse(flow.isInputFrozen); XCTAssertEqual(flow.pendingOutputBytes, 0)
        XCTAssertThrowsError(try flow.appendInput(Data(repeating: 0, count: 9), identity: identity))
        try flow.appendInput(Data(8..<16), identity: identity)
        XCTAssertThrowsError(try flow.appendInput(Data([16]), identity: identity))
        XCTAssertEqual(flow.pendingInputBytes, 16)
        XCTAssertEqual(try flow.peekInput(maximumBytes: 8, identity: identity), peek)
        XCTAssertThrowsError(try flow.peekInput(maximumBytes: 0, identity: identity))
        XCTAssertThrowsError(try flow.consumeInput(writtenBytes: -1, identity: identity))
        try flow.consumeInput(writtenBytes: 8, identity: identity)
        XCTAssertEqual(try flow.peekInput(maximumBytes: 8, identity: identity), Data(8..<16))
    }

    func testFreezeInputInvalidatesPendingWriteAndLeavesOutputDrainable() throws {
        let identity = TerminalSessionIdentity()
        var flow = try TerminalByteFlow(identity: identity, limits: limits)
        try flow.appendInput(Data([1, 2, 3]), identity: identity)
        _ = try flow.peekInput(maximumBytes: 3, identity: identity)
        try flow.appendOutput(Data([4, 5]), identity: identity)
        let batch = try XCTUnwrap(flow.peekOutput(identity: identity))
        try flow.freezeInput(identity: identity); try flow.freezeInput(identity: identity)
        XCTAssertTrue(flow.isInputFrozen); XCTAssertEqual(flow.pendingInputBytes, 0)
        XCTAssertThrowsError(try flow.appendInput(Data(), identity: identity))
        XCTAssertThrowsError(try flow.peekInput(maximumBytes: 1, identity: identity))
        XCTAssertThrowsError(try flow.consumeInput(writtenBytes: 1, identity: identity))
        XCTAssertEqual(try flow.peekOutput(identity: identity), batch)
        try flow.appendOutput(Data([6]), identity: identity)
        try flow.acknowledgeOutput(identity: identity, sequence: batch.sequence)
        XCTAssertEqual(try flow.peekOutput(identity: identity)?.bytes, Data([6]))
    }

    func testSequenceExhaustionNeverWrapsOrAdmitsMoreOutput() throws {
        let identity = TerminalSessionIdentity()
        var flow = try TerminalByteFlow(identity: identity, limits: limits, initialOutputSequence: UInt64.max - 1)
        try flow.appendOutput(Data([1, 2, 3, 4, 5, 6]), identity: identity)
        let batch = try XCTUnwrap(flow.peekOutput(identity: identity))
        XCTAssertEqual(batch.sequence, UInt64.max - 1)
        XCTAssertThrowsError(try flow.acknowledgeOutput(identity: identity, sequence: UInt64.max))
        XCTAssertEqual(flow.pendingOutputBytes, 6)
        try flow.acknowledgeOutput(identity: identity, sequence: batch.sequence)
        XCTAssertTrue(flow.isOutputSequenceExhausted); XCTAssertTrue(flow.isOutputPaused)
        XCTAssertEqual(flow.pendingOutputBytes, 1, "Unpublishable bytes are retained, never dropped")
        XCTAssertThrowsError(try flow.peekOutput(identity: identity)) {
            XCTAssertEqual($0 as? TerminalByteFlow.Rejection, .outputSequenceExhausted)
        }
        XCTAssertThrowsError(try flow.appendOutput(Data([7]), identity: identity))
        XCTAssertThrowsError(try flow.acknowledgeOutput(identity: identity, sequence: 0))
        XCTAssertEqual(flow.pendingOutputBytes, 1)
    }

    func testProductionBoundsAndInvalidLimitCombinations() throws {
        let identity = TerminalSessionIdentity()
        var flow = try TerminalByteFlow(identity: identity)
        XCTAssertEqual(flow.remainingOutputCapacityBytes, 4 * 1024 * 1024)
        try flow.appendInput(Data(repeating: 0x1b, count: 64 * 1024), identity: identity)
        XCTAssertEqual(try flow.peekInput(maximumBytes: Int.max, identity: identity)?.count, 64 * 1024)
        XCTAssertThrowsError(try flow.appendInput(Data(repeating: 0, count: 64 * 1024 + 1), identity: identity))
        for (input, chunk, output, low, batch) in [(0,1,24,6,5),(16,17,24,6,5),(16,8,0,0,1),
            (16,8,24,24,5),(16,8,24,-1,5),(16,8,24,6,25),(Int.max,8,24,6,5),
            (16,8,Int.max,6,5),(16,8,24,6,0)] {
            XCTAssertThrowsError(try TerminalByteFlow(identity: identity, limits: .init(inputCapacityBytes: input,
                maximumInputBytesPerAppend: chunk, outputCapacityBytes: output, outputLowWaterBytes: low,
                maximumOutputBatchBytes: batch)))
        }
    }
}
