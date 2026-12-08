import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatToolHistoryCaptureTests: XCTestCase {
    @MainActor
    func testUnconfirmedBrowserEffectRemainsUnknownAndCannotClaimCompletion() throws {
        let authority = NativeBrowserAuthority()
        authority.documentSettled(at: URL(string: "http://127.0.0.1:28700/fixture")!)
        try authority.allowCurrentSite()
        let run = try authority.beginRun()
        defer { authority.cancel(run) }
        let permit = try authority.runPublicationPermit(for: run)
        let text = #"{"status":"dialogPending","message":"Completion is unconfirmed"}"#
        let call = NativeBrowserToolCall(callID: UUID().uuidString.lowercased(), grantID: run.grant.id.uuidString.lowercased(),
            toolName: "browser_click", arguments: .init())
        let result = NativeBrowserToolResult(success: false, output: text, permit: permit, outcomeStatus: .unknown)
        let outcome = try NativeBrowserChatHistoryCapture.validatedOutcome(call: call, result: result, observedAtMilliseconds: 10)
        XCTAssertEqual(outcome.status, .unknown)
        XCTAssertEqual(outcome.output?.excerpt, text)
        XCTAssertEqual(outcome.output?.sha256, Data(SHA256.hash(data: Data(text.utf8))))
        XCTAssertThrowsError(try NativeBrowserChatHistoryCapture.validatedOutcome(call: call,
            result: .init(success: false, output: text, permit: permit, outcomeStatus: .completed), observedAtMilliseconds: 10))
        XCTAssertThrowsError(try NativeBrowserChatHistoryCapture.validatedOutcome(call: call,
            result: .init(success: true, output: text, permit: permit, outcomeStatus: .unknown), observedAtMilliseconds: 10))
    }

    @MainActor
    func testDurableScreenshotOutcomeAcceptsOnlyMetadataForItsDocument() throws {
        let authority = NativeBrowserAuthority()
        authority.documentSettled(at: URL(string: "http://127.0.0.1:28700/fixture")!)
        try authority.allowCurrentSite()
        let run = try authority.beginRun()
        defer { authority.cancel(run) }
        let permit = try authority.runPublicationPermit(for: run)
        let document = try XCTUnwrap(authority.documentID).uuidString.lowercased()
        let call = NativeBrowserToolCall(callID: UUID().uuidString.lowercased(), grantID: run.grant.id.uuidString.lowercased(),
            toolName: "browser_take_screenshot", arguments: .init(documentId: document))
        let hash = String(repeating: "a", count: 64)
        let metadata: [String: Any] = ["mimeType": "image/jpeg", "documentId": document, "width": 240,
            "height": 160, "sha256": hash, "capturedAtMilliseconds": 7]
        func outcome(_ object: [String: Any]) throws -> NativeChatToolOutcome {
            let output = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
            return try NativeBrowserChatHistoryCapture.validatedOutcome(call: call,
                result: .init(success: true, output: output, permit: permit), observedAtMilliseconds: 10)
        }
        let saved = try outcome(metadata)
        let restored = try JSONDecoder().decode(NativeChatToolOutcome.self, from: JSONEncoder().encode(saved))
        let excerpt = try XCTUnwrap(restored.output?.excerpt)
        XCTAssertTrue(excerpt.contains(hash))
        XCTAssertFalse(excerpt.contains("base64"))
        var withPixels = metadata
        withPixels["base64"] = "/9j/2Q=="
        XCTAssertThrowsError(try outcome(withPixels))
        var foreign = metadata
        foreign["documentId"] = UUID().uuidString.lowercased()
        XCTAssertThrowsError(try outcome(foreign))
    }

    func testStorageFailureExplainsPossibleSideEffectsWithoutClaimingRollback() {
        let message = NativeChatToolHistoryCapture.storageFailure.localizedDescription
        XCTAssertTrue(message.contains("could not save tool history"))
        XCTAssertTrue(message.contains("may already have changed files or browser content"))
        XCTAssertFalse(message.contains("model server"))
    }

    func testCompletedCommandRequiresNativeExecutionAndExactReceipt() throws {
        let result = try commandResult(status: "completed", exitCode: 0)
        XCTAssertThrowsError(try capture(result, executed: false))
        let outcome = try capture(result)
        XCTAssertEqual(outcome.status, .completed)
        XCTAssertEqual(outcome.exitCode, 0)
        XCTAssertEqual(outcome.output?.excerpt, "fixture stdout")
        XCTAssertEqual(outcome.output?.sha256, Data(SHA256.hash(data: Data("fixture stdout".utf8))))
        XCTAssertEqual(outcome.detail, "Native fixture receipt")
    }

    func testNonzeroCancelledAndUnknownRemainDifferent() throws {
        XCTAssertEqual(try capture(commandResult(status: "completed", exitCode: 2)).status, .failed)
        XCTAssertEqual(try capture(commandResult(status: "cancelled", cancelled: true)).status, .cancelled)
        XCTAssertEqual(try capture(commandResult(status: "cleanupIncomplete", cleanup: true)).status, .unknown)
        XCTAssertEqual(try capture(commandResult(status: "supervisionFailed")).status, .unknown)
        XCTAssertThrowsError(try capture(commandResult(status: "cancelled", cancelled: false)))
    }

    func testSourceTruncationAndTimeoutAreNotSuccessEvenWithZeroExit() throws {
        let limited = try capture(commandResult(status: "outputLimit", exitCode: 0, truncated: true))
        XCTAssertEqual(limited.status, .failed)
        XCTAssertEqual(limited.output?.sourceTruncated, true)
        XCTAssertEqual(limited.output?.isTruncated, false)
        let timeout = try capture(commandResult(status: "timedOut", exitCode: 0, timedOut: true))
        XCTAssertEqual(timeout.status, .failed)
    }

    func testPreExecutionDenialIsNotCancellationAndNoProseCanFakeSuccess() throws {
        let denial = NativeWorkspaceToolResult(success: false, output: "Review was declined.")
        XCTAssertEqual(try capture(denial, executed: false).status, .denied)
        XCTAssertThrowsError(try capture(denial, executed: true))
        XCTAssertThrowsError(try capture(.init(success: true, output: "Command completed successfully")))
    }

    func testSuccessfulMutationNeedsNativeVerifiedReceipt() throws {
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(),
            grantID: UUID().uuidString.lowercased(), toolName: "createFile",
            arguments: .init(path: "fixture.txt", text: "hello"))
        XCTAssertThrowsError(try NativeChatToolHistoryCapture.validatedOutcome(call: call,
            result: .init(success: true, output: "Done"), commandExecuted: false, observedAtMilliseconds: 10))
    }

    private func capture(_ result: NativeWorkspaceToolResult, executed: Bool = true) throws -> NativeChatToolOutcome {
        try NativeChatToolHistoryCapture.validatedOutcome(call: .init(
            callID: UUID().uuidString.lowercased(), grantID: UUID().uuidString.lowercased(),
            toolName: "runCommand", arguments: .init(path: ".", command: "printf fixture", timeoutSeconds: 5)),
            result: result, commandExecuted: executed, observedAtMilliseconds: 10)
    }

    private func commandResult(status: String, exitCode: Int? = nil, cancelled: Bool = false,
                               cleanup: Bool = false, truncated: Bool = false,
                               timedOut: Bool = false) throws -> NativeWorkspaceToolResult {
        var value: [String: Any] = ["status": status, "output": "fixture stdout", "truncated": truncated,
            "timedOut": timedOut, "cancelled": cancelled, "launched": true, "cleanupIncomplete": cleanup,
            "workspaceChanged": false, "message": "Native fixture receipt"]
        if let exitCode { value["exitCode"] = exitCode }
        return .init(success: status == "completed" && exitCode == 0 && !truncated && !timedOut && !cancelled && !cleanup,
            output: String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self))
    }
}
