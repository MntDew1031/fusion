import CryptoKit
import Foundation

/// Representation policy, never a grant. Provider admission and the original
/// project grant independently constrain the tools that can use this projection.
enum NativeSubscriptionProjectionStrategy: Sendable {
    case nativeReceiptText, claudeWholeFileBlocks, claudeCommandReceipt
}

/// Immutable, native-derived result representation. The private initializer
/// prevents adapters from supplying their own success, source, blocks or counts.
final class NativeSubscriptionToolProjection: Sendable {
    enum Form: Sendable { case nativeReceiptText, claudeWholeFileBlocks, claudeCommandFailurePreview }
    let form: Form
    let nativeCallID: String
    let nativeSuccess: Bool
    let sourceReceiptUTF8: Data
    let sourceReceiptSHA256: Data
    let publicationFence: NativeWorkspacePublicationFence
    let textBlocks: [String]
    var projectedTextUTF16Units: Int { textBlocks.reduce(0) { $0 + $1.utf16.count } }
    var projectedTextUTF8Bytes: Int { textBlocks.reduce(0) { $0 + $1.utf8.count } }

    private init(form: Form, call: NativeWorkspaceToolCall, result: NativeWorkspaceToolResult,
                 fence: NativeWorkspacePublicationFence, blocks: [String]) {
        self.form = form; nativeCallID = call.callID; nativeSuccess = result.success
        sourceReceiptUTF8 = Data(result.output.utf8)
        sourceReceiptSHA256 = Data(SHA256.hash(data: sourceReceiptUTF8))
        publicationFence = fence; textBlocks = blocks
    }

    private init(browserCall call: NativeBrowserToolCall, result: NativeBrowserToolResult,
                 fence: NativeWorkspacePublicationFence) {
        form = .nativeReceiptText; nativeCallID = call.callID; nativeSuccess = result.success
        sourceReceiptUTF8 = Data(result.output.utf8)
        sourceReceiptSHA256 = Data(SHA256.hash(data: sourceReceiptUTF8))
        publicationFence = fence; textBlocks = [result.output]
    }

    static func browser(call: NativeBrowserToolCall, result: NativeBrowserToolResult,
                        configuration: NativeBrowserConfiguration,
                        fence: NativeWorkspacePublicationFence) throws -> NativeSubscriptionToolProjection {
        try call.validate(configuration: configuration)
        guard result.permit.authorize(), fence.authorize(grantID: fence.grantID) else {
            throw NativeSubscriptionToolError.stale
        }
        guard result.output.utf8.count <= (result.success ? NativeBrowserToolLimits.maximumResultBytes : 4096),
              !result.output.contains("\0"), result.success || result.afterDelivery == nil else {
            throw NativeSubscriptionToolError.limit
        }
        if result.success {
            let output = Data(result.output.utf8)
            if call.toolName == "browser_take_screenshot" {
                try NativeBrowserScreenshotReceipt.validate(output, for: call)
            } else {
                try NativeSubscriptionStrictJSON.validate(output, maximumBytes: NativeBrowserToolLimits.maximumResultBytes)
            }
        }
        return .init(browserCall: call, result: result, fence: fence)
    }

    static func make(call: NativeWorkspaceToolCall, result: NativeWorkspaceToolResult,
                     configuration: NativeWorkspaceConfiguration,
                     expectedPublicationFence: NativeWorkspacePublicationFence,
                     strategy: NativeSubscriptionProjectionStrategy,
                     capability: NativeSubscriptionWorkspaceCapability = .reads,
                     commandExecuted: Bool = false) throws -> NativeSubscriptionToolProjection {
        guard configuration.version == 1 else { throw NativeSubscriptionToolError.unsupported }
        _ = try NativeWorkspaceConfiguration(grantID: configuration.grantId, tools: configuration.tools,
                                             projectName: configuration.projectName, allowsOutsidePaths: configuration.allowsOutsidePaths,
                                             allowsOutsideEdits: configuration.allowsOutsideEdits,
                                             dockerApprovalMode: configuration.dockerApprovalMode)
        try call.validate(configuration: configuration)
        let catalog = try NativeSubscriptionToolCatalog(configuration: configuration, capability: capability)
        try catalog.validate(call.toolName)
        if strategy == .claudeCommandReceipt {
            guard call.toolName == "runCommand" else { throw NativeSubscriptionToolError.unsupported }
        }
        if NativeSubscriptionToolCatalog.mutationNames.contains(call.toolName) {
            guard strategy == .nativeReceiptText else { throw NativeSubscriptionToolError.unsupported }
        }
        if call.toolName == "runCommand" {
            guard strategy == .nativeReceiptText || strategy == .claudeCommandReceipt else { throw NativeSubscriptionToolError.unsupported }
        }
        guard result.publicationFence === expectedPublicationFence,
              expectedPublicationFence.grantID == configuration.grantId,
              expectedPublicationFence.authorize(grantID: call.grantID) else { throw NativeSubscriptionToolError.stale }
        guard result.output.utf8.count <= NativeWorkspaceToolLimits.maximumResultBytes, !result.output.contains("\0") else { throw NativeSubscriptionToolError.limit }
        guard !commandExecuted || call.toolName == "runCommand" else { throw NativeSubscriptionToolError.invalidPhase }
        try result.validateResult(for: call, commandExecuted: commandExecuted)
        if call.toolName == "runCommand" {
            try NativeSubscriptionCommandReceipt.validate(result: result, call: call, commandExecuted: commandExecuted)
        }
        let source = Data(result.output.utf8)
        if result.success { try NativeSubscriptionStrictJSON.validate(source, maximumBytes: NativeWorkspaceToolLimits.maximumResultBytes) }
        if result.success, NativeSubscriptionToolCatalog.mutationNames.contains(call.toolName) {
            try NativeSubscriptionMutationReceipt.validate(source, call: call, selected: result.selectedMutation)
        }
        _ = try result.readContextBytes(for: call)
        var blocks = [result.output]
        var form = Form.nativeReceiptText
        if strategy == .claudeCommandReceipt, !result.success,
           result.output.utf16.count > NativeClaudeCommandFailurePreview.maximumTextUTF16Units {
            // Only actual structured command evidence can become a preview. A
            // large pre-execution denial must not acquire a launch/result claim.
            guard commandExecuted else { throw NativeSubscriptionToolError.transfer }
            blocks = [try NativeClaudeCommandFailurePreview.make(source: source)]
            form = .claudeCommandFailurePreview
        }
        if result.success, call.toolName == "readFile" {
            guard let object = try JSONSerialization.jsonObject(with: source) as? [String:Any],
                  Set(object.keys) == ["path", "text", "byteCount", "sha256"] else { throw NativeSubscriptionToolError.invalidResult }
            let receipt = try JSONDecoder().decode(ReadReceipt.self, from: source)
            let raw = Data(receipt.text.utf8)
            let sha = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
            guard Data(receipt.path.utf8) == Data(call.arguments.path.utf8), raw.count == receipt.byteCount,
                  Data(sha.utf8) == Data(receipt.sha256.utf8) else { throw NativeSubscriptionToolError.invalidResult }
            if strategy == .claudeWholeFileBlocks {
                let metadata = ReadMetadata(path: receipt.path, byteCount: receipt.byteCount, sha256: receipt.sha256)
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                let encoded = try encoder.encode(metadata)
                blocks = [String(decoding: encoded, as: UTF8.self), receipt.text]
                let reconstructed = try JSONDecoder().decode(ReadMetadata.self, from: Data(blocks[0].utf8))
                guard Data(reconstructed.path.utf8) == Data(receipt.path.utf8), reconstructed.byteCount == raw.count,
                      Data(reconstructed.sha256.utf8) == Data(sha.utf8), Data(blocks[1].utf8) == raw else { throw NativeSubscriptionToolError.invalidResult }
                form = .claudeWholeFileBlocks
            }
        }
        guard expectedPublicationFence.authorize(grantID: call.grantID) else { throw NativeSubscriptionToolError.stale }
        return .init(form: form, call: call, result: result, fence: expectedPublicationFence, blocks: blocks)
    }

    func validateSource(call: NativeWorkspaceToolCall, result: NativeWorkspaceToolResult,
                        expectedPublicationFence: NativeWorkspacePublicationFence) throws {
        guard Data(nativeCallID.utf8) == Data(call.callID.utf8), nativeSuccess == result.success,
              sourceReceiptUTF8 == Data(result.output.utf8),
              publicationFence === expectedPublicationFence, result.publicationFence === expectedPublicationFence,
              expectedPublicationFence.authorize(grantID: call.grantID) else { throw NativeSubscriptionToolError.invalidResult }
    }

    private struct ReadReceipt: Decodable { let path: String; let text: String; let byteCount: Int; let sha256: String }
    private struct ReadMetadata: Codable { let path: String; let byteCount: Int; let sha256: String }
}

/// Pure pinned response encoding, not a connected transport or new capability.
/// Arbitrary payload bytes cannot be paired with a claimed projection/count.
struct NativeSubscriptionPreparedReply: Sendable {
    let identity: NativeSubscriptionVendorCallIdentity
    let projection: NativeSubscriptionToolProjection
    let bytes: Data
    private init(identity: NativeSubscriptionVendorCallIdentity, projection: NativeSubscriptionToolProjection, bytes: Data) {
        self.identity = identity; self.projection = projection; self.bytes = bytes
    }
    static func encode(identity: NativeSubscriptionVendorCallIdentity,
                       projection: NativeSubscriptionToolProjection) throws -> Self {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var bytes: Data
        switch identity.scope {
        case .codex:
            guard identity.message == nil, identity.outerControl == nil,
                  projection.form == .nativeReceiptText, projection.textBlocks.count == 1 else { throw NativeSubscriptionToolError.unsupported }
            bytes = try encoder.encode(CodexReply(id: WireID(value: identity.rpc), result: .init(success: projection.nativeSuccess,
                contentItems: projection.textBlocks.map { .init(type: "inputText", text: $0) })))
        case .claude:
            guard identity.message != nil, let outer = identity.outerControl else { throw NativeSubscriptionToolError.invalidIdentity }
            bytes = try encoder.encode(ClaudeReply(response: .init(request_id: outer.string, response: .init(mcp_response:
                .init(id: WireID(value: identity.rpc), result: .init(content: projection.textBlocks.map { .init(type: "text", text: $0) }, isError: !projection.nativeSuccess))))))
        }
        bytes.append(10)
        guard bytes.count <= 4_194_304 else { throw NativeSubscriptionToolError.transfer }
        return Self(identity: identity, projection: projection, bytes: bytes)
    }
    private struct WireID: Encodable {
        let value: NativeSubscriptionRPCID
        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch value { case .integer(let number): try container.encode(number); case .string(let string): try container.encode(string.string) }
        }
    }
    private struct Text: Encodable { let type: String; let text: String }
    private struct CodexReply: Encodable {
        let id: WireID; let result: Result
        struct Result: Encodable { let success: Bool; let contentItems: [Text] }
    }
    private struct ClaudeReply: Encodable {
        let type = "control_response"; let response: Response
        struct Response: Encodable {
            let subtype = "success"; let request_id: String; let response: Payload
            struct Payload: Encodable {
                let mcp_response: MCP
                struct MCP: Encodable {
                    let jsonrpc = "2.0"; let id: WireID; let result: Result
                    struct Result: Encodable { let content: [Text]; let isError: Bool }
                }
            }
        }
    }
}
