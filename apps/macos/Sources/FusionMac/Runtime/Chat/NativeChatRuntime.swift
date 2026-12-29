import Foundation

protocol NativeChatRuntime: Sendable {
    /// Reports implementation support only. Admission and request validation
    /// remain the responsibility of `prepareRun` and the returned run.
    func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool
    func supportsBrowserOpening(for provider: NativeLocalProviderKind) -> Bool
    func prepareRun(for request: NativeRuntimeGenerateRequest,
                    toolHandler: NativeWorkspaceToolHandler?,
                    subscriptionBinding: NativeSubscriptionRunBinding?,
                    workspaceBinding: NativeWorkspaceRunBinding?) throws -> NativePreparedRuntimeRun
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error>
    func events(
        for request: NativeRuntimeGenerateRequest,
        toolHandler: NativeWorkspaceToolHandler?
    ) -> AsyncThrowingStream<NativeRuntimeEvent, Error>
    func events(
        for request: NativeRuntimeGenerateRequest,
        toolHandler: NativeWorkspaceToolHandler?,
        subscriptionBinding: NativeSubscriptionRunBinding?
    ) -> AsyncThrowingStream<NativeRuntimeEvent, Error>
    func events(
        for request: NativeRuntimeGenerateRequest,
        toolHandler: NativeWorkspaceToolHandler?,
        subscriptionBinding: NativeSubscriptionRunBinding?,
        workspaceBinding: NativeWorkspaceRunBinding?
    ) -> AsyncThrowingStream<NativeRuntimeEvent, Error>
    func cancel(requestID: String) async
    func cleanup(requestID: String, mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState
}

extension NativeChatRuntime {
    func supportsBrowserOpening(for provider: NativeLocalProviderKind) -> Bool { false }

    func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool {
        false
    }

    func prepareRun(for request: NativeRuntimeGenerateRequest,
                    toolHandler: NativeWorkspaceToolHandler?,
                    subscriptionBinding: NativeSubscriptionRunBinding?,
                    workspaceBinding: NativeWorkspaceRunBinding?) throws -> NativePreparedRuntimeRun {
        throw NativeRuntimeError.invalidRequest("This runtime does not support retained cleanup yet.")
    }

    func cleanup(requestID: String, mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState {
        // A legacy Void cancellation API cannot prove physical settlement.
        .ownershipUnknown
    }

    func events(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                subscriptionBinding: NativeSubscriptionRunBinding?, workspaceBinding: NativeWorkspaceRunBinding?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        guard workspaceBinding == nil else {
            return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
        }
        return events(for: request, toolHandler: toolHandler, subscriptionBinding: subscriptionBinding)
    }

    func events(
        for request: NativeRuntimeGenerateRequest,
        toolHandler: NativeWorkspaceToolHandler?
    ) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        guard request.workspace == nil, request.browser == nil else {
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: NativeRuntimeError.invalidRequest("Agent access is unavailable."))
            }
        }
        return events(for: request)
    }

    func events(
        for request: NativeRuntimeGenerateRequest,
        toolHandler: NativeWorkspaceToolHandler?,
        subscriptionBinding: NativeSubscriptionRunBinding?
    ) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        // Subscription workspace authority is an explicit adapter contract. A
        // runtime that has not opted into that contract must fail closed rather
        // than silently treating a binding as ordinary local tool access.
        guard subscriptionBinding == nil else {
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: NativeRuntimeError.unsafeCapabilities)
            }
        }
        return events(for: request, toolHandler: toolHandler)
    }
}

struct NativeRuntimeExecutableLocation: Sendable, Equatable {
    let executableURL: URL
    let arguments: [String]
    let currentDirectoryURL: URL?

    init(executableURL: URL, arguments: [String] = [], currentDirectoryURL: URL? = nil) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.currentDirectoryURL = currentDirectoryURL
    }
}

protocol NativeRuntimeExecutableLocating: Sendable {
    func locate() throws -> NativeRuntimeExecutableLocation
}

struct StaticNativeRuntimeExecutableLocator: NativeRuntimeExecutableLocating {
    let location: NativeRuntimeExecutableLocation
    func locate() throws -> NativeRuntimeExecutableLocation { location }
}
