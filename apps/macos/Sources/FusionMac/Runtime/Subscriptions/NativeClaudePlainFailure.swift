import OSLog

/// Plain failures share the workspace stage/code format. Only closed values
/// reach OSLog, including when an unexpected error carries vendor data.
struct NativeClaudePlainFailure: Equatable, Sendable {
    enum Stage: String, Sendable, CaseIterable {
        case launch, bootstrap, attestation, initialize, cleanup
        case credentialHandoff = "credential-handoff"
        case systemInit = "system-init"
        case streamParse = "stream-parse"
        case terminalResult = "terminal-result"
    }

    enum Code: Equatable, Sendable {
        case rejected(NativeClaudeTextDiagnostic)
        case malformed(NativeClaudeMalformedDiagnostic)
        case result(NativeClaudeTextFailure)
        case fixed(Fixed)

        enum Fixed: String, Sendable {
            case busy, cancelled, timeout, unsupported, unexpected, other
            case invalidRequest = "invalid-request"
            case launchFailed = "launch-failed"
            case writeFailed = "write-failed"
            case cleanupIncomplete = "cleanup-incomplete"
            case outputLimit = "output-limit"
            case childExited = "child-exited"
            case foreignResponse = "foreign-response"
        }

        var label: String {
            switch self {
            case .rejected(let value): value.rawValue
            case .malformed(let value): "malformed-" + value.rawValue
            case .result(let value): value.rawValue
            case .fixed(let value): value.rawValue
            }
        }
    }

    typealias Sink = @Sendable (Self) -> Void
    let stage: Stage
    let code: Code

    init(_ stage: Stage, _ error: Error) {
        // Claude loads its own credential after attestation. Only an explicit
        // vendor authentication rejection identifies that boundary.
        let authenticationRejected = NativeClaudeTextDiagnostic.isReportedAuthenticationFailure(error)
        if authenticationRejected { self.stage = .credentialHandoff }
        else if stage == .bootstrap, error as? NativeCodexTransportError == .unsupportedVersion { self.stage = .attestation }
        else { self.stage = stage }
        self.code = Self.classify(error)
    }

    static func record(_ failure: Self) {
        Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "ClaudeText")
            .error("Claude plain failure stage=\(failure.stage.rawValue, privacy: .public) code=\(failure.code.label, privacy: .public)")
    }

    private static func classify(_ error: Error) -> Code {
        switch error as? NativeRuntimeError {
        case .claudeTextProtocolRejected(let code): return .rejected(code)
        case .claudeMalformedResponse(let code): return .malformed(code)
        case .runtimeFailure(let code, _, _):
            if let result = NativeClaudeTextFailure(rawValue: code) { return .result(result) }
            let prefix = "claude-text-"
            if code.hasPrefix(prefix), let reason = NativeClaudeTextDiagnostic(rawValue: String(code.dropFirst(prefix.count))) {
                return .rejected(reason)
            }
        case .authenticationFailed: return .rejected(.assistantReportedAuthenticationFailed)
        case .invalidRequest: return .fixed(.invalidRequest)
        case .busy: return .fixed(.busy)
        case .cancelled: return .fixed(.cancelled)
        case .timedOut: return .fixed(.timeout)
        case .launchFailed: return .fixed(.launchFailed)
        case .writeFailed: return .fixed(.writeFailed)
        case .unsafeCapabilities, .unsupportedVersion: return .fixed(.unsupported)
        case .frameTooLarge, .outputTooLarge: return .fixed(.outputLimit)
        case .childExited: return .fixed(.childExited)
        case .foreignResponse: return .fixed(.foreignResponse)
        case .unexpectedEvent: return .fixed(.unexpected)
        default: break
        }
        switch error as? NativeCodexTransportError {
        case .unsupportedVersion: return .fixed(.unsupported)
        case .invalidRequest: return .fixed(.invalidRequest)
        case .launchFailed: return .fixed(.launchFailed)
        default: break
        }
        switch error as? NativeClaudeAccountError {
        case .cleanupIncomplete: return .fixed(.cleanupIncomplete)
        case .launchFailed: return .fixed(.launchFailed)
        case .writeFailed: return .fixed(.writeFailed)
        case .unsupportedVersion, .missingCLI, .invalidRequest: return .fixed(.unsupported)
        case .childExited: return .fixed(.childExited)
        case .outputLimit: return .fixed(.outputLimit)
        case .busy: return .fixed(.busy)
        case .cancelled: return .fixed(.cancelled)
        case .timedOut: return .fixed(.timeout)
        default: return .fixed(error is CancellationError ? .cancelled : .other)
        }
    }
}
