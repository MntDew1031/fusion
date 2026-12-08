import Foundation
import FusionCore

struct NativeBrowserChatHistoryBridge: Sendable {
    let begin: @Sendable (NativeBrowserToolCall) async throws -> Void
    let commit: @Sendable (NativeBrowserToolCall, NativeBrowserToolResult) async throws -> Void
    let resolve: @Sendable (String, NativeChatToolDelivery) async throws -> Void
    var recordRendererTermination: @MainActor @Sendable (UUID, Bool) -> Void = { _, _ in }
}

/// Host observations only; persistence conveys no browser or workspace authority.
enum NativeBrowserChatHistoryCapture {
    @MainActor
    static func bridge(library: NativeChatLibraryService, owner: NativeChatRunOwner) -> NativeBrowserChatHistoryBridge {
        .init(begin: { call in
            do {
                _ = try await library.beginToolCall(owner: owner, callID: call.callID, toolName: call.toolName)
            } catch { throw NativeChatToolHistoryCapture.storageFailure }
        }, commit: { call, result in
            let outcome = try validatedOutcome(call: call, result: result, observedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000))
            do {
                _ = try await library.recordToolOutcome(owner: owner, callID: call.callID, outcome: outcome)
            } catch { throw NativeChatToolHistoryCapture.storageFailure }
        }, resolve: { callID, delivery in
            do {
                _ = try await library.resolveToolDelivery(owner: owner, callID: callID, delivery: delivery)
            } catch { throw NativeChatToolHistoryCapture.storageFailure }
        }, recordRendererTermination: { [weak library] id, retrying in
            library?.recordBrowserRendererTermination(owner: owner, id: id, retrying: retrying)
        })
    }

    static func validatedOutcome(call: NativeBrowserToolCall, result: NativeBrowserToolResult,
                                 observedAtMilliseconds: Int64) throws -> NativeChatToolOutcome {
        guard result.output.utf8.count <= (result.success ? NativeBrowserToolLimits.maximumResultBytes : 4_096),
              !result.output.contains("\0"),
              result.success == (result.outcomeStatus == .completed) else { throw NativeRuntimeError.malformedResponse }
        if call.toolName == "browser_take_screenshot", result.success {
            try NativeBrowserScreenshotReceipt.validate(Data(result.output.utf8), for: call)
        }
        return try .init(status: result.outcomeStatus, observedAtMilliseconds: observedAtMilliseconds,
            output: .init(browserObservedUTF8: result.output))
    }
}
