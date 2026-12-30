import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Synthetic pinned-protocol facts exercise transport admission only. They never
/// stand in for a native approval, disk mutation, vendor process or installed run.
final class NativeSubscriptionOutsideEditTransportTests: XCTestCase {
    func testCodexOutsideMutationFactsReachReservationWithoutEnablingFullAccess() throws {
        for (name, arguments) in mutations {
            let catalog = try catalog(outsideEdits: true)
            XCTAssertFalse(catalog.allowsOutsidePaths)
            let call = try reserveCodex(name: name, arguments: arguments, catalog: catalog)
            XCTAssertEqual(call.nativeToolName, name)
            XCTAssertEqual(try JSONDecoder().decode(NativeWorkspaceToolArguments.self, from: call.argumentsJSON).path,
                           arguments["path"] as? String)
        }
    }

    func testClaudeAllThreeOutsideMutationFactsReachReservation() throws {
        for (name, arguments) in mutations {
            let catalog = try catalog(outsideEdits: true)
            let scope = NativeSubscriptionVendorScope.claude(session: UUID())
            let message = try NativeSubscriptionOpaqueID("message")
            let use = try NativeSubscriptionOpaqueID("use")
            let bytes = try JSONSerialization.data(withJSONObject: arguments)
            var ledger = try NativeClaudeWorkspaceCallLedger(scope: scope, catalog: catalog)
            try ledger.recordStream(message: message, index: 0, toolUse: use, name: name, arguments: bytes)
            try ledger.recordMirror(message: message, toolUse: use, name: name, arguments: bytes)
            let callback = try JSONSerialization.data(withJSONObject: ["type": "control_request", "request_id": "control",
                "request": ["subtype": "mcp_message", "server_name": "fusion", "message": ["jsonrpc": "2.0", "id": 1,
                    "method": "tools/call", "params": ["name": name, "arguments": arguments,
                        "_meta": ["claudecode/toolUseId": "use", "progressToken": 1]]]]])
            let call = try NativeClaudeWorkspaceCall.decode(callback, scope: scope, messageID: message,
                toolUseID: use, expectedNativeToolName: name, catalog: catalog)
            try ledger.recordCallback(call)
            try ledger.recordMessageStopped(message)
            let reservation = try XCTUnwrap(ledger.reserveNext())
            XCTAssertEqual(try JSONDecoder().decode(NativeWorkspaceToolArguments.self, from: reservation.call.argumentsJSON),
                           try JSONDecoder().decode(NativeWorkspaceToolArguments.self, from: bytes))
            XCTAssertFalse(ledger.isSettled, "Reservation alone is not a native outcome")
        }
    }

    func testOutsideEditFlagDoesNotAdmitReadsCommandsOrUnadvertisedMutations() throws {
        let outside = try catalog(outsideEdits: true)
        for (name, arguments) in [("readFile", ["path": "/private/tmp/outside.txt"]),
                                  ("runCommand", ["path": "/private/tmp", "command": "pwd"])] {
            XCTAssertThrowsError(try reserveCodex(name: name, arguments: arguments, catalog: outside))
            let scope = NativeSubscriptionVendorScope.claude(session: UUID())
            var ledger = try NativeClaudeWorkspaceCallLedger(scope: scope, catalog: outside)
            XCTAssertThrowsError(try ledger.recordStream(message: .init("message"), index: 0, toolUse: .init("use"),
                name: name, arguments: JSONSerialization.data(withJSONObject: arguments)))
        }
        for (name, arguments) in mutations {
            XCTAssertThrowsError(try reserveCodex(name: name, arguments: arguments, catalog: catalog(outsideEdits: false)))
            XCTAssertThrowsError(try reserveCodex(name: name, arguments: arguments,
                catalog: catalog(outsideEdits: true, capability: .reads)))
        }
    }

    func testSchemasAdvertiseAbsoluteEditsAsProposalsAndKeepReadAndCommandScopeRelative() throws {
        let catalog = try catalog(outsideEdits: true)
        let codex = NativeCodexWorkspaceToolSpecifications.specifications(catalog: catalog)
        let claude = try NativeClaudeWorkspaceToolSpecifications.specifications(catalog: catalog)
        for specs in [codex, claude] {
            for name in NativeSubscriptionToolCatalog.mutationNames {
                let tool = try XCTUnwrap(specs.first { ($0["name"] as? String) == name || ($0["name"] as? String) == "fusion_" + name })
                let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
                let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
                let path = try XCTUnwrap(properties["path"] as? [String: Any])
                let description = try XCTUnwrap(path["description"] as? String)
                if name == "trashPath" {
                    XCTAssertFalse(description.contains("absolute"), name)
                } else {
                    XCTAssertTrue(description.contains("absolute"), name)
                    XCTAssertTrue(description.contains("native"), name)
                }
                XCTAssertFalse(description.contains("Full access"), name)
            }
            let read = try XCTUnwrap(specs.first { ($0["name"] as? String) == "readFile" || ($0["name"] as? String) == "fusion_readFile" })
            let schema = try XCTUnwrap(read["inputSchema"] as? [String: Any])
            let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
            XCTAssertFalse(String(describing: properties["path"]).contains("absolute"))
        }
        let envelope = try NativeCodexProtocol.Request.workspaceThread(model: "fixture-model", catalog: catalog).envelope(id: 1)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: envelope) as? [String: Any])
        let params = try XCTUnwrap(object["params"] as? [String: Any])
        XCTAssertEqual(params["sandbox"] as? String, "read-only")
        XCTAssertEqual(params["approvalPolicy"] as? String, "never")
        XCTAssertEqual(params["runtimeWorkspaceRoots"] as? [String], [])
        XCTAssertTrue(NativeCodexWorkspaceInstructions(catalog: catalog).developerPrefix.contains("absolute"))
    }

    func testFullAccessStillAdmitsOutsideReadsButNotAbsoluteCommandCWD() throws {
        let catalog = try NativeSubscriptionToolCatalog(configuration: .init(grantID: UUID().uuidString.lowercased(),
            tools: NativeWorkspaceToolLimits.toolNames, allowsOutsidePaths: true), capability: .reviewedCommands)
        XCTAssertNoThrow(try reserveCodex(name: "readFile", arguments: ["path": "/private/tmp/file"], catalog: catalog))
        XCTAssertThrowsError(try reserveCodex(name: "runCommand", arguments: ["path": "/private/tmp", "command": "pwd"], catalog: catalog))
    }

    func testNetworkRequestIsStrictAndParticipatesInClaudeFactIdentity() throws {
        let offline = Data(#"{"path":".","command":"pwd"}"#.utf8)
        let network = Data(#"{"path":".","command":"pwd","requestsNetwork":true}"#.utf8)
        let offlineKey = try NativeClaudeWorkspaceToolSpecifications.argumentKey(offline, tool: "runCommand")
        let networkKey = try NativeClaudeWorkspaceToolSpecifications.argumentKey(network, tool: "runCommand")
        XCTAssertNotEqual(offlineKey, networkKey)
        XCTAssertNoThrow(try reserveCodex(name: "runCommand", arguments: ["path": ".", "command": "pwd", "requestsNetwork": true], catalog: catalog(outsideEdits: true)))
        for token in ["false", "null", "1", "0", "\"true\""] {
            let bytes = Data(("{\"path\":\".\",\"command\":\"pwd\",\"requestsNetwork\":" + token + "}").utf8)
            XCTAssertThrowsError(try NativeClaudeWorkspaceToolSpecifications.argumentKey(bytes, tool: "runCommand"))
        }
        let scope = NativeSubscriptionVendorScope.claude(session: UUID())
        var ledger = try NativeClaudeWorkspaceCallLedger(scope: scope, catalog: catalog(outsideEdits: true))
        try ledger.recordStream(message: .init("message"), index: 0, toolUse: .init("use"), name: "runCommand", arguments: network)
        XCTAssertThrowsError(try ledger.recordMirror(message: .init("message"), toolUse: .init("use"), name: "runCommand", arguments: offline))
        XCTAssertTrue(ledger.failed)
    }

    func testNetworkSchemaOffersOnlyExplicitTrueOnCommandTool() throws {
        let catalog = try catalog(outsideEdits: true)
        for specs in [NativeCodexWorkspaceToolSpecifications.specifications(catalog: catalog),
                      try NativeClaudeWorkspaceToolSpecifications.specifications(catalog: catalog)] {
            for tool in specs {
                let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
                let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
                if (tool["name"] as? String)?.hasSuffix("runCommand") == true {
                    let network = try XCTUnwrap(properties["requestsNetwork"] as? [String: Any])
                    XCTAssertEqual(network["type"] as? String, "boolean")
                    XCTAssertEqual(network["enum"] as? [Bool], [true])
                    XCTAssertFalse((schema["required"] as? [String] ?? []).contains("requestsNetwork"))
                } else {
                    XCTAssertNil(properties["requestsNetwork"])
                }
            }
        }
    }

    @MainActor
    func testBothVendorTransportsUseNormalBindingAndFreshOutsideConsent() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            for mode in [NativeAgentApprovalMode.askForApproval, .approveForMe] {
                try await exerciseOutsideEdits(provider: provider, mode: mode)
            }
        }
    }

    @MainActor
    private func exerciseOutsideEdits(provider: NativeSubscriptionReadCapability.Provider,
                                      mode: NativeAgentApprovalMode) async throws {
        // Both vendor adapters use the same disposable native binding.
        let root = URL(fileURLWithPath: "/private/tmp/fusion-74f-subscription-" + UUID().uuidString)
        let project = root.appendingPathComponent("project")
        let outside = root.appendingPathComponent("outside")
        for directory in [project, outside] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true,
            protectedPaths: .init(protectedRoots: [root.appendingPathComponent("private-data")]))
        let store = NativeAgentWorkspaceAccessStore()
        store.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease {} }
        defer {
            store.disconnect()
            try? FileManager.default.trashItem(at: root, resultingItemURL: nil)
        }
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: host.rootIdentity,
            displayName: host.displayName, persistence: .sessionOnly)
        await store.replaceHost(host, selection: selection)
        store.selectChatApprovalMode(mode)
        var choices = 0
        store.outsideEditChoiceOverride = { folder, complete in
            choices += 1
            XCTAssertEqual(folder.path, outside.path)
            complete(mode == .askForApproval && choices == 1 ? folder : nil)
        }
        let workspace = try XCTUnwrap(store.binding(selection: selection, isCurrent: { true }))
        XCTAssertEqual(workspace.configuration.allowsOutsideEdits, true)
        XCTAssertNil(workspace.configuration.allowsOutsidePaths)
        let catalog = try NativeSubscriptionToolCatalog(configuration: workspace.configuration, capability: .reviewedMutations)
        let probe = OutsideEditReceiptProbe()
        let firstPath = outside.appendingPathComponent("first.txt")
        let secondPath = outside.appendingPathComponent("second.txt")
        let firstArguments: [String: Any] = ["path": firstPath.path, "text": "native outside receipt"]
        let first: NativeSubscriptionVendorCall
        if provider == .codex {
            first = try reserveCodex(name: "createFile", arguments: firstArguments, catalog: catalog)
        } else {
            let scope = NativeSubscriptionVendorScope.claude(session: UUID())
            let bytes = try JSONSerialization.data(withJSONObject: firstArguments)
            var ledger = try NativeClaudeWorkspaceCallLedger(scope: scope, catalog: catalog)
            let call = NativeSubscriptionVendorCall(identity: .init(scope: scope, rpc: .integer(1), call: try .init("first"),
                message: try .init("message"), outerControl: try .init("control")), nativeToolName: "createFile", argumentsJSON: bytes)
            try ledger.recordStream(message: .init("message"), index: 0, toolUse: .init("first"), name: "createFile", arguments: bytes)
            try ledger.recordMirror(message: .init("message"), toolUse: .init("first"), name: "createFile", arguments: bytes)
            try ledger.recordCallback(call)
            try ledger.recordMessageStopped(.init("message"))
            first = try XCTUnwrap(ledger.reserveNext()).call
        }
        let publisher = NativeSubscriptionToolPublisher(prepare: { identity, projection in
            try .encode(identity: identity, projection: projection)
        }, publish: { reply, admission in
            // Synthetic publisher; the receipt itself comes from the real native writer.
            try admission.perform {}
            await probe.record(reply.projection.sourceReceiptUTF8, success: reply.projection.nativeSuccess)
        }, cancelAndDrain: { true })
        let session = try NativeSubscriptionToolSession(binding: .init(requestID: UUID().uuidString,
            subscriptionConnectionID: UUID().uuidString, workspace: workspace, isCurrent: { true }),
            scope: first.identity.scope,
            capability: .init(provider: provider,
                verifiedVersion: provider == .codex ? NativeCodexProtocol.supportedVersion : "2.1.133",
                transfer: .init(frameBytes: 4_194_304, replyBytesPerTurn: 16_777_216, maximumProjectedTextUTF16Units: 500_000),
                workspaceCapability: .reviewedMutations), publisher: publisher, deadline: .init(remaining: .seconds(10)))
        try await session.submit(first)
        let initialReceipts = await probe.receipts
        let firstResult = try XCTUnwrap(initialReceipts.first)
        XCTAssertTrue(firstResult.1, String(decoding: firstResult.0, as: UTF8.self))
        let asks = mode == .askForApproval
        XCTAssertEqual(choices, asks ? 1 : 0)
        let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: firstResult.0) as? [String: Any])
        XCTAssertEqual(receipt["path"] as? String, firstPath.path)
        XCTAssertEqual(receipt["status"] as? String, "written-and-verified")
        let sha256 = try XCTUnwrap(receipt["sha256"] as? String)
        let arguments = asks ? ["path": secondPath.path, "text": "declined"]
            : ["path": firstPath.path, "text": "declined", "expectedHash": sha256]
        let second = NativeSubscriptionVendorCall(identity: .init(scope: first.identity.scope, rpc: .integer(2),
            call: try .init("second"), message: provider == .claude ? try .init("message2") : nil,
            outerControl: provider == .claude ? try .init("control2") : nil),
            nativeToolName: asks ? "createFile" : "replaceFile",
            argumentsJSON: try JSONSerialization.data(withJSONObject: arguments))
        try await session.submit(second)
        XCTAssertEqual(choices, asks ? 2 : 1, "The second action requires its own decision")
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondPath.path))
        XCTAssertEqual(try String(contentsOf: firstPath, encoding: .utf8), "native outside receipt")
        let receipts = await probe.receipts
        XCTAssertEqual(receipts.map { $0.1 }, [true, false])
        do { try await session.submit(first); XCTFail("Vendor call replay was accepted") } catch {}
        _ = await session.cancelAndDrain()
    }

    private var mutations: [(String, [String: Any])] {
        let hash = String(repeating: "a", count: 64)
        return [("createFile", ["path": "/private/tmp/outside.txt", "text": "fixture"]),
                ("replaceFile", ["path": "/private/tmp/outside.txt", "text": "fixture", "expectedHash": hash]),
                ("editFile", ["path": "/private/tmp/outside.txt", "oldText": "old", "newText": "new", "expectedHash": hash]),
                ("createDirectory", ["path": "/private/tmp/outside-folder"]),
                ("movePath", ["path": "source.txt", "destination": "/private/tmp/outside.txt"]),
                ("movePath", ["path": "/private/tmp/outside.txt", "destination": "target.txt"])]
    }

    private func catalog(outsideEdits: Bool, capability: NativeSubscriptionWorkspaceCapability = .reviewedCommands) throws -> NativeSubscriptionToolCatalog {
        try .init(configuration: .init(grantID: UUID().uuidString.lowercased(), tools: NativeWorkspaceToolLimits.toolNames,
            allowsOutsideEdits: outsideEdits), capability: capability)
    }

    private func reserveCodex(name: String, arguments: [String: Any], catalog: NativeSubscriptionToolCatalog) throws -> NativeSubscriptionVendorCall {
        let scope = NativeSubscriptionVendorScope.codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn"))
        var session = try NativeCodexWorkspaceSession(scope: scope, catalog: catalog, maximumCalls: 4)
        func frame(_ method: String, _ fields: [String: Any]) throws -> Data {
            var params = fields; params["threadId"] = "thread"; params["turnId"] = "turn"
            return try JSONSerialization.data(withJSONObject: ["method": method, "params": params])
        }
        _ = try session.receive(frame("turn/started", ["turn": ["id": "turn", "status": "inProgress"]]))
        _ = try session.receive(frame("item/started", ["item": ["type": "dynamicToolCall", "id": "call",
            "tool": "fusion_" + name, "namespace": NSNull(), "arguments": arguments,
            "status": "inProgress", "contentItems": NSNull(), "success": NSNull()]]))
        return try session.reserve(JSONSerialization.data(withJSONObject: ["id": 1, "method": "item/tool/call",
            "params": ["threadId": "thread", "turnId": "turn", "callId": "call", "tool": "fusion_" + name, "arguments": arguments]]))
    }
}

private actor OutsideEditReceiptProbe {
    private(set) var receipts: [(Data, Bool)] = []
    func record(_ data: Data, success: Bool) { receipts.append((data, success)) }
}
