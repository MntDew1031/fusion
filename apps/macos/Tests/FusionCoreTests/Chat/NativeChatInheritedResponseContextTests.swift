import Foundation
import XCTest
@testable import FusionCore

final class NativeChatInheritedResponseContextTests: XCTestCase {
    private let sourceThreadID = UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
    private let sourceUserID = UUID(uuidString: "20000000-0000-0000-0000-000000000002")!
    private let clonedUserID = UUID(uuidString: "30000000-0000-0000-0000-000000000003")!

    func testThreadRoundTripsExactContextWhileMemoryDocumentRejectsIt() throws {
        let user = try message(id: clonedUserID, role: .user, content: "Cloned prompt", timestamp: 100)
        let inherited = try context(userMessageID: user.id, content: "e\u{301}\n exact ")
        let thread = try thread(messages: [user], inherited: [inherited])
        let encoded = try JSONEncoder().encode(thread)
        let decoded = try JSONDecoder().decode(NativeChatThreadRecord.self, from: encoded)
        XCTAssertEqual(decoded, thread)
        XCTAssertEqual(
            Array(try XCTUnwrap(decoded.inheritedResponseContexts.first).content.utf8),
            Array(inherited.content.utf8)
        )
        XCTAssertThrowsError(try NativeChatLibraryDocument(ownerID: LocalProfileID(), threads: [thread])) {
            XCTAssertEqual($0 as? NativeChatLibraryError, .corrupt)
        }

        let emptyThread = try NativeChatThreadRecord()
        let emptyObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(emptyThread)) as? [String: Any]
        )
        XCTAssertNil(emptyObject["inheritedResponseContexts"])
    }

    func testContextCodecRequiresEveryNonNullKeyAndRejectsUnknownKeys() throws {
        let value = try context(userMessageID: clonedUserID)
        let encoded = try JSONEncoder().encode(value)
        let decoded = try JSONDecoder().decode(NativeChatInheritedResponseContext.self, from: encoded)
        XCTAssertEqual(decoded, value)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let required = [
            "userMessageID", "sourceThreadID", "sourceUserMessageID", "sourceExecutionID",
            "sourceSequence", "status", "content", "isTruncated", "providerKind", "providerID", "modelID",
        ]
        XCTAssertEqual(Set(object.keys), Set(required))

        for key in required {
            var missing = object
            missing.removeValue(forKey: key)
            assertCorrupt(try JSONSerialization.data(withJSONObject: missing))
            var null = object
            null[key] = NSNull()
            assertCorrupt(try JSONSerialization.data(withJSONObject: null))
        }
        var extra = object
        extra["toolPayload"] = ["name": "write"]
        assertCorrupt(try JSONSerialization.data(withJSONObject: extra))

        var threadObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(NativeChatThreadRecord())) as? [String: Any]
        )
        threadObject["inheritedResponseContexts"] = NSNull()
        XCTAssertThrowsError(try JSONDecoder().decode(
            NativeChatThreadRecord.self,
            from: JSONSerialization.data(withJSONObject: threadObject)
        )) { XCTAssertEqual($0 as? NativeChatLibraryError, .corrupt) }
    }

    func testInitializerRejectsStatusesSequencesContentAndUnsafeSourceMetadata() throws {
        for status in [NativeChatExecutionStatus.running, .complete] {
            XCTAssertThrowsError(try context(userMessageID: clonedUserID, status: status))
        }
        XCTAssertThrowsError(try context(userMessageID: clonedUserID, sourceSequence: 0))
        XCTAssertThrowsError(try context(userMessageID: clonedUserID, content: ""))
        XCTAssertNoThrow(try context(
            userMessageID: clonedUserID,
            content: String(repeating: "x", count: NativeChatLibraryLimits.maximumAssistantMessageBytes + 1)
        ))

        for executionID in ["bad id", String(repeating: "a", count: NativeChatLibraryLimits.maximumExecutionIDBytes + 1)] {
            XCTAssertThrowsError(try context(userMessageID: clonedUserID, sourceExecutionID: executionID))
        }
        for providerKind in ["", " padded", "bad\nkind", "bad\u{200d}kind",
                             String(repeating: "k", count: NativeChatLibraryLimits.maximumProviderKindBytes + 1)] {
            XCTAssertThrowsError(try context(userMessageID: clonedUserID, providerKind: providerKind))
        }
        XCTAssertThrowsError(try context(userMessageID: clonedUserID, providerID: "provider\u{0000}"))
        XCTAssertThrowsError(try context(
            userMessageID: clonedUserID,
            modelID: String(repeating: "m", count: NativeChatLibraryLimits.maximumModelIDBytes + 1)
        ))
    }

    func testEqualityAndCodecPreserveCanonicalEquivalentUTF8Bytes() throws {
        let decomposed = "e\u{301}", composed = "\u{e9}"
        XCTAssertEqual(decomposed, composed)
        let first = try context(userMessageID: clonedUserID, content: decomposed)
        let second = try context(userMessageID: clonedUserID, content: composed)
        XCTAssertNotEqual(first, second)
        let roundTrip = try JSONDecoder().decode(
            NativeChatInheritedResponseContext.self,
            from: JSONEncoder().encode(first)
        )
        XCTAssertEqual(Array(roundTrip.content.utf8), Array(decomposed.utf8))
    }

    func testThreadRejectsDuplicateOrOrphanWrongRoleAndAnyLocalExecutionOwner() throws {
        let user = try message(id: clonedUserID, role: .user, content: "User", timestamp: 100)
        let assistant = try message(role: .assistant, content: "Assistant", timestamp: 101)
        let valid = try context(userMessageID: user.id)

        assertInvalidThread(messages: [user], inherited: [valid, valid])
        assertInvalidThread(messages: [user], inherited: [try context(userMessageID: UUID())])
        assertInvalidThread(messages: [user, assistant], inherited: [try context(userMessageID: assistant.id)])

        let running = try execution(id: "local-run", userMessageID: user.id, status: .running)
        assertInvalidThread(messages: [user], executions: [running], inherited: [valid])

        let tooMany = try (0...NativeChatLibraryLimits.maximumMessagesPerThread).map { index in
            try context(userMessageID: UUID(), sourceExecutionID: "source-\(index)")
        }
        XCTAssertThrowsError(try thread(messages: [user], inherited: tooMany)) {
            XCTAssertEqual($0 as? NativeChatLibraryError, .messageLimit)
        }
    }

    func testThreadTransformsPreserveContextAndCompletionRemovesOnlyOwnedResponseState() throws {
        let inheritedUser = try message(id: clonedUserID, role: .user, content: "Inherited", timestamp: 100)
        let localUser = try message(role: .user, content: "Local", timestamp: 101)
        let inherited = try context(userMessageID: inheritedUser.id)
        let running = try execution(
            id: "local-run", userMessageID: localUser.id, status: .running, timestamp: 101
        )
        let zero = try NativeChatResponseState(
            executionID: running.executionID, sequence: 0, content: "", isTruncated: false
        )
        let base = try thread(
            revision: 2, messages: [inheritedUser, localUser], executions: [running],
            responseStates: [zero], inherited: [inherited]
        )

        let appendedMessage = try message(role: .assistant, content: "Unowned note", timestamp: 102)
        XCTAssertEqual(
            try base.appending(appendedMessage, updatedAt: date(102)).inheritedResponseContexts,
            [inherited]
        )
        XCTAssertEqual(try base.renamed(to: "Renamed", updatedAt: date(102)).inheritedResponseContexts, [inherited])

        let completedMessage = try message(role: .assistant, content: "Complete", timestamp: 102)
        let completed = try running.transitioning(
            status: .complete,
            assistantMessageID: completedMessage.id,
            completedAtMilliseconds: 102
        )
        let finished = try base.completingExecution(
            expectedRunning: running,
            assistantMessage: completedMessage,
            completedExecution: completed,
            updatedAt: date(102)
        )
        XCTAssertTrue(finished.responseStates.isEmpty)
        XCTAssertEqual(finished.inheritedResponseContexts, [inherited])

        let newUser = try message(role: .user, content: "New", timestamp: 103)
        let newRun = try execution(id: "new-run", userMessageID: newUser.id, status: .running, timestamp: 103)
        XCTAssertEqual(
            try finished.beginningExecution(
                userMessage: newUser, execution: newRun, updatedAt: date(103)
            ).inheritedResponseContexts,
            [inherited]
        )

        let existingUser = try message(role: .user, content: "Existing", timestamp: 103)
        let startBase = try thread(messages: [inheritedUser, existingUser], inherited: [inherited])
        let existingRun = try execution(
            id: "existing-run", userMessageID: existingUser.id, status: .running, timestamp: 103
        )
        let started = try startBase.startingExecution(existingRun, updatedAt: date(103))
        XCTAssertEqual(started.inheritedResponseContexts, [inherited])
        let cancelled = try existingRun.transitioning(
            status: .cancelled, completedAtMilliseconds: 104
        )
        XCTAssertEqual(
            try started.terminalizingExecution(
                expectedRunning: existingRun, terminalExecution: cancelled, updatedAt: date(104)
            ).inheritedResponseContexts,
            [inherited]
        )
    }

    func testCaptureIncludesMappedTerminalStateAndExcludesUnmappedTarget() throws {
        let firstUser = try message(id: sourceUserID, role: .user, content: "Earlier", timestamp: 100)
        let targetUser = try message(role: .user, content: "Retry target", timestamp: 101)
        let firstExecution = try execution(id: "first-run", userMessageID: firstUser.id, status: .cancelled)
        let targetExecution = try execution(
            id: "target-run", userMessageID: targetUser.id, status: .error, timestamp: 101
        )
        let firstState = try responseState(
            execution: firstExecution, threadID: sourceThreadID, sequence: 4, content: "earlier partial"
        )
        let targetState = try responseState(
            execution: targetExecution, threadID: sourceThreadID, sequence: 8, content: "target partial"
        )
        let source = try thread(
            id: sourceThreadID, revision: 3, messages: [firstUser, targetUser],
            executions: [firstExecution, targetExecution], responseStates: [firstState, targetState]
        )
        let clone = try NativeChatBranchMessageClone(
            sourceMessageID: firstUser.id,
            sourceRole: firstUser.role,
            sourceContent: firstUser.content,
            sourceCreatedAtMilliseconds: firstUser.createdAtMilliseconds,
            clonedMessageID: clonedUserID,
            clonedCreatedAtMilliseconds: 200
        )

        let captured = try NativeChatInheritedResponseContext.capture(
            thread: source, clonedMessages: [clone]
        )
        XCTAssertEqual(captured.count, 1)
        let value = try XCTUnwrap(captured.first)
        XCTAssertEqual(value.userMessageID, clonedUserID)
        XCTAssertEqual(value.sourceThreadID, sourceThreadID)
        XCTAssertEqual(value.sourceUserMessageID, firstUser.id)
        XCTAssertEqual(value.sourceExecutionID, firstExecution.executionID)
        XCTAssertEqual(value.sourceSequence, firstState.sequence)
        XCTAssertEqual(value.status, .cancelled)
        XCTAssertEqual(Array(value.content.utf8), Array(firstState.content.utf8))
        XCTAssertFalse(captured.contains { $0.sourceExecutionID == targetExecution.executionID })
    }

    func testBranchOfBranchCaptureFlattensProvenanceAndSurvivesSourceDeletion() throws {
        let branchUser = try message(id: clonedUserID, role: .user, content: "First clone", timestamp: 200)
        let inherited = try context(
            userMessageID: branchUser.id,
            sourceExecutionID: "original-run",
            sourceSequence: 17,
            status: .interrupted,
            content: "original partial",
            isTruncated: true
        )
        let branch = try thread(messages: [branchUser], inherited: [inherited])
        let secondCloneID = UUID()
        let clone = try NativeChatBranchMessageClone(
            sourceMessageID: branchUser.id,
            sourceRole: .user,
            sourceContent: branchUser.content,
            sourceCreatedAtMilliseconds: branchUser.createdAtMilliseconds,
            clonedMessageID: secondCloneID,
            clonedCreatedAtMilliseconds: 300
        )

        let flattened = try XCTUnwrap(
            NativeChatInheritedResponseContext.capture(thread: branch, clonedMessages: [clone]).first
        )
        XCTAssertEqual(flattened, inherited.remapped(to: secondCloneID))
        XCTAssertEqual(flattened.sourceThreadID, inherited.sourceThreadID)
        XCTAssertEqual(flattened.sourceUserMessageID, inherited.sourceUserMessageID)
        XCTAssertEqual(flattened.sourceExecutionID, inherited.sourceExecutionID)

        let childUser = try message(id: secondCloneID, role: .user, content: "Second clone", timestamp: 300)
        let child = try thread(messages: [childUser], inherited: [flattened])
        let reloaded = try JSONDecoder().decode(NativeChatThreadRecord.self, from: JSONEncoder().encode(child))
        XCTAssertEqual(reloaded.inheritedResponseContexts, [flattened])
    }

    private func context(
        userMessageID: UUID,
        sourceExecutionID: String = "source-run",
        sourceSequence: UInt64 = 7,
        status: NativeChatExecutionStatus = .cancelled,
        content: String = "unfinished",
        isTruncated: Bool = false,
        providerKind: String = "codex",
        providerID: String = "subscription",
        modelID: String = "gpt-test"
    ) throws -> NativeChatInheritedResponseContext {
        try NativeChatInheritedResponseContext(
            userMessageID: userMessageID,
            sourceThreadID: sourceThreadID,
            sourceUserMessageID: sourceUserID,
            sourceExecutionID: sourceExecutionID,
            sourceSequence: sourceSequence,
            status: status,
            content: content,
            isTruncated: isTruncated,
            providerKind: providerKind,
            providerID: providerID,
            modelID: modelID
        )
    }

    private func message(
        id: UUID = UUID(),
        role: NativeChatMessageRole,
        content: String,
        timestamp: Int64
    ) throws -> NativeChatMessageRecord {
        try NativeChatMessageRecord(id: id, role: role, content: content, createdAtMilliseconds: timestamp)
    }

    private func execution(
        id: String,
        userMessageID: UUID,
        status: NativeChatExecutionStatus,
        timestamp: Int64 = 100
    ) throws -> NativeChatExecutionRecord {
        try NativeChatExecutionRecord(
            executionID: id,
            userMessageID: userMessageID,
            startedAtMilliseconds: timestamp,
            completedAtMilliseconds: status == .running ? nil : timestamp + 1,
            providerKind: "codex",
            providerID: "subscription",
            modelID: "gpt-test",
            status: status,
            failureCode: status == .error ? .responseFailure : (status == .interrupted ? .appRestart : nil)
        )
    }

    private func responseState(
        execution: NativeChatExecutionRecord,
        threadID: UUID,
        sequence: UInt64,
        content: String
    ) throws -> NativeChatResponseState {
        let kind: NativeChatMutationKind = execution.status == .interrupted ? .interruptExecution : .terminalExecution
        let receipt = try NativeChatMutationReceipt(
            mutationID: NativeChatMutationID(sequence: sequence),
            kind: kind,
            threadID: threadID,
            resultingThreadRevision: 2,
            messageID: nil,
            executionID: execution.executionID,
            payloadDigest: Data(repeating: UInt8(sequence), count: 32),
            committedGeneration: sequence,
            digestSchemaVersion: .currentV4
        )
        return try NativeChatResponseState(
            executionID: execution.executionID,
            sequence: sequence,
            content: content,
            isTruncated: false,
            lastMutationReceipt: receipt
        )
    }

    private func thread(
        id: UUID = UUID(),
        revision: UInt64 = 1,
        messages: [NativeChatMessageRecord],
        executions: [NativeChatExecutionRecord] = [],
        responseStates: [NativeChatResponseState] = [],
        inherited: [NativeChatInheritedResponseContext] = []
    ) throws -> NativeChatThreadRecord {
        let created = messages.map(\.createdAtMilliseconds).min() ?? 0
        let updated = max(
            messages.map(\.createdAtMilliseconds).max() ?? created,
            executions.compactMap(\.completedAtMilliseconds).max() ?? executions.map(\.startedAtMilliseconds).max() ?? created
        )
        return try NativeChatThreadRecord(
            id: id,
            revision: revision,
            title: "Thread",
            titleIsUserDefined: true,
            createdAtMilliseconds: created,
            updatedAtMilliseconds: updated,
            messages: messages,
            executions: executions,
            responseStates: responseStates,
            inheritedResponseContexts: inherited
        )
    }

    private func date(_ milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
    }

    private func assertCorrupt(
        _ data: @autoclosure () throws -> Data,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try JSONDecoder().decode(NativeChatInheritedResponseContext.self, from: data()),
            file: file,
            line: line
        ) { XCTAssertEqual($0 as? NativeChatLibraryError, .corrupt, file: file, line: line) }
    }

    private func assertInvalidThread(
        messages: [NativeChatMessageRecord],
        executions: [NativeChatExecutionRecord] = [],
        inherited: [NativeChatInheritedResponseContext],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try thread(messages: messages, executions: executions, inherited: inherited),
            file: file,
            line: line
        ) { XCTAssertEqual($0 as? NativeChatLibraryError, .invalidExecution, file: file, line: line) }
    }
}
