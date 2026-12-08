import Foundation
import FusionCore
import XCTest

final class NativeChatResponseStateTests: XCTestCase {
    private let executionID = "response-run"
    private let threadID = UUID()

    func testZeroAndPositiveStateMatricesAreStrict() throws {
        XCTAssertNoThrow(try NativeChatResponseState(
            executionID: executionID, sequence: 0, content: "", isTruncated: false
        ))
        for (content, truncated, proof) in [
            ("visible", false, nil),
            ("", true, nil),
            ("", false, try receipt(kind: .checkpointResponse)),
        ] as [(String, Bool, NativeChatMutationReceipt?)] {
            XCTAssertThrowsError(try NativeChatResponseState(
                executionID: executionID, sequence: 0, content: content,
                isTruncated: truncated, lastMutationReceipt: proof
            )) { XCTAssertEqual($0 as? NativeChatLibraryError, .corrupt) }
        }

        let checkpoint = try receipt(kind: .checkpointResponse, mutationSequence: 1)
        XCTAssertNoThrow(try NativeChatResponseState(
            executionID: executionID, sequence: UInt64.max, content: "visible",
            isTruncated: true, lastMutationReceipt: checkpoint
        ), "Delta ordinal is independent of the receipt's mutation sequence")
        for (content, proof) in [
            ("", checkpoint),
            ("visible", nil),
            ("visible", try receipt(kind: .terminalExecution, digest: .currentV3)),
            ("visible", try receipt(kind: .startExecution)),
            ("visible", try receipt(kind: .checkpointResponse, executionID: "other-run")),
        ] as [(String, NativeChatMutationReceipt?)] {
            XCTAssertThrowsError(try NativeChatResponseState(
                executionID: executionID, sequence: 1, content: content,
                isTruncated: false, lastMutationReceipt: proof
            )) { XCTAssertEqual($0 as? NativeChatLibraryError, .corrupt) }
        }
        XCTAssertThrowsError(try NativeChatResponseState(
            executionID: "bad id", sequence: 0, content: "", isTruncated: false
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .corrupt) }
    }

    func testContentPreservesExactUTF8BeyondLegacyAssistantByteCeiling() throws {
        let proof = try receipt(kind: .checkpointResponse)
        let exact = String(repeating: "é", count: NativeChatLibraryLimits.maximumAssistantMessageBytes / 2)
        XCTAssertEqual(exact.utf8.count, NativeChatLibraryLimits.maximumAssistantMessageBytes)
        let state = try NativeChatResponseState(
            executionID: executionID, sequence: 1, content: exact,
            isTruncated: false, lastMutationReceipt: proof
        )
        XCTAssertEqual(Array(state.content.utf8), Array(exact.utf8))
        XCTAssertNoThrow(try NativeChatResponseState(
            executionID: executionID, sequence: 1, content: exact + "x",
            isTruncated: true, lastMutationReceipt: proof
        ))
    }

    func testCanonicalEquivalentContentRemainsByteDistinctAndWhitespaceIsExact() throws {
        let proof = try receipt(kind: .checkpointResponse)
        let decomposed = "e\u{301}", composed = "\u{e9}"
        XCTAssertEqual(decomposed, composed)
        let first = try NativeChatResponseState(
            executionID: executionID, sequence: 1, content: decomposed,
            isTruncated: false, lastMutationReceipt: proof
        )
        let second = try NativeChatResponseState(
            executionID: executionID, sequence: 1, content: composed,
            isTruncated: false, lastMutationReceipt: proof
        )
        XCTAssertNotEqual(first, second)
        let whitespace = try NativeChatResponseState(
            executionID: executionID, sequence: 1, content: " \n\t ",
            isTruncated: false, lastMutationReceipt: proof
        )
        XCTAssertEqual(Array(whitespace.content.utf8), Array(" \n\t ".utf8))
    }

    func testCodecRequiresExactKeysOmitsNilProofAndRejectsExplicitNull() throws {
        let zero = try NativeChatResponseState(
            executionID: executionID, sequence: 0, content: "", isTruncated: false
        )
        let encoded = try JSONEncoder().encode(zero)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["executionID", "sequence", "content", "isTruncated"])
        XCTAssertEqual(try JSONDecoder().decode(NativeChatResponseState.self, from: encoded), zero)

        let proof = try receipt(kind: .checkpointResponse)
        let positive = try NativeChatResponseState(
            executionID: executionID, sequence: UInt64.max, content: "e\u{301}\n exact ",
            isTruncated: true, lastMutationReceipt: proof
        )
        let positiveData = try JSONEncoder().encode(positive)
        let positiveObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: positiveData) as? [String: Any]
        )
        XCTAssertEqual(
            Set(positiveObject.keys),
            ["executionID", "sequence", "content", "isTruncated", "lastMutationReceipt"]
        )
        let decodedPositive = try JSONDecoder().decode(NativeChatResponseState.self, from: positiveData)
        XCTAssertEqual(decodedPositive, positive)
        XCTAssertEqual(Array(decodedPositive.content.utf8), Array(positive.content.utf8))

        for required in ["executionID", "sequence", "content", "isTruncated"] {
            var missing = object; missing.removeValue(forKey: required)
            assertCorrupt(try JSONSerialization.data(withJSONObject: missing))
            var null = object; null[required] = NSNull()
            assertCorrupt(try JSONSerialization.data(withJSONObject: null))
        }
        var extra = object; extra["providerPayload"] = "secret"
        assertCorrupt(try JSONSerialization.data(withJSONObject: extra))
        var nullProof = object; nullProof["lastMutationReceipt"] = NSNull()
        assertCorrupt(try JSONSerialization.data(withJSONObject: nullProof))
    }

    func testStatusRequiresTheExactProofKindAndCompleteAlwaysRejects() throws {
        let valid: [(NativeChatExecutionStatus, NativeChatMutationKind)] = [
            (.running, .checkpointResponse),
            (.cancelled, .terminalExecution),
            (.error, .terminalExecution),
            (.interrupted, .interruptExecution),
        ]
        for (status, kind) in valid {
            let proof = try receipt(kind: kind)
            let state = try NativeChatResponseState(
                executionID: executionID, sequence: 1, content: "partial",
                isTruncated: false, lastMutationReceipt: proof
            )
            XCTAssertNoThrow(try state.validate(
                execution: execution(status), threadID: threadID, threadRevision: 9,
                documentGeneration: 9, lastMutationSequence: 9, retainedReceipts: [proof]
            ), status.rawValue)
        }

        for (status, kind) in [
            (NativeChatExecutionStatus.running, NativeChatMutationKind.terminalExecution),
            (.cancelled, .checkpointResponse),
            (.error, .interruptExecution),
            (.interrupted, .terminalExecution),
        ] {
            let proof = try receipt(kind: kind)
            let state = try NativeChatResponseState(
                executionID: executionID, sequence: 1, content: "partial",
                isTruncated: false, lastMutationReceipt: proof
            )
            assertCorrupt {
                try state.validate(
                    execution: self.execution(status), threadID: self.threadID, threadRevision: 9,
                    documentGeneration: 9, lastMutationSequence: 9, retainedReceipts: [proof]
                )
            }
        }
        let proof = try receipt(kind: .terminalExecution)
        let state = try NativeChatResponseState(
            executionID: executionID, sequence: 1, content: "partial",
            isTruncated: false, lastMutationReceipt: proof
        )
        assertCorrupt {
            try state.validate(
                execution: self.execution(.complete), threadID: self.threadID, threadRevision: 9,
                documentGeneration: 9, lastMutationSequence: 9, retainedReceipts: [proof]
            )
        }
    }

    func testZeroStateValidatesOnlyAgainstItsMatchingRunningExecution() throws {
        let state = try NativeChatResponseState(
            executionID: executionID, sequence: 0, content: "", isTruncated: false
        )
        XCTAssertNoThrow(try state.validate(
            execution: execution(.running), threadID: threadID, threadRevision: 1,
            documentGeneration: 0, lastMutationSequence: 0, retainedReceipts: []
        ))
        let nonrunning = try [
            execution(.cancelled), execution(.error), execution(.interrupted), execution(.complete),
        ]
        for candidate in nonrunning {
            assertCorrupt {
                try state.validate(
                    execution: candidate, threadID: self.threadID, threadRevision: 1,
                    documentGeneration: 0, lastMutationSequence: 0, retainedReceipts: []
                )
            }
        }
        assertCorrupt {
            try state.validate(
                execution: self.execution(.running, id: "other-run"), threadID: self.threadID,
                threadRevision: 1, documentGeneration: 0, lastMutationSequence: 0, retainedReceipts: []
            )
        }
    }

    func testProofContextBoundsAndCompactionConsistencyFailClosed() throws {
        let proof = try receipt(kind: .checkpointResponse, mutationSequence: 3,
                                threadRevision: 4, generation: 5)
        let state = try NativeChatResponseState(
            executionID: executionID, sequence: 99, content: "partial",
            isTruncated: false, lastMutationReceipt: proof
        )
        XCTAssertNoThrow(try state.validate(
            execution: execution(.running), threadID: threadID, threadRevision: 10,
            documentGeneration: 11, lastMutationSequence: 12, retainedReceipts: []
        ), "A compacted proof remains valid without a receipt-floor cutoff")
        XCTAssertNoThrow(try state.validate(
            execution: execution(.running), threadID: threadID, threadRevision: 10,
            documentGeneration: 11, lastMutationSequence: 12,
            retainedReceipts: [proof, try receipt(kind: .startExecution, mutationSequence: 8)]
        ))

        let invalidContexts: [(NativeChatMutationReceipt, UUID, UInt64, UInt64, UInt64)] = [
            (try receipt(kind: .checkpointResponse, threadID: UUID(), mutationSequence: 3,
                         threadRevision: 4, generation: 5), threadID, 10, 11, 12),
            (try receipt(kind: .checkpointResponse, mutationSequence: 3,
                         threadRevision: 11, generation: 5), threadID, 10, 11, 12),
            (try receipt(kind: .checkpointResponse, mutationSequence: 3,
                         threadRevision: 4, generation: 12), threadID, 10, 11, 12),
            (try receipt(kind: .checkpointResponse, mutationSequence: 13,
                         threadRevision: 4, generation: 5), threadID, 10, 11, 12),
        ]
        for (badProof, suppliedThread, revision, generation, lastSequence) in invalidContexts {
            let bad = try NativeChatResponseState(
                executionID: executionID, sequence: 1, content: "partial",
                isTruncated: false, lastMutationReceipt: badProof
            )
            assertCorrupt {
                try bad.validate(
                    execution: self.execution(.running), threadID: suppliedThread,
                    threadRevision: revision, documentGeneration: generation,
                    lastMutationSequence: lastSequence, retainedReceipts: []
                )
            }
        }

        let changedDigest = try receipt(
            kind: .checkpointResponse, mutationID: proof.mutationID,
            threadRevision: 4, generation: 5, digestByte: 9
        )
        let sameSequenceOtherID = try receipt(
            kind: .checkpointResponse, mutationSequence: proof.mutationID.sequence,
            threadRevision: 4, generation: 5, digestByte: 8
        )
        for conflict in [changedDigest, sameSequenceOtherID] {
            assertCorrupt {
                try state.validate(
                    execution: self.execution(.running), threadID: self.threadID, threadRevision: 10,
                    documentGeneration: 11, lastMutationSequence: 12, retainedReceipts: [conflict]
                )
            }
        }
    }

    func testCurrentSchemaDocumentRejectsOtherwiseValidV4Receipts() throws {
        for receipt in [
            try receipt(kind: .checkpointResponse),
            try receipt(kind: .createThread, executionID: nil),
        ] {
            XCTAssertThrowsError(try NativeChatLibraryDocument(
                ownerID: LocalProfileID(), generation: receipt.committedGeneration,
                mutationReceipts: [receipt]
            )) { XCTAssertEqual($0 as? NativeChatLibraryError, .corrupt) }
        }
    }

    private func execution(_ status: NativeChatExecutionStatus, id: String? = nil) throws -> NativeChatExecutionRecord {
        let executionID = id ?? self.executionID
        switch status {
        case .running:
            return try .init(executionID: executionID, userMessageID: UUID(), startedAtMilliseconds: 1,
                             providerKind: "local", providerID: "provider", modelID: "model", status: .running)
        case .complete:
            return try .init(executionID: executionID, userMessageID: UUID(), assistantMessageID: UUID(),
                             startedAtMilliseconds: 1, completedAtMilliseconds: 2,
                             providerKind: "local", providerID: "provider", modelID: "model", status: .complete)
        case .cancelled:
            return try .init(executionID: executionID, userMessageID: UUID(), startedAtMilliseconds: 1,
                             completedAtMilliseconds: 2, providerKind: "local", providerID: "provider",
                             modelID: "model", status: .cancelled)
        case .error:
            return try .init(executionID: executionID, userMessageID: UUID(), startedAtMilliseconds: 1,
                             completedAtMilliseconds: 2, providerKind: "local", providerID: "provider",
                             modelID: "model", status: .error, failureCode: .providerFailure)
        case .interrupted:
            return try .init(executionID: executionID, userMessageID: UUID(), startedAtMilliseconds: 1,
                             completedAtMilliseconds: 2, providerKind: "local", providerID: "provider",
                             modelID: "model", status: .interrupted, failureCode: .appRestart)
        }
    }

    private func receipt(kind: NativeChatMutationKind, threadID: UUID? = nil,
                         executionID: String? = "response-run", mutationSequence: UInt64 = 3,
                         mutationID: NativeChatMutationID? = nil, threadRevision: UInt64 = 4,
                         generation: UInt64 = 5, digest: NativeChatDigestSchemaVersion = .currentV4,
                         digestByte: UInt8 = 7) throws -> NativeChatMutationReceipt {
        let messageID: UUID? = [.appendMessage, .branchThread, .beginExecution, .completeExecution].contains(kind)
            ? UUID() : nil
        return try NativeChatMutationReceipt(
            mutationID: mutationID ?? NativeChatMutationID(sequence: mutationSequence), kind: kind,
            threadID: threadID ?? self.threadID, resultingThreadRevision: kind == .deleteThread ? nil : threadRevision,
            messageID: messageID, executionID: executionID, payloadDigest: Data(repeating: digestByte, count: 32),
            committedGeneration: generation, digestSchemaVersion: digest
        )
    }

    private func assertCorrupt(_ data: @autoclosure () throws -> Data,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try JSONDecoder().decode(NativeChatResponseState.self, from: data()), file: file, line: line) {
            XCTAssertEqual($0 as? NativeChatLibraryError, .corrupt, file: file, line: line)
        }
    }

    private func assertCorrupt(_ operation: () throws -> Void,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try operation(), file: file, line: line) {
            XCTAssertEqual($0 as? NativeChatLibraryError, .corrupt, file: file, line: line)
        }
    }
}
