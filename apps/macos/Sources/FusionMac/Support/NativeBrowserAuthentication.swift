import AppKit
import AuthenticationServices
import Foundation

/// SwiftUI owns connection state; this adapter owns only Apple's login presentation.
@MainActor
protocol NativeBrowserAuthenticating: AnyObject {
    func authenticate(at url: URL, callbackScheme: String) async throws -> URL
    func cancel()
}

@MainActor
final class NativeBrowserAuthentication: NSObject, NativeBrowserAuthenticating,
    ASWebAuthenticationPresentationContextProviding {
    enum PresentationError: LocalizedError {
        case noWindow, alreadyRunning, couldNotStart, failed

        var errorDescription: String? {
            switch self {
            case .noWindow: "Could not open browser sign-in because no Fusion window is available. Open Settings and try again."
            case .alreadyRunning: "Browser sign-in is already open. Finish or cancel it before trying again."
            case .couldNotStart: "macOS could not start browser sign-in. Bring Fusion to the front and try again."
            case .failed: "Browser sign-in could not finish. Try again."
            }
        }
    }

    private var session: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<URL, Error>?
    private var anchor: NSWindow?
    private var attemptID: UUID?

    static func presentationWindow(key: NSWindow?, main: NSWindow?, windows: [NSWindow]) -> NSWindow? {
        key ?? main ?? windows.first { $0.isVisible && !$0.isMiniaturized && $0.canBecomeKey && !$0.isSheet }
    }

    func authenticate(at url: URL, callbackScheme: String) async throws -> URL {
        guard session == nil else { throw PresentationError.alreadyRunning }
        guard let window = Self.presentationWindow(key: NSApp.keyWindow, main: NSApp.mainWindow, windows: NSApp.windows) else {
            throw PresentationError.noWindow
        }
        try Task.checkCancellation()
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.anchor = window
                self.attemptID = id
                self.continuation = continuation
                let session = Self.makeSession(url: url, callbackScheme: callbackScheme) { [weak self] result, error in
                    Task { @MainActor in
                        guard let self, self.attemptID == id else { return }
                        if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                            self.finish(.failure(CancellationError()))
                        } else if error != nil {
                            self.finish(.failure(PresentationError.failed))
                        } else if let result {
                            self.finish(.success(result))
                        } else {
                            self.finish(.failure(PresentationError.failed))
                        }
                    }
                }
                session.presentationContextProvider = self
                self.session = session
                if !session.start() { self.finish(.failure(PresentationError.couldNotStart)) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard self?.attemptID == id else { return }
                self?.cancel()
            }
        }
    }

    static func makeSession(url: URL, callbackScheme: String,
                            completion: @escaping ASWebAuthenticationSession.CompletionHandler) -> ASWebAuthenticationSession {
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme, completionHandler: completion)
        session.prefersEphemeralWebBrowserSession = false
        return session
    }

    func cancel() {
        let previous = session
        finish(.failure(CancellationError()))
        previous?.cancel()
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        // The real presenting window is retained for the active authentication only.
        anchor ?? Self.presentationWindow(key: NSApp.keyWindow, main: NSApp.mainWindow, windows: NSApp.windows) ?? ASPresentationAnchor()
    }

    private func finish(_ result: Result<URL, Error>) {
        let pending = continuation
        continuation = nil
        attemptID = nil
        session = nil
        anchor = nil
        pending?.resume(with: result)
    }
}
