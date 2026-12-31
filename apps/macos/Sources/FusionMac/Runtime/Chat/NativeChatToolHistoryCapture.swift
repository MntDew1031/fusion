import Foundation
import FusionCore

/// Ephemeral proof of a native write boundary, scoped to one captured run.
/// Sealing closes publication as well as freezing evidence; the library and
/// workspace fences can otherwise be revoked at different points during Stop.
final class NativeChatToolPublicationEvidence: @unchecked Sendable {
    struct Call: Sendable {
        let toolName: String
        let relativePath: String
        var delivery: NativeChatToolDelivery
    }

    private let lock = NSLock()
    private var calls: [String: Call] = [:]
    private var sealed = false
    // This private write authority is reserved before native dispatch. It is
    // never a workspace grant and is used only by retained terminal operations.
    let retentionFence = try! NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())

    func begin(_ call: NativeWorkspaceToolCall) throws {
        try lock.withLock {
            guard !sealed else { throw NativeRuntimeError.cancelled }
            if let prior = calls[call.callID] {
                guard prior.toolName == call.toolName, prior.relativePath == call.arguments.path else {
                    throw NativeRuntimeError.unsafeCapabilities
                }
            } else {
                calls[call.callID] = .init(toolName: call.toolName, relativePath: call.arguments.path,
                                         delivery: .notDelivered)
            }
        }
    }

    func note(_ callID: String, _ stage: NativeChatToolPublicationStage) throws {
        try lock.withLock {
            guard var call = calls[callID] else { throw NativeRuntimeError.unsafeCapabilities }
            switch stage {
            case .writeStarted:
                guard !sealed else { throw NativeRuntimeError.cancelled }
                guard call.delivery == .notDelivered else { throw NativeRuntimeError.unsafeCapabilities }
                call.delivery = .uncertain
            case .handedOff:
                // Terminal reservation may have observed an in-flight write.
                // Keeping that sealed uncertainty is truthful, unlike changing
                // an already reserved terminal payload behind the writer.
                guard !sealed else { return }
                guard call.delivery == .uncertain else { throw NativeRuntimeError.unsafeCapabilities }
                call.delivery = .delivered
            }
            calls[callID] = call
        }
    }

    func seal() -> [String: Call] {
        lock.withLock { sealed = true; return calls }
    }

    func retire() {
        _ = seal()
        retentionFence.revoke()
    }
}

/// Converts native handler evidence, never model prose, into ordinary-chat
/// history. This does not authorize a tool, grant access, or replay a request.
enum NativeChatToolHistoryCapture {
    static var storageFailure: NativeRuntimeError {
        .runtimeFailure(code: "tool-history-save-failed", message: "")
    }

    @MainActor
    static func bridge(library: NativeChatLibraryService, owner: NativeChatRunOwner,
                       tracksPublication: Bool = false) -> NativeChatToolHistoryBridge {
        let publication = tracksPublication ? NativeChatToolPublicationEvidence() : nil
        return .init(begin: { call in
            do {
                if let publication {
                    try await MainActor.run {
                        try library.trackToolPublication(publication, owner: owner)
                        try publication.begin(call)
                    }
                }
                _ = try await library.beginToolCall(owner: owner, callID: call.callID,
                    toolName: call.toolName, relativePath: call.arguments.path.hasPrefix("/") ? nil : call.arguments.path)
            } catch { throw storageFailure }
        }, commit: { call, result, commandExecuted in
            let outcome = try validatedOutcome(call: call, result: result,
                commandExecuted: commandExecuted,
                observedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000))
            do {
                _ = try await library.recordToolOutcome(owner: owner, callID: call.callID, outcome: outcome)
            } catch { throw storageFailure }
        }, resolve: { callID, delivery in
            do {
                _ = try await library.resolveToolDelivery(owner: owner, callID: callID, delivery: delivery)
            } catch { throw storageFailure }
        }, review: .init(chatID: owner.threadID, turnID: owner.requestID, prepare: { call, request in
            do { return try await library.prepareToolReview(owner: owner, call: call, request: request) }
            catch { throw storageFailure }
        }, decide: { review, disposition in
            do { try await library.resolveToolReview(owner: owner, review: review, disposition: disposition) }
            catch { throw storageFailure }
        }), notePublication: { callID, stage in
            try publication?.note(callID, stage)
        })
    }

    static func validatedOutcome(call: NativeWorkspaceToolCall, result: NativeWorkspaceToolResult,
                                 commandExecuted: Bool, observedAtMilliseconds: Int64) throws -> NativeChatToolOutcome {
        guard result.output.utf8.count <= NativeWorkspaceToolLimits.maximumResultBytes,
              !result.output.contains("\0") else { throw NativeRuntimeError.malformedResponse }
        try result.validateResult(for: call, commandExecuted: commandExecuted)
        _ = try result.readContextBytes(for: call)
        if call.toolName == "runCommand", result.nativeRemovalPath == nil {
            // The strict validator also ties launched evidence to the native
            // execution lifecycle and rejects inconsistent status/exit flags.
            try NativeSubscriptionCommandReceipt.validate(result: result, call: call,
                                                            commandExecuted: commandExecuted)
            if result.output.first(where: { !$0.isWhitespace }) == "{" {
                let receipt = try JSONDecoder().decode(CommandEvidence.self, from: Data(result.output.utf8))
                let status: NativeChatToolOutcomeStatus
                switch receipt.status {
                case "cleanupIncomplete", "supervisionFailed": status = .unknown
                case "cancelled": status = .cancelled
                case "notLaunched": status = .failed
                default: status = result.success ? .completed : .failed
                }
                return try .init(status: status, observedAtMilliseconds: observedAtMilliseconds,
                    exitCode: receipt.exitCode,
                    output: .init(observedUTF8: receipt.output, sourceTruncated: receipt.truncated),
                    detail: receipt.message)
            }
            // An unstructured pre-execution denial is not a cancelled command.
            return try .init(status: .denied, observedAtMilliseconds: observedAtMilliseconds,
                             output: .init(observedUTF8: result.output))
        }
        if result.success && ["createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath"].contains(call.toolName) {
            try NativeSubscriptionMutationReceipt.validate(Data(result.output.utf8), call: call,
                                                           selected: result.selectedMutation)
        }
        return try .init(status: result.success ? .completed : .failed,
            observedAtMilliseconds: observedAtMilliseconds, output: .init(observedUTF8: result.output))
    }

    private struct CommandEvidence: Decodable {
        let status: String
        let output: String
        let exitCode: Int32?
        let truncated: Bool
        let message: String
    }
}
