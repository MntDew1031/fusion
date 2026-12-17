#if FUSION_QA_PROFILE && FUSION_QA_DEVICE_LINK
import Darwin
import Foundation
import FusionCore

/// An in-process provider for the signed device-link QA app. Project changes
/// still go through the background chat's exact native grant and review.
struct NativeDeviceLinkQAEngine: NativeChatRuntime {
    static let projectDirectory = "XD1R Synthetic Project"
    private static let codexTicket = "00000000-0000-0000-0000-0000000078C1"
    private static let claudeTicket = "00000000-0000-0000-0000-0000000078C2"

    private enum Script: String {
        case reply = "XD1R reply"
        case approval = "XD1R approval"
        case hold = "XD1R hold"
    }

    static var localConfiguration: NativeModelConfiguration { configuration(kind: .custom) }

    static func subscriptionConfiguration(prompt: String) -> NativeModelConfiguration? {
        switch prompt {
        case "XD1R Codex": configuration(kind: .codex)
        case "XD1R Claude": configuration(kind: .claude)
        default: nil
        }
    }

    static func subscriptionRuntime(kind: NativeLocalProviderKind, ticket: String?) -> NativeDeviceLinkQAEngine? {
        guard kind.isSubscription, let ticket, ticket == configuration(kind: kind).subscriptionConnectionID else { return nil }
        return .init()
    }

    private static func configuration(kind: NativeLocalProviderKind) -> NativeModelConfiguration {
        let modelID: String
        let baseURL: String
        let ticket: String?
        switch kind {
        case .codex: (modelID, baseURL, ticket) = ("xd1r-codex-fixture", "", codexTicket)
        case .claude: (modelID, baseURL, ticket) = ("claude-xd1r-fixture", "", claudeTicket)
        default: (modelID, baseURL, ticket) = (NativeQAProfile.modelID, "http://127.0.0.1:1/v1", nil)
        }
        return .init(provider: .init(kind: kind, providerId: kind.rawValue, modelId: modelID, baseUrl: baseURL),
            subscriptionConnectionID: ticket, supportsSubscriptionWorkspaceReads: kind.isSubscription)
    }

    /// Check the actual grant identity before supplying any fixture workspace
    /// capability, even if another folder has the same display name.
    static func isFixtureProject(_ selection: ProjectSelectionContext?, under root: URL) -> Bool {
        guard let selection else { return false }
        // Use a sibling of the private QA home, where normal agent grants are permitted.
        let path = root.deletingLastPathComponent().appendingPathComponent(projectDirectory, isDirectory: true).path
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o700,
              let fixture = try? ProjectDescriptorIdentity(metadata: info) else { return false }
        return fixture.fileIdentity == selection.rootIdentity
    }

    func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool { true }

    func prepareRun(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                    subscriptionBinding: NativeSubscriptionRunBinding?,
                    workspaceBinding: NativeWorkspaceRunBinding?) throws -> NativePreparedRuntimeRun {
        let kind = request.provider.kind
        let expected = Self.configuration(kind: kind)
        guard [.custom, .codex, .claude].contains(kind), request.provider == expected.provider,
              request.subscriptionConnectionID == expected.subscriptionConnectionID,
              request.apiKey == nil, request.attachments.isEmpty, request.fileAssistance == nil,
              request.browserBinding == nil, request.memoryBinding == nil, request.extensionBinding == nil,
              request.inferenceProfile == nil, !request.isSubscriptionSummary else {
            throw NativeRuntimeError.unsafeCapabilities
        }
        let script: Script
        let workspace: NativeWorkspaceRunBinding?
        if kind.isSubscription {
            guard let subscriptionBinding, subscriptionBinding.requestID == request.requestID,
                  subscriptionBinding.subscriptionConnectionID == expected.subscriptionConnectionID,
                  request.workspace == nil, workspaceBinding == nil, toolHandler == nil,
                  Self.subscriptionConfiguration(prompt: request.prompt) == expected else {
                throw NativeRuntimeError.unsafeCapabilities
            }
            script = .reply
            workspace = subscriptionBinding.workspace
        } else {
            guard subscriptionBinding == nil, request.workspace == workspaceBinding?.configuration else {
                throw NativeRuntimeError.unsafeCapabilities
            }
            guard let localScript = Script(rawValue: request.prompt) else {
                throw NativeRuntimeError.invalidRequest("Use XD1R reply, XD1R approval, or XD1R hold in this QA app.")
            }
            script = localScript
            workspace = workspaceBinding
        }

        let prefix: String
        switch kind {
        case .codex: prefix = "XD1R Codex fixture started. "
        case .claude: prefix = "XD1R Claude fixture started. "
        default: prefix = "XD1R local fixture started. "
        }
        let reply: Run.Reply
        switch script {
        case .reply:
            reply = { "The synthetic reply is complete." }
        case .hold:
            reply = {
                try await Task.sleep(for: .seconds(120))
                return "The synthetic hold is complete."
            }
        case .approval:
            guard let workspace, let toolHandler, let history = workspace.chatHistoryBridge,
                  workspace.configuration.projectName == Self.projectDirectory else {
                throw NativeRuntimeError.unsafeCapabilities
            }
            let callID = UUID().uuidString.lowercased()
            let call = NativeWorkspaceToolCall(callID: callID, grantID: workspace.configuration.grantId,
                toolName: "createFile", arguments: .init(path: "xd1r-review-\(callID).txt",
                    text: "XD1R reviewed synthetic project change\n"))
            try call.validate(configuration: workspace.configuration)
            reply = { try await Self.requestReview(call, history: history, handler: toolHandler) }
        }

        let run = Run(fence: workspace?.publicationFence, prefix: prefix, reply: reply)
        return NativePreparedRuntimeRun(requestID: request.requestID, start: { run.events() },
            cancel: { run.cancel() }, cleanup: { run.cleanup($0) }, acknowledge: { true })
    }

    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
    }

    func cancel(requestID: String) async { }

    private static func requestReview(_ call: NativeWorkspaceToolCall, history: NativeChatToolHistoryBridge,
                                      handler: NativeWorkspaceToolHandler) async throws -> String {
        try await history.begin(call)
        try Task.checkCancellation()
        let result = await handler(call, .init(beginApproval: {}, endApproval: {}, reviewBridge: history.review))
        try result.validateResult(for: call)
        try await history.commit(call, result, false)
        guard !Task.isCancelled, result.publicationFence?.authorize(grantID: call.grantID) == true else {
            try await history.resolve(call.callID, .notDelivered)
            throw NativeRuntimeError.cancelled
        }
        try await history.resolve(call.callID, .delivered)
        if result.success { return "The synthetic project change was approved and saved." }
        guard result.output == "The project change was declined. No write was performed." else {
            throw NativeRuntimeError.runtimeFailure(code: "xd1r-review-unavailable", message: "The synthetic project review could not complete.")
        }
        return "The synthetic project change was declined."
    }

    private final class Run: @unchecked Sendable {
        typealias Reply = @Sendable () async throws -> String

        private let lock = NSLock()
        private let fence: NativeWorkspacePublicationFence?
        private let prefix: String
        private let reply: Reply
        private var producer: Task<Void, Never>?
        private var cancelled = false
        private var settled = false

        init(fence: NativeWorkspacePublicationFence?, prefix: String, reply: @escaping Reply) {
            self.fence = fence
            self.prefix = prefix
            self.reply = reply
        }

        func events() -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
            let relay = NativeRuntimeEventRelay()
            let events = relay.stream(onCancel: { [self] in cancel() })
            let task = lock.withLock { () -> Task<Void, Never>? in
                guard !cancelled else { return nil }
                let task = Task { [self] in
                    do {
                        try Task.checkCancellation()
                        try relay.yield(.accepted)
                        try relay.yield(.delta(prefix))
                        try await Task.sleep(for: .milliseconds(800))
                        let suffix = try await reply()
                        try Task.checkCancellation()
                        try relay.yield(.delta(suffix))
                        try relay.yield(.completed(text: prefix + suffix, finishReason: "stop", usage: nil))
                        relay.finish()
                    } catch {
                        relay.finish(throwing: error)
                    }
                }
                producer = task
                return task
            }
            guard let task else {
                relay.finish(throwing: NativeRuntimeError.cancelled)
                return events
            }
            Task.detached { [self] in
                await task.value
                lock.withLock {
                    producer = nil
                    settled = true
                }
            }
            return events
        }

        func cancel() {
            fence?.revoke()
            let task = lock.withLock { () -> Task<Void, Never>? in
                cancelled = true
                if producer == nil { settled = true }
                return producer
            }
            task?.cancel()
        }

        func cleanup(_ mode: NativeRuntimeCleanupMode) -> NativeRuntimeCleanupState {
            if mode == .cancel { cancel() }
            return lock.withLock { settled ? .settled : .pending }
        }
    }
}
#endif
