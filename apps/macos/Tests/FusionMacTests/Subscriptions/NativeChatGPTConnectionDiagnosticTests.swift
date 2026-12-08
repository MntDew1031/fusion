import Foundation
import XCTest
@testable import FusionMac

final class NativeChatGPTConnectionDiagnosticTests: XCTestCase {
    func testExistingTypedFailuresMapToClosedCategories() {
        let cases: [(Error, NativeChatGPTConnectionDiagnostic.Category)] = [
            (NativeChatGPTNamespaceError.unavailable, .unavailable),
            (NativeChatGPTNamespaceError.busy, .busy),
            (NativeChatGPTNamespaceError.changed, .changedIdentity),
            (NativeChatGPTNamespaceError.cleanupIncomplete, .cleanupIncomplete),
            (NativeChatGPTRegistrationError.unavailable, .unavailable),
            (NativeChatGPTRegistrationError.invalidMetadata, .invalidRegistration),
            (NativeChatGPTRegistrationError.changed, .changedIdentity),
            (NativeChatGPTRegistrationError.invalidTransition, .changedIdentity),
            (NativeChatGPTRegistrationError.alreadyActive, .alreadyActive),
            (NativeChatGPTConnectionError.unavailable, .unavailable),
            (NativeChatGPTConnectionError.changedRegistration, .changedIdentity),
            (NativeChatGPTConnectionError.cleanupIncomplete, .cleanupIncomplete),
            (NativeChatGPTCredentialRecordError.invalidRecord, .invalidProtectedRecord),
            (NativeChatGPTCredentialRecordError.pendingOperation, .pendingProtectedOperation),
            (NativeChatGPTCredentialRecordError.storageUnavailable, .protectedStorage),
            (NativeChatGPTSessionError.invalidResponse, .invalidResponse),
            (NativeChatGPTSessionError.requestFailed, .requestFailed),
            (NativeChatGPTSessionError.redirectRejected, .redirectRejected),
            (NativeChatGPTSessionError.unsupportedRefreshTiming, .refreshTiming),
            (NativeChatGPTSessionError.staleOperation, .staleOperation),
            (NativeChatGPTSessionError.unavailable, .unavailable),
            (NativeChatGPTSessionError.alreadyActive, .alreadyActive),
            (NativeChatGPTSessionError.refreshUncertain, .uncertainRefresh),
            (NativeChatGPTSessionError.cleanupIncomplete, .cleanupIncomplete),
            (NativeChatGPTSessionError.tokenRejected, .authorizationRejected),
            (NativeChatGPTSessionError.tokenOutcomeUnknown, .uncertainRefresh),
            (NativeChatGPTAuthorizationError.invalidAttempt, .invalidAuthorization),
            (NativeChatGPTAuthorizationError.invalidCallback, .invalidAuthorization),
            (NativeChatGPTAuthorizationError.authorizationDenied, .authorizationRejected),
            (NativeChatGPTAuthorizationError.expiredAttempt, .expiredAuthorization),
            (NativeChatGPTAuthorizationError.replayedCallback, .replayedAuthorization),
            (NativeChatGPTAuthorizationError.invalidIdentity, .invalidIdentity),
            (NativeChatGPTAuthorizationError.unsupportedAlgorithm, .unsupportedAlgorithm),
            (NativeChatGPTCatalogFailure.httpStatus(503), .catalogRejected),
            (NativeChatGPTAccountUnavailableError(diagnosticCategory: .uncertainRefresh), .uncertainRefresh),
            (CancellationError(), .cancelled)
        ]
        for (error, expected) in cases {
            XCTAssertEqual(NativeChatGPTConnectionDiagnostic(phase: .preparation, error: error),
                           .init(phase: .preparation, category: expected))
        }
    }

    func testUnknownPayloadIsNeverDescribedRetainedOrPresented() {
        let diagnostic = NativeChatGPTConnectionDiagnostic(phase: .accountSetup, error: HostileConnectionError())
        XCTAssertEqual(diagnostic, .init(phase: .accountSetup, category: .unknown))
        XCTAssertEqual(diagnostic.message, "Diagnostic: [chatgpt-account-setup-unknown].")
        XCTAssertFalse(String(describing: diagnostic).contains("PRIVATE"))
        let error = NSError(domain: "PRIVATE-DOMAIN", code: 503,
            userInfo: [NSLocalizedDescriptionKey: "PRIVATE-TOKEN https://invalid.example/?code=secret",
                       NSUnderlyingErrorKey: NativeChatGPTSessionError.tokenRejected])
        XCTAssertEqual(NativeChatGPTConnectionDiagnostic(phase: .preparation, error: error).category, .unknown,
                       "Do not infer a cause from untrusted descriptions, status codes or nested NSError payloads")
    }
}

private struct HostileConnectionError: Error, LocalizedError, CustomStringConvertible {
    var errorDescription: String? { XCTFail("Do not read unknown localized errors"); return "PRIVATE-ERROR" }
    var description: String { XCTFail("Do not describe unknown errors"); return "PRIVATE-ERROR" }
}
