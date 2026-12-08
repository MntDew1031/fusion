import Foundation

/// A deliberately small curl-compatible read grammar. This is an exact native
/// HTTP operation, never a command string executed with a network-enabled shell.
struct NativeAgentCommandNetworkRequest: Equatable, Sendable {
    let url: URL
    let method: String
    let failOnHTTPError: Bool
    let needsExplicitReview: Bool
    let riskReason: String
    var destination: String { url.absoluteString }

    static func prepare(command: String, workingDirectory: String) throws -> Self? {
        let words = command.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = words.first, first == "curl" || first == "/usr/bin/curl" else { return nil }
        let failure = NativeAgentCommandFailure.unsupportedNetworkRequest
        guard words.count >= 2, words.count <= 8, !command.contains(where: \.isNewline),
              !command.contains(where: { "$`;|&<>\\".contains($0) }) else { throw failure }
        var method = "GET", fail = false
        for option in words.dropFirst().dropLast() {
            switch option {
            case "--head": method = "HEAD"
            case "--fail": fail = true
            case "--silent", "--show-error": break
            default:
                guard option.hasPrefix("-"), !option.hasPrefix("--"), option.count > 1,
                      option.dropFirst().allSatisfy({ "IfsS".contains($0) }) else { throw failure }
                if option.contains("I") { method = "HEAD" }
                if option.contains("f") { fail = true }
            }
        }
        var text = words.last!
        if let quote = text.first, quote == "'" || quote == "\"", text.last == quote {
            text = String(text.dropFirst().dropLast())
        }
        guard text.utf8.allSatisfy({ (33...126).contains($0) }),
              !text.contains(where: { "'\"{}[]".contains($0) }),
              let parts = URLComponents(string: text),
              parts.scheme == "http" || parts.scheme == "https",
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let host = parts.host, host == host.lowercased(), !host.isEmpty, parts.percentEncodedHost == host,
              parts.port == nil || (1...65535).contains(parts.port!),
              let url = parts.url, url.absoluteString == text,
              !parts.percentEncodedPath.lowercased().contains("%00") else { throw failure }
        // Canonical IPv4 and DNS names only. Refuse alternative numeric address
        // formats rather than letting URLSession reinterpret an approved host.
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let canonicalIPv4 = labels.count == 4 && labels.allSatisfy {
            guard let number = UInt8($0) else { return false }
            return String(number) == $0
        }
        let numericSpelling = labels.allSatisfy { label in
            if label.utf8.allSatisfy({ (48...57).contains($0) }) { return true }
            return label.hasPrefix("0x") && label.count > 2
                && label.dropFirst(2).utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        let dnsSuffix = host == "localhost" || (labels.count > 1 && labels.last!.utf8.contains(where: { (97...122).contains($0) }))
        let dnsName = dnsSuffix && labels.allSatisfy {
            !$0.isEmpty && $0.count <= 63 && $0.first != "-" && $0.last != "-"
                && $0.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
        guard host.count <= 253, canonicalIPv4 || (dnsName && !numericSpelling) else { throw failure }
        let scoped = workingDirectory == "." || !NativeAgentApprovalMode.requiresScopedMutationReview(paths: [workingDirectory])
        let lowRisk = method == "HEAD" && host == "127.0.0.1"
            && ["", "/", "/health"].contains(parts.percentEncodedPath) && scoped
        return .init(url: url, method: method, failOnHTTPError: fail, needsExplicitReview: !lowRisk,
            riskReason: lowRisk
                ? "Exact loopback health HEAD request with no body, credentials, query, or redirects."
                : "This destination or request may have effects that Fusion cannot establish as low risk; review this exact request.")
    }
}

/// Reuses the command owner and native settlement contract. There is no child
/// process in this lane: settlement is confirmed by URLSession invalidation,
/// after its task and delegate callbacks have finished.
enum NativeAgentCommandHTTPWorker {
    static func run(_ prepared: NativeAgentPreparedCommand, grantID: String,
                    authorization: NativeWorkspacePublicationFence,
                    cancellation: NativeAgentCommandCancellation, deadline: UInt64,
                    onOutput: @escaping @Sendable (String) -> Void) throws -> NativeAgentCommandReceipt {
        guard let request = prepared.review.networkRequest, !prepared.isFullAccess,
              prepared.nodeAdmission == nil, prepared.verificationProtectedRoots == nil else {
            throw NativeAgentCommandFailure.invalidRequest
        }
        let transfer = NativeAgentCommandHTTPTransfer(request: request, timeout: prepared.review.timeoutSeconds,
                                                       settlement: cancellation)
        try prepared.validate()
        try prepared.validateRestrictedBoundary()
        try authorization.performAuthorized(grantID: grantID) {
            guard !cancellation.isCancelled else { throw NativeAgentCommandFailure.inactive }
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw NativeAgentCommandFailure.admissionTimedOut }
            transfer.start()
        }
        var cancelled = false, timedOut = false, changed = false
        var stoppedAt: UInt64?
        var nextValidation: UInt64 = 0
        var published = Data()
        while cancellation.state == .pending {
            let now = DispatchTime.now().uptimeNanoseconds
            if cancellation.isCancelled || !authorization.authorize(grantID: grantID) { cancelled = true }
            if now >= deadline { timedOut = true }
            if now >= nextValidation {
                do { try prepared.validate(); try prepared.validateRestrictedBoundary() }
                catch { changed = true }
                nextValidation = now + 100_000_000
            }
            if cancelled || timedOut || changed {
                if stoppedAt == nil { stoppedAt = now; transfer.cancel() }
            }
            let snapshot = transfer.snapshot
            if snapshot.data != published {
                published = snapshot.data
                onOutput(String(decoding: published, as: UTF8.self))
            }
            // Retain the native transport's settlement callback if cancellation
            // takes unexpectedly long. The UI must keep its existing hold.
            if let stoppedAt, now - stoppedAt >= 5_000_000_000 { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        do { try prepared.validate() } catch { changed = true }
        let snapshot = transfer.snapshot
        if snapshot.data != published { onOutput(String(decoding: snapshot.data, as: UTF8.self)) }
        let incomplete = cancellation.state != .confirmed
        let failedHTTP = request.failOnHTTPError && (snapshot.httpStatus ?? 0) >= 400
        let status = incomplete ? "cleanupIncomplete" : changed ? "workspaceChanged" : cancelled ? "cancelled"
            : timedOut ? "timedOut" : snapshot.truncated ? "outputLimit" : snapshot.failure ?? "completed"
        let successful = status == "completed" && !failedHTTP && snapshot.httpStatus != nil
        return .init(status: status, output: String(decoding: snapshot.data, as: UTF8.self),
            exitCode: successful ? 0 : failedHTTP ? 22 : 1, terminationSignal: nil,
            truncated: snapshot.truncated, timedOut: timedOut, cancelled: cancelled, launched: true,
            cleanupIncomplete: incomplete, workspaceChanged: changed,
            message: "Fusion performed one native HTTP \(request.method) request for the reviewed URL; no shell or curl process was launched. "
                + (incomplete ? "Transport cleanup is not yet confirmed." : "Transport cleanup is confirmed."),
            capabilityLimits: ["one exact HTTP(S) GET or HEAD request", "no redirects, uploads, cookies, credential storage, or proxy",
                               "no shell network access or filesystem writes", "response limited to 64 KiB"])
    }
}

private final class NativeAgentCommandHTTPTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Snapshot {
        var data = Data()
        var httpStatus: Int?
        var truncated = false
        var failure: String?
    }
    private let lock = NSLock()
    private let request: NativeAgentCommandNetworkRequest
    private let timeout: Int
    private let settlement: NativeAgentCommandCancellation
    private var session: URLSession?
    private var state = Snapshot()
    private var invalidating = false
    var snapshot: Snapshot { lock.withLock { state } }

    init(request: NativeAgentCommandNetworkRequest, timeout: Int, settlement: NativeAgentCommandCancellation) {
        self.request = request; self.timeout = timeout; self.settlement = settlement
    }
    func start() {
        let configuration = CookieFreeNativeHTTPTransport.makeConfiguration(from: .ephemeral,
            requestTimeout: TimeInterval(timeout), resourceTimeout: TimeInterval(timeout))
        configuration.connectionProxyDictionary = [:]
        configuration.httpAdditionalHeaders = [:]
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        lock.withLock { self.session = session }
        var native = URLRequest(url: request.url)
        native.httpMethod = request.method
        native.httpShouldHandleCookies = false
        session.dataTask(with: native).resume()
    }
    func cancel() {
        let session: URLSession? = lock.withLock {
            guard !invalidating else { return nil }
            invalidating = true
            return self.session
        }
        session?.invalidateAndCancel()
    }
    private func refuse(_ reason: String) {
        lock.withLock { if state.failure == nil { state.failure = reason } }
        cancel()
    }
    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        lock.withLock { self.session = nil }
        settlement.markSettled(true)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        refuse("redirectRefused")
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        handle(challenge, completionHandler: completionHandler)
    }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        handle(challenge, completionHandler: completionHandler)
    }
    private func handle(_ challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            refuse("authenticationRefused")
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse, response.url == request.url else {
            refuse("responseRefused"); completionHandler(.cancel); return
        }
        lock.withLock {
            state.httpStatus = response.statusCode
            if request.method == "HEAD" { state.data = Data("HTTP \(response.statusCode)\n".utf8) }
        }
        if (300...399).contains(response.statusCode) {
            refuse("redirectRefused"); completionHandler(.cancel); return
        }
        if request.method != "HEAD", response.expectedContentLength > NativeAgentCommandWorker.outputLimit {
            lock.withLock { state.truncated = true }
            refuse("outputLimit"); completionHandler(.cancel); return
        }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let oversized: Bool = lock.withLock {
            guard !invalidating else { return false }
            let available = NativeAgentCommandWorker.outputLimit - state.data.count
            state.data.append(data.prefix(available))
            if data.count > available { state.truncated = true; return true }
            return false
        }
        if oversized { refuse("outputLimit") }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.withLock {
            if error != nil, state.failure == nil { state.failure = "transportFailed" }
        }
        cancel()
    }
}
