import CryptoKit
import Foundation
import XCTest
@testable import FusionCore

final class NativeChatToolReviewTests: XCTestCase {
    private let owner = LocalProfileID()
    private let threadID = UUID()
    private let reviewID = UUID()
    private let incarnation = UUID()
    private let paneID = UUID()
    private let windowID = UUID()
    private let projectID = ProjectGrantID()
    private let sessionEpoch = UUID()

    func testArchiveBindingRetainsExact213WireShapeAndDescriptorDomain() throws {
        let value = try review()
        let expected: [String: Any] = [
            "profileID": try object(value.binding)["profileID"]!,
            "libraryIncarnation": incarnation.uuidString, "threadID": threadID.uuidString,
            "paneID": paneID.uuidString, "selectionGeneration": 1, "windowID": windowID.uuidString,
            "projectGrantID": try object(value.binding)["projectGrantID"]!, "projectGrantRevision": 1,
            "rootIdentitySHA256": Data(repeating: 1, count: 32).base64EncodedString(),
            "hostGrantID": "host-grant", "sessionEpoch": sessionEpoch.uuidString
        ]
        let oldBindingBytes = try JSONSerialization.data(withJSONObject: expected, options: [.sortedKeys])
        XCTAssertEqual(try encoded(value.binding), oldBindingBytes)
        XCTAssertEqual(value.formatVersion, 1)
        XCTAssertEqual(value.binding.libraryIdentity, .archive(incarnation: incarnation))
        let decoded = try JSONDecoder().decode(NativeChatToolReviewBinding.self, from: oldBindingBytes)
        XCTAssertEqual(decoded, value.binding)
        var oldDescriptor = Data("Fusion.NativeChatToolReview.descriptor.v1\u{0}".utf8)
        oldDescriptor.append(try encoded(value))
        XCTAssertEqual(try value.descriptorSHA256(), Data(SHA256.hash(data: oldDescriptor)))
    }

    func testOrdinaryIdentityUsesDistinctStrictReviewFormat() throws {
        let identity = NativeChatToolReviewLibraryIdentity.ordinaryRecovery(
            storageIdentitySHA256: Data(repeating: 2, count: 32), writerSessionID: UUID())
        let value = try review(libraryIdentity: identity)
        XCTAssertEqual(value.formatVersion, 2)
        XCTAssertNil(value.binding.libraryIncarnation)
        XCTAssertEqual(try decodeReview(object(value)), value)
        let history = try NativeChatToolHistory(records: [record().recording(review: value)])
        XCTAssertEqual(history.formatVersion, 2)
        XCTAssertEqual(try JSONDecoder().decode(NativeChatToolHistory.self, from: encoded(history)), history)
        let binding = try object(value.binding)
        XCTAssertNil(binding["libraryIncarnation"])
        XCTAssertEqual((binding["libraryIdentity"] as? [String: Any])?["kind"] as? String, "ordinaryRecovery")
        for source in [try review(), value] {
            var json = try object(source)
            json["formatVersion"] = source.formatVersion == 1 ? 2 : 1
            XCTAssertThrowsError(try decodeReview(json))
        }
        XCTAssertThrowsError(try review(libraryIdentity: .ordinaryRecovery(
            storageIdentitySHA256: Data([1]), writerSessionID: UUID())))
        for variation in 0..<8 {
            var json = try object(value)
            var b = try XCTUnwrap(json["binding"] as? [String: Any])
            var provenance = try XCTUnwrap(b["libraryIdentity"] as? [String: Any])
            switch variation {
            case 0: b["libraryIncarnation"] = incarnation.uuidString
            case 1: b.removeValue(forKey: "libraryIdentity")
            case 2: b["libraryIdentity"] = NSNull()
            case 3: provenance["storageIdentitySHA256"] = Data([1]).base64EncodedString()
            case 4: provenance["writerSessionID"] = NSNull()
            case 5: provenance["incarnation"] = incarnation.uuidString
            case 6: provenance["kind"] = "unknown"
            default: provenance["credential"] = "fixture"
            }
            if variation >= 3 { b["libraryIdentity"] = provenance }
            json["binding"] = b
            XCTAssertThrowsError(try decodeReview(json), "variation \(variation)")
        }
        var archive = try object(review())
        var b = try XCTUnwrap(archive["binding"] as? [String: Any])
        b.removeValue(forKey: "libraryIncarnation")
        b["libraryIdentity"] = ["kind": "archive", "incarnation": incarnation.uuidString]
        archive["binding"] = b
        XCTAssertThrowsError(try decodeReview(archive), "Archive identity has exactly one canonical wire spelling")
    }

    func testOrdinaryDescriptorCannotChangeStorageSessionOrBindingKind() throws {
        let session = UUID(), hash = Data(repeating: 2, count: 32)
        let value = try review(libraryIdentity: .ordinaryRecovery(storageIdentitySHA256: hash, writerSessionID: session))
        for identity in [NativeChatToolReviewLibraryIdentity.archive(incarnation: incarnation),
                         .ordinaryRecovery(storageIdentitySHA256: hash, writerSessionID: UUID()),
                         .ordinaryRecovery(storageIdentitySHA256: Data(repeating: 3, count: 32), writerSessionID: session)] {
            let changed = try review(libraryIdentity: identity)
            XCTAssertNotEqual(try changed.descriptorSHA256(), try value.descriptorSHA256())
            XCTAssertThrowsError(try changed.validateSuccessor(of: value))
        }
        let accepted = try value.resolving(disposition: .acceptedForThisAttempt, atMilliseconds: 12)
        XCTAssertEqual(accepted.binding.libraryIdentity, value.binding.libraryIdentity)
        XCTAssertEqual(try accepted.descriptorSHA256(), try value.descriptorSHA256())
        XCTAssertEqual(try decodeReview(object(accepted)), accepted)
    }

    func testOrdinaryProvenanceIsReadableHistory() throws {
        let value = try review(libraryIdentity: .ordinaryRecovery(
            storageIdentitySHA256: Data(repeating: 2, count: 32), writerSessionID: UUID()))
        let source = try thread(record: record().recording(review: value))
        XCTAssertEqual(try JSONDecoder().decode(NativeChatThreadRecord.self, from: encoded(source)), source)
    }

    func testVersionOneBytesStayExactWithoutReviewAndVersionTwoRoundTrips() throws {
        let intent = try record()
        let plain = try NativeChatToolHistory(records: [intent])
        let expected = #"{"formatVersion":1,"records":[{"callID":"call","delivery":"pending","executionID":"execution","relativePath":".","requestedAtMilliseconds":10,"sequence":1,"toolName":"runCommand"}]}"#
        XCTAssertEqual(try encoded(plain), Data(expected.utf8))
        let annotated = try NativeChatToolHistory(records: [intent.recording(review: review())])
        XCTAssertEqual(annotated.formatVersion, 2)
        XCTAssertEqual(try JSONDecoder().decode(NativeChatToolHistory.self, from: encoded(annotated)), annotated)
        for (source, version) in [(plain, 2), (annotated, 1)] {
            var json = try object(source); json["formatVersion"] = version
            XCTAssertThrowsError(try JSONDecoder().decode(NativeChatToolHistory.self, from: JSONSerialization.data(withJSONObject: json)))
        }
    }

    func testUnknownNullAndMalformedNestedMetadataRefuse() throws {
        let source = try review()
        for key in ["credential", "command", "bookmark", "resolvedAtMilliseconds"] {
            var json = try object(source); json[key] = NSNull()
            XCTAssertThrowsError(try decodeReview(json))
        }
        var json = try object(source)
        var action = try XCTUnwrap(json["action"] as? [String: Any])
        action["environment"] = ["TOKEN": "fixture"]
        json["action"] = action
        XCTAssertThrowsError(try decodeReview(json))
        json = try object(source)
        var binding = try XCTUnwrap(json["binding"] as? [String: Any])
        binding["rootIdentitySHA256"] = Data([1]).base64EncodedString()
        json["binding"] = binding
        XCTAssertThrowsError(try decodeReview(json))
        json = try object(source); json["resolvedAtMilliseconds"] = 12
        XCTAssertThrowsError(try decodeReview(json))
        json = try object(source); json["disposition"] = "acceptedForThisAttempt"
        XCTAssertThrowsError(try decodeReview(json))
        json = try object(source); json["expiresAtMilliseconds"] = 600_012
        XCTAssertThrowsError(try decodeReview(json))
    }

    func testFingerprintsBindExactBytesAndAbsentDiffersFromEmpty() throws {
        let composed = try NativeChatToolContentFingerprint(observedUTF8: "é")
        let decomposed = try NativeChatToolContentFingerprint(observedUTF8: "e\u{301}")
        XCTAssertNotEqual(composed, decomposed)
        XCTAssertEqual(composed.byteCount, 2)
        XCTAssertEqual(decomposed.byteCount, 3)
        XCTAssertThrowsError(try NativeChatToolContentFingerprint(sha256: Data(repeating: 0, count: 32), byteCount: 0))
        XCTAssertThrowsError(try NativeChatToolContentFingerprint(sha256: Data(repeating: 0, count: 31), byteCount: 1))
        XCTAssertThrowsError(try NativeChatToolContentFingerprint(observedUTF8: String(repeating: "x", count: 262_145)))
        let empty = try NativeChatToolContentFingerprint(observedUTF8: "")
        XCTAssertNoThrow(try NativeChatToolReviewAction(toolName: "createFile", relativePath: "empty.txt", proposedContent: empty))
        XCTAssertThrowsError(try NativeChatToolReviewAction(toolName: "createFile", relativePath: "empty.txt"))
        XCTAssertThrowsError(try NativeChatToolReviewAction(toolName: "createDirectory", relativePath: "empty", proposedContent: empty))
    }

    func testMutationActionShapeAndTargetsAreValidated() throws {
        let contents = try NativeChatToolContentFingerprint(observedUTF8: "old")
        let identity = Data(repeating: 1, count: 32)
        for path in ["/absolute", "../escape", "a/../b", "a//b", "a\\b", ".", "a\u{202E}b"] {
            XCTAssertThrowsError(try NativeChatToolReviewAction(toolName: "replaceFile", relativePath: path,
                sourceIdentitySHA256: identity, oldContent: contents, proposedContent: contents))
        }
        XCTAssertNoThrow(try NativeChatToolReviewAction(toolName: "movePath", relativePath: "old.txt", destination: "new.txt",
            sourceIdentitySHA256: identity, oldContent: contents))
        XCTAssertThrowsError(try NativeChatToolReviewAction(toolName: "movePath", relativePath: "old.txt", destination: "old.txt",
            sourceIdentitySHA256: identity, oldContent: contents))
        XCTAssertThrowsError(try NativeChatToolReviewAction(toolName: "editFile", relativePath: "a.txt", proposedContent: contents))
        XCTAssertThrowsError(try NativeChatToolReviewAction(toolName: "readFile", relativePath: "a.txt"))
        XCTAssertThrowsError(try NativeChatToolReviewAction(toolName: "runCommand", relativePath: ".", command: contents, timeoutSeconds: 121))
    }

    func testExactDecisionIsOneWayAndDoesNotAssertExecution() throws {
        let pending = try record().recording(review: review())
        let accepted = try pending.resolvingReview(id: reviewID, disposition: .acceptedForThisAttempt, atMilliseconds: 12)
        XCTAssertNil(accepted.outcome)
        XCTAssertEqual(accepted.delivery, .pending)
        XCTAssertEqual(try pending.review?.descriptorSHA256(), try accepted.review?.descriptorSHA256())
        XCTAssertEqual(try accepted.resolvingReview(id: reviewID, disposition: .acceptedForThisAttempt, atMilliseconds: 12), accepted)
        XCTAssertThrowsError(try accepted.resolvingReview(id: reviewID, disposition: .declined, atMilliseconds: 12))
        XCTAssertThrowsError(try accepted.resolvingReview(id: reviewID, disposition: .acceptedForThisAttempt, atMilliseconds: 13))
        XCTAssertThrowsError(try pending.resolvingReview(id: UUID(), disposition: .acceptedForThisAttempt, atMilliseconds: 12))
        XCTAssertThrowsError(try pending.resolvingReview(id: reviewID, disposition: .acceptedForThisAttempt, atMilliseconds: 600_012))
        let outcome = try NativeChatToolOutcome(status: .unknown, observedAtMilliseconds: 14)
        let observed = try accepted.recording(outcome: outcome).resolving(delivery: .uncertain)
        XCTAssertEqual(observed.review, accepted.review)
        XCTAssertEqual(observed.outcome, outcome)
    }

    func testChangedIdentityContentTargetModeAndForeignAttachmentRefuse() throws {
        let original = try review()
        let pending = try record().recording(review: original)
        for key in ["id", "executionID", "callID", "preparedAtMilliseconds", "approvalMode"] {
            var json = try object(original)
            switch key {
            case "id": json[key] = UUID().uuidString
            case "preparedAtMilliseconds": json[key] = 12
            case "approvalMode": json[key] = "approveForMe"
            default: json[key] = "other"
            }
            let changed = try decodeReview(json)
            XCTAssertThrowsError(try changed.validateSuccessor(of: original))
            XCTAssertThrowsError(try pending.recording(review: changed))
        }
        for key in ["threadID", "paneID", "libraryIncarnation", "profileID", "sessionEpoch", "projectGrantID"] {
            var json = try object(original)
            var binding = try XCTUnwrap(json["binding"] as? [String: Any]); binding[key] = UUID().uuidString
            json["binding"] = binding
            XCTAssertThrowsError(try decodeReview(json).validateSuccessor(of: original))
        }
        for key in ["relativePath", "command"] {
            var json = try object(original)
            var action = try XCTUnwrap(json["action"] as? [String: Any])
            if key == "relativePath" { action[key] = "subdir" }
            else { action[key] = try object(NativeChatToolContentFingerprint(observedUTF8: "false")) }
            json["action"] = action
            XCTAssertThrowsError(try decodeReview(json).validateSuccessor(of: original))
        }
        XCTAssertThrowsError(try record().recording(review: review(callID: "other")))
        XCTAssertThrowsError(try pending.validateSuccessor(of: pending.resolvingReview(id: reviewID, disposition: .declined, atMilliseconds: 12)))
        XCTAssertThrowsError(try record().validateSuccessor(of: pending))
    }

    func testCanonicallyEquivalentTargetReplacementRefuses() throws {
        let first = try review(action: .init(toolName: "createDirectory", relativePath: "é"))
        let second = try review(action: .init(toolName: "createDirectory", relativePath: "e\u{301}"))
        XCTAssertNotEqual(first, second)
        XCTAssertNotEqual(try first.descriptorSHA256(), try second.descriptorSHA256())
        XCTAssertThrowsError(try second.validateSuccessor(of: first))
    }

    func testSameReviewUUIDCannotBelongToTwoCalls() throws {
        let first = try record().recording(review: review())
        let second = try NativeChatToolRecord(executionID: "execution", callID: "other", sequence: 2,
            toolName: "runCommand", relativePath: ".", requestedAtMilliseconds: 10).recording(review: review(callID: "other"))
        XCTAssertThrowsError(try NativeChatToolHistory(records: [first, second]))
    }

    func testNodeFullAccessStillRequiresExplicitRuntimeReasonAndBoundedTimeout() throws {
        let node = try NativeChatToolNodeReview(manifestSHA256: Data(repeating: 1, count: 32),
            entrySHA256: Data(repeating: 2, count: 32), effectiveArguments: .init(observedUTF8: "[\"node\",\"script.cjs\"]"))
        let action = try NativeChatToolReviewAction(toolName: "runCommand", relativePath: ".",
            command: .init(observedUTF8: "/opt/homebrew/bin/node script.cjs"), timeoutSeconds: 115, nodeRuntime: node)
        XCTAssertNoThrow(try review(action: action, mode: "fullAccessV2", reason: .directNodeRuntime))
        XCTAssertThrowsError(try review(action: action, mode: "fullAccessV2"))
        XCTAssertThrowsError(try review(mode: "fullAccessV2"))
        XCTAssertThrowsError(try NativeChatToolReviewAction(toolName: "runCommand", relativePath: ".",
            command: .init(observedUTF8: "/opt/homebrew/bin/node script.cjs"), timeoutSeconds: 116, nodeRuntime: node))
    }

    func testTerminalAndRestartClassificationPreservesAcceptedAndUnknownOutcome() throws {
        let pending = try record().recording(review: review())
        for status in [NativeChatExecutionStatus.cancelled, .error, .interrupted] {
            let source = try thread(record: pending)
            let running = try XCTUnwrap(source.executions.first)
            let terminal = try running.transitioning(status: status, completedAtMilliseconds: 15,
                failureCode: status == .interrupted ? .appRestart : status == .error ? .providerFailure : nil)
            let ended = try source.terminalizingExecution(expectedRunning: running, terminalExecution: terminal, updatedAt: date(15))
            let saved = try XCTUnwrap(ended.toolHistory?.records.first)
            XCTAssertEqual(saved.review?.disposition, status == .cancelled ? .cancelled : .interrupted)
            XCTAssertNil(saved.outcome)
            XCTAssertEqual(saved.delivery, .pending)
            XCTAssertEqual(try JSONDecoder().decode(NativeChatThreadRecord.self, from: encoded(ended)), ended)
            XCTAssertThrowsError(try ended.recordingTool(pending, updatedAt: date(16)))
        }
        let accepted = try pending.resolvingReview(id: reviewID, disposition: .acceptedForThisAttempt, atMilliseconds: 12)
        let source = try thread(record: accepted)
        let running = source.executions[0]
        let terminal = try running.transitioning(status: .interrupted, completedAtMilliseconds: 15, failureCode: .appRestart)
        let ended = try source.terminalizingExecution(expectedRunning: running, terminalExecution: terminal, updatedAt: date(15))
        XCTAssertEqual(ended.toolHistory?.records.first?.review, accepted.review)
        XCTAssertNil(ended.toolHistory?.records.first?.outcome)
    }

    func testForeignThreadProfileAndReviewOnInitialIntentRefuse() throws {
        let pending = try record().recording(review: review())
        XCTAssertThrowsError(try thread(record: pending, id: UUID()))
        let source = try thread(record: nil)
        XCTAssertThrowsError(try source.recordingTool(pending, updatedAt: date(12)))
    }

    private func review(action: NativeChatToolReviewAction? = nil, mode: String = "askForApproval",
                        reason: NativeChatToolReviewReason = .approvalMode, callID: String = "call",
                        libraryIdentity: NativeChatToolReviewLibraryIdentity? = nil) throws -> NativeChatToolReview {
        let binding = try NativeChatToolReviewBinding(profileID: owner,
            libraryIdentity: libraryIdentity ?? .archive(incarnation: incarnation), threadID: threadID,
            paneID: paneID, selectionGeneration: 1, windowID: windowID, projectGrantID: projectID, projectGrantRevision: 1,
            rootIdentitySHA256: Data(repeating: 1, count: 32), hostGrantID: "host-grant", sessionEpoch: sessionEpoch)
        return try NativeChatToolReview(id: reviewID, executionID: "execution", callID: callID, binding: binding,
            action: action ?? NativeChatToolReviewAction(toolName: "runCommand", relativePath: ".",
                command: .init(observedUTF8: "true"), timeoutSeconds: 30),
            approvalMode: mode, reason: reason, preparedAtMilliseconds: 11, expiresAtMilliseconds: 600_011)
    }

    private func record() throws -> NativeChatToolRecord {
        try .init(executionID: "execution", callID: "call", sequence: 1, toolName: "runCommand", relativePath: ".", requestedAtMilliseconds: 10)
    }

    private func thread(record: NativeChatToolRecord?, id: UUID? = nil) throws -> NativeChatThreadRecord {
        let user = try NativeChatMessageRecord(role: .user, content: "fixture", createdAt: date(1))
        let run = try NativeChatExecutionRecord(executionID: "execution", userMessageID: user.id, startedAtMilliseconds: 5,
            providerKind: "fixture", providerID: "fixture", modelID: "fixture", status: .running)
        return try .init(id: id ?? threadID, revision: 1, title: "Fixture", titleIsUserDefined: true,
            createdAtMilliseconds: 0, updatedAtMilliseconds: 12, messages: [user], executions: [run],
            toolHistory: record.map { try NativeChatToolHistory(records: [$0]) })
    }

    private func date(_ milliseconds: Int64) -> Date { Date(timeIntervalSince1970: Double(milliseconds) / 1_000) }
    private func encoded<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
    private func object<T: Encodable>(_ value: T) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: encoded(value)) as? [String: Any])
    }
    private func decodeReview(_ object: [String: Any]) throws -> NativeChatToolReview {
        try JSONDecoder().decode(NativeChatToolReview.self, from: JSONSerialization.data(withJSONObject: object))
    }
}
