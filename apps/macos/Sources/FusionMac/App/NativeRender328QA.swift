#if FUSION_RENDER328_QA_PROFILE
import Foundation

/// In-process scripted answers for the signed, private QA bundle. No provider or tool is contacted.
struct NativeRender328QA: NativeChatRuntime {
    struct Script: Sendable {
        let chunks: [String]
        var failureCode: String? = nil
        var answer: String { chunks.joined() }
    }

    static let scripts: [String: Script] = [
        "table-pieces": .init(chunks: [
            "| Item | Count |\n| --- |",
            " ---: |\n| Apples | 2 |\n",
            "| Pears | 3 |",
        ]),
        "malformed-table": .init(chunks: [
            "| Item | Count |\n",
            "| --- |\n| Apples |",
            " 2 |\nThe separator has only one cell, so this remains readable text.",
        ]),
        "wide-table": .init(chunks: [
            "| One | Two | Three | Four | Five | Six | Seven | Eight |\n",
            "| --- | --- | --- | --- | --- | --- | --- | --- |\n",
            "| Alpha selectable text | Bravo selectable text | Charlie selectable text | Delta selectable text | Echo selectable text | Foxtrot selectable text | Golf selectable text | Hotel selectable text |",
        ]),
        "three-sources-image": .init(chunks: [
            "The fixture cites [Source one][1], [Source two][2], and",
            " [Source three][3].\n\n![Remote diagram](https://example.invalid/qa328-image.png)\n\n",
            "[1]: https://example.invalid/qa328-one\n[2]: https://example.invalid/qa328-two\n[3]: https://example.invalid/qa328-three",
        ]),
        "mismatched-link": .init(chunks: [
            "The displayed name differs from its destination: ",
            "[Fusion guide](https://example.invalid/qa328-other-destination)",
            ". The fixture never opens the destination.",
        ]),
        "inline-destinations": .init(chunks: [
            "Read [the docs](https://docs.example.invalid/guide), [https://visible.example.invalid](https://act",
            "ual.example.invalid/path), and [https://same.example.invalid/path](https://same.example.invalid/path).\n\n"
                + "- [Start](https://start.example.invalid)\n- [Read](https://read.example.invalid)\n\n"
                + "| Guide |\n| --- |\n| [Library](https://b%C3%BCcher.example.invalid/guide) |\n",
            "\nThe fixture ends here.",
        ]),
        "reasoning": .init(chunks: [
            "<think>First synthetic reasoning fragment.",
            " Second synthetic reasoning fragment.</think>\n\n",
            "The answer is 42.",
        ]),
        "text-tool-call": .init(chunks: [
            "<tool_call>{\"name\":\"deleteFile\",",
            "\"arguments\":{\"path\":\"qa328-synthetic-only.txt\"}}",
            "</tool_call>",
        ]),
        "invalid-structured-call": .init(chunks: [
            "The provider emitted a structured call with invalid arguments.",
            " Fusion refused the call",
            " before any tool action.",
        ], failureCode: "tool-call-arguments-invalid"),
        "long-code-block": .init(chunks: [
            "```python\ndef sample():\n",
            Array(repeating: "    print('synthetic QA line')\n", count: 80).joined(),
            "    return 42\n```",
        ]),
    ]

    let root: URL
    let endpoint: String

    func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool { true }

    func prepareRun(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                    subscriptionBinding: NativeSubscriptionRunBinding?,
                    workspaceBinding: NativeWorkspaceRunBinding?) throws -> NativePreparedRuntimeRun {
        guard request.provider.kind == .custom,
              request.provider.modelId == NativeQAProfile.modelID,
              request.provider.baseUrl == endpoint,
              request.apiKey == nil, request.workspace == nil, request.memory == nil,
              request.fileAssistance == nil, toolHandler == nil,
              subscriptionBinding == nil, workspaceBinding == nil,
              request.prompt.hasPrefix("QA328 "),
              let script = Self.scripts[String(request.prompt.dropFirst("QA328 ".count))] else {
            throw NativeRuntimeError.invalidRequest("Use one of the QA328 scripted prompts in this private bundle.")
        }
        let run = Run(root: root, requestID: request.requestID, scriptID: String(request.prompt.dropFirst("QA328 ".count)), script: script)
        return NativePreparedRuntimeRun(requestID: request.requestID,
            start: { run.events() }, cancel: { run.cancel() },
            cleanup: { mode in await run.cleanup(mode) }, acknowledge: { true })
    }

    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.invalidRequest("QA328 requires a prepared run.")) }
    }

    func cancel(requestID: String) async { }

    private final class Run: @unchecked Sendable {
        let root: URL
        let requestID: String
        let scriptID: String
        let script: Script
        private let lock = NSLock()
        private var task: Task<Void, Never>?
        private var cancelled = false

        init(root: URL, requestID: String, scriptID: String, script: Script) {
            self.root = root; self.requestID = requestID; self.scriptID = scriptID; self.script = script
        }

        func events() -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
            AsyncThrowingStream(bufferingPolicy: .bufferingOldest(16)) { continuation in
                guard lock.withLock({ !cancelled }) else {
                    continuation.finish(throwing: NativeRuntimeError.cancelled)
                    return
                }
                continuation.onTermination = { [self] reason in
                    if case .cancelled = reason { cancel() }
                }
                let producer = Task { [self] in
                    do {
                        try await produce(continuation)
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                let shouldCancel = lock.withLock { () -> Bool in
                    task = producer
                    return cancelled
                }
                if shouldCancel { producer.cancel() }
            }
        }

        func cancel() {
            let producer = lock.withLock { () -> Task<Void, Never>? in
                cancelled = true
                return task
            }
            producer?.cancel()
        }

        func cleanup(_ mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState {
            if mode == .cancel { cancel() }
            let producer = lock.withLock { task }
            await producer?.value
            return .settled
        }

        private func produce(_ continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) async throws {
            try Task.checkCancellation()
            let directory = root.appendingPathComponent("render328", isDirectory: true)
                .appendingPathComponent(requestID, isDirectory: true)
            guard !FileManager.default.fileExists(atPath: directory.path) else { throw NativeRuntimeError.busy }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(scriptID.utf8).write(to: directory.appendingPathComponent("script.txt"))
            guard case .enqueued = continuation.yield(.accepted) else { throw NativeRuntimeError.cancelled }
            for (index, chunk) in script.chunks.enumerated() {
                try Task.checkCancellation()
                guard case .enqueued = continuation.yield(.delta(chunk)) else { throw NativeRuntimeError.cancelled }
                if index < script.chunks.count - 1 {
                    let stage = index + 1
                    try Data().write(to: directory.appendingPathComponent("stage-\(stage).waiting"))
                    let release = directory.appendingPathComponent("stage-\(stage).release")
                    while !FileManager.default.fileExists(atPath: release.path) {
                        try await Task.sleep(for: .milliseconds(100))
                    }
                }
            }
            try Task.checkCancellation()
            if let failureCode = script.failureCode {
                throw NativeRuntimeError.runtimeFailure(code: failureCode, message: "QA structured call rejected")
            }
            guard case .enqueued = continuation.yield(.completed(text: script.answer, finishReason: "fixture", usage: nil)) else {
                throw NativeRuntimeError.cancelled
            }
        }
    }
}
#endif
