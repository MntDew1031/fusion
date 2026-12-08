import Foundation

/// Pure decoder for the pinned 0.149.1 dynamic callback. It neither establishes
/// process ownership nor dispatches tools. The caller supplies the admitted
/// process/session's exact scope; the common session validates grant and replay.
enum NativeCodexWorkspaceCall {
    static func decode(_ frame: Data, scope: NativeSubscriptionVendorScope,
                       catalog: NativeSubscriptionToolCatalog, namespace: String? = nil,
                       acceptsAdditiveFields: Bool = false) throws -> NativeSubscriptionVendorCall {
        guard case .codex(_, let thread, let turn) = scope else { throw NativeSubscriptionToolError.unsupported }
        guard namespace == nil || namespace == "fusion" else { throw NativeSubscriptionToolError.unsupported }
        let outer = try NativeSubscriptionStrictJSON.objectFields(frame)
        try requireKeys(outer, required: ["id", "method", "params"])
        if let rpc = outer[key("jsonrpc")] {
            guard try string(rpc) == Data("2.0".utf8) else { throw NativeSubscriptionToolError.invalidJSON }
        }
        guard try string(outer[key("method")]!) == Data("item/tool/call".utf8) else { throw NativeSubscriptionToolError.unsupported }
        let params = try NativeSubscriptionStrictJSON.objectFields(outer[key("params")]!)
        try requireKeys(params, required: ["threadId", "turnId", "callId", "tool", "arguments"])
        // Result-format offers are advisory; Fusion always returns its existing text receipt.
        guard try opaque(params[key("threadId")]!) == thread,
              try opaque(params[key("turnId")]!) == turn else { throw NativeSubscriptionToolError.invalidIdentity }
        if let namespace {
            guard let rawNamespace = params[key("namespace")],
                  try string(rawNamespace) == Data(namespace.utf8) else { throw NativeSubscriptionToolError.unsupported }
        } else if let rawNamespace = params[key("namespace")], rawNamespace != Data("null".utf8) {
            throw NativeSubscriptionToolError.unsupported
        }
        let wireName = try string(params[key("tool")]!)
        guard let nativeName = catalog.names.first(where: { Data(("fusion_" + $0).utf8) == wireName }) else {
            throw NativeSubscriptionToolError.unsupported
        }
        let arguments = params[key("arguments")]!
        // Retain the original argument bytes. Re-encoding a dictionary can lose
        // number precision, escape representation or canonically distinct keys.
        _ = try NativeSubscriptionStrictJSON.objectFields(arguments,
            maximumBytes: NativeSubscriptionToolArgumentLimits.perCallUTF8Bytes)
        let identity = NativeSubscriptionVendorCallIdentity(scope: scope, rpc: try rpcID(outer[key("id")]!),
            call: try opaque(params[key("callId")]!), message: nil, outerControl: nil)
        return .init(identity: identity, nativeToolName: nativeName, argumentsJSON: arguments)
    }

    private static func key(_ value: String) -> Data { Data(value.utf8) }
    private static func string(_ data: Data) throws -> Data {
        do { return Data(try JSONDecoder().decode(String.self, from: data).utf8) }
        catch { throw NativeSubscriptionToolError.invalidJSON }
    }
    private static func opaque(_ data: Data) throws -> NativeSubscriptionOpaqueID {
        let bytes = try string(data)
        return try .init(String(decoding: bytes, as: UTF8.self))
    }
    static func rpcID(_ data: Data) throws -> NativeSubscriptionRPCID {
        if data.first == 34 { return .string(try opaque(data)) }
        // Integer grammar is preserved from original bytes. Never coerce a Bool,
        // fractional NSNumber or rounded floating-point value into an RPC ID.
        guard let token = String(data: data, encoding: .utf8), let integer = Int64(token) else {
            throw NativeSubscriptionToolError.invalidIdentity
        }
        return .integer(integer)
    }
    private static func requireKeys(_ fields: [Data: Data], required: [String]) throws {
        guard Set(required.map(key)).isSubset(of: Set(fields.keys)) else { throw NativeSubscriptionToolError.invalidJSON }
    }
}

/// A scoped, replay-reserved request that has no native execution admission.
/// Only the transport may publish this fixed denial; it carries no vendor text.
struct NativeCodexRequestRefusal: Error {
    static let toolMessage = "Fusion has not admitted this tool call."
    let bytes: Data
    let method: String
    let isTool: Bool

    init(rawID: Data, method: String) throws {
        _ = try NativeCodexWorkspaceCall.rpcID(rawID)
        self.method = method
        isTool = method == "item/tool/call"
        let body: [String: Any] = isTool
            ? ["result": ["success": false, "contentItems": [["type": "inputText", "text": Self.toolMessage]]]]
            : ["error": ["code": -32601, "message": "Fusion has not admitted this operation."]]
        let encoded = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        var frame = Data("{\"id\":".utf8); frame.append(rawID); frame.append(44)
        frame.append(encoded.dropFirst()); frame.append(10)
        bytes = frame
    }
}
