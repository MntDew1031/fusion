import CryptoKit
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexSchemaCompatibilityTests: XCTestCase {
    private func verifiedSignatureOffMain(_ executable: URL, team: String) -> Bool {
        NativeVendorSignatureTestWorker.check(executable, team: team)
    }
    private typealias Object = [String: Any]

    private func field(_ type: String) -> Object { ["type": type] }
    private func itemBranches(omitting missing: String? = nil) -> Object {
        let agent: Object = ["type": "object", "properties": [
            "type": ["enum": ["agentMessage"], "type": "string"], "id": field("string"), "text": field("string")]]
        var tool: Object = ["type": ["enum": ["dynamicToolCall"], "type": "string"], "id": field("string"),
            "tool": field("string"), "namespace": field("string"), "status": field("string"),
            "arguments": true, "success": field("boolean"),
            "contentItems": ["type": ["array", "null"], "items": ["type": "object", "properties":
                ["type": ["enum": ["inputText"], "type": "string"], "text": field("string")]]]]
        if let missing { tool.removeValue(forKey: missing) }
        return ["oneOf": [agent, ["type": "object", "properties": tool]]]
    }
    private func fieldType(method: String, key: String) -> String {
        if ["refreshToken", "includeHidden", "ephemeral", "allowProviderModelFallback", "success", "willRetry"].contains(key) { return "boolean" }
        if key == "limit" { return "integer" }
        if ["environments", "runtimeWorkspaceRoots", "dynamicTools", "input"].contains(key) { return "array" }
        if ["clientInfo", "capabilities", "thread", "threadSettings", "turn", "tokenUsage", "item", "rateLimits"].contains(key) { return "object" }
        if key == "status", method == "thread/status/changed" { return "object" }
        if key == "error", method == "error" { return "object" }
        return "string"
    }

    private func fixture() -> Object {
        let requestFields: [String: [String]] = [
            "initialize": ["clientInfo", "capabilities"],
            "account/read": ["refreshToken"],
            "account/login/start": ["type"],
            "account/login/cancel": ["loginId"],
            "model/list": ["cursor", "includeHidden", "limit"],
            "thread/start": ["model", "ephemeral", "sandbox", "approvalPolicy", "environments", "runtimeWorkspaceRoots", "dynamicTools", "allowProviderModelFallback", "baseInstructions", "developerInstructions"],
            "turn/start": ["threadId", "input", "environments", "runtimeWorkspaceRoots", "effort"],
            "thread/unsubscribe": ["threadId"],
            "turn/interrupt": ["threadId", "turnId"]
        ]
        let notificationFields: [String: [String]] = [
            "account/updated": ["authMode", "planType"],
            "account/login/completed": ["loginId", "success", "error"],
            "thread/started": ["thread"],
            "thread/settings/updated": ["threadId", "threadSettings"],
            "thread/status/changed": ["threadId", "status"],
            "turn/started": ["threadId", "turn"],
            "turn/completed": ["threadId", "turn"],
            "turn/moderationMetadata": ["threadId", "turnId", "metadata"],
            "thread/tokenUsage/updated": ["threadId", "turnId", "tokenUsage"],
            "item/agentMessage/delta": ["threadId", "turnId", "itemId", "delta"],
            "item/started": ["threadId", "turnId", "item"],
            "item/completed": ["threadId", "turnId", "item"],
            "error": ["threadId", "turnId", "error", "willRetry"],
            "warning": ["message", "threadId"],
            "remoteControl/status/changed": ["status", "installationId", "serverName", "environmentId"],
            "account/rateLimits/updated": ["rateLimits"]
        ]
        func document(_ fields: [String: [String]]) -> Object {
            var definitions: Object = [:]
            let variants: [Object] = fields.sorted { $0.key < $1.key }.enumerated().map { index, entry in
                let name = "Params\(index)"
                var properties = Dictionary(uniqueKeysWithValues: entry.value.map { ($0, field(fieldType(method: entry.key, key: $0))) })
                let identity: Object = ["type": "object", "properties": ["id": field("string")]]
                switch entry.key {
                case "initialize":
                    properties["clientInfo"] = ["type": "object", "properties": ["name": field("string"), "version": field("string")]]
                    properties["capabilities"] = ["type": "object", "properties": ["experimentalApi": field("boolean")]]
                case "account/login/start":
                    definitions[name] = ["oneOf": [
                        ["type": "object", "properties": ["type": ["enum": ["apiKey"], "type": "string"],
                            "apiKey": field("string")], "required": ["type", "apiKey"]],
                        ["type": "object", "properties": ["type": ["enum": ["chatgpt"], "type": "string"]],
                            "required": ["type"]]]]
                    return ["type": "object", "properties": ["method": ["enum": [entry.key], "type": "string"],
                        "params": ["$ref": "#/definitions/\(name)"]]]
                case "thread/start":
                    let tool: Object = ["type": "object", "properties": ["type": ["enum": ["function"], "type": "string"],
                        "name": field("string"), "description": field("string"), "deferLoading": field("boolean"), "inputSchema": true]]
                    let namespace: Object = ["type": "object", "properties": [
                        "type": ["enum": ["namespace"], "type": "string"], "name": field("string"),
                        "tools": ["type": "array", "items": tool]]]
                    properties["dynamicTools"] = ["type": "array", "items": ["oneOf": [tool, namespace]]]
                case "turn/start":
                    properties["input"] = ["type": "array", "items": ["type": "object", "properties": [
                        "type": ["enum": ["text"], "type": "string"], "text": field("string"), "text_elements": field("array")]]]
                case "thread/started": properties["thread"] = identity
                case "thread/settings/updated":
                    properties["threadSettings"] = ["type": "object", "properties": [
                        "approvalPolicy": field("string"), "approvalsReviewer": field("string"),
                        "sandboxPolicy": ["type": "object", "properties": ["type": field("string"), "networkAccess": field("boolean")]],
                        "multiAgentMode": field("string"), "model": field("string"), "modelProvider": field("string"),
                        "cwd": field("string"), "activePermissionProfile": true, "serviceTier": true,
                        "effort": true, "summary": true, "personality": true,
                        "collaborationMode": ["type": "object", "properties": ["mode": field("string"),
                            "settings": ["type": "object", "properties": ["model": field("string"),
                                "reasoning_effort": true, "developer_instructions": true]]]]]]
                case "turn/started", "turn/completed":
                    properties["turn"] = ["type": "object", "properties": ["id": field("string"), "status": field("string"),
                        "itemsView": field("string"),
                        "items": ["type": "array", "items": itemBranches()]]]
                case "item/started", "item/completed":
                    properties["item"] = itemBranches()
                case "error": properties["error"] = ["type": "object", "properties": ["message": field("string"), "codexErrorInfo": field("string")]]
                default: break
                }
                definitions[name] = ["type": "object", "properties": properties]
                return ["type": "object", "properties": ["method": ["enum": [entry.key], "type": "string"], "params": ["$ref": "#/definitions/\(name)"]]]
            }
            return ["definitions": definitions, "oneOf": variants]
        }
        let model: Object = ["type": "object", "properties": ["id": field("string"), "displayName": field("string"),
            "model": field("string"), "hidden": field("boolean"), "isDefault": field("boolean"),
            "defaultReasoningEffort": field("string"), "inputModalities": field("array"),
            "supportedReasoningEfforts": ["type": "array", "items": ["type": "object", "properties": [
                "reasoningEffort": field("string"), "description": field("string")]]]]]
        let turn: Object = ["type": "object", "properties": ["id": field("string"), "status": field("string")]]
        let response: [String: Object] = [
            "InitializeResponse.json": ["type": "object", "properties":
                Dictionary(uniqueKeysWithValues: ["codexHome", "platformFamily", "platformOs", "userAgent"].map { ($0, field("string")) })],
            "v2/GetAccountResponse.json": ["type": "object", "properties": ["account": ["type": "object", "properties": ["type": field("string"), "planType": field("string")]]]],
            "v2/LoginAccountResponse.json": ["oneOf": [["type": "object", "properties": ["type": ["enum": ["apiKey"], "type": "string"]]],
                ["type": "object", "properties": ["type": ["enum": ["chatgpt"], "type": "string"], "loginId": field("string"), "authUrl": field("string")]]]],
            "v2/CancelLoginAccountResponse.json": ["type": "object", "properties": ["status": field("string")]],
            "v2/ModelListResponse.json": ["type": "object", "properties": ["data": ["type": "array", "items": model], "nextCursor": field("string")]],
            "v2/ThreadStartResponse.json": ["type": "object", "properties": ["thread": ["type": "object", "properties": ["id": field("string"), "ephemeral": field("boolean")]],
                "model": field("string"), "approvalPolicy": field("string"), "runtimeWorkspaceRoots": field("array"),
                "sandbox": ["type": "object", "properties": ["type": ["enum": ["readOnly", "dangerFullAccess"], "type": "string"], "networkAccess": field("boolean")]],
                "cwd": field("string"), "modelProvider": field("string")]],
            "v2/TurnStartResponse.json": ["type": "object", "properties": ["turn": turn]],
            "v2/DynamicToolCallResponse.json": ["type": "object", "properties": [
                "success": field("boolean"), "contentItems": ["type": "array", "items": ["type": "object",
                    "properties": ["text": field("string"), "type": ["enum": ["inputText"], "type": "string"]]]]]],
            "v2/ThreadUnsubscribeResponse.json": ["type": "object", "properties": ["status": field("string")]],
            "v2/TurnInterruptResponse.json": ["type": "object", "properties": [:]]]
        return ["ClientRequest.json": document(requestFields),
                "ServerNotification.json": document(notificationFields),
                "ServerRequest.json": document(["item/tool/call": ["threadId", "turnId", "callId", "tool", "arguments", "namespace"]])]
            .merging(response) { _, new in new }
    }

    private func withFixture(_ change: (inout Object) -> Void = { _ in }, check: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var documents = fixture()
        change(&documents)
        for (name, object) in documents {
            let data = try JSONSerialization.data(withJSONObject: object)
            let file = directory.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        try check(directory)
    }

    private func mutate(_ documents: inout Object, file: String, method: String, _ change: (inout Object) -> Void) {
        var document = documents[file] as! Object
        let variants = document["oneOf"] as! [Object]
        let index = variants.firstIndex { ((($0["properties"] as? Object)?["method"] as? Object)?["enum"] as? [String])?.first == method }!
        var definitions = document["definitions"] as! Object
        let properties = variants[index]["properties"] as! Object
        let reference = (properties["params"] as! Object)["$ref"] as! String
        let name = String(reference.split(separator: "/").last!)
        var params = definitions[name] as! Object
        change(&params)
        definitions[name] = params
        document["definitions"] = definitions
        documents[file] = document
    }

    func testCompleteSyntheticContractPassesWithAdditiveNotification() throws {
        try withFixture({ documents in
            var notification = documents["ServerNotification.json"] as! Object
            var variants = notification["oneOf"] as! [Object]
            variants.append(["properties": ["method": ["enum": ["future/added"]], "params": ["type": "object"]]])
            notification["oneOf"] = variants
            documents["ServerNotification.json"] = notification
        }) { try NativeCodexSchemaCompatibility.validate(directory: $0) }
    }

    func testMissingConsumedInitializeFieldsRejectTheSchema() throws {
        let keys = ["codexHome", "platformFamily", "platformOs", "userAgent"]
        for missing in keys {
            try withFixture({ documents in
                documents["InitializeResponse.json"] = ["type": "object", "properties":
                    Dictionary(uniqueKeysWithValues: keys.filter { $0 != missing }.map { ($0, field("string")) })]
            }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0), missing) }
        }
    }

    func testMissingConsumedDynamicToolFieldsRejectTheSchema() throws {
        let keys = ["tool", "namespace", "status", "arguments", "contentItems", "success"]
        for missing in keys {
            try withFixture({ documents in
                mutate(&documents, file: "ServerNotification.json", method: "item/completed") { params in
                    var properties = params["properties"] as! Object
                    properties["item"] = itemBranches(omitting: missing)
                    params["properties"] = properties
                }
            }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0), missing) }
        }
    }

    func testIncompatibleToolResponseRejectsNewerSchema() throws {
        for success in [nil as Object?, field("string"), ["type": "boolean", "const": true]] {
            try withFixture({ documents in
                var reply = documents["v2/DynamicToolCallResponse.json"] as! Object
                var properties = reply["properties"] as! Object
                properties["success"] = success
                reply["properties"] = properties
                documents["v2/DynamicToolCallResponse.json"] = reply
            }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0)) }
        }
    }

    func testMissingFinalAgentTextRejectsNewerSchema() throws {
        try withFixture({ documents in
            mutate(&documents, file: "ServerNotification.json", method: "turn/completed") { params in
                var properties = params["properties"] as! Object
                var turn = properties["turn"] as! Object
                var turnProperties = turn["properties"] as! Object
                turnProperties["items"] = ["type": "array", "items": ["type": "object", "properties":
                    ["type": ["enum": ["agentMessage"], "type": "string"], "id": field("string")]]]
                turn["properties"] = turnProperties
                properties["turn"] = turn
                params["properties"] = properties
            }
        }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0)) }
    }

    func testMissingRequiredMethodAndNotificationFailClosed() throws {
        for (file, method) in [("ClientRequest.json", "turn/start"), ("ServerNotification.json", "turn/completed"), ("ServerRequest.json", "item/tool/call")] {
            try withFixture({ documents in
                var document = documents[file] as! Object
                document["oneOf"] = (document["oneOf"] as! [Object]).filter {
                    ((($0["properties"] as? Object)?["method"] as? Object)?["enum"] as? [String])?.first != method
                }
                documents[file] = document
            }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0), "\(file): \(method)") }
        }
    }

    func testMissingSecurityControlAndWrongFieldShapeFailClosed() throws {
        for (method, key) in [("thread/start", "dynamicTools"), ("thread/start", "sandbox"), ("turn/start", "input")] {
            try withFixture({ documents in
                mutate(&documents, file: "ClientRequest.json", method: method) { params in
                    var fields = params["properties"] as! Object
                    fields.removeValue(forKey: key)
                    params["properties"] = fields
                }
            }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0), "\(method): \(key)") }
        }
        try withFixture({ documents in
            mutate(&documents, file: "ServerNotification.json", method: "item/agentMessage/delta") { params in
                var fields = params["properties"] as! Object
                fields["delta"] = field("boolean")
                params["properties"] = fields
            }
        }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0)) }
    }

    func testNestedResponseAndReportedSecurityShapeFailClosed() throws {
        try withFixture({ documents in
            var response = documents["v2/ModelListResponse.json"] as! Object
            var properties = response["properties"] as! Object
            var data = properties["data"] as! Object
            var model = data["items"] as! Object
            var modelFields = model["properties"] as! Object
            modelFields.removeValue(forKey: "id")
            model["properties"] = modelFields
            data["items"] = model
            properties["data"] = data
            response["properties"] = properties
            documents["v2/ModelListResponse.json"] = response
        }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0)) }
        try withFixture({ documents in
            mutate(&documents, file: "ServerNotification.json", method: "thread/settings/updated") { params in
                var properties = params["properties"] as! Object
                var settings = properties["threadSettings"] as! Object
                var settingsFields = settings["properties"] as! Object
                var sandbox = settingsFields["sandboxPolicy"] as! Object
                var sandboxFields = sandbox["properties"] as! Object
                sandboxFields.removeValue(forKey: "networkAccess")
                sandbox["properties"] = sandboxFields
                settingsFields["sandboxPolicy"] = sandbox
                settings["properties"] = settingsFields
                properties["threadSettings"] = settings
                params["properties"] = properties
            }
        }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0)) }
    }

    func testNestedExperimentalCapabilityAndToolSpecFailClosed() throws {
        try withFixture({ documents in
            mutate(&documents, file: "ClientRequest.json", method: "initialize") { params in
                var properties = params["properties"] as! Object
                var capabilities = properties["capabilities"] as! Object
                capabilities["properties"] = [:]
                properties["capabilities"] = capabilities
                params["properties"] = properties
            }
        }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0)) }
        try withFixture({ documents in
            mutate(&documents, file: "ClientRequest.json", method: "thread/start") { params in
                var properties = params["properties"] as! Object
                var tools = properties["dynamicTools"] as! Object
                var items = tools["items"] as! Object
                var branches = items["oneOf"] as! [Object]
                var namespace = branches[1]
                var namespaceFields = namespace["properties"] as! Object
                namespaceFields.removeValue(forKey: "tools")
                namespace["properties"] = namespaceFields
                branches[1] = namespace
                items["oneOf"] = branches
                tools["items"] = items
                properties["dynamicTools"] = tools
                params["properties"] = properties
            }
        }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0)) }
    }

    func testNewRequiredRequestFieldFailsClosed() throws {
        try withFixture({ documents in
            mutate(&documents, file: "ClientRequest.json", method: "thread/start") { shape in
                var properties = shape["properties"] as? Object ?? [:]
                properties["requiresNewCallerConsent"] = field("boolean")
                shape["properties"] = properties
                shape["required"] = ["requiresNewCallerConsent"]
            }
        }) { url in
            XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: url))
        }
    }

    func testNewRequiredNestedToolFieldRejectsNewCopyButKeepsOlderCopy() throws {
        try withFixture { try NativeCodexSchemaCompatibility.validate(directory: $0) }
        try withFixture({ documents in
            mutate(&documents, file: "ClientRequest.json", method: "thread/start") { params in
                var properties = params["properties"] as! Object
                var tools = properties["dynamicTools"] as! Object
                var items = tools["items"] as! Object
                var branches = items["oneOf"] as! [Object]
                var namespace = branches[1]
                var namespaceProperties = namespace["properties"] as! Object
                var functions = namespaceProperties["tools"] as! Object
                var function = functions["items"] as! Object
                var functionProperties = function["properties"] as! Object
                functionProperties["newRequiredConsent"] = field("boolean")
                function["properties"] = functionProperties
                function["required"] = ["type", "name", "newRequiredConsent"]
                functions["items"] = function
                namespaceProperties["tools"] = functions
                namespace["properties"] = namespaceProperties
                branches[1] = namespace
                items["oneOf"] = branches
                tools["items"] = items
                properties["dynamicTools"] = tools
                params["properties"] = properties
            }
        }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0)) }
    }

    func testNewRequiredNestedTextFieldFailsClosed() throws {
        try withFixture({ documents in
            mutate(&documents, file: "ClientRequest.json", method: "turn/start") { params in
                var properties = params["properties"] as! Object
                var input = properties["input"] as! Object
                var text = input["items"] as! Object
                var fields = text["properties"] as! Object
                fields["newRequiredSource"] = field("string")
                text["properties"] = fields
                text["required"] = ["type", "text", "newRequiredSource"]
                input["items"] = text
                properties["input"] = input
                params["properties"] = properties
            }
        }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0)) }
    }

    func testMissingConsumedFieldInSelectedAccountBranchFailsClosed() throws {
        try withFixture({ documents in
            var response = documents["v2/GetAccountResponse.json"] as! Object
            var properties = response["properties"] as! Object
            properties["account"] = ["oneOf": [
                ["type": "object", "properties": ["type": ["type": "string", "enum": ["chatgpt"]]]],
                ["type": "object", "properties": ["type": ["type": "string", "enum": ["apiKey"]], "planType": field("string")]]
            ]]
            response["properties"] = properties
            documents["v2/GetAccountResponse.json"] = response
        }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0)) }
    }

    func testMissingConsumedNestedSettingsFieldFailsClosed() throws {
        try withFixture({ documents in
            mutate(&documents, file: "ServerNotification.json", method: "thread/settings/updated") { params in
                var properties = params["properties"] as! Object
                var settings = properties["threadSettings"] as! Object
                var settingsFields = settings["properties"] as! Object
                var collaboration = settingsFields["collaborationMode"] as! Object
                var collaborationFields = collaboration["properties"] as! Object
                var nested = collaborationFields["settings"] as! Object
                var nestedFields = nested["properties"] as! Object
                nestedFields.removeValue(forKey: "developer_instructions")
                nested["properties"] = nestedFields
                collaborationFields["settings"] = nested
                collaboration["properties"] = collaborationFields
                settingsFields["collaborationMode"] = collaboration
                settings["properties"] = settingsFields
                properties["threadSettings"] = settings
                params["properties"] = properties
            }
        }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0)) }
    }

    func testSelectedReadOnlyNotificationBranchNeedsNetworkAccess() throws {
        try withFixture({ documents in
            mutate(&documents, file: "ServerNotification.json", method: "thread/settings/updated") { params in
                var properties = params["properties"] as! Object
                var settings = properties["threadSettings"] as! Object
                var fields = settings["properties"] as! Object
                fields["sandboxPolicy"] = ["oneOf": [
                    ["type": "object", "properties": ["type": ["type": "string", "enum": ["readOnly"]]]],
                    ["type": "object", "properties": ["type": ["type": "string", "enum": ["workspaceWrite"]],
                        "networkAccess": field("boolean")]]]]
                settings["properties"] = fields
                properties["threadSettings"] = settings
                params["properties"] = properties
            }
        }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0)) }
    }

    func testOutgoingSandboxConstCannotChangeReadOnlyValue() throws {
        try withFixture({ documents in
            mutate(&documents, file: "ClientRequest.json", method: "thread/start") { params in
                var properties = params["properties"] as! Object
                properties["sandbox"] = ["type": "string", "const": "workspace-write"]
                params["properties"] = properties
            }
        }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0)) }
    }

    func testOutgoingLengthAndUnsupportedPatternConstraintsFailClosed() throws {
        for constraint in [["minLength": 10], ["pattern": "^on-request$"]] as [Object] {
            try withFixture({ documents in
                mutate(&documents, file: "ClientRequest.json", method: "thread/start") { params in
                    var properties = params["properties"] as! Object
                    properties["approvalPolicy"] = field("string").merging(constraint) { _, new in new }
                    params["properties"] = properties
                }
            }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0)) }
        }
    }

    func testContradictorySelectedRequestUnionFailsClosed() throws {
        try withFixture({ documents in
            mutate(&documents, file: "ClientRequest.json", method: "account/login/start") { params in
                let branch: Object = ["type": "object", "properties": ["type": ["type": "string", "enum": ["chatgpt"]]], "required": ["type"]]
                params.removeValue(forKey: "properties")
                params["oneOf"] = [branch, branch]
            }
        }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0)) }
    }

    func testBothLoginRequestAndResponseBranchesAreRequired() throws {
        try withFixture({ documents in
            mutate(&documents, file: "ClientRequest.json", method: "account/login/start") { params in
                params["oneOf"] = (params["oneOf"] as! [Object]).filter {
                    (($0["properties"] as? Object)?["type"] as? Object)?["enum"] as? [String] != ["apiKey"]
                }
            }
        }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0)) }
        try withFixture({ documents in
            var response = documents["v2/LoginAccountResponse.json"] as! Object
            response["oneOf"] = (response["oneOf"] as! [Object]).filter {
                (($0["properties"] as? Object)?["type"] as? Object)?["enum"] as? [String] != ["apiKey"]
            }
            documents["v2/LoginAccountResponse.json"] = response
        }) { XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0)) }
    }

    func testMissingOrLinkedSchemaFileFailsClosed() throws {
        try withFixture({ $0.removeValue(forKey: "ServerRequest.json") }) {
            XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: $0))
        }
        try withFixture { directory in
            let file = directory.appendingPathComponent("ClientRequest.json")
            let linked = directory.appendingPathComponent("linked.json")
            try FileManager.default.moveItem(at: file, to: linked)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: linked)
            XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: directory))
        }
    }

    func testRelocatedInitializeAndDynamicToolResponsesKeepTheSameStrictContract() throws {
        try withFixture({ documents in
            documents["v1/InitializeResponse.json"] = documents.removeValue(forKey: "InitializeResponse.json")
            let legacy = documents.removeValue(forKey: "v2/DynamicToolCallResponse.json") as! Object
            documents["DynamicToolCallResponse.json"] = [
                "oneOf": [["required": ["contentItems"]], ["required": ["errorMessage"]]],
                "anyOf": [["$ref": "#/definitions/Receipt"], ["properties": ["errorMessage": ["type": "string"]],
                                                            "required": ["errorMessage"]]],
                "definitions": ["Receipt": legacy],
            ] as Object
        }) { directory in
            try NativeCodexSchemaCompatibility.validate(directory: directory)
            try Data(#"{"type":"object"}"#.utf8).write(to: directory.appendingPathComponent("InitializeResponse.json"))
            XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: directory),
                                 "A malformed primary schema cannot use the alternate")
        }
    }

    func testOversizedOrMalformedSchemaFailsClosed() throws {
        try withFixture { directory in
            try Data(repeating: 32, count: 4_194_305).write(to: directory.appendingPathComponent("ClientRequest.json"))
            XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: directory))
        }
        try withFixture { directory in
            try Data(#"{"oneOf": [}"#.utf8).write(to: directory.appendingPathComponent("ClientRequest.json"))
            XCTAssertThrowsError(try NativeCodexSchemaCompatibility.validate(directory: directory))
        }
    }

    func testRecordedCodex0169ControlSchemasMatchProductionWireContract() throws {
        var repository = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { repository.deleteLastPathComponent() }
        let directory = repository.appendingPathComponent("docs/macos/evidence/chat-parallel-2026-09-10/pinned-schema")
        func schema(_ name: String) throws -> Object {
            let data = try Data(contentsOf: directory.appendingPathComponent(name + ".json"))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
        }

        let requests: [(String, String, NativeCodexProtocol.Request)] = [
            ("TurnInterruptParams", "turn/interrupt", .interrupt(threadID: "thread", turnID: "turn")),
            ("ThreadUnsubscribeParams", "thread/unsubscribe", .unloadTextThread(threadID: "thread"))
        ]
        for (name, method, request) in requests {
            let definition = try schema(name)
            let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: request.envelope(id: 31)) as? Object)
            let params = try XCTUnwrap(envelope["params"] as? Object)
            let properties = try XCTUnwrap(definition["properties"] as? [String: Object])
            XCTAssertEqual(envelope["method"] as? String, method)
            XCTAssertEqual(Set(params.keys), Set(try XCTUnwrap(definition["required"] as? [String])))
            XCTAssertEqual(Set(params.keys), Set(properties.keys))
            for (key, property) in properties {
                XCTAssertEqual(property["type"] as? String, "string")
                XCTAssertEqual(params[key] as? String, key == "threadId" ? "thread" : "turn")
            }
        }
        XCTAssertEqual(try schema("TurnInterruptResponse")["type"] as? String, "object")
        guard case .response(let id, _, let failed) = try NativeCodexProtocol.decode(Data(#"{"id":31,"result":{}}"#.utf8)) else {
            return XCTFail("The recorded interrupt response must decode as a correlated reply")
        }
        XCTAssertEqual(id, 31)
        XCTAssertFalse(failed)

        let unsubscribe = try schema("ThreadUnsubscribeResponse")
        XCTAssertEqual(unsubscribe["required"] as? [String], ["status"])
        let statuses = try XCTUnwrap((unsubscribe["definitions"] as? [String: Object])?["ThreadUnsubscribeStatus"]?["enum"] as? [String])
        XCTAssertEqual(Set(statuses), ["notLoaded", "notSubscribed", "unsubscribed"])
        for status in statuses {
            let result = try JSONSerialization.data(withJSONObject: ["status": status])
            XCTAssertEqual(try NativeCodexProtocol.acceptUnsubscribe(result, acceptsAdditiveFields: false),
                           status == "unsubscribed")
        }
    }

    func testDeclaredCodex0169GeneratedSchemaAcceptsFusionWireContract() throws {
        let minimum = NativeVendorCompatibility.codex.minimum
        XCTAssertEqual(minimum, "0.169.0")
        let pin = NativeVendorPackage.codex
        guard let path = ProcessInfo.processInfo.environment["FUSION_CODEX_169_FIXTURE_BINARY"] else {
            throw XCTSkip("Exact signed 0.169.0 test artifact was not supplied. The recorded schema checks still run.")
        }
        let binary = URL(fileURLWithPath: path)
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: binary.path),
              pin.version == minimum, pin.team == "2DC432GLL2",
              verifiedSignatureOffMain(binary, team: pin.team) else {
            XCTFail("The supplied Codex fixture is missing, invalid or incorrectly signed")
            return
        }
        let source = try FileHandle(forReadingFrom: binary)
        defer { try? source.close() }
        var hash = SHA256(), count = 0
        while let bytes = try source.read(upToCount: 1_048_576), !bytes.isEmpty {
            count += bytes.count
            hash.update(data: bytes)
        }
        // Preserve the provenance of this exact historical test artifact.
        guard count == 280_704_736,
              hash.finalize().map({ String(format: "%02x", $0) }).joined() == "739cda86e15d30a6e2b40cf8dcbbfb988aaf48b305b27065573bb8e9fd41d002",
              verifiedSignatureOffMain(binary, team: pin.team) else {
            XCTFail("The supplied Codex fixture does not match the declared signed SHA256")
            return
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fusion-codex-0169-schema-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home")
        let schema = root.appendingPathComponent("schema")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: schema, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", "(version 1) (allow default) (deny network*)", binary.path,
                             "app-server", "generate-json-schema", "--experimental", "--out", schema.path]
        process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8",
                               "HOME": home.path, "CODEX_HOME": home.appendingPathComponent(".codex").path,
                               "TMPDIR": root.appendingPathComponent("tmp").path,
                               "XDG_CONFIG_HOME": root.appendingPathComponent("config").path,
                               "XDG_DATA_HOME": root.appendingPathComponent("data").path,
                               "XDG_CACHE_HOME": root.appendingPathComponent("cache").path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        try NativeCodexSchemaCompatibility.validate(directory: schema)
    }
}
