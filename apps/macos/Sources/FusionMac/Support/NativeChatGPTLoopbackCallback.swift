import Darwin
import Foundation

enum NativeChatGPTLoopbackError: Error, Equatable {
    case unavailable, invalidAttempt, invalidCallback, expired, cancelled, alreadyAwaited, cleanupIncomplete
}

/// Binds before browser presentation. This owner validates a private attempt copy;
/// the account session must begin with authorizationAttempt and revalidate the returned URL.
final class NativeChatGPTLoopbackCallback: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let redirectURI: URL
    let authorizationAttempt: NativeChatGPTAuthorizationAttempt
    let authorizationURL: URL
    private let listener: Int32
    private let deadline: ContinuousClock.Instant
    private let connectionTimeout: Duration
    private let now: @Sendable () -> Date
    private let instant: @Sendable () -> ContinuousClock.Instant
    private let closeDescriptor: @Sendable (Int32) -> Int32
    private let lock = NSLock()
    private var cancelled = false
    private var claimed = false
    private var completion: Result<URL, Error>?
    private var callbackWaiter: CheckedContinuation<URL, Error>?
    private var drainWaiters: [CheckedContinuation<NativeRuntimeCleanupState, Never>] = []
    private var cleanup: NativeRuntimeCleanupState = .pending
    private static let maximumRequestBytes = 32_768
    private static let maximumQueryBytes = 24_576

    init(timeout: Duration = .seconds(300), connectionTimeout: Duration = .seconds(2),
         now: @escaping @Sendable () -> Date = { Date() },
         instant: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         closeDescriptor: @escaping @Sendable (Int32) -> Int32 = { Darwin.close($0) },
         makeAttempt: (URL) throws -> NativeChatGPTAuthorizationAttempt) throws {
        guard timeout > .zero, timeout <= .seconds(300), connectionTimeout > .zero,
              connectionTimeout <= .seconds(2) else { throw NativeChatGPTLoopbackError.invalidAttempt }
        let deadline = instant().advanced(by: timeout)
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NativeChatGPTLoopbackError.unavailable }
        do {
            try Self.configure(fd)
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            address.sin_port = 0
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let inspected = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
            }
            guard bound == 0, inspected == 0, address.sin_addr.s_addr == inet_addr("127.0.0.1"),
                  address.sin_port != 0, Darwin.listen(fd, 4) == 0 else { throw NativeChatGPTLoopbackError.unavailable }
            let redirect = URL(string: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/auth/callback")!
            let attempt = try makeAttempt(redirect)
            guard attempt.redirectURI == redirect, !attempt.isConsumed, attempt.expiresAt > now(),
                  instant() < deadline else { throw NativeChatGPTLoopbackError.invalidAttempt }
            self.authorizationURL = try attempt.authorizationURL()
            self.redirectURI = redirect; self.authorizationAttempt = attempt
        } catch {
            // Never retry a close whose descriptor ownership is uncertain.
            guard closeDescriptor(fd) == 0 else { throw NativeChatGPTLoopbackError.cleanupIncomplete }
            throw (error as? NativeChatGPTLoopbackError) ?? NativeChatGPTLoopbackError.invalidAttempt
        }
        self.listener = fd; self.deadline = deadline; self.connectionTimeout = connectionTimeout
        self.now = now; self.instant = instant; self.closeDescriptor = closeDescriptor
        DispatchQueue(label: "fusion.chatgpt.loopback").async { [self] in run() }
    }

    var description: String { "NativeChatGPTLoopbackCallback([redacted])" }
    var debugDescription: String { description }
    var cleanupState: NativeRuntimeCleanupState { lock.withLock { cleanup } }

    /// Only one waiter can receive a callback. Cancellation waits for this owner's close/join.
    func waitForCallback() async throws -> URL {
        let admitted = lock.withLock { () -> Bool in
            guard !claimed else { return false }
            claimed = true; return true
        }
        guard admitted else { throw NativeChatGPTLoopbackError.alreadyAwaited }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result: Result<URL, Error>? = lock.withLock {
                    if let completion { return completion }
                    callbackWaiter = continuation
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: { self.requestCancellation() }
    }

    func cancelAndDrain() async -> NativeRuntimeCleanupState {
        requestCancellation()
        return await withCheckedContinuation { continuation in
            let result: NativeRuntimeCleanupState? = lock.withLock {
                if completion != nil { return cleanup }
                drainWaiters.append(continuation)
                return nil
            }
            if let result { continuation.resume(returning: result) }
        }
    }

    private func requestCancellation() { lock.withLock { if completion == nil { cancelled = true } } }
    private var isCancelled: Bool { lock.withLock { cancelled } }
    private var expired: Bool { instant() >= deadline || now() >= authorizationAttempt.expiresAt }

    /// This serial worker alone uses and closes every socket; cancellation never closes an FD underneath I/O.
    private func run() {
        var attempt = authorizationAttempt
        var result: Result<URL, Error> = .failure(NativeChatGPTLoopbackError.expired)
        var settled = true
        do {
            while !isCancelled, !expired {
                guard try ready(listener, events: Int16(POLLIN), until: deadline) else { break }
                let client = Darwin.accept(listener, nil, nil)
                if client < 0 {
                    if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                    throw NativeChatGPTLoopbackError.unavailable
                }
                let outcome: Result<URL, Error>?
                do {
                    try Self.configure(client)
                    outcome = try receive(client, attempt: &attempt)
                } catch { outcome = nil }
                if closeDescriptor(client) != 0 { settled = false }
                if !settled { break }
                if let outcome { result = outcome; break }
            }
        } catch { result = .failure(NativeChatGPTLoopbackError.unavailable) }
        if closeDescriptor(listener) != 0 { settled = false }
        finish(result, settled: settled)
    }

    private func receive(_ client: Int32, attempt: inout NativeChatGPTAuthorizationAttempt) throws -> Result<URL, Error>? {
        let limit = min(deadline, instant().advanced(by: connectionTimeout))
        guard let bytes = try readRequest(client, until: limit), let callback = parse(bytes) else {
            try? respond(client, accepted: false, until: limit)
            return nil
        }
        guard !isCancelled, !expired else { return nil }
        let outcome: Result<URL, Error>?
        do {
            _ = try attempt.consumeCallback(callback, now: now(), instant: instant())
            outcome = .success(callback)
        } catch NativeChatGPTAuthorizationError.authorizationDenied {
            // A correctly bound OAuth error must reach the session's authoritative validation too.
            outcome = .success(callback)
        } catch {
            outcome = attempt.isConsumed ? .failure(NativeChatGPTLoopbackError.invalidCallback) : nil
        }
        try? respond(client, accepted: outcome != nil, until: limit)
        return outcome
    }

    private func readRequest(_ fd: Int32, until limit: ContinuousClock.Instant) throws -> Data? {
        var data = Data()
        let separator = Data([13, 10, 13, 10])
        var buffer = [UInt8](repeating: 0, count: 4096)
        while try ready(fd, events: Int16(POLLIN), until: limit) {
            let count = Darwin.recv(fd, &buffer, min(buffer.count, Self.maximumRequestBytes + 1 - data.count), 0)
            if count < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                return nil
            }
            guard count > 0 else { return nil }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= Self.maximumRequestBytes else { return nil }
            if let end = data.range(of: separator) {
                // Body bytes and pipelined requests are never interpreted as callbacks.
                guard end.upperBound == data.endIndex else { return nil }
                return data
            }
        }
        return nil
    }

    private func parse(_ data: Data) -> URL? {
        guard data.allSatisfy({ $0 == 9 || $0 == 10 || $0 == 13 || (32...126).contains($0) }),
              data.suffix(4) == Data([13, 10, 13, 10]),
              let text = String(data: data.dropLast(4), encoding: .ascii) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first, lines.count <= 65 else { return nil }
        let request = first.split(separator: " ", omittingEmptySubsequences: false)
        guard request.count == 3, request[0] == "GET", request[2] == "HTTP/1.1" else { return nil }
        let target = String(request[1])
        guard target.hasPrefix("/auth/callback?"), !target.contains("#"),
              target.utf8.count - "/auth/callback?".utf8.count <= Self.maximumQueryBytes else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = String(line[..<colon]).lowercased()
            guard !name.isEmpty, name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  headers[name] == nil else { return nil }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            guard !value.contains("\r"), !value.contains("\n") else { return nil }
            headers[name] = value
        }
        guard let port = redirectURI.port, headers["host"] == "127.0.0.1:\(port)",
              headers["transfer-encoding"] == nil, headers["expect"] == nil,
              headers["content-length"].map({ $0 == "0" }) ?? true else { return nil }
        let raw = "http://127.0.0.1:\(port)" + target
        guard let url = URL(string: raw), url.absoluteString == raw else { return nil }
        return url
    }

    private func respond(_ fd: Int32, accepted: Bool, until limit: ContinuousClock.Instant) throws {
        let body = accepted ? "Sign-in received. You can return to Fusion.\n" : "Request not accepted.\n"
        let status = accepted ? "200 OK" : "400 Bad Request"
        let data = Data(("HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nPragma: no-cache\r\nContent-Security-Policy: default-src 'none'\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body).utf8)
        var offset = 0
        while offset < data.count, try ready(fd, events: Int16(POLLOUT), until: limit) {
            let count = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!.advanced(by: offset), data.count - offset, 0) }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                return
            }
            guard count > 0 else { return }
            offset += count
        }
    }

    private func ready(_ fd: Int32, events: Int16, until limit: ContinuousClock.Instant) throws -> Bool {
        while !isCancelled, !expired, instant() < limit {
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let result = Darwin.poll(&descriptor, 1, 50)
            if result < 0 {
                if errno == EINTR { continue }
                throw NativeChatGPTLoopbackError.unavailable
            }
            if result == 0 { continue }
            if descriptor.revents & events != 0 { return !isCancelled && !expired && instant() < limit }
            if descriptor.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { return false }
        }
        return false
    }

    private static func configure(_ fd: Int32) throws {
        let flags = fcntl(fd, F_GETFL)
        var yes: Int32 = 1
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw NativeChatGPTLoopbackError.unavailable
        }
    }

    private func finish(_ result: Result<URL, Error>, settled: Bool) {
        let deadlineExpired = expired
        lock.lock()
        cleanup = settled ? .settled : .ownershipUnknown
        let final: Result<URL, Error> = !settled ? .failure(NativeChatGPTLoopbackError.cleanupIncomplete) :
            (cancelled ? .failure(NativeChatGPTLoopbackError.cancelled) :
                (deadlineExpired ? .failure(NativeChatGPTLoopbackError.expired) : result))
        completion = final
        let waiter = callbackWaiter; callbackWaiter = nil
        let drains = drainWaiters; drainWaiters.removeAll()
        lock.unlock()
        waiter?.resume(with: final)
        for drain in drains { drain.resume(returning: settled ? .settled : .ownershipUnknown) }
    }
}
