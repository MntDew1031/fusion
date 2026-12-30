import AppKit
import Foundation
import WebKit

struct NativeBrowserDOMControl: Codable, Equatable, Sendable {
    let ref: String
    let role: String
    let name: String
    let disabled: Bool
    let href: String?
    let options: [NativeBrowserDOMOption]?
    let actions: [String]

    init(ref: String, role: String, name: String, disabled: Bool, href: String?, options: [NativeBrowserDOMOption]? = nil, actions: [String] = []) {
        self.ref = ref
        self.role = role
        self.name = name
        self.disabled = disabled
        self.href = href
        self.options = options
        self.actions = actions
    }
}

struct NativeBrowserDOMOption: Codable, Equatable, Sendable {
    let optionRef: String
    let name: String
    let disabled: Bool
}

struct NativeBrowserDOMDialog: Codable, Equatable, Sendable {
    let id: String
    let kind: String
    let untrustedPageMessage: String?
}

struct NativeBrowserImage: Codable, Equatable, Sendable {
    let mimeType: String
    let base64: String
    let width: Int
    let height: Int
}

struct NativeBrowserDOMHeading: Codable, Equatable, Sendable {
    let level: Int
    let text: String
}

struct NativeBrowserDOMSnapshot: Codable, Equatable, Sendable {
    let documentID: String
    let origin: String
    let url: String
    let title: String
    let text: String
    let controls: [NativeBrowserDOMControl]
    var headings: [NativeBrowserDOMHeading]? = nil
    var dialog: NativeBrowserDOMDialog? = nil

    private enum CodingKeys: String, CodingKey {
        case documentID = "documentId"
        case origin, url, title, text, controls, headings, dialog
    }
}

enum NativeBrowserDOMEngineError: Error, Equatable, LocalizedError {
    case busy
    case needsUser
    case partialAction
    case dialogPending
    case unsupportedURL
    case unexpectedURL
    case navigationInProgress
    case staleDocument
    case staleReference
    case changedControl
    case disabledControl
    case missingOption
    case disabledOption
    case unsupportedControl
    case uploadToolRequired
    case changedValue
    case invalidText
    case noHistory
    case malformedRendererResult
    case oversizedRendererResult
    case rendererUnavailable

    var errorDescription: String? {
        switch self {
        case .needsUser:
            return "This page needs the user. Complete password, payment, one-time code or CAPTCHA steps manually."
        case .dialogPending:
            return "A page dialog is blocking the action. Completion is unconfirmed. Inspect and handle the dialog; do not repeat the action."
        case .partialAction:
            return "The page changed during the action. Some input may have been submitted. Inspect the page; do not repeat automatically."
        case .busy:
            return "Another browser DOM operation is still in progress."
        case .unsupportedURL:
            return "Browser DOM tools require an HTTP or HTTPS document with a bounded URL."
        case .unexpectedURL:
            return "The visible browser URL no longer matches the authorized document."
        case .navigationInProgress:
            return "The browser is navigating. Inspect the settled document before using browser tools."
        case .staleDocument:
            return "The browser document changed. Inspect it again before using a control."
        case .staleReference:
            return "The browser control reference is stale. Inspect the document again."
        case .changedControl:
            return "The referenced browser control changed after inspection. Inspect the document again."
        case .disabledControl:
            return "The referenced browser control is disabled."
        case .missingOption:
            return "The requested select option is missing or ambiguous."
        case .disabledOption:
            return "The requested select option is disabled."
        case .uploadToolRequired:
            return "File inputs require browser_upload. No file was selected."
        case .unsupportedControl:
            return "This control does not support agent text entry."
        case .changedValue:
            return "The field value changed since inspection. Inspect it again before replacing it."
        case .noHistory:
            return "There is no earlier page in this browser tab."
        case .invalidText:
            return "The text is invalid or exceeds the field limit."
        case .malformedRendererResult:
            return "The browser renderer returned an invalid semantic result."
        case .oversizedRendererResult:
            return "The browser renderer exceeded the semantic result limit."
        case .rendererUnavailable:
            return "The browser renderer could not complete the semantic operation."
        }
    }
}

/// Joins a renderer callback, native deadline, and task cancellation exactly
/// once. The native caller can therefore settle even while WebKit's content
/// process remains alive but cannot run JavaScript.
private final class NativeBrowserWaitClaim: @unchecked Sendable {
    private let lock = NSLock()
    private let conditionDeadline: ContinuousClock.Instant
    private var continuation: CheckedContinuation<Any?, Error>?
    private var terminal: Result<Any?, Error>?
    private var conditionWindowClosed = false

    init(conditionDeadline: ContinuousClock.Instant) {
        self.conditionDeadline = conditionDeadline
    }

    /// Returns false when cancellation or the deadline won before WebKit could
    /// be started. The supplied continuation is always resumed exactly once.
    func install(_ continuation: CheckedContinuation<Any?, Error>) -> Bool {
        lock.lock()
        if let terminal {
            lock.unlock()
            continuation.resume(with: terminal)
            return false
        }
        self.continuation = continuation
        lock.unlock()
        return true
    }

    func finish(_ result: Result<Any?, Error>) {
        lock.lock()
        guard terminal == nil else { lock.unlock(); return }
        terminal = result
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    func closeConditionWindow() {
        lock.lock()
        conditionWindowClosed = true
        lock.unlock()
    }

    /// The native monotonic close is the sole match-admission clock. Delivery
    /// grace preserves stale/error outcomes, but cannot admit a late match.
    func finishRenderer(
        _ result: Result<Any?, Error>,
        status: String?,
        timeoutResult: Any
    ) {
        lock.lock()
        let conditionIsClosed = conditionWindowClosed || ContinuousClock.now >= conditionDeadline
        let accepted = conditionIsClosed && status == "matched"
            ? Result<Any?, Error>.success(timeoutResult)
            : result
        guard terminal == nil else { lock.unlock(); return }
        terminal = accepted
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: accepted)
    }
}

/// A logical tool result may stop waiting on a page dialog, but its renderer
/// callback retains the operation lane until WebKit actually unwinds.
private final class NativeBrowserActionCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func cancel() { lock.withLock { value = true } }
    var isCancelled: Bool { lock.withLock { value } }
}

@MainActor
private final class NativeBrowserActionClaim {
    let id: UUID
    let validity: UUID
    let expectedURL: String
    let cancellation: NativeBrowserActionCancellation
    var continuation: CheckedContinuation<Any?, Error>?
    var finished = false
    var afterDrain: [() -> Void] = []

    init(id: UUID, validity: UUID, expectedURL: String, cancellation: NativeBrowserActionCancellation) {
        self.id = id; self.validity = validity; self.expectedURL = expectedURL
        self.cancellation = cancellation
    }
    func settle(_ result: Result<Any?, Error>) {
        guard !finished else { return }
        finished = true
        let pending = continuation
        continuation = nil
        pending?.resume(with: result)
    }
    func drained() {
        let callbacks = afterDrain
        afterDrain.removeAll()
        for callback in callbacks { callback() }
    }
}

/// WebKit retains its registered handler; the handler must not retain the
/// session's DOM engine or WKWebView. This bridge exists only in our isolated world.
@MainActor
private final class NativeBrowserActionAuthorization: NSObject, WKScriptMessageHandlerWithReply {
    weak var engine: NativeBrowserDOMEngine?
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        replyHandler(engine?.authorizeActionMessage(message) == true, nil)
    }
}

/// Executes fixed semantic operations against one retained WKWebView.
///
/// All JavaScript is app-authored and runs in a named isolated content world.
/// Model-provided values cross the boundary only through WebKit's arguments
/// dictionary. Renderer refs are random, map directly to `Element` objects, and
/// are useful only for the most recently accepted snapshot.
@MainActor
final class NativeBrowserDOMEngine {
    static let maximumTextBytes = 32 * 1_024
    private static let maximumHeadings = 64
    private static let maximumHeadingBytes = 256
    static let maximumTitleBytes = 1_024
    static let maximumURLBytes = 4 * 1_024
    static let maximumControls = 96
    static let maximumControlNameBytes = 256
    static let maximumOptionsPerSelect = 128
    static let maximumOptionsPerSnapshot = 512
    static let maximumOptionNameBytes = 256
    static let maximumSnapshotBytes = 64 * 1_024
    static let maximumWaitTextBytes = 256
    static let minimumWaitMilliseconds = 250
    static let maximumWaitMilliseconds = 30_000
    // The requested condition window remains timeoutMs. This small native-only
    // grace lets a responsive renderer publish its final deadline check before
    // the monotonic claimant releases a starved WebKit call.
    private static let waitSettlementGraceMilliseconds = 250

    private static let maximumRoleBytes = 64
    private static let maximumHrefBytes = 4 * 1_024
    private static let contentWorld = WKContentWorld.world(name: "Fusion.NativeBrowserDOMEngine.v1")

    private weak var webView: WKWebView?
    private let engineSecret = UUID().uuidString.lowercased()
    private var validityToken = UUID()
    private var activeOperationID: UUID?
    private var activeWaitClaim: NativeBrowserWaitClaim?
    private var activeAction: NativeBrowserActionClaim?
    var hasPendingAction: Bool { activeAction != nil }
    private let actionHandlerName = "fusionAction_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private let actionAuthorization = NativeBrowserActionAuthorization()
    /// Session installs an exact pending-operation/run/document/visibility check.
    /// Standalone DOM fixtures have no host authority and leave this nil.
    var authorizeAction: (() -> Bool)?
    private var snapshotState: SnapshotState?

    init(webView: WKWebView) {
        self.webView = webView
        actionAuthorization.engine = self
        webView.configuration.userContentController.addScriptMessageHandler(actionAuthorization,
            contentWorld: Self.contentWorld, name: actionHandlerName)
    }

    deinit {
        let handlerName = actionHandlerName
        let retainedWebView = webView
        Task { @MainActor in
            retainedWebView?.configuration.userContentController.removeScriptMessageHandler(
                forName: handlerName, contentWorld: Self.contentWorld)
        }
    }

    /// A WK dialog has no public initiating-script identity. Report uncertainty,
    /// never infer that our action ran merely because a native dialog appeared.
    func notePendingDialog() {
        activeAction?.settle(.failure(NativeBrowserDOMEngineError.dialogPending))
    }

    func finishAfterActionDrains(_ finish: @escaping () -> Void) {
        guard let activeAction else { finish(); return }
        activeAction.afterDrain.append(finish)
    }

    func retireControlRefsPreservingAction() { snapshotState = nil }

    fileprivate func authorizeActionMessage(_ message: WKScriptMessage) -> Bool {
        guard message.webView === webView, message.frameInfo.isMainFrame,
              let body = message.body as? [String: String], Set(body.keys) == ["secret", "operation"],
              body["secret"] == engineSecret, let activeAction,
              body["operation"] == activeAction.id.uuidString.lowercased(),
              activeAction.validity == validityToken, !activeAction.cancellation.isCancelled,
              webView?.url?.absoluteString == activeAction.expectedURL,
              webView?.isLoading == false else { return false }
        return authorizeAction?() ?? true
    }

    private func evaluateAction(_ script: String, arguments: [String: Any],
                                operationID: UUID, expectedURL: String) async throws -> Any? {
        guard let webView else {
            finishOperation(operationID)
            throw NativeBrowserDOMEngineError.rendererUnavailable
        }
        guard !Task.isCancelled else {
            finishOperation(operationID)
            throw CancellationError()
        }
        let cancellation = NativeBrowserActionCancellation()
        let claim = NativeBrowserActionClaim(id: operationID, validity: validityToken,
            expectedURL: expectedURL, cancellation: cancellation)
        activeAction = claim
        var arguments = arguments
        arguments["actionHandler"] = actionHandlerName
        arguments["actionToken"] = operationID.uuidString.lowercased()
        return try await withTaskCancellationHandler {
            return try await withCheckedThrowingContinuation { continuation in
                claim.continuation = continuation
                webView.callAsyncJavaScript(script, arguments: arguments, in: nil, in: Self.contentWorld) { [weak self, claim] result in
                    self?.finishOperation(operationID)
                    if self?.activeAction === claim { self?.activeAction = nil }
                    claim.drained()
                    claim.settle(result.map { Optional($0) })
                }
            }
        } onCancel: { [weak self, cancellation] in
            cancellation.cancel()
            Task { @MainActor in
                guard self?.activeAction?.id == operationID else { return }
                self?.invalidate()
            }
        }
    }

    /// Invalidates native admission synchronously and queues fixed isolated-world
    /// cleanup. An already submitted click remains truthfully acknowledged when
    /// its renderer callback arrives; no later action can use its old refs.
    func invalidate() {
        let invalidatedDocumentID = snapshotState?.documentID
        validityToken = UUID()
        snapshotState = nil
        activeWaitClaim?.finish(.failure(NativeBrowserDOMEngineError.staleDocument))
        activeWaitClaim = nil

        guard let webView, let invalidatedDocumentID else { return }
        webView.callAsyncJavaScript(
            Self.invalidateScript,
            arguments: [
                "engineSecret": engineSecret,
                "documentId": invalidatedDocumentID,
            ],
            in: nil,
            in: Self.contentWorld
        ) { _ in }
    }

    func snapshot(expectedURL: URL, allowCrossSiteLink: Bool = false) async throws -> NativeBrowserDOMSnapshot {
        guard activeOperationID == nil else { throw NativeBrowserDOMEngineError.busy }
        invalidate()
        let context = try expectedContext(for: expectedURL)
        try validateNativeDocument(expectedURL: context.url)
        guard webView != nil else { throw NativeBrowserDOMEngineError.rendererUnavailable }
        let operationID = try beginOperation()
        let operationValidity = validityToken

        let documentID = UUID().uuidString.lowercased()
        let refs = (0..<Self.maximumControls).map { _ in
            "br_\(UUID().uuidString.lowercased())"
        }
        let optionRefs = (0..<Self.maximumOptionsPerSnapshot).map { _ in
            "bo_\(UUID().uuidString.lowercased())"
        }

        let value: Any?
        do {
            value = try await evaluateAction(
                Self.snapshotScript,
                arguments: [
                    "engineSecret": engineSecret,
                    "documentId": documentID,
                    "expectedURL": context.url,
                    "expectedOrigin": context.origin,
                    "allowCrossSiteLink": allowCrossSiteLink,
                    "refCandidates": refs,
                    "optionRefCandidates": optionRefs,
                ],
                operationID: operationID, expectedURL: context.url
            )
        } catch {
            if error as? NativeBrowserDOMEngineError == .dialogPending { throw error }
            guard operationValidity == validityToken else {
                throw NativeBrowserDOMEngineError.staleDocument
            }
            throw NativeBrowserDOMEngineError.rendererUnavailable
        }

        guard operationValidity == validityToken else {
            throw NativeBrowserDOMEngineError.staleDocument
        }
        try validateNativeDocument(expectedURL: context.url)

        let accepted = try decodeSnapshot(
            value,
            documentID: documentID,
            context: context,
            candidateRefs: Set(refs),
            candidateOptionRefs: Set(optionRefs)
        )
        snapshotState = SnapshotState(
            documentID: documentID,
            url: context.url,
            origin: context.origin,
            refs: Set(accepted.controls.map(\.ref))
        )
        return accepted
    }

    func click(ref: String, expectedURL: URL, allowCrossSiteLink: Bool = false) async throws {
        try await performAction(ref: ref, expectedURL: expectedURL, text: nil, allowCrossSiteLink: allowCrossSiteLink)
    }

    func openUpload(ref: String, expectedURL: URL) async throws {
        try await performAction(ref: ref, expectedURL: expectedURL, text: nil, upload: true)
    }

    func fill(ref: String, text: String, expectedURL: URL) async throws {
        guard text.utf8.count <= 8192, !text.contains("\0") else {
            throw NativeBrowserDOMEngineError.invalidText
        }
        try await performAction(ref: ref, expectedURL: expectedURL, text: text)
    }

    func selectOption(ref: String, optionRef: String, expectedURL: URL) async throws {
        guard optionRef.hasPrefix("bo_"), UUID(uuidString: String(optionRef.dropFirst(3))) != nil else {
            throw NativeBrowserDOMEngineError.missingOption
        }
        try await performAction(ref: ref, expectedURL: expectedURL, text: nil, selectedOptionRef: optionRef)
    }

    func scroll(deltaX: Int, deltaY: Int, expectedURL: URL) async throws {
        guard (-4000...4000).contains(deltaX), (-4000...4000).contains(deltaY),
              deltaX != 0 || deltaY != 0 else { throw NativeBrowserDOMEngineError.invalidText }
        try await performAction(ref: nil, expectedURL: expectedURL, text: nil, scroll: (deltaX, deltaY))
    }

    /// Observes one fixed semantic condition in the current inspected Document.
    /// Model text is passed only as a WebKit argument and is never interpolated
    /// into JavaScript or treated as a selector.
    func waitForText(_ text: String, timeoutMs: Int, expectedURL: URL) async throws -> Bool {
        guard !text.isEmpty, text.utf8.count <= Self.maximumWaitTextBytes, !text.contains("\0"),
              (Self.minimumWaitMilliseconds...Self.maximumWaitMilliseconds).contains(timeoutMs) else {
            throw NativeBrowserDOMEngineError.invalidText
        }
        let context = try expectedContext(for: expectedURL)
        try validateNativeDocument(expectedURL: context.url)
        guard let webView else { throw NativeBrowserDOMEngineError.rendererUnavailable }
        guard let state = snapshotState,
              state.url == context.url, state.origin == context.origin else {
            throw NativeBrowserDOMEngineError.staleDocument
        }
        let operationID = try beginOperation()
        let operationValidity = validityToken
        let waitToken = UUID().uuidString.lowercased()
        defer { finishOperation(operationID) }

        let conditionDeadlineInstant = ContinuousClock.now.advanced(
            by: .milliseconds(timeoutMs)
        )
        let claim = NativeBrowserWaitClaim(conditionDeadline: conditionDeadlineInstant)
        activeWaitClaim = claim
        defer {
            if activeWaitClaim === claim { activeWaitClaim = nil }
        }
        let nativeTimeoutResult = #"{"version":1,"status":"timedOut"}"#
        let conditionDeadline = Task.detached { [claim] in
            do { try await Task.sleep(for: .milliseconds(timeoutMs)) }
            catch { return }
            claim.closeConditionWindow()
        }
        let nativeSettlementMilliseconds = timeoutMs + Self.waitSettlementGraceMilliseconds
        let deadline = Task.detached { [claim] in
            do { try await Task.sleep(for: .milliseconds(nativeSettlementMilliseconds)) }
            catch { return }
            claim.finish(.success(nativeTimeoutResult))
        }
        defer {
            conditionDeadline.cancel()
            deadline.cancel()
        }

        let value: Any?
        do {
            value = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    guard claim.install(continuation) else { return }
                    webView.callAsyncJavaScript(
                        Self.waitScript,
                        arguments: [
                            "engineSecret": engineSecret,
                            "documentId": state.documentID,
                            "expectedURL": context.url,
                            "expectedOrigin": context.origin,
                            "text": text,
                            "timeoutMs": timeoutMs,
                            "waitToken": waitToken,
                        ],
                        in: nil,
                        in: Self.contentWorld
                    ) { result in
                        switch result {
                        case .success(let value):
                            claim.finishRenderer(
                                .success(value),
                                status: Self.rendererWaitStatus(value),
                                timeoutResult: nativeTimeoutResult
                            )
                        case .failure(let error):
                            claim.finishRenderer(
                                .failure(error), status: nil,
                                timeoutResult: nativeTimeoutResult
                            )
                        }
                    }
                }
            } onCancel: { [weak self] in
                claim.finish(.failure(CancellationError()))
                Task { @MainActor in self?.cancelWait(waitToken) }
            }
        } catch {
            guard operationValidity == validityToken else {
                throw NativeBrowserDOMEngineError.staleDocument
            }
            try Task.checkCancellation()
            throw NativeBrowserDOMEngineError.rendererUnavailable
        }

        try Task.checkCancellation()
        guard operationValidity == validityToken else {
            throw NativeBrowserDOMEngineError.staleDocument
        }
        try validateNativeDocument(expectedURL: context.url)
        let result = try decodeWait(value)
        switch result.status {
        case "needsUser": throw NativeBrowserDOMEngineError.needsUser
        case "matched": return true
        case "timedOut":
            cancelWait(waitToken)
            return false
        case "staleDocument": throw NativeBrowserDOMEngineError.staleDocument
        case "unexpectedURL": throw NativeBrowserDOMEngineError.unexpectedURL
        case "cancelled": throw CancellationError()
        default: throw NativeBrowserDOMEngineError.malformedRendererResult
        }
    }

    private func cancelWait(_ token: String) {
        guard let webView else { return }
        webView.callAsyncJavaScript(
            Self.cancelWaitScript,
            arguments: ["engineSecret": engineSecret, "waitToken": token],
            in: nil,
            in: Self.contentWorld
        ) { _ in }
    }

    func navigateFragment(to url: URL, expectedURL: URL) async throws {
        try await performAction(ref: nil, expectedURL: expectedURL, text: nil, navigationURL: url.absoluteString)
    }

    /// A trusted same-document popstate proves history traversal without weakening
    /// the native provisional-navigation fence for unrelated loads.
    func prepareHistoryTraversal(to destination: URL, expectedURL: URL) async throws -> String {
        let context = try expectedContext(for: expectedURL)
        try validateNativeDocument(expectedURL: context.url)
        guard let webView else { throw NativeBrowserDOMEngineError.rendererUnavailable }
        guard let snapshot = snapshotState, snapshot.url == context.url else {
            throw NativeBrowserDOMEngineError.staleDocument
        }
        let token = UUID().uuidString.lowercased()
        let accepted = try await webView.callAsyncJavaScript("""
        const inspected = globalThis.__fusionNativeBrowserDOMEngine_v1;
        if (!inspected || inspected.engineSecret !== engineSecret ||
            inspected.documentId !== documentId || inspected.documentObject !== document ||
            inspected.documentElementObject !== document.documentElement ||
            location.href !== expectedURL || !inspected.isCurrentRevision() || inspected.needsUser()) return false;
        const key = "__fusionHistory_" + engineSecret;
        const previous = globalThis[key];
        if (previous) previous.finish(false);
        const original = document;
        let resolve;
        const promise = new Promise(r => { resolve = r; });
        const state = { token, promise, finish: null };
        let timer;
        const listener = event => {
          if (!event.isTrusted) return;
          state.finish(document === original && location.href === destination);
        };
        const leaving = event => { if (event.isTrusted) state.finish(false); };
        state.finish = result => {
          removeEventListener("popstate", listener);
          removeEventListener("pagehide", leaving);
          clearTimeout(timer);
          resolve(result);
        };
        addEventListener("popstate", listener);
        addEventListener("pagehide", leaving);
        timer = setTimeout(() => state.finish(false), 5000);
        globalThis[key] = state;
        return true;
        """, arguments: ["engineSecret": engineSecret, "token": token,
                          "documentId": snapshot.documentID,
                          "expectedURL": context.url, "destination": destination.absoluteString],
        in: nil, contentWorld: Self.contentWorld)
        guard accepted as? Bool == true else { throw NativeBrowserDOMEngineError.staleDocument }
        return token
    }

    func cancelHistoryTraversal(_ token: String) async {
        guard let webView else { return }
        _ = try? await webView.callAsyncJavaScript("""
        const key = "__fusionHistory_" + engineSecret;
        const state = globalThis[key];
        if (state && state.token === token) {
          state.finish(false);
          if (globalThis[key] === state) delete globalThis[key];
        }
        """, arguments: ["engineSecret": engineSecret, "token": token],
        in: nil, contentWorld: Self.contentWorld)
    }

    func completedSameDocumentHistoryTraversal(_ token: String) async -> Bool {
        guard let webView else { return false }
        let value = try? await webView.callAsyncJavaScript("""
        const key = "__fusionHistory_" + engineSecret;
        const state = globalThis[key];
        if (!state || state.token !== token) return false;
        const result = await state.promise;
        if (globalThis[key] === state) delete globalThis[key];
        return result;
        """, arguments: ["engineSecret": engineSecret, "token": token],
        in: nil, contentWorld: Self.contentWorld)
        return value as? Bool == true
    }

    private func performAction(ref: String?, expectedURL: URL, text: String?, selectedOptionRef: String? = nil, navigationURL: String? = nil, scroll: (Int, Int)? = nil, upload: Bool = false, allowCrossSiteLink: Bool = false) async throws {
        let context = try expectedContext(for: expectedURL)
        try validateNativeDocument(expectedURL: context.url)
        guard webView != nil else { throw NativeBrowserDOMEngineError.rendererUnavailable }
        guard let state = snapshotState,
              state.url == context.url,
              state.origin == context.origin,
              (navigationURL != nil || scroll != nil || state.refs.contains(ref ?? "")) else {
            throw NativeBrowserDOMEngineError.staleReference
        }

        // Upload only opens the picker. Authorize immediately before issuing
        // the fixed script so WebKit retains its transient activation; the
        // native delegate reauthorizes before exposing a URL to the page.
        if upload, authorizeAction?() == false {
            throw NativeBrowserDOMEngineError.staleDocument
        }
        let operationID = try beginOperation()
        let operationValidity = validityToken

        let value: Any?
        do {
            value = try await evaluateAction(
                Self.clickScript,
                arguments: [
                    "engineSecret": engineSecret,
                    "documentId": state.documentID,
                    "expectedURL": context.url,
                    "expectedOrigin": context.origin,
                    "allowCrossSiteLink": allowCrossSiteLink,
                    "ref": ref ?? "",
                    "destination": navigationURL ?? "",
                    "action": navigationURL != nil ? "navigateFragment" : scroll != nil ? "scroll" : selectedOptionRef != nil ? "selectOption" : upload ? "upload" : text == nil ? "click" : "fill",
                    "deltaX": scroll?.0 ?? 0,
                    "deltaY": scroll?.1 ?? 0,
                    "replacement": text ?? "",
                    "optionRef": selectedOptionRef ?? "",
                ],
                operationID: operationID, expectedURL: context.url
            )
        } catch {
            if error as? NativeBrowserDOMEngineError == .dialogPending { throw error }
            guard operationValidity == validityToken else {
                throw NativeBrowserDOMEngineError.staleDocument
            }
            throw NativeBrowserDOMEngineError.rendererUnavailable
        }

        let result = try decodeClick(value)
        switch result.status {
        case "submitted":
            // A synchronous HTMLElement.click() invocation already happened.
            // Navigation may invalidate the epoch before this callback arrives;
            // that must not be reported as a known non-dispatch.
            if selectedOptionRef != nil { invalidate() }
            return
        case "unexpectedURL":
            throw NativeBrowserDOMEngineError.unexpectedURL
        case "staleDocument":
            throw NativeBrowserDOMEngineError.staleDocument
        case "staleReference":
            throw NativeBrowserDOMEngineError.staleReference
        case "changedControl":
            throw NativeBrowserDOMEngineError.changedControl
        case "disabledControl":
            throw NativeBrowserDOMEngineError.disabledControl
        case "missingOption": throw NativeBrowserDOMEngineError.missingOption
        case "disabledOption": throw NativeBrowserDOMEngineError.disabledOption
        case "needsUser": throw NativeBrowserDOMEngineError.needsUser
        case "partialAction": throw NativeBrowserDOMEngineError.partialAction
        case "unsupportedControl": throw NativeBrowserDOMEngineError.unsupportedControl
        case "uploadToolRequired": throw NativeBrowserDOMEngineError.uploadToolRequired
        case "changedValue": throw NativeBrowserDOMEngineError.changedValue
        case "invalidText": throw NativeBrowserDOMEngineError.invalidText
        default:
            throw NativeBrowserDOMEngineError.malformedRendererResult
        }
    }

    /// Checks the isolated inspection before operations performed by the native host.
    func validateRevision(expectedURL: URL) async throws {
        _ = try await governedAction("validate", expectedURL: expectedURL)
    }

    struct GovernedActionResult {
        let matched: Bool
        let finalValueLength: Int?
        let mode: String?
    }

    func governedAction(_ action: String, ref: String? = nil, targetRef: String? = nil,
                        text: String? = nil, fields: [NativeBrowserFormField]? = nil,
                        key: String? = nil, submit: Bool = false, mode: String = "replace", deltaX: Int = 0, deltaY: Int = 0, expectedURL: URL) async throws -> GovernedActionResult {
        let context = try expectedContext(for: expectedURL)
        try validateNativeDocument(expectedURL: context.url)
        guard webView != nil else { throw NativeBrowserDOMEngineError.rendererUnavailable }
        guard let state = snapshotState, state.url == context.url, state.origin == context.origin else {
            throw NativeBrowserDOMEngineError.staleDocument
        }
        let operationID = try beginOperation()
        let operationValidity = validityToken
        let value: Any?
        do {
            value = try await evaluateAction(Self.governedScript, arguments: [
                "engineSecret": engineSecret, "documentId": state.documentID,
                "expectedURL": context.url, "expectedOrigin": context.origin,
                "action": action, "ref": ref ?? "", "targetRef": targetRef ?? "",
                "text": text ?? "", "fields": (fields ?? []).map { ["ref": $0.ref, "text": $0.text] },
                "keyName": key ?? "", "submit": submit, "mode": mode, "deltaX": deltaX, "deltaY": deltaY,
            ], operationID: operationID, expectedURL: context.url)
        } catch {
            if error as? NativeBrowserDOMEngineError == .dialogPending { throw error }
            guard operationValidity == validityToken else { throw NativeBrowserDOMEngineError.staleDocument }
            throw NativeBrowserDOMEngineError.rendererUnavailable
        }
        let result = try decodeClick(value)
        if ["submitted", "matched", "notFound"].contains(result.status) {
            if ["validate", "find"].contains(action) {
                guard operationValidity == validityToken else { throw NativeBrowserDOMEngineError.staleDocument }
                try validateNativeDocument(expectedURL: context.url)
            }
            if action == "type" {
                guard result.mode == mode, let length = result.finalValueLength, (0...8192).contains(length) else {
                    throw NativeBrowserDOMEngineError.malformedRendererResult
                }
            }
            return GovernedActionResult(matched: result.status != "notFound",
                finalValueLength: result.finalValueLength, mode: result.mode)
        }
        switch result.status {
        case "needsUser": throw NativeBrowserDOMEngineError.needsUser
        case "staleDocument": throw NativeBrowserDOMEngineError.staleDocument
        case "staleReference": throw NativeBrowserDOMEngineError.staleReference
        case "unexpectedURL": throw NativeBrowserDOMEngineError.unexpectedURL
        case "changedControl": throw NativeBrowserDOMEngineError.changedControl
        case "changedValue": throw NativeBrowserDOMEngineError.changedValue
        case "disabledControl": throw NativeBrowserDOMEngineError.disabledControl
        case "invalidText": throw NativeBrowserDOMEngineError.invalidText
        case "unsupportedControl": throw NativeBrowserDOMEngineError.unsupportedControl
        case "partialAction": throw NativeBrowserDOMEngineError.partialAction
        default: throw NativeBrowserDOMEngineError.malformedRendererResult
        }
    }

    func screenshot(expectedURL: URL) async throws -> NativeBrowserImage {
        try await validateRevision(expectedURL: expectedURL)
        guard let webView else { throw NativeBrowserDOMEngineError.rendererUnavailable }
        let operationID = try beginOperation()
        let validity = validityToken
        let configuration = WKSnapshotConfiguration()
        configuration.snapshotWidth = 640
        let captured: NSImage
        do { captured = try await webView.takeSnapshot(configuration: configuration) }
        catch { finishOperation(operationID); throw NativeBrowserDOMEngineError.rendererUnavailable }
        finishOperation(operationID)
        guard validity == validityToken else { throw NativeBrowserDOMEngineError.staleDocument }
        try await validateRevision(expectedURL: expectedURL)
        guard let source = captured.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw NativeBrowserDOMEngineError.rendererUnavailable
        }
        var width = min(source.width, 640, max(1, Int(Double(source.width) * 1440 / Double(source.height))))
        while width >= 80 {
            let height = max(1, Int(Double(source.height) * Double(width) / Double(source.width)))
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw NativeBrowserDOMEngineError.rendererUnavailable
            }
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let resized = context.makeImage(), let data = NSBitmapImageRep(cgImage: resized).representation(using: .jpeg, properties: [.compressionFactor: 0.6]) else {
                throw NativeBrowserDOMEngineError.rendererUnavailable
            }
            if data.count <= 47_000 {
                return NativeBrowserImage(mimeType: "image/jpeg", base64: data.base64EncodedString(), width: width, height: height)
            }
            width = width * 3 / 4
        }
        throw NativeBrowserDOMEngineError.oversizedRendererResult
    }

    private func beginOperation() throws -> UUID {
        guard activeOperationID == nil else { throw NativeBrowserDOMEngineError.busy }
        let operationID = UUID()
        activeOperationID = operationID
        return operationID
    }

    private func finishOperation(_ operationID: UUID) {
        if activeOperationID == operationID {
            activeOperationID = nil
        }
    }

    private func validateNativeDocument(expectedURL: String) throws {
        guard let webView else { throw NativeBrowserDOMEngineError.rendererUnavailable }
        guard webView.url?.absoluteString == expectedURL else {
            throw NativeBrowserDOMEngineError.unexpectedURL
        }
        guard !webView.isLoading else {
            throw NativeBrowserDOMEngineError.navigationInProgress
        }
    }

    private func expectedContext(for expectedURL: URL) throws -> ExpectedContext {
        let url = expectedURL.absoluteString
        guard !url.isEmpty, url.utf8.count <= Self.maximumURLBytes,
              let components = URLComponents(url: expectedURL, resolvingAgainstBaseURL: false),
              let rawScheme = components.scheme?.lowercased(),
              rawScheme == "http" || rawScheme == "https",
              components.user == nil, components.password == nil,
              let host = components.host, !host.isEmpty else {
            throw NativeBrowserDOMEngineError.unsupportedURL
        }

        var originComponents = URLComponents()
        originComponents.scheme = rawScheme
        originComponents.host = host.lowercased()
        if let port = components.port,
           !((rawScheme == "http" && port == 80) || (rawScheme == "https" && port == 443)) {
            originComponents.port = port
        }
        guard let origin = originComponents.string, !origin.isEmpty,
              origin.utf8.count <= Self.maximumURLBytes else {
            throw NativeBrowserDOMEngineError.unsupportedURL
        }
        return ExpectedContext(url: url, origin: origin)
    }

    private func decodeSnapshot(
        _ value: Any?,
        documentID: String,
        context: ExpectedContext,
        candidateRefs: Set<String>,
        candidateOptionRefs: Set<String>
    ) throws -> NativeBrowserDOMSnapshot {
        guard let json = value as? String else {
            throw NativeBrowserDOMEngineError.malformedRendererResult
        }
        let data = Data(json.utf8)
        guard data.count <= Self.maximumSnapshotBytes else {
            throw NativeBrowserDOMEngineError.oversizedRendererResult
        }

        let raw: RawSnapshot
        do {
            raw = try JSONDecoder().decode(RawSnapshot.self, from: data)
        } catch {
            if let status = try? JSONDecoder().decode(RawStatusResult.self, from: data),
               status.version == 1 {
                switch status.status {
                case "unexpectedURL": throw NativeBrowserDOMEngineError.unexpectedURL
                case "oversized": throw NativeBrowserDOMEngineError.oversizedRendererResult
                case "needsUser": throw NativeBrowserDOMEngineError.needsUser
                default: break
                }
            }
            throw NativeBrowserDOMEngineError.malformedRendererResult
        }
        guard raw.version == 1,
              raw.documentID == documentID,
              raw.origin == context.origin,
              raw.url == context.url,
              raw.title.utf8.count <= Self.maximumTitleBytes,
              raw.text.utf8.count <= Self.maximumTextBytes,
              raw.controls.count <= Self.maximumControls,
              raw.headings.count <= Self.maximumHeadings,
              raw.headings.allSatisfy({
                  (1...6).contains($0.level) && !$0.text.isEmpty && $0.text.utf8.count <= Self.maximumHeadingBytes
              }) else {
            throw NativeBrowserDOMEngineError.malformedRendererResult
        }

        var seen = Set<String>()
        var seenOptions = Set<String>()
        var optionCount = 0
        let allowedActions: Set<String> = ["click", "fill", "selectOption", "upload"]
        let controls = try raw.controls.map { control -> NativeBrowserDOMControl in
            let actionSet = Set(control.actions)
            guard candidateRefs.contains(control.ref), seen.insert(control.ref).inserted,
                  !control.role.isEmpty, control.role.utf8.count <= Self.maximumRoleBytes,
                  control.name.utf8.count <= Self.maximumControlNameBytes,
                  (control.href?.utf8.count ?? 0) <= Self.maximumHrefBytes,
                  control.actions.count <= allowedActions.count,
                  actionSet.count == control.actions.count,
                  actionSet.isSubset(of: allowedActions),
                  !control.disabled || control.actions.isEmpty else {
                throw NativeBrowserDOMEngineError.malformedRendererResult
            }
            let options = try control.options.map { rawOptions -> [NativeBrowserDOMOption] in
                guard !rawOptions.isEmpty,
                      rawOptions.count <= Self.maximumOptionsPerSelect,
                      optionCount + rawOptions.count <= Self.maximumOptionsPerSnapshot else {
                    throw NativeBrowserDOMEngineError.malformedRendererResult
                }
                optionCount += rawOptions.count
                return try rawOptions.map { option in
                    guard candidateOptionRefs.contains(option.optionRef),
                          seenOptions.insert(option.optionRef).inserted,
                          option.name.utf8.count <= Self.maximumOptionNameBytes else {
                        throw NativeBrowserDOMEngineError.malformedRendererResult
                    }
                    return NativeBrowserDOMOption(
                        optionRef: option.optionRef,
                        name: option.name,
                        disabled: option.disabled
                    )
                }
            }
            return NativeBrowserDOMControl(
                ref: control.ref,
                role: control.role,
                name: control.name,
                disabled: control.disabled,
                href: control.href,
                options: options,
                actions: control.actions
            )
        }

        var acceptedControls = controls
        var snapshot = NativeBrowserDOMSnapshot(
            documentID: documentID,
            origin: context.origin,
            url: context.url,
            title: raw.title,
            text: raw.text,
            controls: acceptedControls,
            headings: raw.headings
        )
        let encoder = JSONEncoder()
        while try encoder.encode(snapshot).count > Self.maximumSnapshotBytes,
              !acceptedControls.isEmpty {
            acceptedControls.removeLast()
            snapshot = NativeBrowserDOMSnapshot(
                documentID: documentID,
                origin: context.origin,
                url: context.url,
                title: raw.title,
                text: raw.text,
                controls: acceptedControls,
                headings: raw.headings
            )
        }
        guard try encoder.encode(snapshot).count <= Self.maximumSnapshotBytes else {
            throw NativeBrowserDOMEngineError.oversizedRendererResult
        }
        return snapshot
    }

    private func decodeClick(_ value: Any?) throws -> RawClickResult {
        guard let json = value as? String else {
            throw NativeBrowserDOMEngineError.malformedRendererResult
        }
        let data = Data(json.utf8)
        guard data.count <= 256 else {
            throw NativeBrowserDOMEngineError.oversizedRendererResult
        }
        do {
            let result = try JSONDecoder().decode(RawClickResult.self, from: data)
            guard result.version == 1 else {
                throw NativeBrowserDOMEngineError.malformedRendererResult
            }
            return result
        } catch let error as NativeBrowserDOMEngineError {
            throw error
        } catch {
            throw NativeBrowserDOMEngineError.malformedRendererResult
        }
    }

    private func decodeWait(_ value: Any?) throws -> RawWaitResult {
        guard let json = value as? String else {
            throw NativeBrowserDOMEngineError.malformedRendererResult
        }
        let data = Data(json.utf8)
        guard data.count <= 256,
              let result = try? JSONDecoder().decode(RawWaitResult.self, from: data),
              result.version == 1 else {
            throw NativeBrowserDOMEngineError.malformedRendererResult
        }
        return result
    }

    private static func rendererWaitStatus(_ value: Any) -> String? {
        guard let json = value as? String,
              let result = try? JSONDecoder().decode(RawWaitResult.self, from: Data(json.utf8)),
              result.version == 1 else { return nil }
        return result.status
    }

    private struct ExpectedContext {
        let url: String
        let origin: String
    }

    private struct SnapshotState {
        let documentID: String
        let url: String
        let origin: String
        let refs: Set<String>
    }

    private struct RawSnapshot: Decodable {
        let version: Int
        let documentID: String
        let origin: String
        let url: String
        let title: String
        let text: String
        let controls: [RawControl]
        let headings: [NativeBrowserDOMHeading]

        private enum CodingKeys: String, CodingKey {
            case version
            case documentID = "documentId"
            case origin, url, title, text, controls, headings
        }
    }

    private struct RawControl: Decodable {
        let ref: String
        let role: String
        let name: String
        let disabled: Bool
        let href: String?
        let options: [RawOption]?
        let actions: [String]
    }

    private struct RawOption: Decodable {
        let optionRef: String
        let name: String
        let disabled: Bool
    }

    private struct RawClickResult: Decodable {
        let version: Int
        let status: String
        let finalValueLength: Int?
        let mode: String?
    }

    private struct RawWaitResult: Decodable {
        let version: Int
        let status: String
    }

    private struct RawStatusResult: Decodable {
        let version: Int
        let status: String
    }

    private static let invalidateScript = #"""
    const key = "__fusionNativeBrowserDOMEngine_v1";
    const state = globalThis[key];
    if (state && state.engineSecret === String(engineSecret || "") &&
        state.documentId === String(documentId || "")) {
      if (state.waiters instanceof Map) {
        for (const waiter of state.waiters.values()) waiter.finish("staleDocument");
        state.waiters.clear();
      }
      if (typeof state.disposeRevision === "function") state.disposeRevision();
      if (state.refs instanceof Map) state.refs.clear();
      delete globalThis[key];
      return true;
    }
    return false;
    """#

    private static let snapshotScript = #"""
    const key = "__fusionNativeBrowserDOMEngine_v1";
    const previous = globalThis[key];
    if (previous && previous.engineSecret === String(engineSecret || "")) {
      if (typeof previous.disposeRevision === "function") previous.disposeRevision();
      if (previous.waiters instanceof Map) for (const waiter of previous.waiters.values()) waiter.finish("staleDocument");
      if (previous.refs instanceof Map) previous.refs.clear();
      delete globalThis[key];
    }
    const MAX_TEXT_BYTES = 32768;
    const MAX_TITLE_BYTES = 1024;
    const MAX_URL_BYTES = 4096;
    const MAX_NAME_BYTES = 256;
    const MAX_ROLE_BYTES = 64;
    const MAX_HREF_BYTES = 4096;
    const MAX_SNAPSHOT_BYTES = 65536;
    const MAX_CONTROLS = 96;
    const MAX_HEADINGS = 64;
    const MAX_HEADING_BYTES = 256;
    const MAX_OPTIONS_PER_SELECT = 128;
    const MAX_OPTIONS_PER_SNAPSHOT = 512;
    const MAX_OPTION_NAME_BYTES = 256;
    const MAX_OPTION_VALUE_BYTES = 8192;
    const MAX_VISITED_NODES = 20000;
    const MAX_CONTROL_ANCESTORS = 256;
    const encoder = new TextEncoder();

    const byteLength = value => encoder.encode(String(value)).byteLength;
    const utf8Prefix = (value, maximumBytes) => {
      const source = String(value || "").slice(0, maximumBytes);
      if (byteLength(source) <= maximumBytes) return source;
      let low = 0;
      let high = source.length;
      while (low < high) {
        const middle = Math.ceil((low + high) / 2);
        if (byteLength(source.slice(0, middle)) <= maximumBytes) low = middle;
        else high = middle - 1;
      }
      let result = source.slice(0, low);
      if (result.length && /[\uD800-\uDBFF]/u.test(result[result.length - 1])) {
        result = result.slice(0, -1);
      }
      return result;
    };
    const cleanText = (value, maximumBytes) => utf8Prefix(
      utf8Prefix(value, maximumBytes).replace(/\s+/gu, " ").trim(), maximumBytes
    );
    const exactOptionName = value => {
      const source = String(value ?? "");
      // Oversized hostile labels make the whole select non-actionable. They are
      // never truncated into a descriptor that could identify another option.
      if (source.length > 16384) return null;
      for (let index = 0; index < source.length; index += 1) {
        const codeUnit = source.charCodeAt(index);
        if (codeUnit === 0) return null;
        if (codeUnit >= 0xD800 && codeUnit <= 0xDBFF) {
          if (index + 1 >= source.length) return null;
          const next = source.charCodeAt(index + 1);
          if (next < 0xDC00 || next > 0xDFFF) return null;
          index += 1;
        } else if (codeUnit >= 0xDC00 && codeUnit <= 0xDFFF) {
          return null;
        }
      }
      const normalized = source.replace(/\s+/gu, " ").trim();
      return byteLength(normalized) <= MAX_OPTION_NAME_BYTES ? normalized : null;
    };
    const documentURL = utf8Prefix(String(document.URL), MAX_URL_BYTES);
    const documentOrigin = utf8Prefix(String(location.origin), MAX_URL_BYTES);
    if (documentURL !== String(expectedURL || "") ||
        documentOrigin !== String(expectedOrigin || "")) {
      return JSON.stringify({ version: 1, status: "unexpectedURL" });
    }
    const suppliedRefs = Array.isArray(refCandidates) ? refCandidates : [];
    const suppliedOptionRefs = Array.isArray(optionRefCandidates) ? optionRefCandidates : [];
    if (suppliedRefs.length !== MAX_CONTROLS || new Set(suppliedRefs).size !== MAX_CONTROLS) {
      return JSON.stringify({ version: 1, status: "invalidArguments" });
    }
    if (suppliedOptionRefs.length !== MAX_OPTIONS_PER_SNAPSHOT ||
        new Set(suppliedOptionRefs).size !== MAX_OPTIONS_PER_SNAPSHOT) {
      return JSON.stringify({ version: 1, status: "invalidArguments" });
    }

    const isSensitiveContainer = element => {
      let current = element;
      let depth = 0;
      while (current && depth < 256) {
        const tag = String(current.tagName || "").toLowerCase();
        if (tag === "script" || tag === "style" || tag === "noscript" ||
            tag === "template" || tag === "input" || tag === "textarea" ||
            tag === "select") return true;
        if (current.hasAttribute("contenteditable") &&
            current.getAttribute("contenteditable") !== "false") return true;
        current = current.parentElement;
        depth += 1;
      }
      return current !== null;
    };
    const cssVisible = (element, cache) => {
      if (!(element instanceof Element)) return false;
      if (cache.has(element)) return cache.get(element);
      const chain = [];
      let current = element;
      let depth = 0;
      while (current && !cache.has(current) && depth < 256) {
        chain.push(current);
        current = current.parentElement;
        depth += 1;
      }
      let visible = current ? (cache.get(current) ?? false) : true;
      if (depth >= 256 && current) visible = false;
      for (let index = chain.length - 1; index >= 0; index -= 1) {
        const item = chain[index];
        const style = getComputedStyle(item);
        visible = visible && !item.hidden && item.getAttribute("aria-hidden") !== "true" &&
          style.display !== "none" && style.visibility !== "hidden" &&
          style.visibility !== "collapse" && style.contentVisibility !== "hidden" &&
          Number.parseFloat(style.opacity || "1") > 0;
        cache.set(item, visible);
      }
      return cache.get(element) === true && element.getClientRects().length > 0;
    };
    const needsUser = () => {
      const candidates = document.querySelectorAll("input,iframe,[class],[id],[role],[data-sitekey],[data-captcha]");
      if (candidates.length > MAX_VISITED_NODES) return true;
      const cache = new WeakMap();
      for (const element of candidates) {
        if (!cssVisible(element,cache)) continue;
        const attributes = (["id","name","class","title","aria-label","placeholder","autocomplete","src"].map(name => String(element.getAttribute(name)||"").slice(0,512)).join(" ") + " " + (element instanceof HTMLInputElement ? nameFor(element,cache) : "")).toLowerCase();
        const autocomplete = String(element.getAttribute("autocomplete")||"").toLowerCase().split(/\s+/u);
        if (element.hasAttribute("data-sitekey") || element.hasAttribute("data-captcha")) return true;
        if (element instanceof HTMLInputElement && (element.type === "password" || autocomplete.some(token => ["current-password","new-password","one-time-code","webauthn"].includes(token) || token.startsWith("cc-")))) return true;
        if (/captcha|hcaptcha|recaptcha|turnstile|challenge-platform|verify.you.are.human|not.a.robot/u.test(attributes)) return true;
        if (element instanceof HTMLInputElement && /password|passcode|one.?time|verification.?code|credit.?card|card.?number|security.?code|\bcvv\b|\bcvc\b/u.test(attributes)) return true;
      }
      return false;
    };
    const boundedElementText = (element, maximumBytes, visibilityCache) => {
      const walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT);
      let result = "";
      let node = walker.nextNode();
      let visited = 0;
      while (node && visited < 128 && byteLength(result) < maximumBytes) {
        visited += 1;
        const parent = node.parentElement;
        if (parent && !isSensitiveContainer(parent) && cssVisible(parent, visibilityCache)) {
          const piece = cleanText(node.nodeValue, maximumBytes);
          if (piece) result = cleanText(result ? result + " " + piece : piece, maximumBytes);
        }
        node = walker.nextNode();
      }
      return result;
    };
    const roleFor = element => {
      const explicit = cleanText(element.getAttribute("role"), MAX_ROLE_BYTES)
        .split(" ")[0].toLowerCase();
      if (explicit) return explicit;
      const tag = String(element.tagName || "").toLowerCase();
      if (tag === "a") return "link";
      if (tag === "button" || tag === "summary") return "button";
      if (tag === "select") return "combobox";
      if (tag === "textarea") return "textbox";
      if (tag === "input") {
        const type = String(element.getAttribute("type") || "text").toLowerCase();
        if (type === "checkbox") return "checkbox";
        if (type === "radio") return "radio";
        if (type === "button" || type === "submit" || type === "reset" || type === "image") return "button";
        return "textbox";
      }
      return "control";
    };
    const nameFor = (element, visibilityCache) => {
      const aria = cleanText(element.getAttribute("aria-label"), MAX_NAME_BYTES);
      if (aria) return aria;
      const labelledBy = utf8Prefix(element.getAttribute("aria-labelledby"), 8192)
        .trim().split(/\s+/u).slice(0, 8);
      let labelled = "";
      for (const id of labelledBy) {
        const label = document.getElementById(id.slice(0, 1024));
        if (label) {
          const piece = boundedElementText(label, MAX_NAME_BYTES, visibilityCache);
          if (piece) labelled = cleanText(labelled ? labelled + " " + piece : piece, MAX_NAME_BYTES);
        }
      }
      if (labelled) return labelled;
      if (element.labels) {
        let labels = "";
        const labelCount = Math.min(element.labels.length, 8);
        for (let index = 0; index < labelCount; index += 1) {
          const label = element.labels[index];
          const piece = boundedElementText(label, MAX_NAME_BYTES, visibilityCache);
          if (piece) labels = cleanText(labels ? labels + " " + piece : piece, MAX_NAME_BYTES);
        }
        if (labels) return labels;
      }
      const ownText = boundedElementText(element, MAX_NAME_BYTES, visibilityCache);
      if (ownText) return ownText;
      for (const attribute of ["alt", "title", "placeholder"]) {
        const fallback = cleanText(element.getAttribute(attribute), MAX_NAME_BYTES);
        if (fallback) return fallback;
      }
      return roleFor(element);
    };
    const isControl = element => {
      if (!(element instanceof HTMLElement)) return false;
      const tag = String(element.tagName || "").toLowerCase();
      if (tag === "input" && String(element.getAttribute("type") || "text").toLowerCase() === "hidden") {
        return false;
      }
      if (["a", "button", "input", "select", "textarea", "summary"].includes(tag)) {
        return tag !== "a" || element.hasAttribute("href");
      }
      // Explicit interaction affordances need opaque refs even when authors use
      // a generic element. Do not expose every layout/text container as a control.
      if (element.hasAttribute("tabindex") && element.tabIndex >= 0 ||
          element.draggable || element.hasAttribute("ondrop")) return true;
      return ["button", "link", "checkbox", "radio", "switch", "menuitem", "tab", "option"]
        .includes(utf8Prefix(element.getAttribute("role"), MAX_ROLE_BYTES)
          .trim().split(/\s+/u)[0].toLowerCase());
    };
    const disabledFor = element => Boolean(element.disabled) ||
      element.matches(":disabled") || element.getAttribute("aria-disabled") === "true" ||
      element.closest("[inert]") !== null;
    const fingerprint = (element, visibilityCache) => {
      if (!isControl(element) || !cssVisible(element, visibilityCache)) return null;
      const tag = String(element.tagName).toLowerCase();
      return {
        tag,
        role: roleFor(element),
        name: nameFor(element, visibilityCache),
        disabled: disabledFor(element),
        href: tag === "a" ? String(element.href || "") : null,
        visible: true
      };
    };

    const structurePathFor = element => {
      const path = [];
      let current = element;
      while (current && current !== document && path.length < MAX_CONTROL_ANCESTORS) {
        path.push({
          node: current,
          parentNode: current.parentNode,
          previousElementSibling: current.previousElementSibling,
          nextElementSibling: current.nextElementSibling
        });
        current = current.parentNode;
      }
      return current === document ? path : null;
    };
    const supportsClick = (element, controlFingerprint) => {
      if (controlFingerprint.disabled || element.hasAttribute("is") || element.hasAttribute("popovertarget") ||
          element.hasAttribute("command") || element.hasAttribute("commandfor") ||
          element.getRootNode() !== document || (element.assignedSlot ?? null) !== null) return false;
      if (element instanceof HTMLAnchorElement) {
        try { const url = new URL(element.href); return ["http:","https:"].includes(url.protocol) && (allowCrossSiteLink === true || url.origin === documentOrigin) && !url.username && !url.password; }
        catch { return false; }
      }
      if (element instanceof HTMLButtonElement) return element.type !== "reset" || element.form === null;
      if (element instanceof HTMLInputElement) return ["button","submit","checkbox","radio","file"].includes(element.type);
      return element instanceof HTMLElement && element.tagName === "SUMMARY";
    };
    const formStateFor = element => element.form ? JSON.stringify({
      action:String(element.form.action),method:String(element.form.method),target:String(element.form.target),
      enctype:String(element.form.enctype),submitAction:element.getAttribute("formaction"),
      submitMethod:element.getAttribute("formmethod"),submitTarget:element.getAttribute("formtarget")
    }) : null;

    const wireHref = raw => {
      if (!raw || byteLength(raw) > MAX_HREF_BYTES) return null;
      try {
        const value = new URL(raw);
        if (!["http:", "https:"].includes(value.protocol) || value.username || value.password) return null;
        return raw;
      } catch { return null; }
    };

    // Private comparison data never enters the snapshot or tool result.
    const fillStateFor = element => {
      const tag = String(element.tagName || "").toLowerCase();
      const type = tag === "input" ? String(element.type || "text").toLowerCase() : tag;
      if (!(element instanceof HTMLTextAreaElement) &&
          (!(element instanceof HTMLInputElement) || !["text", "search", "email", "url", "tel"].includes(type))) return null;
      const autocomplete = String(element.getAttribute("autocomplete") || "").toLowerCase();
      if (autocomplete.split(/\s+/u).some(token => ["username", "current-password", "new-password", "one-time-code", "webauthn"].includes(token) || token.startsWith("cc-"))) return null;
      const prototype = tag === "textarea" ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
      const getter = Object.getOwnPropertyDescriptor(prototype, "value").get;
      const value = getter.call(element);
      if (value.length > 8192 || byteLength(value) > 8192) return null;
      return { type, multiple: Boolean(element.multiple), autocomplete, readOnly: Boolean(element.readOnly), maxLength: element.maxLength, value,
        formAction: element.form ? String(element.form.action) : null, formMethod: element.form ? String(element.form.method) : null };
    };
    const selectStateFor = element => {
      if (!(element instanceof HTMLSelectElement)) return null;
      const optionsGetter = Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, "options")?.get;
      const multipleGetter = Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, "multiple")?.get;
      const valueGetter = Object.getOwnPropertyDescriptor(HTMLOptionElement.prototype, "value")?.get;
      const disabledGetter = Object.getOwnPropertyDescriptor(HTMLOptionElement.prototype, "disabled")?.get;
      const selectedGetter = Object.getOwnPropertyDescriptor(HTMLOptionElement.prototype, "selected")?.get;
      const labelGetter = Object.getOwnPropertyDescriptor(HTMLOptionElement.prototype, "label")?.get;
      const groupDisabledGetter = Object.getOwnPropertyDescriptor(HTMLOptGroupElement.prototype, "disabled")?.get;
      if (!optionsGetter || !multipleGetter || !valueGetter || !disabledGetter ||
          !selectedGetter || !labelGetter || !groupDisabledGetter) return null;
      const collection = optionsGetter.call(element);
      if (!collection || collection.length === 0 || collection.length > MAX_OPTIONS_PER_SELECT) return null;
      const options = [];
      for (let index = 0; index < collection.length; index += 1) {
        const option = collection.item(index);
        if (!(option instanceof HTMLOptionElement)) return null;
        const value = valueGetter.call(option);
        if (typeof value !== "string" || value.length > MAX_OPTION_VALUE_BYTES) return null;
        if (value.includes("\0") || byteLength(value) > MAX_OPTION_VALUE_BYTES) return null;
        const name = exactOptionName(labelGetter.call(option));
        if (name === null) return null;
        const parent = option.parentElement;
        const groupDisabled = parent instanceof HTMLOptGroupElement
          ? Boolean(groupDisabledGetter.call(parent)) : false;
        options.push({
          element: option,
          value,
          name,
          disabled: Boolean(disabledGetter.call(option)) || groupDisabled,
          selected: Boolean(selectedGetter.call(option))
        });
      }
      return { multiple: Boolean(multipleGetter.call(element)), options };
    };

    if (needsUser()) return JSON.stringify({version:1,status:"needsUser"});
    const root = document.body || document.documentElement;
    const controls = [];
    const headings = [];
    const records = new Map();
    const visibilityCache = new WeakMap();
    let text = "";
    let visited = 0;
    let optionRefIndex = 0;
    if (root) {
      const walker = document.createTreeWalker(
        root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT
      );
      let node = root;
      while (node && visited < MAX_VISITED_NODES &&
             (byteLength(text) < MAX_TEXT_BYTES || controls.length < MAX_CONTROLS ||
              headings.length < MAX_HEADINGS)) {
        visited += 1;
        if (node.nodeType === Node.TEXT_NODE) {
          const parent = node.parentElement;
          if (parent && !isSensitiveContainer(parent) && cssVisible(parent, visibilityCache)) {
            const piece = cleanText(node.nodeValue, MAX_TEXT_BYTES);
            if (piece) text = cleanText(text ? text + " " + piece : piece, MAX_TEXT_BYTES);
          }
        } else if (node.nodeType === Node.ELEMENT_NODE) {
          const heading = headings.length < MAX_HEADINGS && /^H([1-6])$/u.exec(node.tagName);
          if (heading && !isSensitiveContainer(node) && cssVisible(node, visibilityCache)) {
            const headingText = boundedElementText(node, MAX_HEADING_BYTES, visibilityCache);
            if (headingText) headings.push({ level: Number(heading[1]), text: headingText });
          }
          if (controls.length >= MAX_CONTROLS) {
            node = walker.nextNode();
            continue;
          }
          const controlFingerprint = fingerprint(node, visibilityCache);
          if (controlFingerprint) {
            const structurePath = structurePathFor(node);
            const fillState = fillStateFor(node);
            let selectState = selectStateFor(node);
            let publicOptions;
            let publishable = true;
            if (node instanceof HTMLSelectElement) {
              publishable = selectState !== null &&
                optionRefIndex + selectState.options.length <= MAX_OPTIONS_PER_SNAPSHOT;
              if (publishable) {
                selectState.options = selectState.options.map(option => ({
                  ...option,
                  optionRef: String(suppliedOptionRefs[optionRefIndex++])
                }));
                publicOptions = selectState.options.map(option => ({
                  optionRef: option.optionRef,
                  name: option.name,
                  disabled: option.disabled
                }));
              }
            }
            if (publishable && structurePath !== null) {
              const ref = String(suppliedRefs[controls.length]);
              const wireControl = {
                ref,
                role: controlFingerprint.role,
                name: controlFingerprint.name,
                disabled: controlFingerprint.disabled,
                href: wireHref(controlFingerprint.href),
                actions: [
                  ...(supportsClick(node, controlFingerprint) ?
                    [node instanceof HTMLInputElement && node.type === "file" ? "upload" : "click"] : []),
                  ...(fillState !== null && !fillState.readOnly && !controlFingerprint.disabled ? ["fill"] : []),
                  ...(selectState !== null && !controlFingerprint.disabled ? ["selectOption"] : [])
                ]
              };
              if (publicOptions) wireControl.options = publicOptions;
              controls.push(wireControl);
              records.set(ref, {
                element: node,
                fingerprint: JSON.stringify(controlFingerprint),
                fillState,
                selectState,
                formOwner: node.form ?? null,
                formState: formStateFor(node),
                structurePath,
                rootNode: node.getRootNode(),
                assignedSlot: node.assignedSlot ?? null
              });
            }
          }
        }
        node = walker.nextNode();
      }
    }

    const title = cleanText(document.title, MAX_TITLE_BYTES);
    const result = {
      version: 1,
      documentId: String(documentId || ""),
      origin: documentOrigin,
      url: documentURL,
      title,
      text,
      controls,
      headings
    };
    let json = JSON.stringify(result);
    while (byteLength(json) > MAX_SNAPSHOT_BYTES && controls.length) {
      const removed = controls.pop();
      records.delete(removed.ref);
      json = JSON.stringify(result);
    }
    while (byteLength(json) > MAX_SNAPSHOT_BYTES && result.text) {
      result.text = utf8Prefix(result.text, Math.max(0, byteLength(result.text) - 1024));
      json = JSON.stringify(result);
    }
    if (byteLength(json) > MAX_SNAPSHOT_BYTES) {
      return JSON.stringify({ version: 1, status: "oversized" });
    }

    const finalRefs = new Map();
    for (const control of controls) {
      const record = records.get(control.ref);
      if (record) finalRefs.set(control.ref, record);
    }
    const snapshotText = () => {
      const currentRoot = document.body || document.documentElement;
      if (!currentRoot) return "";
      const currentVisibility = new WeakMap();
      // Keep traversal and visit accounting identical to the public snapshot so
      // a wait cannot match text beyond that bounded semantic view.
      const walker = document.createTreeWalker(
        currentRoot, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT
      );
      let currentText = "";
      let currentVisited = 0;
      let currentNode = currentRoot;
      while (currentNode && currentVisited < MAX_VISITED_NODES) {
        currentVisited += 1;
        if (currentNode.nodeType === Node.TEXT_NODE && byteLength(currentText) < MAX_TEXT_BYTES) {
          const parent = currentNode.parentElement;
          if (parent && !isSensitiveContainer(parent) && cssVisible(parent, currentVisibility)) {
            const piece = cleanText(currentNode.nodeValue, MAX_TEXT_BYTES);
            if (piece) currentText = cleanText(
              currentText ? currentText + " " + piece : piece, MAX_TEXT_BYTES
            );
          }
        }
        currentNode = walker.nextNode();
      }
      return currentText;
    };
    let revisionChanged = false;
    const revisionObserver = new MutationObserver(() => { revisionChanged = true; });
    revisionObserver.observe(document.documentElement,{subtree:true,childList:true,characterData:true,attributes:true});
    const trustedInput = event => { if (event.isTrusted) revisionChanged = true; };
    document.addEventListener("input",trustedInput,true);
    document.addEventListener("change",trustedInput,true);
    const isCurrentRevision = () => {
      if (revisionObserver.takeRecords().length) revisionChanged = true;
      if (revisionChanged) return false;
      for (const record of finalRefs.values()) {
        if (!record.element.isConnected) return false;
        if (record.fillState && JSON.stringify(fillStateFor(record.element)) !== JSON.stringify(record.fillState)) return false;
        if (record.selectState) {
          const current = selectStateFor(record.element);
          if (!current || current.options.length !== record.selectState.options.length || current.options.some((option,index) => option.selected !== record.selectState.options[index].selected)) return false;
        }
      }
      return true;
    };
    const disposeRevision = () => {
      revisionObserver.disconnect();
      document.removeEventListener("input",trustedInput,true);
      document.removeEventListener("change",trustedInput,true);
    };
    globalThis[key] = {
      engineSecret: String(engineSecret || ""),
      documentId: String(documentId || ""),
      expectedURL: documentURL,
      expectedOrigin: documentOrigin,
      documentObject: document,
      documentElementObject: document.documentElement,
      refs: finalRefs,
      waiters: new Map(),
      snapshotText, needsUser, isCurrentRevision, disposeRevision, formStateFor, supportsClick,
      fillStateFor,
      selectStateFor,
      clickElement: HTMLElement.prototype.click,
      fingerprint: element => fingerprint(element, new WeakMap())
    };
    return json;
    """#

    private static let waitScript = #"""
    const key = "__fusionNativeBrowserDOMEngine_v1";
    const response = status => JSON.stringify({ version: 1, status });
    const state = globalThis[key];
    const expectedDocumentId = String(documentId || "");
    const expectedURLText = String(expectedURL || "");
    const expectedOriginText = String(expectedOrigin || "");
    const needle = String(text || "");
    const token = String(waitToken || "");
    const duration = Number(timeoutMs);
    const byteLength = value => new TextEncoder().encode(String(value)).byteLength;
    if (!state || state.engineSecret !== String(engineSecret || "") ||
        state.documentId !== expectedDocumentId || state.documentObject !== document ||
        state.documentElementObject !== document.documentElement ||
        !(state.refs instanceof Map) || !(state.waiters instanceof Map) ||
        typeof state.snapshotText !== "function") return response("staleDocument");
    if (String(document.URL) !== expectedURLText || String(location.origin) !== expectedOriginText ||
        state.expectedURL !== expectedURLText || state.expectedOrigin !== expectedOriginText) {
      return response("unexpectedURL");
    }
    if (!needle || byteLength(needle) > 256 || !Number.isInteger(duration) ||
        duration < 250 || duration > 30000 || !token || state.waiters.has(token)) {
      return response("invalidArguments");
    }

    if (state.needsUser()) return response("needsUser");
    if (!state.isCurrentRevision()) return response("staleDocument");

    let observer;
    let interval;
    let finalCheckTimer;
    let timer;
    let mutationSchedule = { timer: undefined };
    let settled = false;
    let resolve;
    const promise = new Promise(value => { resolve = value; });
    const finish = status => {
      if (settled) return;
      settled = true;
      if (observer) observer.disconnect();
      if (interval) clearInterval(interval);
      if (finalCheckTimer) clearTimeout(finalCheckTimer);
      if (timer) clearTimeout(timer);
      if (mutationSchedule.timer !== undefined) clearTimeout(mutationSchedule.timer);
      if (state.waiters.get(token)?.finish === finish) state.waiters.delete(token);
      resolve(response(status));
    };
    const check = () => {
      if (settled) return;
      if (globalThis[key] !== state || state.documentObject !== document ||
          state.documentElementObject !== document.documentElement ||
          String(document.URL) !== expectedURLText || String(location.origin) !== expectedOriginText) {
        finish("staleDocument");
        return;
      }
      try {
        if (state.needsUser()) { finish("needsUser"); return; }
        if (state.snapshotText().includes(needle)) finish("matched");
      } catch {
        finish("staleDocument");
      }
    };
    state.waiters.set(token, { finish });
    // Bound hostile mutation churn to at most ten semantic rescans per second.
    const requestMutationCheck = () => {
      if (settled || mutationSchedule.timer !== undefined) return;
      mutationSchedule.timer = setTimeout(() => {
        mutationSchedule.timer = undefined;
        check();
      }, 100);
    };
    observer = new MutationObserver(requestMutationCheck);
    observer.observe(document.documentElement, {
      subtree: true, childList: true, characterData: true, attributes: true
    });
    interval = setInterval(check, 250);
    // Observe once with scheduler margin before the exact native condition
    // deadline. The deadline timer only settles and can never create a late match.
    const remaining = duration;
    finalCheckTimer = setTimeout(check, Math.max(0, remaining - 100));
    timer = setTimeout(() => finish("timedOut"), remaining);
    check();
    return await promise;
    """#

    private static let cancelWaitScript = #"""
    const key = "__fusionNativeBrowserDOMEngine_v1";
    const state = globalThis[key];
    if (!state || state.engineSecret !== String(engineSecret || "") ||
        !(state.waiters instanceof Map)) return false;
    const waiter = state.waiters.get(String(waitToken || ""));
    if (!waiter || typeof waiter.finish !== "function") return false;
    waiter.finish("cancelled");
    return true;
    """#

    private static let clickScript = #"""
    const key = "__fusionNativeBrowserDOMEngine_v1";
    const response = status => JSON.stringify({ version: 1, status });
    const authorizeStage = async () => {
      try { return await window.webkit.messageHandlers[actionHandler].postMessage({secret:engineSecret,operation:actionToken}) === true; }
      catch { return false; }
    };
    if (action !== "upload" && !await authorizeStage()) return response("staleDocument");
    const state = globalThis[key];
    if (!state || state.engineSecret !== String(engineSecret || "") ||
        state.documentId !== String(documentId || "") ||
        state.documentObject !== document ||
        state.documentElementObject !== document.documentElement) {
      return response("staleDocument");
    }
    if (String(document.URL) !== String(expectedURL || "") ||
        String(location.origin) !== String(expectedOrigin || "") ||
        state.expectedURL !== String(expectedURL || "") ||
        state.expectedOrigin !== String(expectedOrigin || "")) {
      return response("unexpectedURL");
    }
    if (!(state.refs instanceof Map)) return response("staleDocument");
    if (state.needsUser()) return response("needsUser");
    const revisionFresh = state.isCurrentRevision();
    if (String(action) === "scroll") {
      if (!Number.isInteger(deltaX) || !Number.isInteger(deltaY) ||
          Math.abs(deltaX) > 4000 || Math.abs(deltaY) > 4000 || (!deltaX && !deltaY)) return response("invalidArguments");
      if (!revisionFresh) return response("staleDocument");
      window.scrollBy({ left: deltaX, top: deltaY, behavior: "instant" });
      return response("submitted");
    }
    if (String(action) === "navigateFragment") {
      const next = new URL(String(destination));
      const here = new URL(String(document.URL));
      if (next.origin !== here.origin || next.pathname !== here.pathname || next.search !== here.search) return response("unexpectedURL");
      if (!revisionFresh) return response("staleDocument");
      location.hash = next.hash;
      return response("submitted");
    }
    const record = state.refs.get(String(ref || ""));
    if (!record) return response("staleReference");
    const target = record.element;
    if (!(target instanceof HTMLElement) || !target.isConnected ||
        target.ownerDocument !== document) {
      return response("staleReference");
    }
    const current = state.fingerprint(target);
    if (!current || JSON.stringify(current) !== record.fingerprint) {
      return response("changedControl");
    }
    if (current.disabled) return response("disabledControl");
    if (String(action) === "fill") {
      const previous = record.fillState;
      const currentFill = state.fillStateFor(target);
      if (!previous || !currentFill || currentFill.readOnly) return response("unsupportedControl");
      if ((target.form ?? null) !== record.formOwner || JSON.stringify(previous) !== JSON.stringify(currentFill)) return response("changedValue");
      if (typeof replacement !== "string" || replacement.length > 8192 ||
          replacement.includes("\0") || new TextEncoder().encode(replacement).byteLength > 8192 ||
          (currentFill.maxLength >= 0 && replacement.length > currentFill.maxLength)) return response("invalidText");
      const probe = document.createElement(target instanceof HTMLTextAreaElement ? "textarea" : "input");
      if (probe instanceof HTMLInputElement) { probe.type = currentFill.type; probe.multiple = currentFill.multiple; }
      probe.value = replacement;
      if (probe.value !== replacement) return response("invalidText");
      const prototype = target instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
      if (!revisionFresh) return response("staleDocument");
      Object.getOwnPropertyDescriptor(prototype, "value").set.call(target, replacement);
      target.dispatchEvent(new InputEvent("input", { bubbles: true, composed: true, inputType: "insertReplacementText", data: replacement }));
      if (!await authorizeStage() || state.needsUser()) return response("partialAction");
      if (state.documentObject === document && state.documentElementObject === document.documentElement && target.isConnected && target.ownerDocument === document) target.dispatchEvent(new Event("change", { bubbles: true }));
      return response("submitted");
    }
    if (String(action) === "selectOption") {
      const previous = record.selectState;
      const currentSelect = state.selectStateFor(target);
      if (!previous || !currentSelect || !(target instanceof HTMLSelectElement)) {
        return response("unsupportedControl");
      }
      if ((target.form ?? null) !== record.formOwner ||
          previous.multiple !== currentSelect.multiple ||
          previous.options.length !== currentSelect.options.length) {
        return response("changedControl");
      }
      for (let index = 0; index < previous.options.length; index += 1) {
        const before = previous.options[index];
        const now = currentSelect.options[index];
        if (before.element !== now.element || before.value !== now.value ||
            before.name !== now.name || before.disabled !== now.disabled) {
          return response("changedControl");
        }
        if (before.selected !== now.selected) {
          return response("changedValue");
        }
      }
      const requestedOptionRef = String(optionRef || "");
      let selectedIndex = -1;
      for (let index = 0; index < previous.options.length; index += 1) {
        if (previous.options[index].optionRef === requestedOptionRef) {
          if (selectedIndex !== -1) return response("missingOption");
          selectedIndex = index;
        }
      }
      if (selectedIndex === -1) return response("missingOption");
      if (previous.options[selectedIndex].disabled) return response("disabledOption");
      const setter = Object.getOwnPropertyDescriptor(HTMLOptionElement.prototype, "selected")?.set;
      const getter = Object.getOwnPropertyDescriptor(HTMLOptionElement.prototype, "selected")?.get;
      if (!setter || !getter) return response("unsupportedControl");
      if (!revisionFresh) return response("staleDocument");
      let changed = false;
      for (let index = 0; index < currentSelect.options.length; index += 1) {
        const option = currentSelect.options[index].element;
        const shouldSelect = index === selectedIndex;
        if (Boolean(getter.call(option)) !== shouldSelect) {
          setter.call(option, shouldSelect);
          changed = true;
        }
      }
      if (!Boolean(getter.call(currentSelect.options[selectedIndex].element))) {
        return response("changedValue");
      }
      if (changed) {
        target.dispatchEvent(new Event("input", { bubbles: true, composed: true }));
        if (!await authorizeStage() || state.needsUser()) return response("partialAction");
        if (state.documentObject === document && state.documentElementObject === document.documentElement &&
            target.isConnected && target.ownerDocument === document) {
          target.dispatchEvent(new Event("change", { bubbles: true }));
        }
      }
      return response("submitted");
    }
    if (!["click", "upload"].includes(String(action))) return response("invalidArguments");
    const fileInput = target instanceof HTMLInputElement && target.type === "file";
    if (action === "click" && fileInput) return response("uploadToolRequired");
    if (action === "upload" && !fileInput) return response("unsupportedControl");
    if (!state.supportsClick(target,current) || (target.form ?? null) !== record.formOwner ||
        state.formStateFor(target) !== record.formState || typeof state.clickElement !== "function") return response("unsupportedControl");
    if (target instanceof HTMLAnchorElement) {
      let destination;
      try { destination = new URL(target.href); } catch { return response("unsupportedControl"); }
      if (!["http:","https:"].includes(destination.protocol) || (allowCrossSiteLink !== true && destination.origin !== expectedOrigin) || destination.username || destination.password) return response("unsupportedControl");
    }
    if (target.form) {
      let destination;
      try { destination = new URL(target.getAttribute("formaction") || target.form.action,document.URL); } catch { return response("unsupportedControl"); }
      if (destination.origin !== expectedOrigin || !["http:","https:"].includes(destination.protocol) || destination.username || destination.password) return response("unsupportedControl");
    }
    if (!Array.isArray(record.structurePath) || record.structurePath.length === 0 ||
        record.structurePath.length > 256 || target.getRootNode() !== record.rootNode ||
        (target.assignedSlot ?? null) !== record.assignedSlot) {
      return response("changedControl");
    }
    let structuralNode = target;
    for (const part of record.structurePath) {
      if (part.node !== structuralNode || structuralNode.parentNode !== part.parentNode ||
          structuralNode.previousElementSibling !== part.previousElementSibling ||
          structuralNode.nextElementSibling !== part.nextElementSibling) {
        return response("changedControl");
      }
      structuralNode = structuralNode.parentNode;
    }
    if (structuralNode !== document) return response("changedControl");
    const style = getComputedStyle(target);
    const rect = target.getBoundingClientRect();
    const x = rect.left + rect.width / 2;
    const y = rect.top + rect.height / 2;
    if (style.pointerEvents === "none" || !Number.isFinite(x) || !Number.isFinite(y) ||
        rect.width <= 0 || rect.height <= 0 || x < 0 || y < 0 ||
        x >= window.innerWidth || y >= window.innerHeight) {
      return response("changedControl");
    }
    const hit = document.elementFromPoint(x, y);
    if (!(hit instanceof Element) || (hit !== target && !target.contains(hit))) {
      return response("changedControl");
    }
    if (!revisionFresh) return response("staleDocument");
    if (action === "upload") {
      try { HTMLInputElement.prototype.showPicker.call(target); }
      catch { return response("unsupportedControl"); }
    } else {
      state.clickElement.call(target);
    }
    return response("submitted");
    """#

    private static let governedScript = #"""
    const response = status => JSON.stringify({version: 1, status});
    const authorizeStage = async () => {
      try { return await window.webkit.messageHandlers[actionHandler].postMessage({secret:engineSecret,operation:actionToken}) === true; }
      catch { return false; }
    };
    if (!["validate","find"].includes(action) && !await authorizeStage()) return response("staleDocument");
    const state = globalThis.__fusionNativeBrowserDOMEngine_v1;
    if (!state || state.engineSecret !== engineSecret || state.documentId !== documentId ||
        state.documentObject !== document || state.documentElementObject !== document.documentElement) return response("staleDocument");
    if (location.href !== expectedURL || location.origin !== expectedOrigin) return response("unexpectedURL");
    if (state.needsUser()) return response("needsUser");
    if (!state.isCurrentRevision()) return response("staleDocument");
    if (action === "validate") return response("submitted");
    if (action === "find") return response(state.snapshotText().includes(text) ? "matched" : "notFound");
    if (action === "wheel") {
      if (!Number.isInteger(deltaX) || !Number.isInteger(deltaY) || Math.abs(deltaX)>4000 || Math.abs(deltaY)>4000 || (!deltaX && !deltaY)) return response("invalidText");
      const hit = document.elementFromPoint(innerWidth/2,innerHeight/2) || document.documentElement;
      const accepted = hit.dispatchEvent(new WheelEvent("wheel",{bubbles:true,cancelable:true,composed:true,deltaX,deltaY,deltaMode:0,clientX:innerWidth/2,clientY:innerHeight/2}));
      if (!accepted) return response("submitted");
      if (!await authorizeStage() || state.needsUser()) return response("partialAction");
      if (state.documentObject !== document || state.documentElementObject !== document.documentElement || location.href !== expectedURL) return response("submitted");
      let target = hit;
      for (let depth=0; target && depth<32; depth+=1,target=target.parentElement) {
        const style = getComputedStyle(target);
        if ((deltaY && /auto|scroll/u.test(style.overflowY) && target.scrollHeight>target.clientHeight) ||
            (deltaX && /auto|scroll/u.test(style.overflowX) && target.scrollWidth>target.clientWidth)) {
          target.scrollBy({left:deltaX,top:deltaY,behavior:"instant"}); return response("submitted");
        }
      }
      window.scrollBy({left:deltaX,top:deltaY,behavior:"instant"});
      return response("submitted");
    }
    const getTarget = identifier => {
      const record = state.refs.get(identifier);
      if (!record) return {error:"staleReference"};
      const element = record.element;
      if (!(element instanceof HTMLElement) || !element.isConnected || element.ownerDocument !== document) return {error:"staleReference"};
      const current = state.fingerprint(element);
      if (!current || JSON.stringify(current) !== record.fingerprint) return {error:"changedControl"};
      if (current.disabled) return {error:"disabledControl"};
      return {element, record};
    };
    const prepareFill = (identifier, value, append) => {
      const target = getTarget(identifier);
      if (target.error) return target;
      const previous = target.record.fillState;
      const current = state.fillStateFor(target.element);
      if (!previous || !current || current.readOnly) return {error:"unsupportedControl"};
      if ((target.element.form ?? null) !== target.record.formOwner || JSON.stringify(previous) !== JSON.stringify(current)) return {error:"changedValue"};
      const replacement = append ? current.value + value : value;
      if (typeof replacement !== "string" || replacement.includes("\0") || new TextEncoder().encode(replacement).length > 8192 ||
          (current.maxLength >= 0 && replacement.length > current.maxLength)) return {error:"invalidText"};
      const probe = document.createElement(target.element instanceof HTMLTextAreaElement ? "textarea" : "input");
      if (probe instanceof HTMLInputElement) { probe.type = current.type; probe.multiple = current.multiple; }
      probe.value = replacement;
      if (probe.value !== replacement) return {error:"invalidText"};
      return {...target, replacement, current};
    };
    const setValue = prepared => {
      const prototype = prepared.element instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
      Object.getOwnPropertyDescriptor(prototype,"value").set.call(prepared.element, prepared.replacement);
    };
    const events = async prepared => {
      if (!await authorizeStage() || !prepared.element.isConnected || prepared.element.ownerDocument !== document || state.needsUser() || prepared.element.value !== prepared.replacement) return false;
      prepared.element.dispatchEvent(new InputEvent("input", {bubbles:true,composed:true,inputType:"insertReplacementText",data:prepared.replacement}));
      if (!await authorizeStage() || state.needsUser()) return false;
      if (prepared.element.isConnected && prepared.element.ownerDocument === document && prepared.element.value === prepared.replacement) prepared.element.dispatchEvent(new Event("change",{bubbles:true}));
      return true;
    };
    const submitForm = async prepared => {
      if (!await authorizeStage() || state.needsUser()) return false;
      const form = prepared.element.form;
      if (!form || form !== prepared.record.formOwner || String(form.action) !== prepared.current.formAction || String(form.method) !== prepared.current.formMethod || state.needsUser()) return false;
      let destination;
      try { destination = new URL(form.action,document.URL); } catch { return false; }
      if (destination.origin !== expectedOrigin || !["http:","https:"].includes(destination.protocol) || destination.username || destination.password) return false;
      HTMLFormElement.prototype.requestSubmit.call(form);
      return true;
    };
    if (action === "fillForm") {
      if (!Array.isArray(fields) || fields.length < 1 || fields.length > 16) return response("invalidText");
      const prepared = fields.map(field => prepareFill(field.ref,field.text,false));
      const invalid = prepared.find(field => field.error);
      if (invalid) return response(invalid.error);
      // Install all validated values before page event handlers can replace later fields.
      for (const field of prepared) setValue(field);
      for (const field of prepared) {
        if (!field.element.isConnected || field.element.ownerDocument !== document || state.needsUser()) return response("partialAction");
        if (!await events(field)) return response("partialAction");
      }
      return response("submitted");
    }
    if (action === "type") {
      if (!["replace", "append"].includes(mode)) return response("invalidText");
      const prepared = prepareFill(ref,text,mode === "append");
      if (prepared.error) return response(prepared.error);
      setValue(prepared);
      if (!await events(prepared)) return response("partialAction");
      const finalState = state.fillStateFor(prepared.element);
      if (!finalState || finalState.value.length > 8192) return response("partialAction");
      const finalValueLength = finalState.value.length;
      if (submit && !await submitForm(prepared)) return response("partialAction");
      return JSON.stringify({version:1,status:"submitted",finalValueLength,mode});
    }
    const target = getTarget(ref);
    if (target.error) return response(target.error);
    const element = target.element;
    if (action === "hover") {
      const box = element.getBoundingClientRect();
      if (box.width <= 0 || box.height <= 0 || box.left < 0 || box.top < 0 || box.right > innerWidth || box.bottom > innerHeight) return response("changedControl");
      const options = {bubbles:true,composed:true,clientX:box.left+box.width/2,clientY:box.top+box.height/2};
      element.dispatchEvent(new MouseEvent("mouseover",options));
      if (!await authorizeStage() || !element.isConnected || state.needsUser()) return response("partialAction");
      element.dispatchEvent(new MouseEvent("mouseenter",{...options,bubbles:false}));
      if (!await authorizeStage() || !element.isConnected || state.needsUser()) return response("partialAction");
      element.dispatchEvent(new MouseEvent("mousemove",options));
      return response("submitted");
    }
    if (action === "drag") {
      const destination = getTarget(targetRef);
      if (destination.error) return response(destination.error);
      if (!element.draggable) return response("unsupportedControl");
      const transfer = new DataTransfer();
      for (const [node,type] of [[element,"dragstart"],[destination.element,"dragenter"],[destination.element,"dragover"],[destination.element,"drop"],[element,"dragend"]]) {
        if (!await authorizeStage() || !node.isConnected || state.needsUser()) return response("partialAction");
        node.dispatchEvent(new DragEvent(type,{bubbles:true,cancelable:true,composed:true,dataTransfer:transfer}));
      }
      return response("submitted");
    }
    if (action === "pressKey") {
      if (keyName === "Enter") {
        if (element instanceof HTMLButtonElement || element instanceof HTMLAnchorElement) {
          if ((element instanceof HTMLInputElement && element.type === "file") ||
              !state.supportsClick(element,state.fingerprint(element)) || (element.form ?? null) !== target.record.formOwner ||
              state.formStateFor(element) !== target.record.formState) return response("changedControl");
          if (element.form) {
            let destination;
            try { destination = new URL(element.getAttribute("formaction") || element.form.action,document.URL); } catch { return response("unsupportedControl"); }
            if (destination.origin !== expectedOrigin || !["http:","https:"].includes(destination.protocol) || destination.username || destination.password) return response("unsupportedControl");
          }
          HTMLElement.prototype.click.call(element); return response("submitted");
        }
        const prepared = prepareFill(ref,"",true);
        if (prepared.error) return response(prepared.error);
        return response(await submitForm(prepared) ? "submitted" : "unsupportedControl");
      }
      if (keyName === "Escape") { element.blur(); return response("submitted"); }
      if (keyName === "Tab") {
        const candidates = [...state.refs.values()].map(value => value.element).filter(value => value.isConnected && !value.disabled && value.tabIndex >= 0);
        const index = candidates.indexOf(element);
        if (index < 0 || !candidates[index+1]) return response("unsupportedControl");
        candidates[index+1].focus(); return response("submitted");
      }
      if (["PageUp","PageDown"].includes(keyName)) {
        window.scrollBy({top:(keyName === "PageDown" ? 1 : -1)*Math.min(innerHeight,1000),behavior:"instant"}); return response("submitted");
      }
      const prepared = prepareFill(ref,"",true);
      if (prepared.error) return response(prepared.error);
      const start = element.selectionStart, end = element.selectionEnd;
      if (!Number.isInteger(start) || !Number.isInteger(end)) return response("unsupportedControl");
      const boundaries = [...new Intl.Segmenter(undefined,{granularity:"grapheme"}).segment(prepared.replacement)].map(part => part.index).concat(prepared.replacement.length);
      const previous = [...boundaries].reverse().find(position => position < start) ?? 0;
      const next = boundaries.find(position => position > end) ?? prepared.replacement.length;
      if (["Backspace","Delete"].includes(keyName)) {
        const from = start === end && keyName === "Backspace" ? previous : start;
        const to = start === end && keyName === "Delete" ? next : end;
        prepared.replacement = prepared.replacement.slice(0,from)+prepared.replacement.slice(to);
        setValue(prepared); element.setSelectionRange(from,from);
        if (!await events(prepared)) return response("partialAction");
      } else {
        const position = keyName === "Home" || keyName === "ArrowUp" ? 0 : keyName === "End" || keyName === "ArrowDown" ? prepared.replacement.length : keyName === "ArrowLeft" ? previous : next;
        element.setSelectionRange(position,position);
      }
      return response("submitted");
    }
    return response("unsupportedControl");
    """#

}
