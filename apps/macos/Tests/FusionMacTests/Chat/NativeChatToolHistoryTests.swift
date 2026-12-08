import CryptoKit
import Foundation
import FusionCore
@testable import FusionMac
import XCTest

final class NativeChatToolHistoryTests: XCTestCase {
    func testOutputBoundsUTF8AndAuthenticatesExactObservedBytes() throws {
        let text = String(repeating: "a", count: 2_047) + "🐈" + "tail"
        let output = NativeChatToolOutput(observedUTF8: text)
        XCTAssertEqual(output.excerpt.utf8.count, 2_047)
        XCTAssertTrue(output.isTruncated)
        XCTAssertEqual(output.totalByteCount, text.utf8.count)
        XCTAssertEqual(output.sha256, Data(SHA256.hash(data: Data(text.utf8))))
        XCTAssertEqual(try JSONDecoder().decode(NativeChatToolOutput.self, from: JSONEncoder().encode(output)), output)
    }

    func testStrictUnknownKeysNullsAndFalseOutputDigestRefuse() throws {
        let output = NativeChatToolOutput(observedUTF8: "fixture output")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(output)) as? [String: Any])
        json["environment"] = "must never persist"
        XCTAssertThrowsError(try JSONDecoder().decode(NativeChatToolOutput.self, from: JSONSerialization.data(withJSONObject: json)))
        json.removeValue(forKey: "environment")
        json["sha256"] = Data(repeating: 0, count: 32).base64EncodedString()
        XCTAssertThrowsError(try JSONDecoder().decode(NativeChatToolOutput.self, from: JSONSerialization.data(withJSONObject: json)))
        json["excerpt"] = NSNull()
        XCTAssertThrowsError(try JSONDecoder().decode(NativeChatToolOutput.self, from: JSONSerialization.data(withJSONObject: json)))
    }

    func testIdentityOrderingScopeAndOutcomeValidation() throws {
        let intent = try record(callID: "call:1")
        XCTAssertThrowsError(try NativeChatToolHistory(records: [intent, intent]))
        XCTAssertThrowsError(try record(sequence: 2))
        for path in ["/tmp/secret", "../secret", "a/../secret", "a//b", "a\\b"] {
            XCTAssertThrowsError(try record(path: path))
        }
        XCTAssertNoThrow(try record(path: "."))
        XCTAssertThrowsError(try NativeChatToolOutcome(status: .completed, observedAtMilliseconds: 11, exitCode: 1))
        XCTAssertNoThrow(try NativeChatToolOutcome(status: .failed, observedAtMilliseconds: 11, exitCode: 0))
        XCTAssertNoThrow(try NativeChatToolOutcome(status: .cancelled, observedAtMilliseconds: 11, exitCode: -15))
        XCTAssertNoThrow(try NativeChatToolOutcome(status: .unknown, observedAtMilliseconds: 11))
    }

    func testOutcomeAndDeliveryAreIndependentAndImmutable() throws {
        let intent = try record()
        XCTAssertNil(intent.outcome)
        XCTAssertThrowsError(try intent.resolving(delivery: .delivered))
        let outcome = try NativeChatToolOutcome(status: .failed, observedAtMilliseconds: 11, exitCode: 2,
            output: NativeChatToolOutput(observedUTF8: "fixture failure"))
        let observed = try intent.recording(outcome: outcome)
        let uncertain = try observed.resolving(delivery: .uncertain)
        XCTAssertEqual(uncertain.outcome, outcome)
        XCTAssertEqual(try uncertain.recording(outcome: outcome), uncertain)
        XCTAssertEqual(try uncertain.resolving(delivery: .uncertain), uncertain)
        XCTAssertThrowsError(try uncertain.resolving(delivery: .delivered))
        XCTAssertThrowsError(try observed.recording(outcome: NativeChatToolOutcome(status: .completed, observedAtMilliseconds: 11)))
    }

    func testMixedTurnAdmitsAndSettles144thReceipt() async throws {
        XCTAssertEqual(NativeChatToolHistory.maximumRecordsPerExecution, 144)
        let message = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Mixed tools", createdAtMilliseconds: 1)
        let execution = try NativeChatExecutionRecord(executionID: "mixed-history", userMessageID: message.id,
            startedAtMilliseconds: 1, providerKind: "local", providerID: "fixture", modelID: "fixture", status: .running)
        let records = try (1...143).map { sequence in
            try NativeChatToolRecord(executionID: execution.executionID, callID: "call-\(sequence)", sequence: sequence,
                toolName: sequence <= 96 ? "readFile" : "browser_snapshot", requestedAtMilliseconds: 1,
                outcome: .init(status: .completed, observedAtMilliseconds: 2, output: .init(observedUTF8: "{}")),
                delivery: .delivered)
        }
        let thread = try NativeChatThreadRecord(id: UUID(), revision: 1, title: "Fixture", titleIsUserDefined: true,
            createdAtMilliseconds: 1, updatedAtMilliseconds: 2, messages: [message], executions: [execution],
            toolHistory: .init(records: records))
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let owner = LocalProfileID()
        let disk = NativeChatFolderStore(rootURL: fixture.root, ownerID: owner)
        let created = try await disk.create(metadata: .init(ownerID: owner, thread: thread),
            initialRecords: [.init(messages: [message], executions: [execution],
                toolRecords: records, updatedAtMilliseconds: 2)])
        let intent = try NativeChatToolRecord(executionID: execution.executionID, callID: "call-144", sequence: 144,
            toolName: "browser_snapshot", requestedAtMilliseconds: 2)
        let admitted = try await disk.append(threadID: thread.id,
            transaction: .init(toolRecords: [intent], updatedAtMilliseconds: 2),
            expectedRevision: created.metadata.revision)
        let completed = try intent.recording(outcome: .init(status: .completed, observedAtMilliseconds: 3,
            output: .init(browserObservedUTF8: String(repeating: "x", count: 65_536)))).resolving(delivery: .delivered)
        _ = try await disk.append(threadID: thread.id,
            transaction: .init(toolRecords: [completed], updatedAtMilliseconds: 3),
            expectedRevision: admitted.metadata.revision)
        let fresh = NativeChatFolderStore(rootURL: fixture.root, ownerID: owner)
        let reopened = try await fresh.snapshot(threadID: thread.id)
        let projected = try NativeChatFolderThreadStorage.project(reopened.metadata, reopened.page.records)
        XCTAssertEqual(projected.toolHistory?.records, records + [completed])
        XCTAssertThrowsError(try NativeChatToolRecord(executionID: execution.executionID, callID: "call-145", sequence: 145,
            toolName: "browser_snapshot", requestedAtMilliseconds: 3))
    }

    private func record(callID: String = "call", sequence: Int = 1, path: String? = "fixture.txt") throws -> NativeChatToolRecord {
        let record = try NativeChatToolRecord(executionID: "execution", callID: callID, sequence: sequence,
            toolName: "runCommand", relativePath: path, requestedAtMilliseconds: 10)
        if sequence != 1 { _ = try NativeChatToolHistory(records: [record]) }
        return record
    }
}
