import Foundation
import OSLog

/// Carries only a system or HTTP status, never an error description or payload.
enum NativeAuthStatus: Error, Equatable, Sendable {
    case osStatus(Int32)
    case http(Int)
}

/// Closed diagnostic fields cannot retain credentials, identities, URLs or response bodies.
struct NativeAuthDiagnostic: Equatable, Sendable {
    enum Stage: String, CaseIterable, Sendable {
        case exchange, keychainWrite, transactionCancel, sessionRevoke, keychainRemove
    }
    let stage: Stage
    let status: NativeAuthStatus?

    func log() {
        Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "NativeAuthentication")
            .error("\(message, privacy: .public)")
    }

    var message: String {
        let detail: String
        switch status {
        case .osStatus(let value): detail = "OSStatus \(value)"
        case .http(let value): detail = "HTTP \(value)"
        case nil: detail = "status unavailable"
        }
        return "Diagnostic: [\(stage.rawValue) \(detail)]."
    }
}
