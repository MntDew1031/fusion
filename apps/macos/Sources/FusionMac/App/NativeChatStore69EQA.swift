#if FUSION_CHATSTORE_69E_QA_PROFILE
import Darwin
import Foundation
import WebKit

/// Signed QA-only provider shapes. Every reply is produced in this process;
/// the ordinary pane and folder chat store still own send and persistence.
struct NativeChatStore69EQA: NativeChatRuntime {
    let endpoint: String
    var interruption: Interruption? = nil
    static let modelID = "fusion-chatstore69e-fixture"
    static let codexTicket = "00000000-0000-0000-0000-0000000069EC"
    static let claudeTicket = "00000000-0000-0000-0000-0000000069ED"
    static let projectDirectory = "qa69e-project"
    static let projectFile = "qa69e-tool.txt"
    static let projectText = "QA69E synthetic native project read\n"
    static let browserOrigin = "http://127.0.0.1:49152"
    static let browserPage = URL(string: browserOrigin + "/qa69e-browser")!
    static let browserText = "QA69E synthetic native browser snapshot"

    @MainActor static func loadBrowserFixture(_ session: LocalPreviewSession) {
        session.webView.loadHTMLString("""
            <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'">
            <title>QA69E Browser Fixture</title><main>\(browserText)</main>
            """, baseURL: browserPage)
    }

    struct Interruption: Sendable {
        enum Stage: String, Sendable { case append, tool }
        let candidateID: String
        let stage: Stage

        func observeAppend(_ phase: NativeChatFolderStore.Phase, _ transaction: NativeChatFolderTransaction) throws {
            guard stage == .append, phase == .logSynced,
                  let prompt = transaction.messages.first(where: { $0.role == .user && $0.content == "QA69E interrupt-append" }),
                  let execution = transaction.executions.first(where: { $0.status == .running && $0.userMessageID == prompt.id })
            else { return }
            try pause(requestID: execution.executionID)
        }

        func pause(requestID: String, callID: String? = nil) throws {
            let line = "QA69E-CUT \(candidateID) \(getpid()) \(stage.rawValue) \(requestID) \(callID ?? "-")\n"
            try FileHandle.standardOutput.write(contentsOf: Data(line.utf8))
            guard raise(SIGSTOP) == 0 else { throw NativeRuntimeError.unsafeCapabilities }
            throw NativeRuntimeError.cancelled
        }
    }

    static func configuration(title: String, endpoint: String) throws -> NativeModelConfiguration {
        let kind: NativeLocalProviderKind
        let baseURL: String
        let ticket: String?
        switch title {
        case "QA69E Local": kind = .custom; baseURL = endpoint; ticket = nil
        case "QA69E API": kind = .openai; baseURL = "https://api.openai.com/v1"; ticket = nil
        case "QA69E Codex": kind = .codex; baseURL = ""; ticket = codexTicket
        case "QA69E Claude": kind = .claude; baseURL = ""; ticket = claudeTicket
        default: throw NativeRuntimeError.invalidRequest("Rename this QA chat to QA69E Local, API, Codex, or Claude before sending.")
        }
        return NativeModelConfiguration(provider: .init(kind: kind, providerId: kind.rawValue,
            modelId: kind == .claude ? "claude-fixture" : modelID, baseUrl: baseURL),
            subscriptionConnectionID: ticket)
    }

    func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool { true }

    func prepareRun(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                    subscriptionBinding: NativeSubscriptionRunBinding?,
                    workspaceBinding: NativeWorkspaceRunBinding?) throws -> NativePreparedRuntimeRun {
        let title: String
        switch request.provider.kind {
        case .custom: title = "QA69E Local"
        case .openai: title = "QA69E API"
        case .codex: title = "QA69E Codex"
        case .claude: title = "QA69E Claude"
        default: throw NativeRuntimeError.unsafeCapabilities
        }
        let expected = try Self.configuration(title: title, endpoint: endpoint)
        guard request.provider == expected.provider,
              request.subscriptionConnectionID == expected.subscriptionConnectionID,
              request.apiKey == nil, request.memory == nil, request.fileAssistance == nil,
              request.attachments.isEmpty, subscriptionBinding == nil else {
            throw NativeRuntimeError.unsafeCapabilities
        }
        if ["QA69E extensions", "QA69E extensions-off"].contains(request.prompt) {
            guard request.provider.kind == .custom, request.workspace == nil, request.browser == nil
            else { throw NativeRuntimeError.unsafeCapabilities }
            let expectsProject = request.prompt == "QA69E extensions"
            let producer = ToolRun {
                guard expectsProject else {
                    guard request.extensionBinding == nil else { throw NativeRuntimeError.unsafeCapabilities }
                    return "Fixture project received no extensions."
                }
                guard let binding = request.extensionBinding,
                      let tool = binding.configuration.tools.first,
                      binding.configuration.tools.map(\.toolName) == ["fixture-allowed"],
                      binding.configuration.skills.map(\.name) == ["fixture-skill"]
                else { throw NativeRuntimeError.unsafeCapabilities }
                let call = NativeExtensionToolCall(callID: UUID().uuidString.lowercased(),
                    grantID: binding.configuration.grantId, serverID: tool.serverId, toolName: tool.toolName,
                    arguments: Data("{}".utf8))
                let result = await binding.execute(call)
                guard result.success else { return "Fixture MCP call was declined or unavailable." }
                try await binding.recordDelivery(call.callID)
                return "Fixture scope and allowed MCP call verified."
            }
            return NativePreparedRuntimeRun(requestID: request.requestID,
                start: { producer.events() }, cancel: { producer.cancel() },
                cleanup: { producer.cleanup($0) }, acknowledge: { true })
        }
        if ["QA69E project", "QA69E interrupt-tool", "QA69E browser"].contains(request.prompt) {
            guard request.provider.kind == .custom, request.inferenceProfile == nil else {
                throw NativeRuntimeError.unsafeCapabilities
            }
            let tool: Tool
            if request.prompt == "QA69E browser" {
                guard let browser = request.browserBinding, browser.configuration.origin == Self.browserOrigin,
                      let history = browser.chatHistoryBridge else { throw NativeRuntimeError.unsafeCapabilities }
                tool = { try await Self.snapshot(browser, history: history) }
            } else {
                guard request.browser == nil, let workspace = workspaceBinding,
                      workspace.configuration == request.workspace, let toolHandler,
                      let history = workspace.chatHistoryBridge else { throw NativeRuntimeError.unsafeCapabilities }
                let cut = request.prompt == "QA69E interrupt-tool" && interruption?.stage == .tool ? interruption : nil
                tool = { try await Self.readProject(workspace, history: history, handler: toolHandler,
                    requestID: request.requestID, cut: cut) }
            }
            let producer = ToolRun(tool: tool)
            return NativePreparedRuntimeRun(requestID: request.requestID,
                start: { producer.events() }, cancel: { producer.cancel() },
                cleanup: { producer.cleanup($0) }, acknowledge: { true })
        }
        guard request.workspace == nil, request.browser == nil,
              toolHandler == nil, workspaceBinding == nil else { throw NativeRuntimeError.unsafeCapabilities }
        if ["QA69E RECONNECT-A1", "QA69E RECONNECT-A3"].contains(request.prompt) {
            let prefix = "Fixture reply started. "
            let suffix = "Fixture reply finished."
            return NativePreparedRuntimeRun(requestID: request.requestID, start: {
                AsyncThrowingStream { continuation in
                    let worker = Task {
                        continuation.yield(.accepted)
                        continuation.yield(.delta(prefix))
                        do { try await Task.sleep(for: .seconds(12)) }
                        catch { continuation.finish(); return }
                        continuation.yield(.delta(suffix))
                        continuation.yield(.completed(text: prefix + suffix, finishReason: "stop", usage: nil))
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in worker.cancel() }
                }
            }, cancel: {}, cleanup: { _ in .settled }, acknowledge: { true })
        }
        let answer: String
        if request.prompt == "QA69E coding-bundle" {
            answer = """
            ```text path=one.txt
            First reviewed fixture
            ```
            ```text path=two.txt
            Second reviewed fixture
            ```
            ```text path=three.txt
            Third reviewed fixture
            ```
            """
        } else if request.prompt == "QA69E coding-snippet" {
            answer = """
            ```sh
            echo fusion-394-fixture
            pwd
            ```
            """
        } else if request.prompt == "Continue" {
            answer = "Fixture continuation completed."
        } else if request.prompt == "[Memory: shared/QA-70D.md]" {
            answer = "Synthetic citation fixture received."
        } else if request.inferenceProfile == .contextSummary || request.isSubscriptionSummary {
            answer = "QA69E SUMMARY \(request.provider.kind.rawValue)"
        } else {
            guard request.prompt.hasPrefix("QA69E ") else {
                throw NativeRuntimeError.invalidRequest("Send QA69E followed by a short marker.")
            }
            let marker = request.prompt.dropFirst("QA69E ".count)
            guard (1...128).contains(marker.utf8.count), marker.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }) else { throw NativeRuntimeError.invalidRequest("Use a short ASCII QA marker.") }
            answer = "QA69E ACK \(request.provider.kind.rawValue) \(marker)"
        }
        return NativePreparedRuntimeRun(requestID: request.requestID, start: {
            AsyncThrowingStream { continuation in
                continuation.yield(.accepted)
                continuation.yield(.delta(answer))
                continuation.yield(.completed(text: answer, finishReason: "stop", usage: nil))
                continuation.finish()
            }
        }, cancel: {}, cleanup: { _ in .settled }, acknowledge: { true })
    }

    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
    }

    func cancel(requestID: String) async { }

    private typealias Tool = @Sendable () async throws -> String

    private static func readProject(_ workspace: NativeWorkspaceRunBinding, history: NativeChatToolHistoryBridge,
                                    handler: NativeWorkspaceToolHandler, requestID: String, cut: Interruption?) async throws -> String {
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: workspace.configuration.grantId,
            toolName: "readFile", arguments: .init(path: projectFile))
        try call.validate(configuration: workspace.configuration)
        try await history.begin(call)
        try Task.checkCancellation()
        let result = await handler(call, .init(beginApproval: { throw NativeRuntimeError.unsafeCapabilities },
            endApproval: { throw NativeRuntimeError.unsafeCapabilities }))
        let object = try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any]
        guard result.success, object?["text"] as? String == projectText else { throw NativeRuntimeError.unsafeCapabilities }
        try Task.checkCancellation()
        try cut?.pause(requestID: requestID, callID: call.callID)
        try await history.commit(call, result, false)
        try Task.checkCancellation()
        guard result.publicationFence?.authorize(grantID: call.grantID) == true else { throw NativeRuntimeError.cancelled }
        try await history.resolve(call.callID, .delivered)
        return "QA69E ACK project readFile"
    }

    private static func snapshot(_ browser: NativeBrowserRunBinding, history: NativeBrowserChatHistoryBridge) async throws -> String {
        let call = NativeBrowserToolCall(callID: UUID().uuidString.lowercased(), grantID: browser.configuration.grantId,
            toolName: "browser_snapshot", arguments: .init())
        try call.validate(configuration: browser.configuration)
        try await history.begin(call)
        try Task.checkCancellation()
        let result = try await browser.execute(call)
        let page = try JSONDecoder().decode(NativeBrowserDOMSnapshot.self, from: Data(result.output.utf8))
        guard result.success, page.url == browserPage.absoluteString, page.text.contains(browserText),
              result.afterDelivery == nil else { throw NativeRuntimeError.unsafeCapabilities }
        try await history.commit(call, result)
        try Task.checkCancellation()
        guard result.permit.authorize() else { throw NativeRuntimeError.cancelled }
        try await history.resolve(call.callID, .delivered)
        return "QA69E ACK browser snapshot"
    }

    private final class ToolRun: @unchecked Sendable {
        private let tool: Tool
        private let lock = NSLock()
        private var task: Task<Void, Never>?
        private var cancelled = false

        init(tool: @escaping Tool) { self.tool = tool }

        func events() -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
            AsyncThrowingStream { continuation in
                lock.withLock {
                    guard !cancelled else { continuation.finish(throwing: NativeRuntimeError.cancelled); return }
                    task = Task { [self, tool] in
                        defer { lock.withLock { task = nil } }
                        do {
                            try Task.checkCancellation()
                            continuation.yield(.accepted)
                            let answer = try await tool()
                            try Task.checkCancellation()
                            continuation.yield(.toolReceiptDelivered)
                            continuation.yield(.delta(answer))
                            continuation.yield(.completed(text: answer, finishReason: "stop", usage: nil))
                            continuation.finish()
                        } catch { continuation.finish(throwing: error) }
                    }
                }
                continuation.onTermination = { [weak self] reason in
                    if case .cancelled = reason { self?.cancel() }
                }
            }
        }

        func cancel() {
            let producer = lock.withLock { cancelled = true; return task }
            producer?.cancel()
        }

        func cleanup(_ mode: NativeRuntimeCleanupMode) -> NativeRuntimeCleanupState {
            if mode == .cancel { cancel() }
            return lock.withLock { task == nil ? .settled : .pending }
        }
    }
}
#endif
