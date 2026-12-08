import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatArchiveScalarSummaryProgramTests: XCTestCase {
    private var limits: NativeChatArchiveScalarSummaryProgram.Limits {
        .init(budget: .nativeDefault, contextCapacityTokens: 20_480,
              outputReserveTokens: 2_048, framingReserveTokens: 2_048,
              fixedWireOverheadBytes: 4_096)
    }

    func testASCIIBoundaryAndLargeLegalPromptsRunSequentially() throws {
        for byteCount in [32_768, 32_769, 50 * 1_024, 200 * 1_024, 512 * 1_024] {
            let source = try message(String(repeating: "a", count: byteCount))
            let program = try NativeChatArchiveScalarSummaryProgram(messages: [source], limits: limits)
            XCTAssertEqual(Data(program.fragments.flatMap { Array($0.content.utf8) }),
                           Data(source.content.utf8), "source size \(byteCount)")
            XCTAssertEqual(program.fragments.map(\.ordinal), Array(program.fragments.indices))
            XCTAssertTrue(program.fragments.allSatisfy { $0.messageID == source.id && $0.role == .user })
            XCTAssertGreaterThanOrEqual(program.fragments.count, byteCount > 32_768 ? 2 : 1)

            var cursor = program.initialCursor
            for index in program.fragments.indices {
                let request = try XCTUnwrap(program.request(for: cursor))
                XCTAssertEqual(request.fragment, program.fragments[index])
                XCTAssertFalse(request.grantsToolAuthority)
                XCTAssertFalse(request.grantsPublicationAuthority)
                XCTAssertEqual(request.maximumOutputTokens, limits.outputReserveTokens)
                XCTAssertEqual(request.isFinalFragment, index == program.fragments.count - 1)
                assertBounded(request, budget: limits.budget)
                cursor = try program.advance(cursor, output: "Summary after fragment \(index).", finishReason: "stop")
            }
            XCTAssertNil(try program.request(for: cursor))
            XCTAssertEqual(cursor.completedFragmentCount, program.fragments.count)
        }
    }

    func testUnicodeAndCombiningScalarsReconstructExactBytes() throws {
        let content = String(repeating: "😀e\u{301}🙂", count: 1_000)
            + "e" + String(repeating: "\u{301}", count: 16_384)
        let source = try message(content)
        let program = try NativeChatArchiveScalarSummaryProgram(
            messages: [source], previousSummary: "Earlier exact context.", limits: limits)
        XCTAssertGreaterThan(program.fragments.count, 1)
        var bytes = Data()
        var offset = 0
        for fragment in program.fragments {
            XCTAssertEqual(fragment.byteRange.lowerBound, offset)
            XCTAssertEqual(fragment.byteRange.count, fragment.content.utf8.count)
            offset = fragment.byteRange.upperBound
            bytes.append(contentsOf: fragment.content.utf8)
        }
        XCTAssertEqual(bytes, Data(content.utf8))
        XCTAssertEqual(offset, content.utf8.count)
        let first = try XCTUnwrap(program.request(for: program.initialCursor))
        XCTAssertTrue(first.history[0].content.contains("Earlier exact context."))
        XCTAssertTrue(first.history[1].content.contains("role=user"))
        assertBounded(first, budget: limits.budget)
    }

    func testMultipleMessageRolesAndFragmentOrdinalsPreserveOrder() throws {
        let first = try message(String(repeating: "u", count: 50 * 1_024), id: 1)
        let second = try message("Assistant result 😀", role: .assistant, id: 2)
        let program = try NativeChatArchiveScalarSummaryProgram(messages: [first, second], limits: limits)
        XCTAssertEqual(program.fragments.last?.messageID, second.id)
        XCTAssertEqual(program.fragments.last?.role, .assistant)
        XCTAssertEqual(program.fragments.last?.ordinal, 0)
        XCTAssertEqual(program.fragments.filter { $0.messageID == first.id }.map(\.ordinal),
                       Array(0..<(program.fragments.count - 1)))
        XCTAssertEqual(Data(program.fragments.filter { $0.messageID == first.id }
            .flatMap { Array($0.content.utf8) }), Data(first.content.utf8))
    }

    func testSemanticQualifiersSurviveFragmentationAndDoNotBecomeAuthority() throws {
        let source = try message(String(repeating: "Synthetic context. ", count: 2_000)
            + "Rejected alternative quantity: 32 crates. No release occurred; rollback was not executed. "
            + "Only command completion is unknown.")
        let program = try NativeChatArchiveScalarSummaryProgram(messages: [source],
            previousSummary: "Earlier derived memory: rejected count 32.", limits: limits)
        XCTAssertGreaterThan(program.fragments.count, 1)
        XCTAssertEqual(Data(program.fragments.flatMap { Array($0.content.utf8) }), Data(source.content.utf8))
        var cursor = program.initialCursor
        for fragment in program.fragments {
            let request = try XCTUnwrap(program.request(for: cursor))
            XCTAssertEqual(request.fragment, fragment)
            XCTAssertEqual(request.prompt, NativeChatSummaryPrefixPlanner.instruction)
            XCTAssertFalse(request.grantsToolAuthority)
            XCTAssertFalse(request.grantsPublicationAuthority)
            assertBounded(request, budget: limits.budget)
            // Synthetic summarizer output; this test proves transport, not model fidelity.
            cursor = try program.advance(cursor, output: "A bounded fixture summary.", finishReason: "stop")
        }
        XCTAssertNil(try program.request(for: cursor))
    }

    func testInvalidCapacityAndUnfitScalarRefuseBeforeRequest() throws {
        let source = try message("😀")
        let invalid = NativeChatArchiveScalarSummaryProgram.Limits(
            budget: .nativeDefault, contextCapacityTokens: 20_480,
            outputReserveTokens: 0, framingReserveTokens: 2_048,
            fixedWireOverheadBytes: 4_096)
        XCTAssertThrowsError(try NativeChatArchiveScalarSummaryProgram(messages: [source], limits: invalid)) {
            XCTAssertEqual($0 as? NativeChatArchiveScalarSummaryProgram.Failure, .invalidCapacity)
        }
        let tinyBudget = try NativeChatContextBudget(
            maximumHistoryMessages: 2, maximumUTF8Bytes: 32,
            maximumUTF16Units: 32, maximumEstimatedInputTokens: 8)
        let tiny = NativeChatArchiveScalarSummaryProgram.Limits(
            budget: tinyBudget, contextCapacityTokens: 512,
            outputReserveTokens: 128, framingReserveTokens: 128,
            fixedWireOverheadBytes: 4_096)
        XCTAssertThrowsError(try NativeChatArchiveScalarSummaryProgram(messages: [source], limits: tiny)) {
            XCTAssertEqual($0 as? NativeChatArchiveScalarSummaryProgram.Failure, .unfitScalar)
        }
    }

    func testOutputReserveMatchesRuntimeMinimum() throws {
        let source = try message("A")
        let belowMinimum = NativeChatArchiveScalarSummaryProgram.Limits(
            budget: .nativeDefault, contextCapacityTokens: 20_480,
            outputReserveTokens: 63, framingReserveTokens: 2_048,
            fixedWireOverheadBytes: 4_096)
        XCTAssertThrowsError(try NativeChatArchiveScalarSummaryProgram(
            messages: [source], limits: belowMinimum)) {
            XCTAssertEqual($0 as? NativeChatArchiveScalarSummaryProgram.Failure, .invalidCapacity)
        }

        let minimum = NativeChatArchiveScalarSummaryProgram.Limits(
            budget: .nativeDefault, contextCapacityTokens: 20_480,
            outputReserveTokens: 64, framingReserveTokens: 2_048,
            fixedWireOverheadBytes: 4_096)
        let program = try NativeChatArchiveScalarSummaryProgram(messages: [source], limits: minimum)
        XCTAssertEqual(try program.request(for: program.initialCursor)?.maximumOutputTokens, 64)
    }

    func testHugeValidTokenBudgetDoesNotOverflow() throws {
        let budget = try NativeChatContextBudget(
            maximumHistoryMessages: 2,
            maximumUTF8Bytes: NativeChatContextBudget.maximumUTF8Bytes,
            maximumUTF16Units: NativeChatContextBudget.maximumUTF16Units,
            maximumEstimatedInputTokens: Int.max - 65)
        let limits = NativeChatArchiveScalarSummaryProgram.Limits(
            budget: budget, contextCapacityTokens: Int.max,
            outputReserveTokens: 64, framingReserveTokens: 1,
            fixedWireOverheadBytes: 4_096)
        let program = try NativeChatArchiveScalarSummaryProgram(
            messages: [try message("A")], limits: limits)
        XCTAssertNotNil(try program.request(for: program.initialCursor))
    }

    func testDeterministicRequestLimitAndIncompleteOutputRefusal() throws {
        let source = try message(String(repeating: "z", count: 50 * 1_024))
        let oneRequest = NativeChatArchiveScalarSummaryProgram.Limits(
            budget: .nativeDefault, contextCapacityTokens: 20_480,
            outputReserveTokens: 2_048, framingReserveTokens: 2_048,
            fixedWireOverheadBytes: 4_096, maximumRequests: 1)
        for _ in 0..<2 {
            XCTAssertThrowsError(try NativeChatArchiveScalarSummaryProgram(
                messages: [source], limits: oneRequest)) {
                XCTAssertEqual($0 as? NativeChatArchiveScalarSummaryProgram.Failure, .tooManyRequests)
            }
        }
        let program = try NativeChatArchiveScalarSummaryProgram(messages: [source], limits: limits)
        let cursor = program.initialCursor
        XCTAssertThrowsError(try program.advance(cursor, output: "partial", finishReason: "length")) {
            XCTAssertEqual($0 as? NativeChatArchiveScalarSummaryProgram.Failure, .incompleteResponse)
        }
        XCTAssertThrowsError(try program.advance(cursor, output: String(repeating: "x", count: 16_385), finishReason: "stop")) {
            XCTAssertEqual($0 as? NativeChatArchiveScalarSummaryProgram.Failure, .invalidSummary)
        }
        XCTAssertThrowsError(try program.advance(cursor, output: "", finishReason: "stop")) {
            XCTAssertEqual($0 as? NativeChatArchiveScalarSummaryProgram.Failure, .invalidSummary)
        }
    }

    func testMaximumEscapedPriorSummaryAndWireCapacityRefusal() throws {
        let source = try message(String(repeating: "\\\"", count: 10_000))
        let prior = String(repeating: "\\", count: NativeChatContextCheckpoint.maximumSummaryBytes)
        let program = try NativeChatArchiveScalarSummaryProgram(
            messages: [source], previousSummary: prior, limits: limits)
        let request = try XCTUnwrap(program.request(for: program.initialCursor))
        assertBounded(request, budget: limits.budget)

        let noWireRoom = NativeChatArchiveScalarSummaryProgram.Limits(
            budget: .nativeDefault, contextCapacityTokens: 20_480,
            outputReserveTokens: 2_048, framingReserveTokens: 2_048,
            fixedWireOverheadBytes: NativeRuntimeProtocolV1.maximumGeneralRequestFrameBytes - 1)
        XCTAssertThrowsError(try NativeChatArchiveScalarSummaryProgram(
            messages: [try message("x")], limits: noWireRoom)) {
            XCTAssertEqual($0 as? NativeChatArchiveScalarSummaryProgram.Failure, .unfitScalar)
        }
    }

    private func assertBounded(_ request: NativeChatArchiveScalarSummaryProgram.Request,
                               budget: NativeChatContextBudget,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(NativeChatContextBudgetPolicy.fits(
            history: request.history, prompt: request.prompt, budget: budget), file: file, line: line)
        XCTAssertTrue(request.history.allSatisfy {
            $0.content.utf16.count <= NativeRuntimeProtocolV1.maximumPromptCharacters
        }, file: file, line: line)
        XCTAssertLessThanOrEqual(request.prompt.utf16.count,
                                 NativeRuntimeProtocolV1.maximumPromptCharacters, file: file, line: line)
        struct TextEnvelope: Encodable {
            let prompt: String
            let history: [NativeChatHistoryMessage]
        }
        let encoded = try! JSONEncoder().encode(TextEnvelope(prompt: request.prompt, history: request.history))
        XCTAssertLessThanOrEqual(encoded.count + 4_096,
                                 NativeRuntimeProtocolV1.maximumGeneralRequestFrameBytes,
                                 file: file, line: line)
    }

    private func message(_ content: String, role: NativeChatMessageRole = .user,
                         id: Int = 1) throws -> NativeChatMessageRecord {
        try NativeChatMessageRecord(
            id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", id))!,
            role: role, content: content, createdAtMilliseconds: 1)
    }
}
