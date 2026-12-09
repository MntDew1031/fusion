import Foundation
import Network

/// Numeric addresses of an open connection, read from the connection itself.
struct NativeSocketFacts: Sendable, Equatable {
    let local: String
    let remote: String
}

/// Called with nil before connecting, then with the open connection's addresses
/// before the first request byte, and again whenever that connection's path changes.
typealias NativeRouteGate = @Sendable (NativeSocketFacts?) -> Bool

/// The one native path for key-carrying model discovery and context-check requests
/// on a routed provider. It opens the connection, runs the gate on the open socket,
/// and only then writes the request line and headers. A refused gate closes the
/// socket with nothing written. It never follows redirects, uses no proxy, and
/// keeps no cookies, cache or credentials.
struct NativeAdmittedHTTPTransport: NativeHTTPTransport {
    /// Test seam. Production uses the identity mapping.
    struct Seam: Sendable {
        var endpoint: @Sendable (_ host: String, _ port: UInt16) -> (host: String, port: UInt16) = { ($0, $1) }
        var facts: @Sendable (NativeSocketFacts) -> NativeSocketFacts = { $0 }
    }

    private let timeout: TimeInterval
    private let seam: Seam

    init(timeout: TimeInterval = 20, seam: Seam = .init()) {
        self.timeout = timeout
        self.seam = seam
    }

    /// This transport never sends without an admission gate.
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        throw NativeAwayStateError.unavailable
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int, gate: @escaping NativeRouteGate) async throws -> NativeHTTPResult {
        try await send(request, maximumResponseBytes: maximumResponseBytes, gate: gate, viaTailscale: false)
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int, gate: @escaping NativeRouteGate,
              viaTailscale: Bool) async throws -> NativeHTTPResult {
        guard let url = request.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host,
              viaTailscale ? NativeAwayRouting.isTailscaleHost(host) : IPv4Address(host) != nil || IPv6Address(host) != nil,
              let port = UInt16(exactly: url.port ?? (scheme == "https" ? 443 : 80)), port != 0,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              let head = Self.requestHead(request, url: url, host: host, port: url.port) else {
            throw NativeModelConnectionError.invalidEndpoint
        }
        guard gate(nil) else { throw NativeAwayStateError.unavailable }
        let target = seam.endpoint(host, port)
        guard let targetPort = NWEndpoint.Port(rawValue: target.port) else { throw NativeModelConnectionError.invalidEndpoint }
        let parameters: NWParameters = scheme == "https" ? .tls : .tcp
        parameters.preferNoProxies = true
        let exchange = Exchange(
            connection: NWConnection(host: NWEndpoint.Host(target.host), port: targetPort, using: parameters),
            request: head + (request.httpBody ?? Data()), url: url, limit: maximumResponseBytes,
            gate: gate, facts: seam.facts)
        return try await withTaskCancellationHandler {
            try await exchange.run(timeout: timeout)
        } onCancel: { exchange.finish(.failure(CancellationError())) }
    }

    private static func requestHead(_ request: URLRequest, url: URL, host: String, port: Int?) -> Data? {
        let method = request.httpMethod ?? "GET"
        let path = url.path(percentEncoded: true).isEmpty ? "/" : url.path(percentEncoded: true)
        let authority = (host.contains(":") ? "[\(host)]" : host) + (port.map { ":\($0)" } ?? "")
        var lines = ["\(method) \(path) HTTP/1.1", "Host: \(authority)", "Connection: close", "Accept-Encoding: identity"]
        let owned: Set<String> = ["host", "connection", "accept-encoding", "content-length", "transfer-encoding",
                                  "proxy-authorization", "proxy-connection"]
        for (name, value) in (request.allHTTPHeaderFields ?? [:]).sorted(by: { $0.key < $1.key })
        where !owned.contains(name.lowercased()) {
            lines.append("\(name): \(value)")
        }
        if let body = request.httpBody { lines.append("Content-Length: \(body.count)") }
        let text = lines.joined(separator: "\r\n")
        // A header may never smuggle a second line.
        guard method.utf8.allSatisfy({ (65...90).contains($0) }),
              text.utf8.allSatisfy({ $0 == 13 || $0 == 10 || (32...126).contains($0) }),
              text.components(separatedBy: "\r\n").count == lines.count,
              !lines.contains(where: { $0.contains("\r") || $0.contains("\n") }) else { return nil }
        return Data((text + "\r\n\r\n").utf8)
    }

    /// One connection, one request, one terminal result.
    private final class Exchange: @unchecked Sendable {
        private let connection: NWConnection
        private let request: Data
        private let url: URL
        private let limit: Int
        private let gate: NativeRouteGate
        private let facts: @Sendable (NativeSocketFacts) -> NativeSocketFacts
        private let queue = DispatchQueue(label: "com.obsidian-raven.fusion.model-admitted-http")
        private let lock = NSLock()
        private var continuation: CheckedContinuation<NativeHTTPResult, Error>?
        private var finished = false
        private var admitted = false
        private var buffer = Data()

        init(connection: NWConnection, request: Data, url: URL, limit: Int, gate: @escaping NativeRouteGate,
             facts: @escaping @Sendable (NativeSocketFacts) -> NativeSocketFacts) {
            self.connection = connection; self.request = request; self.url = url
            self.limit = limit; self.gate = gate; self.facts = facts
        }

        func run(timeout: TimeInterval) async throws -> NativeHTTPResult {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if finished { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                self.continuation = continuation
                lock.unlock()
                connection.stateUpdateHandler = { [weak self] state in self?.state(state) }
                connection.pathUpdateHandler = { [weak self] path in self?.pathChanged(path) }
                connection.viabilityUpdateHandler = { [weak self] viable in
                    if !viable { self?.finish(.failure(NativeAwayStateError.unavailable)) }
                }
                queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.finish(.failure(NativeModelConnectionError.timedOut))
                }
                connection.start(queue: queue)
            }
        }

        func finish(_ result: Result<NativeHTTPResult, Error>) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let continuation = self.continuation; self.continuation = nil
            buffer.removeAll(keepingCapacity: false)
            lock.unlock()
            connection.cancel()
            continuation?.resume(with: result)
        }

        private func current(_ path: NWPath?) -> NativeSocketFacts? {
            guard let local = Self.numeric(path?.localEndpoint), let remote = Self.numeric(path?.remoteEndpoint) else { return nil }
            return facts(.init(local: local, remote: remote))
        }

        private static func numeric(_ endpoint: NWEndpoint?) -> String? {
            guard case .hostPort(let host, _)? = endpoint else { return nil }
            let text: String
            switch host {
            case .ipv4(let address): text = "\(address)"
            case .ipv6(let address): text = "\(address)"
            default: return nil
            }
            return text.split(separator: "%").first.map(String.init)
        }

        private func state(_ state: NWConnection.State) {
            switch state {
            case .ready:
                lock.lock(); let first = !admitted && !finished; lock.unlock()
                guard first else { return }
                // The admission check: on the open socket, before the first request byte.
                guard let facts = current(connection.currentPath), gate(facts) else {
                    finish(.failure(NativeAwayStateError.unavailable)); return
                }
                lock.lock(); admitted = true; lock.unlock()
                connection.send(content: request, completion: .contentProcessed { [weak self] error in
                    if error != nil { self?.finish(.failure(NativeModelConnectionError.unreachable)) }
                })
                receive()
            case .waiting(let error), .failed(let error):
                finish(.failure(failure(error)))
            case .cancelled:
                finish(.failure(NativeModelConnectionError.unreachable))
            default: break
            }
        }

        /// A network change while the request is open cancels it. Nothing is resent.
        private func pathChanged(_ path: NWPath) {
            lock.lock(); let open = admitted && !finished; lock.unlock()
            guard open else { return }
            guard path.status == .satisfied, let facts = current(path), gate(facts) else {
                finish(.failure(NativeAwayStateError.unavailable)); return
            }
        }

        private func failure(_ error: NWError) -> Error {
            if connection.currentPath?.unsatisfiedReason == .localNetworkDenied { return NativeModelConnectionError.localNetworkDenied }
            if case .tls = error { return NativeModelConnectionError.secureConnection }
            return NativeModelConnectionError.unreachable
        }

        private func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, complete, error in
                guard let self else { return }
                self.lock.lock()
                if self.finished { self.lock.unlock(); return }
                if let chunk { self.buffer.append(chunk) }
                let bytes = self.buffer
                self.lock.unlock()
                let ended = complete || error != nil
                do {
                    if let response = try NativeHTTPResponseParser.parse(bytes, ended: ended, limit: self.limit) {
                        self.finish(.success(.init(statusCode: response.status, url: self.url,
                                                   mimeType: response.mimeType, data: response.body)))
                    } else if ended {
                        self.finish(.failure(NativeModelConnectionError.invalidResponse))
                    } else { self.receive() }
                } catch { self.finish(.failure(error)) }
            }
        }
    }
}

private extension UInt8 {
    var isHexDigit: Bool { (48...57).contains(self) || (65...70).contains(self) || (97...102).contains(self) }
}

/// A strict HTTP/1.1 response reader for one `Connection: close` exchange.
enum NativeHTTPResponseParser {
    struct Response: Equatable { let status: Int; let mimeType: String?; let body: Data }
    static let maximumHeadBytes = 65_536

    /// Returns nil until a whole response is available. Throws on anything malformed or oversized.
    static func parse(_ input: Data, ended: Bool, limit: Int) throws -> Response? {
        let data = Data(input)
        guard let headEnd = data.range(of: Data("\r\n\r\n".utf8)), headEnd.lowerBound <= maximumHeadBytes else {
            guard data.count <= maximumHeadBytes else { throw NativeModelConnectionError.invalidResponse }
            return nil
        }
        let headBytes = data[..<headEnd.lowerBound]
        guard headBytes.allSatisfy({ $0 == 13 || $0 == 10 || $0 == 9 || (32...126).contains($0) }) else {
            throw NativeModelConnectionError.invalidResponse
        }
        var lines = String(decoding: headBytes, as: UTF8.self).components(separatedBy: "\r\n")
        let statusLine = lines.removeFirst().split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard statusLine.count >= 2, statusLine[0] == "HTTP/1.1" || statusLine[0] == "HTTP/1.0",
              statusLine[1].count == 3, let status = Int(statusLine[1]), (200...599).contains(status) else {
            throw NativeModelConnectionError.invalidResponse
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                  !line.hasPrefix(" "), !line.hasPrefix("\t") else { throw NativeModelConnectionError.invalidResponse }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            // Conflicting framing headers are a smuggling risk; refuse them.
            if ["content-length", "transfer-encoding"].contains(name), headers[name] != nil {
                throw NativeModelConnectionError.invalidResponse
            }
            headers[name] = value
        }
        let mimeType = headers["content-type"]?.split(separator: ";").first
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let rest = Data(data[headEnd.upperBound...])
        if status == 204 || status == 304 { return .init(status: status, mimeType: mimeType, body: Data()) }
        if let encoding = headers["transfer-encoding"] {
            guard encoding.lowercased() == "chunked", headers["content-length"] == nil else {
                throw NativeModelConnectionError.invalidResponse
            }
            guard let body = try dechunk(rest, limit: limit) else { return nil }
            return .init(status: status, mimeType: mimeType, body: body)
        }
        if let declared = headers["content-length"] {
            guard declared.utf8.allSatisfy({ (48...57).contains($0) }), let length = Int(declared), length <= limit else {
                throw NativeModelConnectionError.invalidResponse
            }
            guard rest.count >= length else { return nil }
            return .init(status: status, mimeType: mimeType, body: Data(rest.prefix(length)))
        }
        guard rest.count <= limit else { throw NativeModelConnectionError.invalidResponse }
        return ended ? .init(status: status, mimeType: mimeType, body: rest) : nil
    }

    private static func dechunk(_ data: Data, limit: Int) throws -> Data? {
        var body = Data()
        var cursor = 0
        let newline = Data("\r\n".utf8)
        while true {
            guard let lineEnd = data.range(of: newline, in: cursor..<data.count) else {
                guard data.count - cursor <= 32 else { throw NativeModelConnectionError.invalidResponse }
                return nil
            }
            let sizeText = String(decoding: data[cursor..<lineEnd.lowerBound], as: UTF8.self)
                .split(separator: ";", omittingEmptySubsequences: false).first.map(String.init) ?? ""
            // Hex digits only: Int(_:radix:) would also accept a sign.
            guard (1...8).contains(sizeText.count), sizeText.utf8.allSatisfy({ $0.isHexDigit }),
                  let size = Int(sizeText, radix: 16), size <= limit - body.count else {
                throw NativeModelConnectionError.invalidResponse
            }
            if size == 0 { return body }
            let start = lineEnd.upperBound
            guard data.count >= start + size + 2 else { return nil }
            guard data[(start + size)..<(start + size + 2)] == newline else { throw NativeModelConnectionError.invalidResponse }
            body.append(data[start..<(start + size)])
            cursor = start + size + 2
        }
    }
}
