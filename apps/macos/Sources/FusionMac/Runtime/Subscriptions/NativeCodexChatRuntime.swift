import Foundation

/// A persistent proxy: account ownership is resolved at admission, never captured
/// when a window first creates its runtime (which can precede saved sign-in restore).
struct NativeCodexChatRuntime: NativeChatRuntime {
    let store: NativeCodexSubscriptionStore
    var sideChat = false
    func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool { request.provider.kind == .codex }
    func prepareRun(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                    subscriptionBinding: NativeSubscriptionRunBinding?, workspaceBinding: NativeWorkspaceRunBinding?) throws -> NativePreparedRuntimeRun {
        guard request.browserBinding === subscriptionBinding?.browser, toolHandler == nil, workspaceBinding == nil,
              !(sideChat || request.isSubscriptionSummary) || subscriptionBinding == nil else {
            throw NativeRuntimeError.unsafeCapabilities
        }
        _ = try Self.transcript(request)
        if let binding = subscriptionBinding {
            guard binding.requestID == request.requestID,
                  binding.subscriptionConnectionID == request.subscriptionConnectionID else { throw NativeRuntimeError.unsafeCapabilities }
        }
        let registry = store.preparedRuns
        let owner = try registry.reserve(request.requestID, fence: subscriptionBinding?.workspace.publicationFence,
                                         input: NativeSubscriptionAttachmentAdmission.codexInput(request))
        let evidence = NativeSubscriptionDispatchRecord.capture(request)
        let lifetime = NativeCodexPreparedHandleLifetime(owner: owner, registry: registry)
        return NativePreparedRuntimeRun(requestID: request.requestID, start: { [store, owner, registry] in
            defer { withExtendedLifetime(lifetime) {} }
            return AsyncThrowingStream(bufferingPolicy: .bufferingOldest(4096)) { continuation in
                guard registry.permits(owner), owner.activate() else {
                    continuation.finish(throwing: NativeRuntimeError.cancelled); return
                }
                continuation.onTermination = { reason in
                    if case .cancelled = reason { owner.requestCancellation() }
                }
                let task = Task { @MainActor in
                    guard let ticket = request.subscriptionConnectionID, ticket == store.chatAdmissionID else {
                        continuation.finish(throwing: NativeRuntimeError.cancelled); return
                    }
                    if registry.queuesPreparedRuns {
                        do {
                            try await store.preparedRunQueue.acquire(owner) {
                                try owner.publish(.waitingForConnection(.codex), to: continuation)
                            }
                        } catch {
                            continuation.finish(throwing: error is CancellationError ? NativeRuntimeError.cancelled : error)
                            return
                        }
                    }
                    await store.waitForCatalogRefresh(connectionID: request.subscriptionConnectionID)
                    store.beginChat(request, subscriptionBinding: subscriptionBinding,
                        continuation: continuation, prepared: owner, dispatchEvidence: evidence)
                }
                owner.installStartup(task)
            }
        }, cancel: { withExtendedLifetime(lifetime) { owner.requestCancellation() } },
            cleanup: { mode in withExtendedLifetime(lifetime) { owner.cleanup(mode) } },
            acknowledge: { withExtendedLifetime(lifetime) { registry.acknowledge(owner) } },
            contextAccounting: { evidence?.snapshot.accounting })
    }
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        events(for: request, toolHandler: nil, subscriptionBinding: nil)
    }
    func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        events(for: request, toolHandler: toolHandler, subscriptionBinding: nil)
    }
    func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                subscriptionBinding: NativeSubscriptionRunBinding?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(4096)) { continuation in
            guard request.browserBinding === subscriptionBinding?.browser, toolHandler == nil,
                  !(sideChat || request.isSubscriptionSummary) || subscriptionBinding == nil else {
                subscriptionBinding?.workspace.publicationFence.revoke()
                continuation.finish(throwing: NativeRuntimeError.unsafeCapabilities); return
            }
            let legacy: NativeCodexLegacyRunOwnership
            do { legacy = try store.preparedRuns.reserveLegacy(request.requestID, fence: subscriptionBinding?.workspace.publicationFence) }
            catch { continuation.finish(throwing: error); return }
            let admission = Task { @MainActor in
                store.beginChat(request, subscriptionBinding: subscriptionBinding, continuation: continuation, legacy: legacy)
            }
            Task.detached { [store] in
                await admission.value
                if !legacy.isAdmitted { store.preparedRuns.finishLegacy(legacy) }
            }
            continuation.onTermination = { reason in
                if case .cancelled = reason {
                    subscriptionBinding?.workspace.publicationFence.revoke()
                    legacy.cancel()
                    admission.cancel()
                    Task { await store.cancelLegacyChat(legacy) }
                }
            }
        }
    }
    func cancel(requestID: String) async { await store.cancelChat(requestID: requestID) }

    static func transcript(_ request: NativeRuntimeGenerateRequest) throws -> String {
        guard request.provider.kind == .codex, request.provider.providerId == "codex", request.provider.baseUrl.isEmpty,
              request.workspace == nil, request.fileAssistance == nil, request.apiKey == nil else {
            throw NativeRuntimeError.unsafeCapabilities
        }
        try NativeSubscriptionRequestContract.validate(request)
        var messages = request.history.map { ["role": $0.role.rawValue, "content": $0.content] }
        messages.append(["role": "user", "content": try NativeSubscriptionAttachmentAdmission.prompt(request)])
        let data = try JSONSerialization.data(withJSONObject: messages, options: [.sortedKeys, .withoutEscapingSlashes])
        guard data.count <= 128 * 1024, let transcript = String(data: data, encoding: .utf8) else {
            if !request.attachments.isEmpty {
                throw NativeSubscriptionAttachmentAdmission.wireLimitError(provider: .codex)
            }
            throw NativeRuntimeError.outputTooLarge
        }
        if request.subscriptionPurpose != nil {
            let decoded = try JSONDecoder().decode([NativeChatHistoryMessage].self, from: data)
            guard let final = decoded.last, final.role == .user else { throw NativeRuntimeError.unsafeCapabilities }
            try NativeSubscriptionRequestContract.validateSerializedConversation(
                request, history: Array(decoded.dropLast()), prompt: final.content)
        }
        return transcript
    }
    static let signedOutCode = "codex-text-signed-out"
    static func failure(_ error: Error) -> Error {
        if error is CancellationError { return NativeRuntimeError.cancelled }
        guard let error = error as? NativeCodexTransportError else { return error }
        switch error {
        case .cancelled: return NativeRuntimeError.cancelled
        case .timedOut: return NativeRuntimeError.timedOut
        case .busy: return NativeRuntimeError.busy
        case .textProtocolRejected(let diagnostic): return NativeRuntimeError.runtimeFailure(code: "codex-text-" + diagnostic.rawValue, message: "")
        case .sessionExhausted: return NativeRuntimeError.invalidRequest("This Codex connection reached its session limit. Reconnect, then send again.")
        case .outputLimit, .oversizedFrame: return NativeRuntimeError.outputTooLarge
        case .capabilityNotAdmitted: return NativeRuntimeError.unsafeCapabilities
        case .notStarted: return NativeRuntimeError.invalidRequest("Codex disconnected. Reconnect in Models settings, then retry.")
        case .childExited: return NativeRuntimeError.runtimeFailure(code: "codex-text-process-exit", message: "")
        case .signedOut: return NativeRuntimeError.runtimeFailure(code: signedOutCode, message: "")
        case .modelUnavailable: return NativeRuntimeError.runtimeFailure(code: "codex-text-model-unavailable", message: "")
        case .usageLimit: return NativeRuntimeError.runtimeFailure(code: "codex-text-usage-limit", message: "")
        case .connectionDropped: return NativeRuntimeError.runtimeFailure(code: "codex-text-connection-dropped", message: "")
        // Fixed codes, so the chat shows this guidance instead of a generic local message.
        case .remoteFailure: return NativeRuntimeError.runtimeFailure(code: "codex-text-reply-failed", message: "")
        default: return NativeRuntimeError.malformedResponse
        }
    }
}
