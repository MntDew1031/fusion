import Foundation

/// Pure decoder for the pinned 2.1.133 SDK MCP tool callback. The caller must
/// supply an admitted Claude process/session and the corresponding streamed
/// assistant message/tool-use identity. This does not establish that association,
/// validate streamed argument equivalence, dispatch a tool or grant access.
enum NativeClaudeWorkspaceCall {
    static func decode(_ frame: Data, scope: NativeSubscriptionVendorScope,
                       messageID: NativeSubscriptionOpaqueID, toolUseID: NativeSubscriptionOpaqueID,
                       expectedNativeToolName: String,
                       catalog: NativeSubscriptionToolCatalog,
                       protocolProfile: NativeClaudeProtocolProfile = .pinned2_1_133) throws -> NativeSubscriptionVendorCall {
        func fields(_ data: Data, keys: [String]) throws -> [Data: Data] {
            try Self.fields(data, keys: keys, allowsMetadata: protocolProfile.isCandidate)
        }
        guard case .claude = scope else { throw NativeSubscriptionToolError.unsupported }
        try catalog.validate(expectedNativeToolName)
        let outer = try fields(frame, keys: ["type", "request_id", "request"])
        guard try string(outer[key("type")]!) == Data("control_request".utf8) else {
            throw NativeSubscriptionToolError.unsupported
        }
        let controlID = try opaque(outer[key("request_id")]!)
        let request = try fields(outer[key("request")]!, keys: ["subtype", "server_name", "message"])
        guard try string(request[key("subtype")]!) == Data("mcp_message".utf8),
              try string(request[key("server_name")]!) == Data("fusion".utf8) else {
            throw NativeSubscriptionToolError.unsupported
        }
        let message = try fields(request[key("message")]!, keys: ["jsonrpc", "id", "method", "params"])
        guard try string(message[key("jsonrpc")]!) == Data("2.0".utf8),
              try string(message[key("method")]!) == Data("tools/call".utf8) else {
            throw NativeSubscriptionToolError.unsupported
        }
        let rpc = try rpcID(message[key("id")]!)
        let params = try fields(message[key("params")]!, keys: ["name", "arguments", "_meta"])
        guard try string(params[key("name")]!) == Data(expectedNativeToolName.utf8) else {
            throw NativeSubscriptionToolError.invalidIdentity
        }
        let meta = try fields(params[key("_meta")]!, keys: ["claudecode/toolUseId", "progressToken"])
        guard try opaque(meta[key("claudecode/toolUseId")]!) == toolUseID,
              try rpcID(meta[key("progressToken")]!) == rpc else {
            throw NativeSubscriptionToolError.invalidIdentity
        }
        let arguments = params[key("arguments")]!
        _ = try NativeSubscriptionStrictJSON.objectFields(arguments,
            maximumBytes: NativeSubscriptionToolArgumentLimits.perCallUTF8Bytes)
        return .init(identity: .init(scope: scope, rpc: rpc, call: toolUseID,
                                    message: messageID, outerControl: controlID),
                     nativeToolName: expectedNativeToolName, argumentsJSON: arguments)
    }

    private static func key(_ value: String) -> Data { Data(value.utf8) }
    private static func fields(_ data: Data, keys: [String], allowsMetadata: Bool) throws -> [Data: Data] {
        let result = try NativeSubscriptionStrictJSON.objectFields(data)
        guard allowsMetadata ? Set(keys.map(key)).isSubset(of: Set(result.keys)) : Set(result.keys) == Set(keys.map(key)) else { throw NativeSubscriptionToolError.invalidJSON }
        return result
    }
    private static func string(_ data: Data) throws -> Data {
        do { return Data(try JSONDecoder().decode(String.self, from: data).utf8) }
        catch { throw NativeSubscriptionToolError.invalidJSON }
    }
    private static func opaque(_ data: Data) throws -> NativeSubscriptionOpaqueID {
        try .init(String(decoding: string(data), as: UTF8.self))
    }
    private static func rpcID(_ data: Data) throws -> NativeSubscriptionRPCID {
        if data.first == 34 { return .string(try opaque(data)) }
        guard let token = String(data: data, encoding: .utf8), let integer = Int64(token) else {
            throw NativeSubscriptionToolError.invalidIdentity
        }
        return .integer(integer)
    }
}
