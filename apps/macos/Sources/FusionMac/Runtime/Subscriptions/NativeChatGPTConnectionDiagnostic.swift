import Foundation

/// Descriptive only: closed labels never retain errors, account identifiers, URLs or response payloads.
struct NativeChatGPTConnectionDiagnostic: Equatable, Sendable {
    enum Phase: String, Sendable {
        case registration = "registration"
        case createRegistration = "create-registration"
        case accountSetup = "account-setup"
        case preparation = "preparation"
        case accountCheck = "account-check"
        case signIn = "sign-in"
        case catalog = "catalog"
        case listener = "listener"
        case reply = "reply"
        case signOut = "sign-out"
        case cleanup = "cleanup"
        /// First-launch merge: which old connection could not be checked.
        case migrationCodex = "migration-codex"
        case migrationChatGPTInFusion = "migration-chatgpt-in-fusion"
    }

    enum Category: String, Sendable {
        case unknown, unavailable, busy, cancelled
        case changedIdentity = "changed-identity"
        case invalidRegistration = "invalid-registration"
        case protectedStorage = "protected-storage"
        case invalidProtectedRecord = "invalid-protected-record"
        case pendingProtectedOperation = "pending-protected-operation"
        case refreshTiming = "refresh-timing"
        case uncertainRefresh = "uncertain-refresh"
        case cleanupIncomplete = "cleanup-incomplete"
        case authorizationRejected = "authorization-rejected"
        case invalidResponse = "invalid-response"
        case requestFailed = "request-failed"
        case redirectRejected = "redirect-rejected"
        case staleOperation = "stale-operation"
        case alreadyActive = "already-active"
        case invalidAuthorization = "invalid-authorization"
        case expiredAuthorization = "expired-authorization"
        case replayedAuthorization = "replayed-authorization"
        case invalidIdentity = "invalid-identity"
        case unsupportedAlgorithm = "unsupported-algorithm"
        case catalogRejected = "catalog-rejected"
        case connectionEnded = "connection-ended"
        case signInFailed = "sign-in-failed"
        case timedOut = "timed-out"
    }

    let phase: Phase
    let category: Category

    init(phase: Phase, category: Category) { self.phase = phase; self.category = category }
    init(phase: Phase, error: Error) { self.init(phase: phase, category: Self.category(for: error)) }

    var message: String {
        // Both interpolations come exclusively from the closed enums above.
        "Diagnostic: [chatgpt-\(phase.rawValue)-\(category.rawValue)]."
    }

    static func category(for error: Error) -> Category {
        if error is CancellationError { return .cancelled }
        if let failure = error as? NativeChatGPTAccountUnavailableError { return failure.diagnosticCategory }
        if let failure = error as? NativeChatGPTNamespaceError {
            switch failure {
            case .unavailable: return .unavailable
            case .busy: return .busy
            case .changed: return .changedIdentity
            case .cleanupIncomplete: return .cleanupIncomplete
            }
        }
        if let failure = error as? NativeChatGPTRegistrationError {
            switch failure {
            case .unavailable: return .unavailable
            case .invalidMetadata: return .invalidRegistration
            case .changed, .invalidTransition: return .changedIdentity
            case .alreadyActive: return .alreadyActive
            }
        }
        if let failure = error as? NativeChatGPTConnectionError {
            switch failure {
            case .unavailable: return .unavailable
            case .changedRegistration: return .changedIdentity
            case .cleanupIncomplete: return .cleanupIncomplete
            }
        }
        if let failure = error as? NativeChatGPTCredentialRecordError {
            switch failure {
            case .storageUnavailable: return .protectedStorage
            case .invalidRecord: return .invalidProtectedRecord
            case .pendingOperation: return .pendingProtectedOperation
            }
        }
        if let failure = error as? NativeChatGPTSessionError {
            switch failure {
            case .invalidResponse: return .invalidResponse
            case .requestFailed: return .requestFailed
            case .redirectRejected: return .redirectRejected
            case .unsupportedRefreshTiming: return .refreshTiming
            case .staleOperation: return .staleOperation
            case .unavailable: return .unavailable
            case .alreadyActive: return .alreadyActive
            case .refreshUncertain, .tokenOutcomeUnknown: return .uncertainRefresh
            case .cleanupIncomplete: return .cleanupIncomplete
            case .tokenRejected: return .authorizationRejected
            }
        }
        if let failure = error as? NativeChatGPTAuthorizationError {
            switch failure {
            case .invalidAttempt, .invalidCallback: return .invalidAuthorization
            case .authorizationDenied: return .authorizationRejected
            case .expiredAttempt: return .expiredAuthorization
            case .replayedCallback: return .replayedAuthorization
            case .invalidIdentity: return .invalidIdentity
            case .unsupportedAlgorithm: return .unsupportedAlgorithm
            }
        }
        if error is NativeChatGPTCatalogFailure { return .catalogRejected }
        // In particular, never inspect NSError userInfo or stringify an unknown error.
        return .unknown
    }
}
