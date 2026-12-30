import AppKit
import CryptoKit
import Foundation
import WebKit
import XCTest
@testable import FusionMac

/// Wire/DTO acceptance only: supervisor ready admission and retained callback
/// ownership require separate process-transport tests.
@MainActor
final class NativeBrowserWireProtocolTests: XCTestCase {
    private let grantID = "12345678-1234-1234-1234-123456789abc"
    private let callID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
    private let documentID = "11111111-2222-3333-4444-555555555555"
    private let origin = "https://example.com"
    private let sessionKey = Data(repeating: 7, count: 32)
    private var sessionID: String { NativeRuntimeWireCodec.base64URL(Data(repeating: 8, count: 32)) }

    func testBrowser300TypingAcceptsOnlyExplicitReplaceOrAppendModes() throws {
        for mode in ["replace", "append"] {
            let json = try JSONSerialization.data(withJSONObject: ["documentId": documentID,
                "ref": "br_" + documentID, "text": "hello", "mode": mode])
            let arguments = try JSONDecoder().decode(NativeBrowserToolArguments.self, from: json)
            XCTAssertNoThrow(try arguments.validate(tool: "browser_type"))
            XCTAssertThrowsError(try arguments.validate(tool: "browser_fill"))
        }
        let invalid = try JSONSerialization.data(withJSONObject: ["documentId": documentID,
            "ref": "br_" + documentID, "text": "hello", "mode": "guess"])
        XCTAssertThrowsError(try JSONDecoder().decode(NativeBrowserToolArguments.self, from: invalid).validate(tool: "browser_type"))
    }

    func testBrowser287RegistryContainsAllSeventeenGovernedNames() {
        let governed: Set<String> = ["browser_click", "browser_drag", "browser_fill_form", "browser_find", "browser_handle_dialog", "browser_hover", "browser_mouse_wheel", "browser_navigate", "browser_navigate_back", "browser_press_key", "browser_resize", "browser_select_option", "browser_snapshot", "browser_tabs", "browser_take_screenshot", "browser_type", "browser_wait_for", "browser_upload"]
        XCTAssertTrue(governed.isSubset(of: Set(NativeBrowserToolLimits.names)))
        XCTAssertEqual(NativeBrowserToolLimits.maximumCalls, 48)
    }

    func testBrowser287NewToolArgumentsAreBoundedAndDisjoint() throws {
        let ref = "br_" + documentID
        XCTAssertNoThrow(try NativeBrowserToolArguments(documentId: documentID, ref: ref, text: "hello", submit: false).validate(tool: "browser_type"))
        XCTAssertNoThrow(try NativeBrowserToolArguments(documentId: documentID, fields: [.init(ref: ref, text: "hello")]).validate(tool: "browser_fill_form"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: documentID, fields: [.init(ref: ref, text: "a"), .init(ref: ref, text: "b")]).validate(tool: "browser_fill_form"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: documentID, ref: ref, key: "Command+Q").validate(tool: "browser_press_key"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: documentID, width: 0, height: 500).validate(tool: "browser_resize"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: documentID, ref: ref).validate(tool: "browser_take_screenshot"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: documentID, url: "file:///tmp/no", action: "new").validate(tool: "browser_tabs"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: documentID, action: "select").validate(tool: "browser_tabs"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: documentID, text: "yes", dialogId: documentID).validate(tool: "browser_handle_dialog"))
    }

    func testExactBrowserCapabilityIsAdditiveAndOlderTextHandshakeRemainsAllowed() throws {
        let old = try ready(browser: nil)
        XCTAssertTrue(try XCTUnwrap(old.capabilities).isAllowed)
        XCTAssertNil(old.capabilities?.browserTools)
        let current = try ready(browser: browserCapability)
        XCTAssertTrue(try XCTUnwrap(current.capabilities).isAllowed)
        XCTAssertTrue(try XCTUnwrap(current.capabilities?.browserTools).isAllowed)
        let request = try NativeRuntimeGenerateRequest(prompt: "Text only", provider: .developerDefault)
        let payload = try object(NativeRuntimeWireCodec.generate(request))
        XCTAssertNil(payload["browser"])
        XCTAssertNil(payload["workspace"])
        XCTAssertEqual(payload["timeoutMs"] as? Int, 120_000)
        XCTAssertNoThrow(try NativeRuntimeWireCodec.preflight(request))
    }

    func testBrowserCapabilityRejectsVersionToolAndBudgetMismatch() throws {
        let changes: [[String: Any]] = [
            ["version": 2], ["maximumResultUTF8Bytes": 65_535],
            ["maximumResultUTF8BytesPerTurn": 524_289], ["maximumCallsPerTurn": 13],
            ["toolNames": ["browser_snapshot"]],
            ["toolNames": ["browser_click", "browser_snapshot"]],
            ["toolNames": ["browser_snapshot", "browser_snapshot"]],
            ["toolNames": ["browser_snapshot", "browser_click", "runCommand"]],
        ]
        for change in changes {
            var capability = browserCapability
            capability.merge(change) { _, new in new }
            let decoded = try ready(browser: capability)
            XCTAssertFalse(try XCTUnwrap(decoded.capabilities).isAllowed, "Accepted \(change)")
            XCTAssertFalse(try XCTUnwrap(decoded.capabilities?.browserTools).isAllowed)
        }
    }

    func testBrowserCapabilityRejectsNullMissingUnknownAndWrongTypedFields() throws {
        XCTAssertThrowsError(try ready(browser: NSNull()))
        for key in browserCapability.keys {
            var missing = browserCapability
            missing.removeValue(forKey: key)
            XCTAssertThrowsError(try ready(browser: missing), "Accepted missing \(key)")
        }
        let malformed: [[String: Any]] = [
            ["filesystem": true], ["version": "1"], ["maximumCallsPerTurn": NSNull()],
        ]
        for change in malformed {
            var capability = browserCapability
            capability.merge(change) { _, new in new }
            XCTAssertThrowsError(try ready(browser: capability), "Accepted \(change)")
        }
    }

    func testAuthenticatedBrowserSnapshotAndClickDecodeOnlyTheirOwnArguments() throws {
        let configuration = try config()
        let snapshotEnvelope = try decode(callPayload())
        XCTAssertNil(snapshotEnvelope.arguments)
        let snapshot = try validatedCall(snapshotEnvelope, configuration: configuration)
        XCTAssertEqual(snapshot.toolName, "browser_snapshot")
        XCTAssertEqual(snapshot.arguments, NativeBrowserToolArguments())
        let arguments = ["documentId": documentID, "ref": "br_\(documentID)"]
        let clickEnvelope = try decode(callPayload(tool: "browser_click", arguments: arguments))
        XCTAssertNil(clickEnvelope.arguments)
        let click = try validatedCall(clickEnvelope, configuration: configuration)
        XCTAssertEqual(click.arguments.documentId, documentID)
        XCTAssertEqual(click.arguments.ref, "br_\(documentID)")
    }

    func testBrowserCallDecodeAndValidationRejectForeignIDsMissingKeysAndArgumentConfusion() throws {
        let configuration = try config()
        let changes: [[String: Any]] = [
            ["callId": callID.uppercased()], ["callId": "provider-call-1"],
            ["grantId": grantID.uppercased()], ["grantId": callID],
            ["toolName": "readFile"], ["unexpected": true],
            ["arguments": ["path": "README.md"]],
            ["arguments": ["documentId": NSNull()]],
            ["arguments": ["documentId": documentID, "ref": "br_\(documentID)"]],
            ["arguments": NSNull()], ["callId": NSNull()],
        ]
        for change in changes {
            var payload = callPayload()
            payload.merge(change) { _, new in new }
            XCTAssertThrowsError(try validatedCall(decode(payload), configuration: configuration), "Accepted \(change)")
        }
        for key in ["requestId", "callId", "grantId", "toolName", "arguments"] {
            var payload = callPayload()
            payload.removeValue(forKey: key)
            XCTAssertThrowsError(try decode(payload), "Accepted missing \(key)")
        }
        let badArguments: [[String: Any]] = [
            [:], ["documentId": documentID], ["documentId": documentID, "ref": documentID],
            ["documentId": callID.uppercased(), "ref": "br_\(documentID)"],
            ["documentId": documentID, "ref": "br_\(callID.uppercased())"],
            ["documentId": documentID, "ref": "br_\(documentID)", "script": "alert(1)"],
        ]
        for arguments in badArguments {
            XCTAssertThrowsError(try validatedCall(decode(callPayload(tool: "browser_click", arguments: arguments)), configuration: configuration))
        }
        XCTAssertThrowsError(try validatedCall(decode(callPayload(tool: "browser_click", arguments: [
            "documentId": documentID, "ref": "br_\(documentID)",
        ])), configuration: config(tools: ["browser_snapshot"])))
    }

    func testAuthenticatedBrowserEventRejectsTamperingForeignSessionAndReplay() throws {
        let frame = try signed(callPayload())
        XCTAssertThrowsError(try NativeRuntimeWireCodec.decodeAuthenticatedResponse(frame,
            sessionKey: Data(repeating: 9, count: 32), expectedSessionID: sessionID, expectedSequence: 1))
        XCTAssertThrowsError(try NativeRuntimeWireCodec.decodeAuthenticatedResponse(frame,
            sessionKey: sessionKey, expectedSessionID: NativeRuntimeWireCodec.base64URL(Data(repeating: 9, count: 32)), expectedSequence: 1))
        XCTAssertThrowsError(try NativeRuntimeWireCodec.decodeAuthenticatedResponse(frame,
            sessionKey: sessionKey, expectedSessionID: sessionID, expectedSequence: 2))
    }

    func testRealBindingEncodesIndependentBrowserAndWorkspaceConfigurations() async throws {
        let session = try await loadedSession()
        defer { session.tearDown() }
        let binding = try NativeBrowserRunBinding(session: session)
        defer { binding.cancel() }
        for withWorkspace in [false, true] {
            let workspace = withWorkspace ? try NativeWorkspaceConfiguration(grantID: callID, tools: ["readFile"]) : nil
            let request = try NativeRuntimeGenerateRequest(prompt: "Inspect this page", provider: .developerDefault,
                workspace: workspace, browserBinding: binding)
            let payload = try object(NativeRuntimeWireCodec.generate(request))
            let browser = try XCTUnwrap(payload["browser"] as? [String: Any])
            XCTAssertEqual(Set(browser.keys), ["version", "grantId", "origin", "tools"])
            XCTAssertEqual(browser["version"] as? Int, 1)
            XCTAssertEqual(browser["grantId"] as? String, binding.configuration.grantId)
            XCTAssertEqual(browser["origin"] as? String, origin)
            XCTAssertEqual(browser["tools"] as? [String], [
                "browser_snapshot", "browser_click", "browser_fill", "browser_select_option", "browser_navigate",
                "browser_scroll", "browser_navigate_back", "browser_navigate_forward", "browser_reload", "browser_wait", "browser_drag", "browser_fill_form", "browser_find", "browser_handle_dialog", "browser_hover", "browser_mouse_wheel", "browser_press_key", "browser_resize", "browser_tabs", "browser_take_screenshot", "browser_type", "browser_wait_for", "browser_upload",
            ])
            XCTAssertEqual(payload["timeoutMs"] as? Int, 600_000)
            XCTAssertNil(payload["browserBinding"])
            if withWorkspace {
                XCTAssertEqual((payload["workspace"] as? [String: Any])?["grantId"] as? String, callID)
                XCTAssertNotEqual(binding.configuration.grantId, callID)
            } else { XCTAssertNil(payload["workspace"]) }
            XCTAssertNoThrow(try NativeRuntimeWireCodec.preflight(request))
        }
        let oversized = try NativeRuntimeGenerateRequest(prompt: String(repeating: "🪐", count: 16_000),
            provider: .developerDefault, browserBinding: binding)
        XCTAssertThrowsError(try NativeRuntimeWireCodec.preflight(oversized)) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .frameTooLarge)
        }
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Too long", provider: .developerDefault,
            timeout: .seconds(601), browserBinding: binding))
    }

    func testRealBrowserBindingRejectsFileAssistanceAndKeepsSubscriptionsOffLocalWire() async throws {
        let session = try await loadedSession()
        defer { session.tearDown() }
        let binding = try NativeBrowserRunBinding(session: session)
        defer { binding.cancel() }
        let file = try NativeRuntimeFileAssistance(contextID: callID, mode: .create)
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Mixed", provider: .developerDefault,
            fileAssistance: file, browserBinding: binding))
        for kind in [NativeLocalProviderKind.codex, .claude] {
            let provider = NativeLocalModelProvider(kind: kind, providerId: kind.rawValue, modelId: "fixture-model", baseUrl: "")
            let connectionID = UUID().uuidString
            let text = try NativeRuntimeGenerateRequest(prompt: "Text", provider: provider, subscriptionConnectionID: connectionID)
            XCTAssertNoThrow(try NativeRuntimeWireCodec.preflight(text))
            XCTAssertThrowsError(try NativeRuntimeWireCodec.generate(text))
            let browser = try NativeRuntimeGenerateRequest(prompt: "Browser", provider: provider,
                subscriptionConnectionID: connectionID, browserBinding: binding)
            XCTAssertNoThrow(try NativeRuntimeWireCodec.preflight(browser))
            XCTAssertThrowsError(try NativeRuntimeWireCodec.generate(browser))
            XCTAssertTrue(browser.browserBinding === binding)
        }
    }

    func testActualSnapshotResultSerializesDistinctEnvelopeWithoutNativePermit() async throws {
        let session = try await loadedSession()
        defer { session.tearDown() }
        let binding = try NativeBrowserRunBinding(session: session)
        defer { binding.cancel() }
        let call = NativeBrowserToolCall(callID: callID, grantID: binding.configuration.grantId,
            toolName: "browser_snapshot", arguments: NativeBrowserToolArguments())
        let result = try await binding.execute(call)
        XCTAssertTrue(result.success)
        XCTAssertTrue(result.permit.authorize())
        let payload = try object(NativeRuntimeWireCodec.browserToolResult(requestID: "request_1", call: call, result: result))
        XCTAssertEqual(Set(payload.keys), ["type", "requestId", "callId", "grantId", "success", "output"])
        XCTAssertEqual(payload["type"] as? String, "browser-tool-result")
        XCTAssertEqual(payload["callId"] as? String, callID)
        XCTAssertEqual(payload["grantId"] as? String, binding.configuration.grantId)
        let output = try XCTUnwrap(payload["output"] as? String)
        let snapshot = try JSONDecoder().decode(NativeBrowserDOMSnapshot.self, from: Data(output.utf8))
        XCTAssertEqual(snapshot.documentID, session.browserAuthority.documentID?.uuidString.lowercased())
        XCTAssertEqual(snapshot.origin, origin)
        XCTAssertLessThanOrEqual(output.utf8.count, 65_536)
        binding.cancel()
        XCTAssertFalse(result.permit.authorize())
    }

    func testActualScrollResultIsOnlyASubmissionReceiptAndRequiresFreshInspection() async throws {
        let session = try await loadedSession()
        defer { session.tearDown() }
        let binding = try NativeBrowserRunBinding(session: session)
        defer { binding.cancel() }
        let snapshotCall = NativeBrowserToolCall(
            callID: callID,
            grantID: binding.configuration.grantId,
            toolName: "browser_snapshot",
            arguments: NativeBrowserToolArguments()
        )
        let snapshotResult = try await binding.execute(snapshotCall)
        let snapshot = try JSONDecoder().decode(
            NativeBrowserDOMSnapshot.self,
            from: Data(snapshotResult.output.utf8)
        )
        let scrollCall = NativeBrowserToolCall(
            callID: "bbbbbbbb-cccc-dddd-eeee-ffffffffffff",
            grantID: binding.configuration.grantId,
            toolName: "browser_scroll",
            arguments: NativeBrowserToolArguments(
                documentId: snapshot.documentID,
                deltaX: 1,
                deltaY: 0
            )
        )

        let scrollResult = try await binding.execute(scrollCall)

        XCTAssertTrue(scrollResult.success)
        XCTAssertTrue(scrollResult.permit.authorize())
        let receipt = try object(Data(scrollResult.output.utf8))
        XCTAssertEqual(Set(receipt.keys), ["status", "documentId", "inspectAgain"])
        XCTAssertEqual(receipt["status"] as? String, "submitted")
        XCTAssertEqual(receipt["documentId"] as? String, snapshot.documentID)
        XCTAssertEqual(receipt["inspectAgain"] as? Bool, true)
        XCTAssertNil(receipt["text"])
        XCTAssertNil(receipt["url"])
    }

    private var browserCapability: [String: Any] {
        ["version": 1, "toolNames": [
            "browser_snapshot", "browser_click", "browser_fill", "browser_select_option", "browser_navigate",
            "browser_scroll", "browser_navigate_back", "browser_navigate_forward", "browser_reload", "browser_wait", "browser_drag", "browser_fill_form", "browser_find", "browser_handle_dialog", "browser_hover", "browser_mouse_wheel", "browser_press_key", "browser_resize", "browser_tabs", "browser_take_screenshot", "browser_type", "browser_wait_for", "browser_upload",
        ], "maximumResultUTF8Bytes": 65_536,
         "maximumResultUTF8BytesPerTurn": 524_288, "maximumCallsPerTurn": 48]
    }

    func testFillAndNavigationArgumentsHaveDisjointBoundedContracts() throws {
        let id = "11111111-2222-3333-4444-555555555555"
        let ref = "br_aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let optionRef = "bo_aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        XCTAssertNoThrow(try NativeBrowserToolArguments(documentId: id, ref: ref, text: "line1\n雪🙂").validate(tool: "browser_fill"))
        XCTAssertNoThrow(try NativeBrowserToolArguments(documentId: id, ref: ref, text: "").validate(tool: "browser_fill"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: id, ref: ref, text: String(repeating: "é", count: 4097)).validate(tool: "browser_fill"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: id, ref: ref, text: "a\0b").validate(tool: "browser_fill"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: id, ref: ref, text: "x").validate(tool: "browser_click"))
        XCTAssertNoThrow(try NativeBrowserToolArguments(documentId: id, ref: ref, optionRef: optionRef).validate(tool: "browser_select_option"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: id, ref: ref, optionRef: "bo_not-a-uuid").validate(tool: "browser_select_option"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: id, ref: ref, optionRef: ref).validate(tool: "browser_select_option"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: id, ref: ref, text: "wrong", optionRef: optionRef).validate(tool: "browser_select_option"))
        for url in ["https://example.com/next?q=one", "http://127.0.0.1:8000/form"] {
            XCTAssertNoThrow(try NativeBrowserToolArguments(documentId: id, url: url).validate(tool: "browser_navigate"))
        }
        for url in ["example.com", "https://user:pass@example.com", "javascript:alert(1)", "https://example.com/a b", "https://example.com/\n", "file:///tmp/a"] {
            XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: id, url: url).validate(tool: "browser_navigate"), url)
        }
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: id, ref: ref, url: "https://example.com").validate(tool: "browser_navigate"))
    }

    func testScrollAndBackArgumentsAreDisjointBoundedIntegerContracts() throws {
        let id = "11111111-2222-3333-4444-555555555555"
        for (deltaX, deltaY) in [(0, 4000), (0, -4000), (4000, 0), (-4000, 0)] {
            XCTAssertNoThrow(try NativeBrowserToolArguments(
                documentId: id,
                deltaX: deltaX,
                deltaY: deltaY
            ).validate(tool: "browser_scroll"))
        }
        for (deltaX, deltaY) in [(0, 0), (4001, 0), (-4001, 0), (0, 4001), (0, -4001)] {
            XCTAssertThrowsError(try NativeBrowserToolArguments(
                documentId: id,
                deltaX: deltaX,
                deltaY: deltaY
            ).validate(tool: "browser_scroll"))
        }
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: id, deltaX: 1).validate(tool: "browser_scroll"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: id, deltaY: 1).validate(tool: "browser_scroll"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(
            documentId: id,
            ref: "br_aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
            deltaX: 1,
            deltaY: 0
        ).validate(tool: "browser_scroll"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(
            documentId: id,
            url: "https://example.com",
            deltaX: 1,
            deltaY: 0
        ).validate(tool: "browser_scroll"))
        XCTAssertNoThrow(try NativeBrowserToolArguments(documentId: id).validate(tool: "browser_navigate_back"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: id, deltaX: 0, deltaY: 1).validate(tool: "browser_navigate_back"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: id, url: "https://example.com").validate(tool: "browser_navigate_back"))
        XCTAssertNoThrow(try NativeBrowserToolArguments(documentId: id).validate(tool: "browser_navigate_forward"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(
            documentId: id,
            ref: "br_aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        ).validate(tool: "browser_navigate_forward"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: id, url: "https://example.com").validate(tool: "browser_navigate_forward"))
        XCTAssertNoThrow(try NativeBrowserToolArguments(documentId: id).validate(tool: "browser_reload"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(
            documentId: id,
            ref: "br_aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        ).validate(tool: "browser_reload"))
        XCTAssertThrowsError(try NativeBrowserToolArguments(documentId: id, url: "https://example.com").validate(tool: "browser_reload"))
        XCTAssertNoThrow(try NativeBrowserToolArguments(
            documentId: id, text: "Build complete", timeoutMs: 250
        ).validate(tool: "browser_wait"))
        XCTAssertNoThrow(try NativeBrowserToolArguments(
            documentId: id, text: String(repeating: "é", count: 128), timeoutMs: 30_000
        ).validate(tool: "browser_wait"))
        for arguments in [
            NativeBrowserToolArguments(documentId: id, text: "", timeoutMs: 1_000),
            NativeBrowserToolArguments(documentId: id, text: String(repeating: "x", count: 257), timeoutMs: 1_000),
            NativeBrowserToolArguments(documentId: id, text: "ready\0now", timeoutMs: 1_000),
            NativeBrowserToolArguments(documentId: id, text: "ready", timeoutMs: 249),
            NativeBrowserToolArguments(documentId: id, text: "ready", timeoutMs: 30_001),
            NativeBrowserToolArguments(documentId: id, ref: "br_aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", text: "ready", timeoutMs: 1_000),
            NativeBrowserToolArguments(documentId: id, text: "ready", url: "https://example.com", timeoutMs: 1_000),
        ] {
            XCTAssertThrowsError(try arguments.validate(tool: "browser_wait"))
        }

        let fractional = callPayload(tool: "browser_scroll", arguments: [
            "documentId": id, "deltaX": 0.5, "deltaY": 1,
        ])
        XCTAssertThrowsError(try decode(fractional))
    }

    private func ready(browser: Any?) throws -> NativeRuntimeOutputEnvelope {
        var capabilities: [String: Any] = [
            "generate": true, "cancel": true, "tools": true, "filesystem": false,
            "toolNames": ["proposeNativeFile"],
            "fileProposals": ["version": 1, "modes": ["create", "replace"], "maximumTextUTF8Bytes": 16_384, "maximumProposalsPerTurn": 1],
            "workspaceTools": ["version": 6, "maximumFileUTF8Bytes": 262_144, "maximumFragmentUTF8Bytes": 16_384,
                "maximumReadContextUTF8BytesPerTurn": 1_048_576, "maximumResultUTF8BytesPerTurn": 8_388_608, "maximumFrameBytes": 4_194_304,
                "approvalToolNames": ["createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath", "runCommand"],
                "toolNames": ["listDirectory", "readFile", "readFileRange", "searchFiles", "createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath", "runCommand"],
                "maximumResultUTF8Bytes": 2_097_152, "maximumCallsPerTurn": 96, "maximumApprovalWaitMs": 600_000, "maximumExecutionWaitMs": 605_000],
        ]
        if let browser { capabilities["browserTools"] = browser }
        return try decode(["type": "ready", "requestId": "auth_1", "sessionId": sessionID, "capabilities": capabilities])
    }

    private func callPayload(tool: String = "browser_snapshot", arguments: [String: Any] = [:]) -> [String: Any] {
        ["type": "browser-tool-call", "requestId": "request_1", "callId": callID, "grantId": grantID,
         "toolName": tool, "arguments": arguments]
    }

    private func config(tools: [String] = [
        "browser_snapshot", "browser_click", "browser_fill", "browser_select_option", "browser_navigate",
        "browser_scroll", "browser_navigate_back", "browser_navigate_forward", "browser_reload", "browser_wait", "browser_drag", "browser_fill_form", "browser_find", "browser_handle_dialog", "browser_hover", "browser_mouse_wheel", "browser_press_key", "browser_resize", "browser_tabs", "browser_take_screenshot", "browser_type", "browser_wait_for", "browser_upload",
    ]) throws -> NativeBrowserConfiguration {
        try NativeBrowserConfiguration(grantID: grantID, origin: origin, tools: tools)
    }

    private func validatedCall(_ envelope: NativeRuntimeOutputEnvelope, configuration: NativeBrowserConfiguration) throws -> NativeBrowserToolCall {
        let call = NativeBrowserToolCall(callID: try XCTUnwrap(envelope.callID), grantID: try XCTUnwrap(envelope.grantID),
            toolName: try XCTUnwrap(envelope.toolName), arguments: try XCTUnwrap(envelope.browserArguments))
        try call.validate(configuration: configuration)
        return call
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func decode(_ payload: [String: Any]) throws -> NativeRuntimeOutputEnvelope {
        try NativeRuntimeWireCodec.decodeAuthenticatedResponse(signed(payload), sessionKey: sessionKey,
            expectedSessionID: sessionID, expectedSequence: 1)
    }

    private func signed(_ payload: [String: Any]) throws -> Data {
        let encoded = NativeRuntimeWireCodec.base64URL(try JSONSerialization.data(withJSONObject: payload))
        let input = Data("fusion.native-runtime|3|response|\(sessionID)|1|\(encoded)".utf8)
        let mac = NativeRuntimeWireCodec.base64URL(Data(HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: sessionKey))))
        return try JSONSerialization.data(withJSONObject: ["protocol": "fusion.native-runtime", "version": 3,
            "type": "response", "sessionId": sessionID, "sequence": 1, "payload": encoded, "mac": mac])
    }

    private func loadedSession() async throws -> LocalPreviewSession {
        let session = LocalPreviewSession(paneID: UUID())
        let page = URL(string: "https://example.com/wire-fixture")!
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        session.webView.loadHTMLString("<!doctype html><html><head><title>Wire fixture</title></head><body><main>Wire page</main><button>Inspect</button></body></html>", baseURL: page)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.webView.isLoading || session.webView.url != page || session.browserAuthority.documentID == nil {
            if ContinuousClock.now >= deadline {
                session.tearDown()
                XCTFail("WK wire fixture did not settle")
                throw NativeBrowserAuthority.Failure.unavailable
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        do { try session.allowBrowserAgentOnCurrentSite() }
        catch { session.tearDown(); throw error }
        return session
    }
}
