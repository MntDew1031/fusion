#if FUSION_QA_PROFILE
import Foundation
import FusionCore
import Security

/// Only a signed disposable QA bundle can opt into this synthetic loopback fixture.
@MainActor enum NativeChatSyncLoopbackQA {
    struct Configuration: Decodable {
        let issuer: String
        let certificateDER: Data
    }
    static let configuration: Configuration? = {
        guard let url = Bundle.main.url(forResource: "M114BLoopback", withExtension: "json") else { return nil }
        do {
            let data = try Data(contentsOf: url)
            guard data.count < 16_384 else { throw NativeQAProfile.Disabled() }
            let value = try JSONDecoder().decode(Configuration.self, from: data)
            guard let issuer = URL(string: value.issuer), issuer.scheme == "https", issuer.host == "127.0.0.1",
                  let port = issuer.port, (1024...65535).contains(port), issuer.path.isEmpty,
                  issuer.user == nil, issuer.password == nil, issuer.query == nil, issuer.fragment == nil,
                  issuer.absoluteString == value.issuer,
                  SecCertificateCreateWithData(nil, value.certificateDER as CFData) != nil else { throw NativeQAProfile.Disabled() }
            _ = NativeQAProfile.configuration
            return value
        } catch { preconditionFailure("Invalid signed M114B loopback fixture manifest") }
    }()
    static let transport: (any NativeHTTPTransport)? = configuration.map { PinnedTransport(issuer: $0.issuer, certificate: $0.certificateDER) }
    static func connection() -> NativeConnectionStore? {
        guard let configuration, let transport else { return nil }
        let root = NativeQAProfile.configuration.root
        return NativeConnectionStore(client: URLSessionNativeAuthClient(transport: transport),
            handshakeClient: URLSessionNativeHostedHandshakeClient(transport: transport),
            vault: KeychainNativeCredentialVault(backend: SyntheticKeys(root: root.appendingPathComponent("m114b-synthetic-keys"))),
            metadata: NativeAccountMetadataStore(rootURL: root.appendingPathComponent("accounts")),
            browser: Browser(issuer: configuration.issuer, transport: transport,
                requestFile: root.appendingPathComponent("M114B-consent-request.json")))
    }

    struct SyntheticKeys: NativeKeychainBackend {
        let root: URL
        private func file(_ account: String) throws -> URL {
            guard account.count == 64, account.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { throw NativeQAProfile.Disabled() }
            let manager = FileManager.default
            if !manager.fileExists(atPath: root.path) {
                try manager.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
            }
            let info = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard info.isDirectory == true, info.isSymbolicLink == false else { throw NativeQAProfile.Disabled() }
            return root.appendingPathComponent(account)
        }
        func read(account: String) throws -> Data? {
            let url = try file(account)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let data = try Data(contentsOf: url)
            guard data.count <= 512 else { throw NativeQAProfile.Disabled() }
            return data
        }
        func write(_ data: Data, account: String) throws {
            guard data.count <= 512 else { throw NativeQAProfile.Disabled() }
            let url = try file(account)
            try data.write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        func remove(account: String) throws {
            let url = try file(account)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }

    final class Browser: NativeBrowserAuthenticating {
        let issuer: String
        let transport: any NativeHTTPTransport
        let requestFile: URL
        private var attempt: UUID?
        init(issuer: String, transport: any NativeHTTPTransport, requestFile: URL) {
            self.issuer = issuer; self.transport = transport; self.requestFile = requestFile
        }
        func authenticate(at url: URL, callbackScheme: String) async throws -> URL {
            guard url.scheme == "https", url.host == "127.0.0.1", url.port == URL(string: issuer)?.port,
                  url.path == "/native/auth/authorize", callbackScheme == "com.obsidian-raven.fusion.mac.dev",
                  let transaction = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "transactionId" })?.value,
                  UUID(uuidString: transaction) != nil else { throw NativeQAProfile.Disabled() }
            let id = UUID(); attempt = id
            try JSONSerialization.data(withJSONObject: ["authorizationURL": url.absoluteString], options: [.sortedKeys])
                .write(to: requestFile, options: .atomic)
            let poll = URL(string: issuer + "/__m114b/callback?transactionId=" + transaction)!
            for _ in 0..<600 {
                guard attempt == id else { throw CancellationError() }
                try Task.checkCancellation()
                let result = try await transport.send(URLRequest(url: poll), maximumResponseBytes: 8_192)
                if result.statusCode == 200,
                   let object = try JSONSerialization.jsonObject(with: result.data) as? [String: String],
                   let text = object["callback"], let callback = URL(string: text), callback.scheme == callbackScheme {
                    attempt = nil
                    return callback
                }
                guard result.statusCode == 204 else { throw NativeQAProfile.Disabled() }
                try await Task.sleep(for: .milliseconds(500))
            }
            throw NativeQAProfile.Disabled()
        }
        func cancel() { attempt = nil }
    }

    final class PinnedTransport: NSObject, NativeHTTPTransport, URLSessionTaskDelegate, @unchecked Sendable {
        let issuer: String
        let certificate: Data
        init(issuer: String, certificate: Data) { self.issuer = issuer; self.certificate = certificate }
        func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
            guard let url = request.url, url.scheme == "https", url.host == "127.0.0.1",
                  url.port == URL(string: issuer)?.port, url.user == nil, url.password == nil,
                  url.path.hasPrefix("/api/native/v1/") || url.path == "/__m114b/callback" else { throw NativeQAProfile.Disabled() }
            let session = URLSession(configuration: CookieFreeNativeHTTPTransport.makeConfiguration(from: .ephemeral), delegate: self, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let (bytes, response) = try await session.bytes(for: request, delegate: self)
            defer { bytes.task.cancel() }
            guard let response = response as? HTTPURLResponse, response.url == url,
                  !(300...399).contains(response.statusCode) else { throw NativeQAProfile.Disabled() }
            var data = Data()
            for try await byte in bytes {
                guard data.count < maximumResponseBytes else { throw NativeIdentityError.responseTooLarge }
                data.append(byte)
            }
            return NativeHTTPResult(statusCode: response.statusCode, url: url, mimeType: response.mimeType, data: data,
                                    retryAfter: response.value(forHTTPHeaderField: "Retry-After"))
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            urlSession(session, didReceive: challenge, completionHandler: completionHandler)
        }
        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                  challenge.protectionSpace.host == "127.0.0.1", challenge.protectionSpace.port == URL(string: issuer)?.port,
                  let trust = challenge.protectionSpace.serverTrust,
                  let leaf = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                  let first = leaf.first, SecCertificateCopyData(first) as Data == certificate else {
                completionHandler(.cancelAuthenticationChallenge, nil); return
            }
            completionHandler(.useCredential, URLCredential(trust: trust))
        }
    }
}
#endif
