import Darwin
import CoreFoundation
import Foundation

/// Checks the generated schemas from an isolated, already verified vendor program.
/// The live transport still validates all requests and handshake frames.
enum NativeCodexSchemaCompatibility {
    enum Failure: Error, Equatable { case unsupported }
    private typealias Object = [String: Any]

    private static let requests: [String: [String: String]] = [
        "initialize": ["clientInfo": "object", "capabilities": "object"],
        "account/read": ["refreshToken": "boolean"],
        "account/login/start": ["type": "string"],
        "account/login/cancel": ["loginId": "string"],
        "model/list": ["cursor": "string", "includeHidden": "boolean", "limit": "integer"],
        "thread/start": ["model": "string", "ephemeral": "boolean", "sandbox": "string", "approvalPolicy": "string",
                         "environments": "array", "runtimeWorkspaceRoots": "array", "dynamicTools": "array",
                         "allowProviderModelFallback": "boolean", "baseInstructions": "string", "developerInstructions": "string"],
        "turn/start": ["threadId": "string", "input": "array", "environments": "array", "runtimeWorkspaceRoots": "array", "effort": "string"],
        "thread/unsubscribe": ["threadId": "string"],
        "turn/interrupt": ["threadId": "string", "turnId": "string"]
    ]
    private static let notifications: [String: [String: String]] = [
        "account/updated": ["authMode": "string", "planType": "string"],
        "account/login/completed": ["loginId": "string", "success": "boolean", "error": "string"],
        "thread/started": ["thread": "object"],
        "thread/settings/updated": ["threadId": "string", "threadSettings": "object"],
        "thread/status/changed": ["threadId": "string", "status": "object"],
        "turn/started": ["threadId": "string", "turn": "object"],
        "turn/completed": ["threadId": "string", "turn": "object"],
        "turn/moderationMetadata": ["threadId": "string", "turnId": "string", "metadata": "any"],
        "thread/tokenUsage/updated": ["threadId": "string", "turnId": "string", "tokenUsage": "object"],
        "item/agentMessage/delta": ["threadId": "string", "turnId": "string", "itemId": "string", "delta": "string"],
        "item/started": ["threadId": "string", "turnId": "string", "item": "object"],
        "item/completed": ["threadId": "string", "turnId": "string", "item": "object"],
        "error": ["threadId": "string", "turnId": "string", "error": "object", "willRetry": "boolean"],
        "warning": ["message": "string", "threadId": "string"],
        "remoteControl/status/changed": ["status": "string", "installationId": "string", "serverName": "string", "environmentId": "string"],
        "account/rateLimits/updated": ["rateLimits": "object"]
    ]
    private static let serverRequests: [String: [String: String]] = [
        "item/tool/call": ["threadId": "string", "turnId": "string", "callId": "string", "tool": "string", "arguments": "any", "namespace": "string"]
    ]
    private static let nestedRequests: [String: [String: String]] = [
        "initialize": ["clientInfo.name": "string", "clientInfo.version": "string", "capabilities.experimentalApi": "boolean"],
        "thread/start": ["dynamicTools[].type": "string", "dynamicTools[].name": "string",
                         "dynamicTools[].tools": "array", "dynamicTools[].tools[].type": "string",
                         "dynamicTools[].tools[].name": "string", "dynamicTools[].tools[].description": "string",
                         "dynamicTools[].tools[].deferLoading": "boolean", "dynamicTools[].tools[].inputSchema": "any"],
        "turn/start": ["input[].type": "string", "input[].text": "string", "input[].text_elements": "array"]
    ]
    private static let responseFields: [String: [String: String]] = [
        "InitializeResponse.json": ["codexHome": "string", "platformFamily": "string",
                                    "platformOs": "string", "userAgent": "string"],
        "GetAccountResponse.json": ["account": "object", "account.type": "string", "account.planType": "string"],
        "LoginAccountResponse.json": ["type": "string", "loginId": "string", "authUrl": "string"],
        "CancelLoginAccountResponse.json": ["status": "string"],
        "ModelListResponse.json": ["data": "array", "nextCursor": "string", "data[].id": "string",
                                   "data[].displayName": "string", "data[].model": "string", "data[].hidden": "boolean",
                                   "data[].isDefault": "boolean", "data[].defaultReasoningEffort": "string",
                                   "data[].supportedReasoningEfforts": "array",
                                   "data[].supportedReasoningEfforts[].reasoningEffort": "string",
                                   "data[].supportedReasoningEfforts[].description": "string", "data[].inputModalities": "array"],
        "ThreadStartResponse.json": ["thread": "object", "thread.id": "string", "thread.ephemeral": "boolean",
                                     "model": "string", "approvalPolicy": "string", "runtimeWorkspaceRoots": "array",
                                     "sandbox": "object", "sandbox.type": "string", "sandbox.networkAccess": "boolean",
                                     "cwd": "string", "modelProvider": "string"],
        "TurnStartResponse.json": ["turn": "object", "turn.id": "string", "turn.status": "string"],
        "ThreadUnsubscribeResponse.json": ["status": "string"],
        "TurnInterruptResponse.json": [:]
    ]
    private static let nestedNotifications: [String: [String: String]] = [
        "thread/started": ["thread.id": "string"],
        "thread/settings/updated": ["threadSettings.cwd": "string", "threadSettings.approvalPolicy": "string",
                                    "threadSettings.approvalsReviewer": "string", "threadSettings.activePermissionProfile": "any",
                                    "threadSettings.sandboxPolicy": "object", "threadSettings.sandboxPolicy.type": "string",
                                    "threadSettings.sandboxPolicy.networkAccess": "boolean", "threadSettings.multiAgentMode": "string",
                                    "threadSettings.model": "string", "threadSettings.modelProvider": "string",
                                    "threadSettings.serviceTier": "any", "threadSettings.effort": "any",
                                    "threadSettings.summary": "any", "threadSettings.personality": "any",
                                    "threadSettings.collaborationMode": "object", "threadSettings.collaborationMode.mode": "string",
                                    "threadSettings.collaborationMode.settings": "object",
                                    "threadSettings.collaborationMode.settings.model": "string",
                                    "threadSettings.collaborationMode.settings.reasoning_effort": "any",
                                    "threadSettings.collaborationMode.settings.developer_instructions": "any"],
        "turn/started": ["turn.id": "string", "turn.status": "string"],
        "turn/completed": ["turn.id": "string", "turn.status": "string", "turn.itemsView": "string", "turn.items": "array",
                            "turn.items[].type": "string", "turn.items[].id": "string"],
        "item/started": ["item.type": "string", "item.id": "string", "item.text": "string"],
        "item/completed": ["item.type": "string", "item.id": "string", "item.text": "string"],
        "error": ["error.message": "string", "error.codexErrorInfo": "string"]
    ]
    private static let tool: Object = ["type": "function", "name": "fusion_listDirectory",
                                       "description": "List files", "deferLoading": false, "inputSchema": ["type": "object"]]
    private static let thread: Object = ["model": "model", "ephemeral": true, "sandbox": "read-only",
                                         "approvalPolicy": "never", "environments": [], "runtimeWorkspaceRoots": [],
                                         "dynamicTools": [], "allowProviderModelFallback": false,
                                         "baseInstructions": "instructions", "developerInstructions": "instructions"]
    private static let requestExamples: [String: [Object]] = [
        "initialize": [["clientInfo": ["name": "fusion", "version": "version"], "capabilities": ["experimentalApi": true]]],
        "account/read": [["refreshToken": false]],
        "account/login/start": [["type": "chatgpt"], ["type": "apiKey", "apiKey": "synthetic"]],
        "account/login/cancel": [["loginId": "id"]],
        "model/list": [["limit": 100, "includeHidden": true], ["limit": 100, "includeHidden": true, "cursor": "cursor"]],
        "thread/start": [["ephemeral": true, "sandbox": "read-only", "approvalPolicy": "never"],
                         ["ephemeral": true, "sandbox": "danger-full-access", "approvalPolicy": "never"],
                         thread,
                         thread.merging(["sandbox": "danger-full-access"]) { _, new in new },
                         thread.merging(["dynamicTools": [tool]]) { _, new in new },
                         thread.merging(["dynamicTools": [["type": "namespace", "name": "fusion", "description": "tools", "tools": [tool]]]]) { _, new in new }],
        "turn/start": [["threadId": "id", "input": [["type": "text", "text": "prompt"]]],
                       ["threadId": "id", "input": [["type": "text", "text": "prompt", "text_elements": []]],
                        "environments": [], "runtimeWorkspaceRoots": []],
                       ["threadId": "id", "input": [["type": "text", "text": "prompt", "text_elements": []]],
                        "environments": [], "runtimeWorkspaceRoots": [], "effort": "medium"]],
        "thread/unsubscribe": [["threadId": "id"]],
        "turn/interrupt": [["threadId": "id", "turnId": "id"]]
    ]

    static func validate(directory: URL) throws {
        let client = try document("ClientRequest.json", in: directory)
        let notification = try document("ServerNotification.json", in: directory)
        let server = try document("ServerRequest.json", in: directory)
        try check(client, methods: requests, outgoing: true)
        try check(client, methods: nestedRequests, requireAllMethods: false)
        try check(notification, methods: notifications)
        try check(server, methods: serverRequests)
        try check(notification, methods: nestedNotifications, requireAllMethods: false, selectedBranches: true)
        for (name, fields) in responseFields {
            let v2Name = "v2/" + name
            let response = try name == "InitializeResponse.json"
                ? document(name, in: directory, ifAbsent: "v1/" + name)
                : document(v2Name, in: directory)
            let definitions = response["definitions"] as? Object ?? [:]
            for (path, type) in fields {
                guard responsePathSchemas(path, in: response, definitions: definitions).contains(where: {
                    compatible($0, with: type, definitions: definitions, visited: [])
                }) else { throw Failure.unsupported }
            }
        }
        try checkDynamicToolItems(in: notification)
        try checkFinalAgentItem(in: notification)
        let toolResponse = try document("v2/DynamicToolCallResponse.json", in: directory,
                                        ifAbsent: "DynamicToolCallResponse.json")
        let toolDefinitions = toolResponse["definitions"] as? Object ?? [:]
        let toolReplies: [Object] = [true, false].map { success in
            ["success": success, "contentItems": [["type": "inputText", "text": "receipt"]]]
        }
        guard toolReplies.allSatisfy({
            accepts($0, schema: toolResponse, definitions: toolDefinitions, visited: [])
        }) else { throw Failure.unsupported }
        // A combined schema can declare exclusivity in oneOf and the types
        // in anyOf. One typed branch must describe both receipts we emit.
        let contentShapes: [Any] = [toolResponse] + Array((toolResponse["anyOf"] as? [Any] ?? []).prefix(64))
        let toolFields = ["success": "boolean", "contentItems": "array", "contentItems[].text": "string"]
        guard contentShapes.contains(where: { shape in
            toolReplies.allSatisfy { accepts($0, schema: shape, definitions: toolDefinitions, visited: []) } &&
            toolFields.allSatisfy { field, type in
                pathSchemas(field, in: shape, definitions: toolDefinitions).contains {
                    compatible($0, with: type, definitions: toolDefinitions, visited: [])
                }
            }
        }) else { throw Failure.unsupported }
        try literal("chatgpt", at: "type", method: "account/login/start", in: client)
        try literal("apiKey", at: "type", method: "account/login/start", in: client)
        let loginResponse = try document("v2/LoginAccountResponse.json", in: directory)
        let loginDefinitions = loginResponse["definitions"] as? Object ?? [:]
        guard let loginBranches = loginResponse["oneOf"] as? [Any],
              loginBranches.filter({ branch in
                  fieldSchemas("type", in: branch, definitions: loginDefinitions, visited: []).contains {
                      declares("apiKey", schema: $0, definitions: loginDefinitions, visited: [])
                  }
              }).count == 1 else { throw Failure.unsupported }
        try literal("read-only", at: "sandbox", method: "thread/start", in: client)
        try literal("danger-full-access", at: "sandbox", method: "thread/start", in: client)
        try literal("never", at: "approvalPolicy", method: "thread/start", in: client)
        try literal("disabled", at: "status", method: "remoteControl/status/changed", in: notification)
        try literal("text", at: "input[].type", method: "turn/start", in: client)
        try literal("namespace", at: "dynamicTools[].type", method: "thread/start", in: client)
        try literal("function", at: "dynamicTools[].tools[].type", method: "thread/start", in: client)
        let threadResponse = try document("v2/ThreadStartResponse.json", in: directory)
        let responseDefinitions = threadResponse["definitions"] as? Object ?? [:]
        guard pathSchemas("sandbox.type", in: threadResponse, definitions: responseDefinitions).contains(where: {
            allows("readOnly", schema: $0, definitions: responseDefinitions, visited: [])
        }),
              pathSchemas("sandbox.type", in: threadResponse, definitions: responseDefinitions).contains(where: {
                  allows("dangerFullAccess", schema: $0, definitions: responseDefinitions, visited: [])
              }) else { throw Failure.unsupported }
    }

    private static func checkDynamicToolItems(in document: Object) throws {
        for method in ["item/started", "item/completed"] {
            let (item, definitions) = try itemBranch("dynamicToolCall", method: method, path: "params.item", in: document)
            let fields = ["id": "string", "tool": "string", "namespace": "string", "status": "string",
                          "contentItems": "array", "contentItems[].text": "string", "success": "boolean",
                          "arguments": "any"]
            for (path, type) in fields {
                guard pathSchemas(path, in: item, definitions: definitions).contains(where: {
                    compatible($0, with: type, definitions: definitions, visited: [])
                }) else { throw Failure.unsupported }
            }
            guard pathSchemas("contentItems[].type", in: item, definitions: definitions).contains(where: {
                allows("inputText", schema: $0, definitions: definitions, visited: [])
            }) else { throw Failure.unsupported }
        }
    }

    private static func checkFinalAgentItem(in document: Object) throws {
        let (item, definitions) = try itemBranch("agentMessage", method: "turn/completed",
                                                 path: "params.turn.items[]", in: document)
        guard pathSchemas("text", in: item, definitions: definitions).contains(where: {
            compatible($0, with: "string", definitions: definitions, visited: [])
        }) else { throw Failure.unsupported }
    }

    private static func itemBranch(_ type: String, method: String, path: String,
                                   in document: Object) throws -> (Any, Object) {
        guard let variants = document["oneOf"] as? [Object], let definitions = document["definitions"] as? Object,
              let notification = variants.first(where: {
                  pathSchemas("method", in: $0, definitions: definitions).contains {
                      declares(method, schema: $0, definitions: definitions, visited: [])
                  }
              }) else { throw Failure.unsupported }
        let items = pathSchemas(path, in: notification, definitions: definitions)
            .flatMap { alternatives($0, definitions: definitions, visited: []) }
            .filter { item in
                pathSchemas("type", in: item, definitions: definitions).contains {
                    declares(type, schema: $0, definitions: definitions, visited: [])
                }
            }
        guard items.count == 1, let item = items.first else { throw Failure.unsupported }
        return (item, definitions)
    }

    private static func alternatives(_ schema: Any, definitions: Object, visited: Set<String>) -> [Any] {
        guard let object = schema as? Object else { return [] }
        if let reference = object["$ref"] as? String {
            guard reference.hasPrefix("#/definitions/"), visited.count < 32, !visited.contains(reference),
                  let next = definitions[String(reference.dropFirst("#/definitions/".count))] else { return [] }
            return alternatives(next, definitions: definitions, visited: visited.union([reference]))
        }
        guard let choices = object["oneOf"] as? [Any] else { return [schema] }
        // Item branches are shallow; referenced alternatives may not recursively fan out.
        return Array(choices.prefix(64))
    }

    private static func document(_ name: String, in directory: URL, ifAbsent alternate: String? = nil) throws -> Object {
        let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let root = open(directory.path, directoryFlags)
        guard root >= 0 else { throw Failure.unsupported }
        defer { Darwin.close(root) }
        let nested = name.hasPrefix("v1/") || name.hasPrefix("v2/")
        let parent = nested ? openat(root, String(name.prefix(2)), directoryFlags) : root
        guard parent >= 0 else { throw Failure.unsupported }
        defer { if nested { Darwin.close(parent) } }
        let leaf = nested ? String(name.dropFirst(3)) : name
        let descriptor = openat(parent, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        // Generators may publish a wire schema at another known location.
        // Apply the same strict parsing and wire checks to either file.
        if descriptor < 0, errno == ENOENT, let alternate {
            return try document(alternate, in: directory)
        }
        guard descriptor >= 0 else { throw Failure.unsupported }
        let source = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? source.close() }
        var info = stat()
        let max = 4_194_304
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= max,
              let data = try source.read(upToCount: max + 1), data.count == info.st_size,
              (try? NativeSubscriptionStrictJSON.validate(data, maximumBytes: max)) != nil,
              let object = try? JSONSerialization.jsonObject(with: data) as? Object else { throw Failure.unsupported }
        return object
    }

    private static func check(_ document: Object, methods: [String: [String: String]], requireAllMethods: Bool = true,
                              outgoing: Bool = false, selectedBranches: Bool = false) throws {
        guard let variants = document["oneOf"] as? [Object], variants.count <= 512,
              let definitions = document["definitions"] as? Object, definitions.count <= 2_048 else { throw Failure.unsupported }
        var found = Set<String>()
        for variant in variants {
            guard let properties = variant["properties"] as? Object,
                  let method = properties["method"] as? Object,
                  let names = method["enum"] as? [String], names.count == 1,
                  let name = names.first, name.utf8.count <= 256 else { throw Failure.unsupported }
            guard methods[name] != nil else { continue } // Additive vendor methods have no Fusion authority.
            guard found.insert(name).inserted, let params = properties["params"], let fields = methods[name] else {
                throw Failure.unsupported
            }
            if outgoing {
                guard let examples = requestExamples[name], examples.allSatisfy({ params in
                    accepts(["id": 1, "method": name, "params": params], schema: variant,
                            definitions: definitions, visited: [])
                }) else {
                    throw Failure.unsupported
                }
            }
            for (field, type) in fields {
                let candidates = selectedBranches
                    ? responsePathSchemas(field, in: params, definitions: definitions)
                    : pathSchemas(field, in: params, definitions: definitions)
                guard !candidates.isEmpty,
                      candidates.contains(where: { compatible($0, with: type, definitions: definitions, visited: []) }) else {
                    throw Failure.unsupported
                }
            }
        }
        guard !requireAllMethods || found.count == methods.count else { throw Failure.unsupported }
    }

    private static func accepts(_ value: Any, schema: Any, definitions: Object, visited: Set<String>) -> Bool {
        if let allowed = schema as? Bool { return allowed }
        guard let shape = schema as? Object else { return false }
        if let reference = shape["$ref"] as? String {
            guard reference.hasPrefix("#/definitions/"), !visited.contains(reference), visited.count < 32,
                  let next = definitions[String(reference.dropFirst("#/definitions/".count))] else { return false }
            return accepts(value, schema: next, definitions: definitions, visited: visited.union([reference]))
        }
        guard shape["oneOf"] == nil || shape["oneOf"] is [Any],
              shape["anyOf"] == nil || shape["anyOf"] is [Any],
              shape["allOf"] == nil || shape["allOf"] is [Any],
              shape["required"] == nil || shape["required"] is [String],
              Set(shape.keys).isDisjoint(with: ["not", "if", "then", "else", "contains", "uniqueItems",
                                               "patternProperties", "propertyNames", "dependencies", "dependentRequired",
                                               "dependentSchemas", "multipleOf", "exclusiveMinimum", "exclusiveMaximum",
                                               "pattern"]) else { return false }
        if let choices = shape["oneOf"] as? [Any] {
            guard choices.count <= 64, choices.filter({
                accepts(value, schema: $0, definitions: definitions, visited: visited)
            }).count == 1 else { return false }
        }
        if let choices = shape["anyOf"] as? [Any] {
            guard choices.count <= 64, choices.contains(where: {
                accepts(value, schema: $0, definitions: definitions, visited: visited)
            }) else { return false }
        }
        if let choices = shape["allOf"] as? [Any] {
            guard choices.count <= 64, choices.allSatisfy({
                accepts(value, schema: $0, definitions: definitions, visited: visited)
            }) else { return false }
        }
        if let constant = shape["const"], !sameJSON(value, constant) { return false }
        if let allowed = shape["enum"] as? [Any], !allowed.contains(where: { sameJSON(value, $0) }) { return false }
        if let types = shape["type"] as? [String], !types.contains(where: { matches(value, type: $0) }) { return false }
        if let type = shape["type"] as? String, !matches(value, type: type) { return false }
        if let format = shape["format"] as? String {
            guard let number = value as? Int, ["int64", "uint", "uint16", "uint32", "uint64"].contains(format),
                  !format.hasPrefix("uint") || number >= 0,
                  format != "uint16" || number <= 65_535,
                  format != "uint32" || number <= 4_294_967_295 else { return false }
        }
        if let text = value as? String {
            if let minimum = shape["minLength"] as? Int, text.unicodeScalars.count < minimum { return false }
            if let maximum = shape["maxLength"] as? Int, text.unicodeScalars.count > maximum { return false }
        }
        if let number = value as? Int {
            if let minimum = shape["minimum"] as? Int, number < minimum { return false }
            if let maximum = shape["maximum"] as? Int, number > maximum { return false }
        }
        if let object = value as? Object {
            guard Set(shape["required"] as? [String] ?? []).isSubset(of: Set(object.keys)) else { return false }
            if let minimum = shape["minProperties"] as? Int, object.count < minimum { return false }
            if let maximum = shape["maxProperties"] as? Int, object.count > maximum { return false }
            let properties = shape["properties"] as? Object ?? [:]
            return object.allSatisfy { key, item in
                guard let property = properties[key] ?? shape["additionalProperties"] else { return true }
                return accepts(item, schema: property, definitions: definitions, visited: visited)
            }
        }
        if let array = value as? [Any] {
            if let minimum = shape["minItems"] as? Int, array.count < minimum { return false }
            if let maximum = shape["maxItems"] as? Int, array.count > maximum { return false }
            if let items = shape["items"] {
                return array.allSatisfy { accepts($0, schema: items, definitions: definitions, visited: visited) }
            }
        }
        return true
    }

    private static func sameJSON(_ lhs: Any, _ rhs: Any) -> Bool {
        guard let left = try? JSONSerialization.data(withJSONObject: lhs, options: [.sortedKeys, .fragmentsAllowed]),
              let right = try? JSONSerialization.data(withJSONObject: rhs, options: [.sortedKeys, .fragmentsAllowed]) else { return false }
        return left == right
    }

    private static func matches(_ value: Any, type: String) -> Bool {
        switch type {
        case "object": return value is Object
        case "array": return value is [Any]
        case "string": return value is String
        case "boolean": return (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
        case "integer": return value is Int
        case "number": return value is NSNumber
        case "null": return value is NSNull
        default: return false
        }
    }

    private static func responsePathSchemas(_ path: String, in schema: Any, definitions: Object) -> [Any] {
        let components = path.split(separator: ".").map(String.init)
        func selected(_ schema: Any, visited: Set<String>) -> [Any] {
            guard let object = schema as? Object else { return [] }
            if let reference = object["$ref"] as? String, reference.hasPrefix("#/definitions/"),
               !visited.contains(reference), visited.count < 32,
               let next = definitions[String(reference.dropFirst("#/definitions/".count))] {
                return selected(next, visited: visited.union([reference]))
            }
            if let branches = object["oneOf"] as? [Any] {
                for discriminator in ["chatgpt", "readOnly"] {
                    let matches = branches.filter {
                        fieldSchemas("type", in: $0, definitions: definitions, visited: []).contains {
                            declares(discriminator, schema: $0, definitions: definitions, visited: [])
                        }
                    }
                    if !matches.isEmpty { return matches.count == 1 ? selected(matches[0], visited: visited) : [] }
                }
                return branches.flatMap { selected($0, visited: visited) }
            }
            if let branches = object["anyOf"] as? [Any] { return branches.flatMap { selected($0, visited: visited) } }
            return [schema]
        }
        return components.reduce([schema]) { candidates, component in
            candidates.flatMap { candidate in
                selected(candidate, visited: []).flatMap { shape -> [Any] in
                    let name = component.hasSuffix("[]") ? String(component.dropLast(2)) : component
                    let fields = fieldSchemas(name, in: shape, definitions: definitions, visited: [])
                    return component.hasSuffix("[]") ? fields.flatMap {
                        itemSchemas(in: $0, definitions: definitions, visited: [])
                    } : fields
                }
            }
        }
    }

    private static func declares(_ value: String, schema: Any, definitions: Object, visited: Set<String>) -> Bool {
        guard let object = schema as? Object else { return false }
        if let names = object["enum"] as? [String] { return names == [value] }
        if let reference = object["$ref"] as? String, reference.hasPrefix("#/definitions/"),
           !visited.contains(reference), visited.count < 32,
           let next = definitions[String(reference.dropFirst("#/definitions/".count))] {
            return declares(value, schema: next, definitions: definitions, visited: visited.union([reference]))
        }
        return false
    }

    private static func literal(_ value: String, at field: String, method name: String, in document: Object) throws {
        guard let variants = document["oneOf"] as? [Object], let definitions = document["definitions"] as? Object,
              let variant = variants.first(where: { variant in
                  guard let properties = variant["properties"] as? Object,
                        let method = properties["method"] as? Object,
                        let names = method["enum"] as? [String] else { return false }
                  return names == [name]
              }), let properties = variant["properties"] as? Object, let params = properties["params"],
              pathSchemas(field, in: params, definitions: definitions).contains(where: {
                  allows(value, schema: $0, definitions: definitions, visited: [])
              }) else { throw Failure.unsupported }
    }

    private static func fieldSchemas(_ field: String, in schema: Any, definitions: Object, visited: Set<String>) -> [Any] {
        guard let object = schema as? Object else { return [] }
        if let properties = object["properties"] as? Object, let value = properties[field] { return [value] }
        if let reference = object["$ref"] as? String, reference.hasPrefix("#/definitions/"),
           !visited.contains(reference), visited.count < 32,
           let next = definitions[String(reference.dropFirst("#/definitions/".count))] {
            return fieldSchemas(field, in: next, definitions: definitions, visited: visited.union([reference]))
        }
        let choices = (object["oneOf"] as? [Any]) ?? (object["anyOf"] as? [Any]) ?? (object["allOf"] as? [Any]) ?? []
        return choices.prefix(64).flatMap { fieldSchemas(field, in: $0, definitions: definitions, visited: visited) }
    }

    private static func pathSchemas(_ path: String, in schema: Any, definitions: Object) -> [Any] {
        path.split(separator: ".").reduce([schema]) { candidates, component in
            let name = String(component)
            if name.hasSuffix("[]") {
                return candidates.flatMap { fieldSchemas(String(name.dropLast(2)), in: $0, definitions: definitions, visited: []) }
                    .flatMap { itemSchemas(in: $0, definitions: definitions, visited: []) }
            }
            return candidates.flatMap { fieldSchemas(name, in: $0, definitions: definitions, visited: []) }
        }
    }

    private static func itemSchemas(in schema: Any, definitions: Object, visited: Set<String>) -> [Any] {
        guard let object = schema as? Object else { return [] }
        if let items = object["items"] { return [items] }
        if let reference = object["$ref"] as? String, reference.hasPrefix("#/definitions/"),
           !visited.contains(reference), visited.count < 32,
           let next = definitions[String(reference.dropFirst("#/definitions/".count))] {
            return itemSchemas(in: next, definitions: definitions, visited: visited.union([reference]))
        }
        let choices = (object["oneOf"] as? [Any]) ?? (object["anyOf"] as? [Any]) ?? (object["allOf"] as? [Any]) ?? []
        return choices.prefix(64).flatMap { itemSchemas(in: $0, definitions: definitions, visited: visited) }
    }

    private static func compatible(_ schema: Any, with expected: String, definitions: Object, visited: Set<String>) -> Bool {
        if expected == "any" { return true }
        guard let object = schema as? Object else { return false }
        if let types = object["type"] as? [String], types.contains(expected) { return true }
        if object["type"] as? String == expected { return true }
        if let reference = object["$ref"] as? String, reference.hasPrefix("#/definitions/"),
           !visited.contains(reference), visited.count < 32,
           let next = definitions[String(reference.dropFirst("#/definitions/".count))] {
            return compatible(next, with: expected, definitions: definitions, visited: visited.union([reference]))
        }
        let choices = (object["oneOf"] as? [Any]) ?? (object["anyOf"] as? [Any]) ?? (object["allOf"] as? [Any]) ?? []
        return choices.prefix(64).contains { compatible($0, with: expected, definitions: definitions, visited: visited) }
    }

    private static func allows(_ value: String, schema: Any, definitions: Object, visited: Set<String>) -> Bool {
        guard let object = schema as? Object else { return false }
        if let choices = object["enum"] as? [String] { return choices.contains(value) }
        if let reference = object["$ref"] as? String, reference.hasPrefix("#/definitions/"),
           !visited.contains(reference), visited.count < 32,
           let next = definitions[String(reference.dropFirst("#/definitions/".count))] {
            return allows(value, schema: next, definitions: definitions, visited: visited.union([reference]))
        }
        let choices = (object["oneOf"] as? [Any]) ?? (object["anyOf"] as? [Any]) ?? (object["allOf"] as? [Any]) ?? []
        if !choices.isEmpty { return choices.prefix(64).contains { allows(value, schema: $0, definitions: definitions, visited: visited) } }
        return compatible(object, with: "string", definitions: definitions, visited: visited)
    }
}
