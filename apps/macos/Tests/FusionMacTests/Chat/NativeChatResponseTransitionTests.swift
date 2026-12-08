import Foundation
import FusionCore
import XCTest

final class NativeChatResponseTransitionTests: XCTestCase {
    private let executionID = "transition-run"
    private let threadID = UUID(uuidString: "81000000-0000-0000-0000-000000000001")!

    func testFundedMarkerAdvancesToItsFirstNonemptyPrefix() throws {
        let marker = try NativeChatResponseState(
            executionID: executionID, sequence: 0, content: "", isTruncated: false
        )
        let first = try state(sequence: 1, content: "First delta")

        XCTAssertNoThrow(try first.validateSuccessor(of: marker))
    }

    func testGrowthRequiresAnExactUTF8Prefix() throws {
        let decomposed = "e\u{301}"
        let composed = "\u{e9}"
        let previous = try state(sequence: 1, content: decomposed)
        let canonicallyPrefixed = try state(sequence: 2, content: composed + " suffix", mutationSequence: 2)
        XCTAssertTrue(canonicallyPrefixed.content.hasPrefix(previous.content))
        XCTAssertFalse(canonicallyPrefixed.content.utf8.starts(with: previous.content.utf8))
        assertCorrupt { try canonicallyPrefixed.validateSuccessor(of: previous) }

        let valid = try state(sequence: 2, content: decomposed + " suffix", mutationSequence: 2)
        XCTAssertNoThrow(try valid.validateSuccessor(of: previous))

        for invalid in [
            try state(sequence: 2, content: "e", mutationSequence: 2),
            try state(sequence: 2, content: "eX\u{301}", mutationSequence: 2),
        ] {
            assertCorrupt { try invalid.validateSuccessor(of: previous) }
        }
    }

    func testOrdinalRegressionEqualityAndMaximumAreCheckedWithoutOverflow() throws {
        let previous = try state(sequence: 7, content: "prefix", mutationSequence: 7)
        XCTAssertNoThrow(try previous.validateSuccessor(of: previous))
        assertCorrupt {
            try self.state(sequence: 6, content: "prefix", mutationSequence: 6)
                .validateSuccessor(of: previous)
        }
        assertCorrupt {
            try self.state(sequence: 7, content: "prefix+", mutationSequence: 8)
                .validateSuccessor(of: previous)
        }
        assertCorrupt {
            try self.state(sequence: 7, content: "prefix", isTruncated: true, mutationSequence: 8)
                .validateSuccessor(of: previous)
        }

        let beforeMaximum = try state(sequence: UInt64.max - 1, content: "max", mutationSequence: 9)
        let maximum = try state(sequence: UInt64.max, content: "maximum", mutationSequence: 10)
        XCTAssertNoThrow(try maximum.validateSuccessor(of: beforeMaximum))
        XCTAssertNoThrow(try maximum.validateSuccessor(of: maximum))
    }

    func testUnchangedContentCanAdvanceOnlyToRecordTruncation() throws {
        let previous = try state(sequence: 11, content: "full prefix", mutationSequence: 11)
        let overflow = try state(
            sequence: 12, content: previous.content, isTruncated: true, mutationSequence: 12
        )
        XCTAssertNoThrow(try overflow.validateSuccessor(of: previous))

        let unchanged = try state(sequence: 12, content: previous.content, mutationSequence: 12)
        assertCorrupt { try unchanged.validateSuccessor(of: previous) }
    }

    func testTruncatedStateIsFrozenExceptForStableOrdinalTerminalProof() throws {
        let truncated = try state(
            sequence: 13, content: "retained prefix", isTruncated: true, mutationSequence: 13
        )
        let terminal = try state(
            sequence: 13, content: truncated.content, isTruncated: true,
            receiptKind: .terminalExecution, mutationSequence: 14
        )
        XCTAssertNoThrow(try terminal.validateSuccessor(of: truncated))

        for invalid in [
            try state(sequence: 14, content: truncated.content, isTruncated: true, mutationSequence: 14),
            try state(sequence: 14, content: truncated.content + "x", isTruncated: true, mutationSequence: 14),
            try state(sequence: 13, content: truncated.content, isTruncated: false, mutationSequence: 14),
        ] {
            assertCorrupt { try invalid.validateSuccessor(of: truncated) }
        }
    }

    func testStableOrdinalRejectsAChangedCheckpointButAllowsTerminalReceiptReplacement() throws {
        let previous = try state(sequence: 21, content: "partial", mutationSequence: 21)
        let changedCheckpoint = try state(sequence: 21, content: "partial", mutationSequence: 22)
        assertCorrupt { try changedCheckpoint.validateSuccessor(of: previous) }

        let terminal = try state(
            sequence: 21, content: "partial", receiptKind: .terminalExecution, mutationSequence: 22
        )
        XCTAssertNoThrow(try terminal.validateSuccessor(of: previous))
        XCTAssertNotEqual(terminal.lastMutationReceipt, previous.lastMutationReceipt)

        let interrupted = try state(
            sequence: 21, content: "partial", receiptKind: .interruptExecution, mutationSequence: 23
        )
        XCTAssertNoThrow(try interrupted.validateSuccessor(of: previous))
    }

    func testDifferentExecutionCannotContinueThePrefix() throws {
        let previous = try state(sequence: 1, content: "prefix")
        let other = try state(
            executionID: "other-run", sequence: 2, content: "prefix plus", mutationSequence: 2
        )

        assertCorrupt { try other.validateSuccessor(of: previous) }
    }

    func testTerminalProofCanOnlyBeReusedExactly() throws {
        for kind in [NativeChatMutationKind.terminalExecution, .interruptExecution] {
            let terminal = try state(sequence: 2, content: "done for now", receiptKind: kind, mutationSequence: 3)
            XCTAssertNoThrow(try terminal.validateSuccessor(of: terminal))
            let replacement = try state(sequence: 2, content: terminal.content, receiptKind: kind, mutationSequence: 4)
            assertCorrupt { try replacement.validateSuccessor(of: terminal) }
            let resumed = try state(sequence: 3, content: terminal.content + "+", mutationSequence: 4)
            assertCorrupt { try resumed.validateSuccessor(of: terminal) }
        }
    }

    private func state(
        executionID: String? = nil,
        sequence: UInt64,
        content: String,
        isTruncated: Bool = false,
        receiptKind: NativeChatMutationKind = .checkpointResponse,
        mutationSequence: UInt64 = 1
    ) throws -> NativeChatResponseState {
        let executionID = executionID ?? self.executionID
        return try NativeChatResponseState(
            executionID: executionID,
            sequence: sequence,
            content: content,
            isTruncated: isTruncated,
            lastMutationReceipt: try receipt(
                kind: receiptKind, executionID: executionID, mutationSequence: mutationSequence
            )
        )
    }

    private func receipt(
        kind: NativeChatMutationKind,
        executionID: String,
        mutationSequence: UInt64
    ) throws -> NativeChatMutationReceipt {
        try NativeChatMutationReceipt(
            mutationID: NativeChatMutationID(
                sequence: mutationSequence,
                nonce: UUID(uuidString: String(format: "82000000-0000-0000-0000-%012llX", mutationSequence))!
            ),
            kind: kind,
            threadID: threadID,
            resultingThreadRevision: mutationSequence + 1,
            messageID: nil,
            executionID: executionID,
            payloadDigest: Data(repeating: UInt8(truncatingIfNeeded: mutationSequence), count: 32),
            committedGeneration: mutationSequence + 1,
            digestSchemaVersion: .currentV4
        )
    }

    private func assertCorrupt(
        _ operation: () throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try operation(), file: file, line: line) {
            XCTAssertEqual($0 as? NativeChatLibraryError, .corrupt, file: file, line: line)
        }
    }
}
