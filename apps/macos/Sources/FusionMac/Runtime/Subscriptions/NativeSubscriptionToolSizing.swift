import Foundation

/// Swift counterpart of Runtime/mastra-engine.ts NATIVE_WORKSPACE_ARGUMENT_LIMITS.
/// Existing NativeWorkspaceToolLimits owns all result/read/file/call constants.
enum NativeSubscriptionToolArgumentLimits {
    static let perCallUTF8Bytes = 2_097_152
    static let perTurnUTF8Bytes = 8_388_608
}

struct NativeSubscriptionTransferLimits: Sendable {
    let frameBytes: Int
    let replyBytesPerTurn: Int
    let maximumProjectedTextUTF16Units: Int
    init(frameBytes: Int, replyBytesPerTurn: Int, maximumProjectedTextUTF16Units: Int) throws {
        guard (1...4_194_304).contains(frameBytes), (1...33_554_432).contains(replyBytesPerTurn),
              (1...2_097_152).contains(maximumProjectedTextUTF16Units) else { throw NativeSubscriptionToolError.limit }
        self.frameBytes = frameBytes; self.replyBytesPerTurn = replyBytesPerTurn; self.maximumProjectedTextUTF16Units = maximumProjectedTextUTF16Units
    }
}

struct NativeSubscriptionToolLedger: Sendable {
    private(set) var calls = 0
    private(set) var argumentBytes = 0
    private(set) var resultBytes = 0
    private(set) var readBytes = 0
    private(set) var replyBytes = 0
    mutating func admitArguments(_ bytes: Int) throws {
        guard bytes >= 0, bytes <= NativeSubscriptionToolArgumentLimits.perCallUTF8Bytes,
              calls < NativeWorkspaceToolLimits.maximumCalls,
              argumentBytes <= NativeSubscriptionToolArgumentLimits.perTurnUTF8Bytes - bytes else { throw NativeSubscriptionToolError.limit }
        calls += 1; argumentBytes += bytes
    }
    mutating func admitResult(_ result: NativeWorkspaceToolResult, call: NativeWorkspaceToolCall, commandExecuted: Bool = false) throws {
        let size = result.output.utf8.count
        guard size <= NativeWorkspaceToolLimits.maximumResultBytes, !result.output.contains("\0") else { throw NativeSubscriptionToolError.limit }
        try result.validateResult(for: call, commandExecuted: commandExecuted)
        if result.success { try NativeSubscriptionStrictJSON.validate(Data(result.output.utf8), maximumBytes: NativeWorkspaceToolLimits.maximumResultBytes) }
        let read = try result.readContextBytes(for: call)
        guard resultBytes <= NativeWorkspaceToolLimits.maximumResultBytesPerTurn - size,
              readBytes <= NativeWorkspaceToolLimits.maximumReadContextBytes - read else { throw NativeSubscriptionToolError.limit }
        resultBytes += size; readBytes += read
    }
    mutating func admitReply(_ reply: NativeSubscriptionPreparedReply, projection: NativeSubscriptionToolProjection,
                            limits: NativeSubscriptionTransferLimits) throws {
        guard reply.projection === projection, !reply.bytes.isEmpty,
              reply.bytes.count <= limits.frameBytes, projection.projectedTextUTF16Units <= limits.maximumProjectedTextUTF16Units,
              replyBytes <= limits.replyBytesPerTurn - reply.bytes.count else { throw NativeSubscriptionToolError.transfer }
        replyBytes += reply.bytes.count
    }
}
