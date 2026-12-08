import Foundation
import XCTest
@testable import FusionCore

final class NativeChatLibraryModelsTests: XCTestCase {
    func testExactIdentifiersRolesOrderingAndExplicitTitleRoundTrip() throws {
        let threadID = UUID(), userID = UUID(), assistantID = UUID()
        let start = Date(timeIntervalSince1970: 1_900_000_000)
        let user = try NativeChatMessageRecord(id: userID, role: .user,
            content: "Build the durable library", createdAt: start)
        let assistant = try NativeChatMessageRecord(id: assistantID, role: .assistant,
            content: "Working on it.", createdAt: start.addingTimeInterval(1))
        let thread = try NativeChatThreadRecord(id: threadID, revision: 3, title: "Durable chats",
            titleIsUserDefined: true, createdAt: start, updatedAt: start.addingTimeInterval(1),
            messages: [user, assistant])
        let data = try JSONEncoder().encode(thread)
        let decoded = try JSONDecoder().decode(NativeChatThreadRecord.self, from: data)
        XCTAssertEqual(decoded, thread)
        XCTAssertEqual(decoded.id, threadID)
        XCTAssertEqual(decoded.messages.map(\.id), [userID, assistantID])
        XCTAssertEqual(decoded.messages.map(\.role), [.user, .assistant])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["lineage"], "A nil lineage must be omitted rather than encoded as null")
    }

    func testLineageRoundTripsWithoutRequiringTheParentAndRejectsMalformedShapes() throws {
        let parentThreadID = UUID(), parentMessageID = UUID()
        let lineage = NativeChatThreadLineage(kind: .edit,
            parentThreadID: parentThreadID, parentMessageID: parentMessageID)
        let child = try NativeChatThreadRecord(title: "Independent child", lineage: lineage)
        let data = try JSONEncoder().encode(child)
        let decoded = try JSONDecoder().decode(NativeChatThreadRecord.self, from: data)
        XCTAssertEqual(decoded.lineage, lineage)
        XCTAssertNotEqual(decoded.id, parentThreadID)
        let base = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for malformed: Any in [
            NSNull(),
            ["kind": "edit", "parentThreadID": parentThreadID.uuidString],
            ["kind": "unknown", "parentThreadID": parentThreadID.uuidString,
             "parentMessageID": parentMessageID.uuidString],
            ["kind": "retry", "parentThreadID": "not-a-uuid",
             "parentMessageID": parentMessageID.uuidString],
            ["kind": "retry", "parentThreadID": parentThreadID.uuidString,
             "parentMessageID": parentMessageID.uuidString, "extra": true],
        ] {
            var altered = base
            altered["lineage"] = malformed
            XCTAssertThrowsError(try JSONDecoder().decode(NativeChatThreadRecord.self,
                from: JSONSerialization.data(withJSONObject: altered, options: [.sortedKeys])))
        }
    }

    func testReceiptDigestVersionAndKindMatrixAreStrictAndPersisted() throws {
        let mutationID = try NativeChatMutationID(sequence: 1)
        let threadID = UUID(), messageID = UUID(), digest = Data(repeating: 7, count: 32)
        func receipt(
            _ kind: NativeChatMutationKind,
            revision: UInt64?,
            messageID: UUID?,
            executionID: String? = nil,
            digestSchemaVersion: NativeChatDigestSchemaVersion = .currentV2
        ) throws -> NativeChatMutationReceipt {
            try NativeChatMutationReceipt(
                mutationID: mutationID,
                kind: kind,
                threadID: threadID,
                resultingThreadRevision: revision,
                messageID: messageID,
                executionID: executionID,
                payloadDigest: digest,
                committedGeneration: 1,
                digestSchemaVersion: digestSchemaVersion
            )
        }
        XCTAssertNoThrow(try receipt(.createThread, revision: 1, messageID: nil))
        XCTAssertNoThrow(try receipt(.appendMessage, revision: 2, messageID: messageID))
        XCTAssertNoThrow(try receipt(.renameThread, revision: 2, messageID: nil))
        XCTAssertNoThrow(try receipt(.deleteThread, revision: nil, messageID: nil))
        XCTAssertNoThrow(try receipt(.branchThread, revision: 1, messageID: messageID))
        XCTAssertThrowsError(try receipt(.branchThread, revision: 1, messageID: messageID,
                                         digestSchemaVersion: .legacyV1))
        XCTAssertThrowsError(try receipt(.appendMessage, revision: 2, messageID: nil))
        XCTAssertThrowsError(try receipt(.deleteThread, revision: 1, messageID: nil))
        XCTAssertThrowsError(try receipt(.createThread, revision: 1, messageID: messageID))

        let executionID = "execution-1"
        XCTAssertNoThrow(try receipt(
            .beginExecution, revision: 2, messageID: messageID, executionID: executionID,
            digestSchemaVersion: .currentV3
        ))
        XCTAssertNoThrow(try receipt(
            .startExecution, revision: 3, messageID: nil, executionID: executionID,
            digestSchemaVersion: .currentV3
        ))
        XCTAssertNoThrow(try receipt(
            .completeExecution, revision: 3, messageID: messageID, executionID: executionID,
            digestSchemaVersion: .currentV3
        ))
        XCTAssertNoThrow(try receipt(
            .terminalExecution, revision: 3, messageID: nil, executionID: executionID,
            digestSchemaVersion: .currentV3
        ))
        XCTAssertNoThrow(try receipt(
            .interruptExecution, revision: 3, messageID: nil, executionID: executionID,
            digestSchemaVersion: .currentV3
        ))
        XCTAssertThrowsError(try receipt(
            .beginExecution, revision: 2, messageID: messageID, executionID: executionID,
            digestSchemaVersion: .currentV2
        ))
        XCTAssertThrowsError(try receipt(
            .startExecution, revision: 3, messageID: messageID, executionID: executionID,
            digestSchemaVersion: .currentV3
        ))
        XCTAssertThrowsError(try receipt(
            .completeExecution, revision: 3, messageID: nil, executionID: executionID,
            digestSchemaVersion: .currentV3
        ))
        XCTAssertThrowsError(try receipt(
            .terminalExecution, revision: 3, messageID: nil, executionID: "bad\nexecution",
            digestSchemaVersion: .currentV3
        ))

        let persisted = try receipt(.createThread, revision: 1, messageID: nil)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(persisted)) as? [String: Any])
        XCTAssertEqual(object["digestSchemaVersion"] as? Int, 2)
        object.removeValue(forKey: "digestSchemaVersion")
        XCTAssertThrowsError(try JSONDecoder().decode(NativeChatMutationReceipt.self,
            from: JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])))

        let executionPersisted = try receipt(.startExecution, revision: 3, messageID: nil,
            executionID: executionID, digestSchemaVersion: .currentV3)
        var executionObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(executionPersisted)) as? [String: Any])
        XCTAssertEqual(executionObject["executionID"] as? String, executionID)
        executionObject["executionID"] = NSNull()
        XCTAssertThrowsError(try JSONDecoder().decode(NativeChatMutationReceipt.self,
            from: JSONSerialization.data(withJSONObject: executionObject, options: [.sortedKeys])))
    }

    func testBranchIntentRejectsReusedIDsCardinalityAndTimestampOverflow() throws {
        let mutationID = try NativeChatMutationID(sequence: 1)
        let sourceThreadID = UUID(), targetID = UUID(), branchID = UUID(), submittedID = UUID()
        let clone = try NativeChatBranchMessageClone(
            sourceMessageID: UUID(),
            sourceRole: .assistant,
            sourceContent: "Prior answer",
            sourceCreatedAtMilliseconds: 10,
            clonedMessageID: UUID(),
            clonedCreatedAtMilliseconds: 100
        )
        XCTAssertNoThrow(try NativeChatBranchIntent(
            mutationID: mutationID,
            expectedGeneration: 4,
            branchID: branchID,
            kind: .edit,
            sourceThreadID: sourceThreadID,
            sourceThreadRevision: 3,
            targetMessageID: targetID,
            targetMessageContent: "Original",
            targetMessageCreatedAtMilliseconds: 11,
            clonedMessages: [clone],
            submittedMessageID: submittedID,
            submittedContent: "Edited",
            branchCreatedAtMilliseconds: 100,
            submittedMessageCreatedAtMilliseconds: 101
        ))

        let overflowClone = try NativeChatBranchMessageClone(
            sourceMessageID: UUID(),
            sourceRole: .assistant,
            sourceContent: "Prior answer",
            sourceCreatedAtMilliseconds: 10,
            clonedMessageID: UUID(),
            clonedCreatedAtMilliseconds: Int64.max
        )
        XCTAssertThrowsError(try NativeChatBranchIntent(
            mutationID: mutationID,
            expectedGeneration: 4,
            branchID: branchID,
            kind: .retry,
            sourceThreadID: sourceThreadID,
            sourceThreadRevision: 3,
            targetMessageID: targetID,
            targetMessageContent: "Original",
            targetMessageCreatedAtMilliseconds: 11,
            clonedMessages: [clone],
            submittedMessageID: submittedID,
            submittedContent: "Changed retry",
            branchCreatedAtMilliseconds: 100,
            submittedMessageCreatedAtMilliseconds: 101
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .staleThread) }

        XCTAssertThrowsError(try NativeChatBranchIntent(
            mutationID: mutationID,
            expectedGeneration: 4,
            branchID: branchID,
            kind: .edit,
            sourceThreadID: sourceThreadID,
            sourceThreadRevision: 3,
            targetMessageID: targetID,
            targetMessageContent: "Original",
            targetMessageCreatedAtMilliseconds: 11,
            clonedMessages: [clone],
            submittedMessageID: clone.clonedMessageID,
            submittedContent: "Edited",
            branchCreatedAtMilliseconds: 100,
            submittedMessageCreatedAtMilliseconds: 101
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .duplicateMessageID) }

        XCTAssertThrowsError(try NativeChatBranchIntent(
            mutationID: mutationID,
            expectedGeneration: 4,
            branchID: sourceThreadID,
            kind: .edit,
            sourceThreadID: sourceThreadID,
            sourceThreadRevision: 3,
            targetMessageID: targetID,
            targetMessageContent: "Original",
            targetMessageCreatedAtMilliseconds: 11,
            clonedMessages: [clone],
            submittedMessageID: submittedID,
            submittedContent: "Edited",
            branchCreatedAtMilliseconds: 100,
            submittedMessageCreatedAtMilliseconds: 101
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .duplicateMessageID) }

        let tooMany = try (0..<(NativeChatLibraryLimits.maximumMessagesPerThread - 1)).map { index in
            try NativeChatBranchMessageClone(
                sourceMessageID: UUID(),
                sourceRole: .user,
                sourceContent: "Source \(index)",
                sourceCreatedAtMilliseconds: Int64(index),
                clonedMessageID: UUID(),
                clonedCreatedAtMilliseconds: Int64(1_000 + index)
            )
        }
        XCTAssertThrowsError(try NativeChatBranchIntent(
            mutationID: mutationID,
            expectedGeneration: 4,
            branchID: branchID,
            kind: .edit,
            sourceThreadID: sourceThreadID,
            sourceThreadRevision: 3,
            targetMessageID: targetID,
            targetMessageContent: "Original",
            targetMessageCreatedAtMilliseconds: 200,
            clonedMessages: tooMany,
            submittedMessageID: submittedID,
            submittedContent: "Edited",
            branchCreatedAtMilliseconds: 1_000,
            submittedMessageCreatedAtMilliseconds: 1_099
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .messageLimit) }

        XCTAssertThrowsError(try NativeChatBranchIntent(
            mutationID: mutationID,
            expectedGeneration: 4,
            branchID: branchID,
            kind: .edit,
            sourceThreadID: sourceThreadID,
            sourceThreadRevision: 3,
            targetMessageID: targetID,
            targetMessageContent: "Original",
            targetMessageCreatedAtMilliseconds: 11,
            clonedMessages: [overflowClone],
            submittedMessageID: submittedID,
            submittedContent: "Edited",
            branchCreatedAtMilliseconds: Int64.max,
            submittedMessageCreatedAtMilliseconds: Int64.max
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .invalidTimestamp) }

        let exactMessage = String(
            repeating: "m",
            count: NativeChatLibraryLimits.maximumMessageBytes
        )
        XCTAssertNoThrow(try NativeChatBranchIntent(
            mutationID: mutationID,
            expectedGeneration: 4,
            branchID: UUID(),
            kind: .edit,
            sourceThreadID: sourceThreadID,
            sourceThreadRevision: 3,
            targetMessageID: targetID,
            targetMessageContent: "Original",
            targetMessageCreatedAtMilliseconds: 11,
            clonedMessages: [],
            submittedMessageID: UUID(),
            submittedContent: exactMessage,
            branchCreatedAtMilliseconds: 100,
            submittedMessageCreatedAtMilliseconds: 100
        ))
        XCTAssertThrowsError(try NativeChatBranchIntent(
            mutationID: mutationID,
            expectedGeneration: 4,
            branchID: UUID(),
            kind: .edit,
            sourceThreadID: sourceThreadID,
            sourceThreadRevision: 3,
            targetMessageID: targetID,
            targetMessageContent: "Original",
            targetMessageCreatedAtMilliseconds: 11,
            clonedMessages: [],
            submittedMessageID: UUID(),
            submittedContent: exactMessage + "x",
            branchCreatedAtMilliseconds: 100,
            submittedMessageCreatedAtMilliseconds: 100
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .invalidMessage) }
    }

    func testRetryIntentRequiresCanonicalNonemptyLegacyTargetWithoutChangingEditSemantics() throws {
        func intent(
            kind: NativeChatThreadLineageKind,
            target: String,
            submitted: String
        ) throws -> NativeChatBranchIntent {
            try NativeChatBranchIntent(
                mutationID: NativeChatMutationID(sequence: 1),
                expectedGeneration: 0,
                branchID: UUID(),
                kind: kind,
                sourceThreadID: UUID(),
                sourceThreadRevision: 1,
                targetMessageID: UUID(),
                targetMessageContent: target,
                targetMessageCreatedAtMilliseconds: 10,
                clonedMessages: [],
                submittedMessageID: UUID(),
                submittedContent: submitted,
                branchCreatedAtMilliseconds: 20,
                submittedMessageCreatedAtMilliseconds: 20
            )
        }

        XCTAssertNoThrow(try intent(
            kind: .retry,
            target: " \n Legacy prompt \t",
            submitted: "Legacy prompt"
        ))
        XCTAssertThrowsError(try intent(kind: .retry, target: " \n\t ", submitted: "still nonempty")) {
            XCTAssertEqual($0 as? NativeChatLibraryError, .invalidMessage)
        }
        XCTAssertThrowsError(try intent(
            kind: .retry,
            target: "  Legacy prompt  ",
            submitted: "  Legacy prompt  "
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .staleThread) }
        XCTAssertNoThrow(try intent(
            kind: .edit,
            target: "  Original prompt  ",
            submitted: "  Edited prompt  "
        ))
    }

    func testInMemoryLimitsRemainBounded() throws {
        XCTAssertEqual(NativeChatLibraryLimits.maximumThreads, 256)
        XCTAssertEqual(NativeChatLibraryLimits.maximumMessagesPerThread, 100)
        XCTAssertEqual(NativeChatLibraryLimits.maximumMessagesTotal, 1_000)
        XCTAssertEqual(NativeChatLibraryLimits.maximumExecutionsPerThread, 100)
        XCTAssertEqual(NativeChatLibraryLimits.maximumExecutionsTotal, 1_000)
        XCTAssertEqual(NativeChatLibraryLimits.maximumMutationReceipts, 256)
        XCTAssertEqual(NativeChatLibraryLimits.maximumMessageBytes, 16 * 1_024)
        XCTAssertEqual(NativeChatLibraryLimits.maximumAssistantMessageBytes, 1_152 * 1_024)
        XCTAssertEqual(NativeChatLibraryLimits.maximumUserMessageBytes, 512 * 1_024)
        XCTAssertEqual(NativeChatLibraryLimits.maximumTitleBytes, 256)
    }

    func testUserBoundRemainsIndependentOfMultipartAssistantStorage() throws {
        let wide = String(repeating: "u", count: NativeChatLibraryLimits.maximumUserMessageBytes)
        XCTAssertNoThrow(try NativeChatMessageRecord(
            id: UUID(),
            role: .user,
            content: wide,
            createdAtMilliseconds: 1
        ))
        XCTAssertThrowsError(try NativeChatMessageRecord(
            id: UUID(),
            role: .user,
            content: wide + "u",
            createdAtMilliseconds: 1
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .invalidMessage) }

        let assistant = String(
            repeating: "a",
            count: NativeChatLibraryLimits.maximumAssistantMessageBytes
        )
        XCTAssertNoThrow(try NativeChatMessageRecord(
            id: UUID(),
            role: .assistant,
            content: assistant,
            createdAtMilliseconds: 1
        ))
        XCTAssertNoThrow(try NativeChatMessageRecord(
            id: UUID(),
            role: .assistant,
            content: assistant + "a",
            createdAtMilliseconds: 1
        ))
    }

    func testExecutionStatusesUsageAndStrictFieldMatricesRoundTrip() throws {
        let userID = UUID(), assistantID = UUID()
        let user = try NativeChatMessageRecord(
            id: userID, role: .user, content: "prompt", createdAtMilliseconds: 10
        )
        let assistant = try NativeChatMessageRecord(
            id: assistantID, role: .assistant, content: "answer", createdAtMilliseconds: 12
        )
        let usage = try NativeChatTokenUsage(inputTokens: 12, outputTokens: 7, totalTokens: 19)
        let complete = try NativeChatExecutionRecord(
            executionID: "run_ABC-123",
            userMessageID: userID,
            assistantMessageID: assistantID,
            startedAtMilliseconds: 10,
            completedAtMilliseconds: 12,
            providerKind: "openai-compatible",
            providerID: "local-provider",
            modelID: "local/model",
            status: .complete,
            finishReason: "stop",
            tokenUsage: usage
        )
        let thread = try NativeChatThreadRecord(
            id: UUID(),
            revision: 3,
            title: "Execution metadata",
            titleIsUserDefined: true,
            createdAtMilliseconds: 10,
            updatedAtMilliseconds: 12,
            messages: [user, assistant],
            executions: [complete]
        )
        XCTAssertEqual(try JSONDecoder().decode(NativeChatThreadRecord.self,
            from: JSONEncoder().encode(thread)), thread)
        XCTAssertEqual(thread.executions[0].tokenUsage, usage)

        let zero = try NativeChatTokenUsage(totalTokens: 0)
        XCTAssertEqual(zero.totalTokens, 0)
        XCTAssertThrowsError(try NativeChatTokenUsage()) {
            XCTAssertEqual($0 as? NativeChatLibraryError, .invalidExecution)
        }
        XCTAssertThrowsError(try NativeChatTokenUsage(totalTokens: 1_000_000_001)) {
            XCTAssertEqual($0 as? NativeChatLibraryError, .invalidExecution)
        }

        for status in [NativeChatExecutionStatus.cancelled, .error, .interrupted] {
            let code: NativeChatExecutionFailureCode? = status == .error ? .providerFailure
                : status == .interrupted ? .appRestart : nil
            XCTAssertNoThrow(try NativeChatExecutionRecord(
                executionID: "terminal-\(status.rawValue)",
                userMessageID: userID,
                startedAtMilliseconds: 10,
                completedAtMilliseconds: 11,
                providerKind: "local",
                providerID: "provider",
                modelID: "model",
                status: status,
                failureCode: code
            ))
        }
        XCTAssertThrowsError(try NativeChatExecutionRecord(
            executionID: "bad id",
            userMessageID: userID,
            startedAtMilliseconds: 10,
            providerKind: "local",
            providerID: "provider",
            modelID: "model",
            status: .running
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .invalidExecution) }
        XCTAssertThrowsError(try NativeChatExecutionRecord(
            executionID: "bad-complete",
            userMessageID: userID,
            startedAtMilliseconds: 10,
            completedAtMilliseconds: 11,
            providerKind: "local",
            providerID: "provider",
            modelID: "model",
            status: .complete
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .invalidExecution) }

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(complete)) as? [String: Any])
        object["rawProviderResponse"] = "secret"
        XCTAssertThrowsError(try JSONDecoder().decode(NativeChatExecutionRecord.self,
            from: JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])))
    }

    func testEveryExecutionStatusRejectsIllegalOptionalFieldPresence() throws {
        let userID = UUID(), assistantID = UUID()
        let usage = try NativeChatTokenUsage(totalTokens: 1)
        typealias Matrix = (
            String, NativeChatExecutionStatus, UUID?, Int64?, String?, NativeChatExecutionFailureCode?,
            NativeChatTokenUsage?
        )
        let invalid: [Matrix] = [
            ("running-assistant", .running, assistantID, nil, nil, nil, nil),
            ("running-completed", .running, nil, 11, nil, nil, nil),
            ("running-finish", .running, nil, nil, "stop", nil, nil),
            ("running-failure", .running, nil, nil, nil, .timeout, nil),
            ("running-usage", .running, nil, nil, nil, nil, usage),
            ("complete-no-assistant", .complete, nil, 11, nil, nil, nil),
            ("complete-no-timestamp", .complete, assistantID, nil, nil, nil, nil),
            ("complete-failure", .complete, assistantID, 11, nil, .providerFailure, nil),
            ("cancelled-no-timestamp", .cancelled, nil, nil, nil, nil, nil),
            ("cancelled-assistant", .cancelled, assistantID, 11, nil, nil, nil),
            ("cancelled-finish", .cancelled, nil, 11, "stop", nil, nil),
            ("cancelled-failure", .cancelled, nil, 11, nil, .timeout, nil),
            ("cancelled-usage", .cancelled, nil, 11, nil, nil, usage),
            ("error-no-timestamp", .error, nil, nil, nil, .timeout, nil),
            ("error-no-code", .error, nil, 11, nil, nil, nil),
            ("error-restart-code", .error, nil, 11, nil, .appRestart, nil),
            ("error-assistant", .error, assistantID, 11, nil, .timeout, nil),
            ("error-finish", .error, nil, 11, "stop", .timeout, nil),
            ("error-usage", .error, nil, 11, nil, .timeout, usage),
            ("interrupted-no-timestamp", .interrupted, nil, nil, nil, .appRestart, nil),
            ("interrupted-no-code", .interrupted, nil, 11, nil, nil, nil),
            ("interrupted-wrong-code", .interrupted, nil, 11, nil, .timeout, nil),
            ("interrupted-assistant", .interrupted, assistantID, 11, nil, .appRestart, nil),
            ("interrupted-finish", .interrupted, nil, 11, "stop", .appRestart, nil),
            ("interrupted-usage", .interrupted, nil, 11, nil, .appRestart, usage),
        ]
        for (name, status, assistant, completedAt, finish, failure, tokenUsage) in invalid {
            XCTAssertThrowsError(try NativeChatExecutionRecord(
                executionID: name,
                userMessageID: userID,
                assistantMessageID: assistant,
                startedAtMilliseconds: 10,
                completedAtMilliseconds: completedAt,
                providerKind: "local",
                providerID: "provider",
                modelID: "model",
                status: status,
                finishReason: finish,
                failureCode: failure,
                tokenUsage: tokenUsage
            ), name) { XCTAssertEqual($0 as? NativeChatLibraryError, .invalidExecution, name) }
        }
    }

    func testExecutionAndUsageRawJSONRejectNullExtraAndMalformedValues() throws {
        let execution = try NativeChatExecutionRecord(executionID: "strict-json", userMessageID: UUID(),
            assistantMessageID: UUID(), startedAtMilliseconds: 10, completedAtMilliseconds: 11,
            providerKind: "local", providerID: "provider", modelID: "model", status: .complete,
            finishReason: "stop", tokenUsage: NativeChatTokenUsage(inputTokens: 1, outputTokens: 0, totalTokens: 1))
        let base = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(execution)) as? [String: Any])
        func alteredExecution(_ mutate: (inout [String: Any]) -> Void) throws -> Data {
            var object = base
            mutate(&object)
            return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }
        for field in ["executionID", "userMessageID", "assistantMessageID", "startedAt", "completedAt",
                      "providerKind", "providerID", "modelID", "status", "finishReason", "tokenUsage"] {
            XCTAssertThrowsError(try JSONDecoder().decode(NativeChatExecutionRecord.self,
                from: alteredExecution { $0[field] = NSNull() }), "Accepted null execution field: \(field)")
        }
        XCTAssertThrowsError(try JSONDecoder().decode(NativeChatExecutionRecord.self,
            from: alteredExecution { $0["futureField"] = true }))
        XCTAssertThrowsError(try JSONDecoder().decode(NativeChatExecutionRecord.self,
            from: alteredExecution { $0["status"] = "future-status" }))
        let malformedFields: [(String, Any)] = [
            ("executionID", "bad id"), ("userMessageID", "not-a-uuid"),
            ("assistantMessageID", "not-a-uuid"), ("startedAt", -1), ("startedAt", 1.5),
            ("completedAt", 9), ("providerKind", " bad"), ("providerID", ""),
            ("modelID", "line\nbreak"), ("finishReason", " stop"),
        ]
        for (field, value) in malformedFields {
            XCTAssertThrowsError(try JSONDecoder().decode(NativeChatExecutionRecord.self,
                from: alteredExecution { $0[field] = value }), "Accepted malformed \(field): \(value)")
        }
        XCTAssertThrowsError(try JSONDecoder().decode(NativeChatExecutionRecord.self,
            from: alteredExecution {
                $0["status"] = "error"
                $0.removeValue(forKey: "assistantMessageID")
                $0.removeValue(forKey: "finishReason")
                $0.removeValue(forKey: "tokenUsage")
                $0["failureCode"] = "future-failure"
            }))
        XCTAssertThrowsError(try JSONDecoder().decode(NativeChatExecutionRecord.self,
            from: alteredExecution { $0["failureCode"] = NSNull() }))
        let invalidUsage: [Any] = [
            [String: Any](), ["inputTokens": NSNull()], ["inputTokens": -1],
            ["outputTokens": 1.5], ["totalTokens": 1_000_000_001],
            ["inputTokens": 1, "cachedTokens": 1],
        ]
        for usage in invalidUsage {
            XCTAssertThrowsError(try JSONDecoder().decode(NativeChatExecutionRecord.self,
                from: alteredExecution { $0["tokenUsage"] = usage }),
                "Accepted malformed token usage: \(usage)")
        }
    }

    func testExecutionIdentifiersMetadataAndTimestampBoundsAreStrict() throws {
        let userID = UUID(), assistantID = UUID()
        func running(
            id: String = "bounded-run",
            startedAt: Int64 = 10,
            providerKind: String = "local",
            providerID: String = "provider",
            modelID: String = "model"
        ) throws -> NativeChatExecutionRecord {
            try NativeChatExecutionRecord(
                executionID: id,
                userMessageID: userID,
                startedAtMilliseconds: startedAt,
                providerKind: providerKind,
                providerID: providerID,
                modelID: modelID,
                status: .running
            )
        }
        XCTAssertNoThrow(try running(id: String(repeating: "a", count: 64)))
        XCTAssertNoThrow(try running(
            providerKind: String(repeating: "k", count: 80),
            providerID: String(repeating: "p", count: 80),
            modelID: String(repeating: "m", count: 200)
        ))
        for invalidID in ["", "bad id", "bad/route", "é", String(repeating: "a", count: 65)] {
            XCTAssertThrowsError(try running(id: invalidID), invalidID)
        }
        for invalidKind in ["", " leading", "trailing ", "line\nbreak", "join\u{200D}er",
                            String(repeating: "k", count: 81)] {
            XCTAssertThrowsError(try running(providerKind: invalidKind), invalidKind)
        }
        XCTAssertThrowsError(try running(providerID: String(repeating: "p", count: 81)))
        XCTAssertThrowsError(try running(modelID: String(repeating: "m", count: 201)))
        XCTAssertThrowsError(try running(startedAt: -1))

        for invalidFinish in ["", " stop", "stop ", "stop\nnow", "stop\u{200D}now",
                              String(repeating: "f", count: 81)] {
            XCTAssertThrowsError(try NativeChatExecutionRecord(
                executionID: "finish-bound",
                userMessageID: userID,
                assistantMessageID: assistantID,
                startedAtMilliseconds: 10,
                completedAtMilliseconds: 11,
                providerKind: "local",
                providerID: "provider",
                modelID: "model",
                status: .complete,
                finishReason: invalidFinish
            ), invalidFinish)
        }
        XCTAssertNoThrow(try NativeChatExecutionRecord(
            executionID: "finish-exact",
            userMessageID: userID,
            assistantMessageID: assistantID,
            startedAtMilliseconds: 10,
            completedAtMilliseconds: 11,
            providerKind: "local",
            providerID: "provider",
            modelID: "model",
            status: .complete,
            finishReason: String(repeating: "f", count: 80)
        ))
        XCTAssertThrowsError(try NativeChatExecutionRecord(
            executionID: "time-backwards",
            userMessageID: userID,
            assistantMessageID: assistantID,
            startedAtMilliseconds: 11,
            completedAtMilliseconds: 10,
            providerKind: "local",
            providerID: "provider",
            modelID: "model",
            status: .complete
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .invalidTimestamp) }
    }

    func testExecutionCardinalityAcceptsExactLimitsAndRejectsPlusOne() throws {
        func thread(ordinal: Int, count: Int) throws -> NativeChatThreadRecord {
            let messages = try (0..<count).map { index in
                try NativeChatMessageRecord(
                    id: stableUUID(namespace: 0x20 + ordinal, value: index + 1),
                    role: .user,
                    content: "p\(ordinal)-\(index)",
                    createdAtMilliseconds: Int64(index)
                )
            }
            let executions = try messages.enumerated().map { index, message in
                try NativeChatExecutionRecord(
                    executionID: "limit-\(ordinal)-\(index)",
                    userMessageID: message.id,
                    startedAtMilliseconds: message.createdAtMilliseconds,
                    providerKind: "local",
                    providerID: "provider",
                    modelID: "model",
                    status: .running
                )
            }
            return try NativeChatThreadRecord(
                id: stableUUID(namespace: 0x10, value: ordinal + 1),
                revision: 1,
                title: "Limit \(ordinal)",
                titleIsUserDefined: true,
                createdAtMilliseconds: 0,
                updatedAtMilliseconds: Int64(max(0, count - 1)),
                messages: messages,
                executions: executions
            )
        }
        let exactThread = try thread(ordinal: 0, count: 100)
        XCTAssertEqual(exactThread.executions.count, NativeChatLibraryLimits.maximumExecutionsPerThread)
        XCTAssertThrowsError(try thread(ordinal: 0, count: 101)) {
            XCTAssertEqual($0 as? NativeChatLibraryError, .executionLimit)
        }

        let exactThreads = try (0..<10).map { try thread(ordinal: $0, count: 100) }
        let exactDocument = try NativeChatLibraryDocument(ownerID: LocalProfileID(), threads: exactThreads)
        XCTAssertEqual(
            exactDocument.threads.reduce(0) { $0 + $1.executions.count },
            NativeChatLibraryLimits.maximumExecutionsTotal
        )
        let plusOne = try thread(ordinal: 10, count: 1)
        XCTAssertThrowsError(try NativeChatLibraryDocument(
            ownerID: LocalProfileID(), threads: exactThreads + [plusOne]
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .executionLimit) }
    }

    func testExecutionReferencesAndGlobalOwnershipFailClosed() throws {
        let user = try NativeChatMessageRecord(id: UUID(), role: .user, content: "prompt", createdAtMilliseconds: 1)
        let assistant = try NativeChatMessageRecord(id: UUID(), role: .assistant, content: "answer", createdAtMilliseconds: 2)
        let running = try NativeChatExecutionRecord(
            executionID: "shared-run",
            userMessageID: user.id,
            startedAtMilliseconds: 1,
            providerKind: "local",
            providerID: "provider",
            modelID: "model",
            status: .running
        )
        let earlyAssistant = try NativeChatMessageRecord(
            id: UUID(), role: .assistant, content: "early", createdAtMilliseconds: 1
        )
        let outOfOrderComplete = try NativeChatExecutionRecord(
            executionID: "out-of-order",
            userMessageID: user.id,
            assistantMessageID: earlyAssistant.id,
            startedAtMilliseconds: 1,
            completedAtMilliseconds: 1,
            providerKind: "local",
            providerID: "provider",
            modelID: "model",
            status: .complete
        )
        XCTAssertThrowsError(try NativeChatThreadRecord(
            id: UUID(), revision: 1, title: "Invalid", titleIsUserDefined: false,
            createdAtMilliseconds: 1,
            updatedAtMilliseconds: 1,
            messages: [earlyAssistant, user],
            executions: [outOfOrderComplete]
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .invalidExecution) }

        let missingUser = try NativeChatExecutionRecord(
            executionID: "missing-user", userMessageID: UUID(), startedAtMilliseconds: 1,
            providerKind: "local", providerID: "provider", modelID: "model", status: .running
        )
        XCTAssertThrowsError(try NativeChatThreadRecord(
            id: UUID(), revision: 1, title: "Invalid", titleIsUserDefined: false,
            createdAtMilliseconds: 1, updatedAtMilliseconds: 2,
            messages: [user, assistant], executions: [missingUser]
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .invalidExecution) }

        let assistantAsUser = try NativeChatExecutionRecord(
            executionID: "assistant-as-user", userMessageID: assistant.id, startedAtMilliseconds: 2,
            providerKind: "local", providerID: "provider", modelID: "model", status: .running
        )
        XCTAssertThrowsError(try NativeChatThreadRecord(
            id: UUID(), revision: 1, title: "Invalid", titleIsUserDefined: false,
            createdAtMilliseconds: 1, updatedAtMilliseconds: 2,
            messages: [user, assistant], executions: [assistantAsUser]
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .invalidExecution) }

        let missingAssistant = try NativeChatExecutionRecord(
            executionID: "missing-assistant", userMessageID: user.id,
            assistantMessageID: UUID(), startedAtMilliseconds: 1, completedAtMilliseconds: 2,
            providerKind: "local", providerID: "provider", modelID: "model", status: .complete
        )
        XCTAssertThrowsError(try NativeChatThreadRecord(
            id: UUID(), revision: 1, title: "Invalid", titleIsUserDefined: false,
            createdAtMilliseconds: 1, updatedAtMilliseconds: 2,
            messages: [user, assistant], executions: [missingAssistant]
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .invalidExecution) }

        let userAsAssistant = try NativeChatExecutionRecord(
            executionID: "user-as-assistant", userMessageID: user.id,
            assistantMessageID: user.id, startedAtMilliseconds: 1, completedAtMilliseconds: 2,
            providerKind: "local", providerID: "provider", modelID: "model", status: .complete
        )
        XCTAssertThrowsError(try NativeChatThreadRecord(
            id: UUID(), revision: 1, title: "Invalid", titleIsUserDefined: false,
            createdAtMilliseconds: 1, updatedAtMilliseconds: 2,
            messages: [user, assistant], executions: [userAsAssistant]
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .invalidExecution) }

        let secondRun = try NativeChatExecutionRecord(
            executionID: "same-user-two", userMessageID: user.id, startedAtMilliseconds: 1,
            providerKind: "local", providerID: "provider", modelID: "model", status: .running
        )
        XCTAssertThrowsError(try NativeChatThreadRecord(
            id: UUID(), revision: 1, title: "Invalid", titleIsUserDefined: false,
            createdAtMilliseconds: 1, updatedAtMilliseconds: 2,
            messages: [user, assistant], executions: [running, secondRun]
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .invalidExecution) }

        let otherUserForAssistant = try NativeChatMessageRecord(
            id: UUID(), role: .user, content: "other prompt", createdAtMilliseconds: 1
        )
        let firstComplete = try NativeChatExecutionRecord(
            executionID: "assistant-owner-one", userMessageID: user.id,
            assistantMessageID: assistant.id, startedAtMilliseconds: 1, completedAtMilliseconds: 2,
            providerKind: "local", providerID: "provider", modelID: "model", status: .complete
        )
        let secondComplete = try NativeChatExecutionRecord(
            executionID: "assistant-owner-two", userMessageID: otherUserForAssistant.id,
            assistantMessageID: assistant.id, startedAtMilliseconds: 1, completedAtMilliseconds: 2,
            providerKind: "local", providerID: "provider", modelID: "model", status: .complete
        )
        XCTAssertThrowsError(try NativeChatThreadRecord(
            id: UUID(), revision: 1, title: "Invalid", titleIsUserDefined: false,
            createdAtMilliseconds: 1, updatedAtMilliseconds: 2,
            messages: [user, otherUserForAssistant, assistant], executions: [firstComplete, secondComplete]
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .invalidExecution) }

        let startsTooEarly = try NativeChatExecutionRecord(
            executionID: "starts-too-early", userMessageID: user.id, startedAtMilliseconds: 0,
            providerKind: "local", providerID: "provider", modelID: "model", status: .running
        )
        XCTAssertThrowsError(try NativeChatThreadRecord(
            id: UUID(), revision: 1, title: "Invalid", titleIsUserDefined: false,
            createdAtMilliseconds: 1, updatedAtMilliseconds: 2,
            messages: [user, assistant], executions: [startsTooEarly]
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .invalidTimestamp) }

        let completesTooLate = try NativeChatExecutionRecord(
            executionID: "completes-too-late", userMessageID: user.id,
            assistantMessageID: assistant.id, startedAtMilliseconds: 1, completedAtMilliseconds: 3,
            providerKind: "local", providerID: "provider", modelID: "model", status: .complete
        )
        XCTAssertThrowsError(try NativeChatThreadRecord(
            id: UUID(), revision: 1, title: "Invalid", titleIsUserDefined: false,
            createdAtMilliseconds: 1, updatedAtMilliseconds: 2,
            messages: [user, assistant], executions: [completesTooLate]
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .invalidTimestamp) }

        XCTAssertThrowsError(try NativeChatThreadRecord(
            id: UUID(), revision: 1, title: "Invalid", titleIsUserDefined: false,
            createdAtMilliseconds: 1,
            updatedAtMilliseconds: 2,
            messages: [user],
            executions: [running, running]
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .duplicateExecutionID) }

        let first = try NativeChatThreadRecord(
            id: UUID(), revision: 1, title: "First", titleIsUserDefined: false,
            createdAtMilliseconds: 1,
            updatedAtMilliseconds: 1,
            messages: [user],
            executions: [running]
        )
        let otherUser = try NativeChatMessageRecord(
            id: UUID(), role: .user, content: "other", createdAtMilliseconds: 1
        )
        let duplicate = try NativeChatExecutionRecord(
            executionID: running.executionID,
            userMessageID: otherUser.id,
            startedAtMilliseconds: 1,
            providerKind: "local",
            providerID: "provider",
            modelID: "model",
            status: .running
        )
        let second = try NativeChatThreadRecord(
            id: UUID(), revision: 1, title: "Second", titleIsUserDefined: false,
            createdAtMilliseconds: 1,
            updatedAtMilliseconds: 1,
            messages: [otherUser],
            executions: [duplicate]
        )
        XCTAssertThrowsError(try NativeChatLibraryDocument(
            ownerID: LocalProfileID(), threads: [first, second]
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .duplicateExecutionID) }
    }

    func testReceiptWindowCompactsAndAdvancesFloorWithoutBecomingLifetimeLimit() throws {
        let owner = LocalProfileID(), threadID = UUID()
        var document = try NativeChatLibraryDocument(ownerID: owner)
        for sequence in 1...300 {
            let mutation = try NativeChatMutationID(sequence: UInt64(sequence))
            let receipt = try NativeChatMutationReceipt(
                mutationID: mutation,
                kind: .createThread,
                threadID: threadID,
                resultingThreadRevision: 1,
                messageID: nil,
                payloadDigest: Data(repeating: UInt8(sequence % 255), count: 32),
                committedGeneration: UInt64(sequence)
            )
            document = try document.applying(threads: [], receipt: receipt)
        }
        XCTAssertEqual(document.generation, 300)
        XCTAssertEqual(document.mutationReceipts.count, 256)
        XCTAssertEqual(document.mutationReceiptFloor, 44)
        XCTAssertEqual(document.mutationReceipts.first?.mutationID.sequence, 45)
    }

    func testFirstUserMessageDerivesBoundedTitleButRenameIsNeverOverwritten() throws {
        let start = Date(timeIntervalSince1970: 1_900_000_000)
        var thread = try NativeChatThreadRecord(createdAt: start)
        let first = try NativeChatMessageRecord(
            role: .user,
            content: "  A useful first line for the title  \nignored second line",
            createdAt: start
        )
        thread = try thread.appending(first, updatedAt: start)
        XCTAssertEqual(thread.title, "A useful first line for the title")
        XCTAssertFalse(thread.titleIsUserDefined)

        thread = try thread.renamed(to: "  My chosen title  ", updatedAt: start.addingTimeInterval(1))
        let later = try NativeChatMessageRecord(
            role: .user, content: "Never replace the title", createdAt: start.addingTimeInterval(2)
        )
        thread = try thread.appending(later, updatedAt: start.addingTimeInterval(2))
        XCTAssertEqual(thread.title, "My chosen title")
        XCTAssertTrue(thread.titleIsUserDefined)
    }

    func testAutomaticTitleSanitizesFormatScalarsWithoutRejectingEmojiPrompt() throws {
        let start = Date(timeIntervalSince1970: 1_900_000_000)
        let prompt = "👨‍👩‍👧‍👦 family plan\nignored"
        let message = try NativeChatMessageRecord(role: .user, content: prompt, createdAt: start)
        let thread = try NativeChatThreadRecord(createdAt: start).appending(message, updatedAt: start)
        XCTAssertFalse(thread.title.isEmpty)
        XCTAssertLessThanOrEqual(thread.title.utf8.count, NativeChatLibraryLimits.maximumTitleBytes)
        XCTAssertFalse(thread.title.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }))
    }

    func testRejectsUnsafeBoundsAndInvalidOrdering() throws {
        XCTAssertThrowsError(try NativeChatMessageRecord(role: .user, content: "")) {
            XCTAssertEqual($0 as? NativeChatLibraryError, .invalidMessage)
        }
        XCTAssertThrowsError(try NativeChatThreadRecord(title: "\n")) {
            XCTAssertEqual($0 as? NativeChatLibraryError, .invalidTitle)
        }
        let start = Date(timeIntervalSince1970: 1_900_000_000)
        let early = try NativeChatMessageRecord(role: .user, content: "early", createdAt: start)
        let late = try NativeChatMessageRecord(
            role: .assistant, content: "late", createdAt: start.addingTimeInterval(1)
        )
        XCTAssertThrowsError(try NativeChatThreadRecord(
            createdAt: start, updatedAt: start.addingTimeInterval(1), messages: [late, early]
        )) {
            XCTAssertEqual($0 as? NativeChatLibraryError, .invalidTimestamp)
        }
    }

    private func stableUUID(namespace: Int, value: Int) -> UUID {
        UUID(uuidString: String(format: "%08X-0000-0000-0000-%012X", namespace, value))!
    }
}
