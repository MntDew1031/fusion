import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeChatGPTLoopbackCallbackTests: XCTestCase {
    func testUnrelatedHTTPAndStateFailuresPreserveTheExactCallback() async throws {
        let listener = try makeListener()
        let target = callbackTarget(listener)
        let host = "127.0.0.1:\(try XCTUnwrap(listener.redirectURI.port))"
        let invalid = [
            "POST \(target) HTTP/1.1\r\nHost: \(host)\r\n\r\n",
            "GET /wrong?state=synthetic HTTP/1.1\r\nHost: \(host)\r\n\r\n",
            "GET /auth/%63allback?state=synthetic HTTP/1.1\r\nHost: \(host)\r\n\r\n",
            "GET \(target) HTTP/1.1\r\nHost: attacker.invalid\r\n\r\n",
            "GET \(target) HTTP/1.1\r\nHost: 127.0.0.1:1\r\n\r\n",
            "GET \(target) HTTP/1.1\r\nHost: \(host)\r\nhost: \(host)\r\n\r\n",
            "GET \(target) HTTP/1.1\r\nHost: \(host)\r\nX-Test: one\r\nX-Test: two\r\n\r\n",
            "GET \(target) HTTP/1.1\r\nHost: \(host)\r\nContent-Length: 1\r\n\r\nx",
            "GET \(target) HTTP/1.1\r\nHost: \(host)\r\nTransfer-Encoding: chunked\r\n\r\n",
            request(listener, target: "/auth/callback?state=unrelated&code=do-not-reflect&client_id=oaiapp_fixture"),
            request(listener, target: target + "&state=duplicate"),
            request(listener, target: target + "&extra=unrelated"),
            request(listener, target: target + "#fragment")
        ]
        for raw in invalid {
            let response = try await exchange(listener, raw)
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 400 Bad Request"))
            XCTAssertTrue(response.contains("Cache-Control: no-store"))
            XCTAssertFalse(response.contains("do-not-reflect"))
            XCTAssertEqual(listener.cleanupState, .pending)
        }
        let response = try await exchange(listener, request(listener, target: target))
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 200 OK"))
        XCTAssertFalse(response.contains("synthetic-code"))
        let url = try await listener.waitForCallback()
        XCTAssertEqual(url.absoluteString, "http://\(host)" + target)
        XCTAssertEqual(listener.cleanupState, .settled)
        var sessionCopy = listener.authorizationAttempt
        let code = try sessionCopy.consumeCallback(url)
        XCTAssertEqual(code.code, "synthetic-code")
        do { _ = try await listener.waitForCallback(); XCTFail("Callback published twice") }
        catch { XCTAssertEqual(error as? NativeChatGPTLoopbackError, .alreadyAwaited) }
        XCTAssertThrowsError(try LoopbackTestSocket(port: try XCTUnwrap(listener.redirectURI.port)))
    }

    func testOversizedHeadersAndQueryDoNotConsumeTheAttempt() async throws {
        let listener = try makeListener()
        let host = "127.0.0.1:\(try XCTUnwrap(listener.redirectURI.port))"
        let oversizedHeader = "GET /auth/callback?state=unrelated HTTP/1.1\r\nHost: \(host)\r\nX-Large: " + String(repeating: "a", count: 33_000) + "\r\n\r\n"
        let oversizedQuery = request(listener, target: "/auth/callback?code=" + String(repeating: "a", count: 24_577))
        for raw in [oversizedHeader, oversizedQuery] {
            let response = try await exchange(listener, raw)
            XCTAssertTrue(response.isEmpty || response.hasPrefix("HTTP/1.1 400 Bad Request"))
            XCTAssertEqual(listener.cleanupState, .pending)
        }
        _ = try await exchange(listener, request(listener, target: callbackTarget(listener)))
        _ = try await listener.waitForCallback()
        XCTAssertEqual(listener.cleanupState, .settled)
    }

    func testPartialConnectionTimesOutWithoutBlockingTheNextCallback() async throws {
        let listener = try makeListener(connectionTimeout: .milliseconds(50))
        let port = try XCTUnwrap(listener.redirectURI.port)
        let response = try await Task.detached {
            let socket = try LoopbackTestSocket(port: port)
            try socket.send("GET /auth/callback?")
            return try socket.response()
        }.value
        XCTAssertTrue(response.isEmpty)
        XCTAssertEqual(listener.cleanupState, .pending)
        _ = try await exchange(listener, request(listener, target: callbackTarget(listener)))
        _ = try await listener.waitForCallback()
    }

    func testCancellationJoinsSocketsAndRefusesLateCallback() async throws {
        let closes = LoopbackCloseProbe()
        let listener = try makeListener(close: { closes.close($0) })
        let socket = try LoopbackTestSocket(port: try XCTUnwrap(listener.redirectURI.port))
        try socket.send("GET /auth/callback?")
        let first = await listener.cancelAndDrain()
        XCTAssertEqual(first, .settled)
        let closeCount = closes.values.count
        let late = "state=" + listener.authorizationAttempt.state + "&code=late&client_id=oaiapp_fixture HTTP/1.1\r\nHost: 127.0.0.1:\(listener.redirectURI.port!)\r\n\r\n"
        _ = try? socket.send(late)
        do { _ = try await listener.waitForCallback(); XCTFail("Late callback published") }
        catch { XCTAssertEqual(error as? NativeChatGPTLoopbackError, .cancelled) }
        for _ in 0..<3 {
            let repeated = await listener.cancelAndDrain()
            XCTAssertEqual(repeated, .settled)
        }
        XCTAssertEqual(closes.values.count, closeCount)
        XCTAssertFalse(closes.values.isEmpty)
        XCTAssertEqual(Set(closes.values).count, closes.values.count)
        XCTAssertThrowsError(try LoopbackTestSocket(port: try XCTUnwrap(listener.redirectURI.port)))
    }

    func testCancelledWaiterReturnsOnlyAfterDrain() async throws {
        let listener = try makeListener()
        let wait = Task { try await listener.waitForCallback() }
        wait.cancel()
        do { _ = try await wait.value; XCTFail("Cancelled waiter received callback") }
        catch { XCTAssertEqual(error as? NativeChatGPTLoopbackError, .cancelled) }
        XCTAssertEqual(listener.cleanupState, .settled)
    }

    func testMonotonicExpirySurvivesWallClockRollback() async throws {
        let clock = LoopbackTestClock()
        let listener = try makeListener(now: { clock.date }, instant: { clock.instant })
        clock.advanceMonotonicAndRollBackWall()
        do { _ = try await listener.waitForCallback(); XCTFail("Expired listener returned callback") }
        catch { XCTAssertEqual(error as? NativeChatGPTLoopbackError, .expired) }
        XCTAssertEqual(listener.cleanupState, .settled)
    }

    func testBoundOAuthErrorIsReturnedForSessionValidationButWrongClientStops() async throws {
        let denied = try makeListener()
        let target = "/auth/callback?state=" + denied.authorizationAttempt.state + "&error=access_denied"
        _ = try await exchange(denied, request(denied, target: target))
        let callback = try await denied.waitForCallback()
        var sessionCopy = denied.authorizationAttempt
        XCTAssertThrowsError(try sessionCopy.consumeCallback(callback)) {
            XCTAssertEqual($0 as? NativeChatGPTAuthorizationError, .authorizationDenied)
        }
        let invalid = try makeListener()
        _ = try await exchange(invalid, request(invalid,
            target: callbackTarget(invalid).replacingOccurrences(of: "oaiapp_fixture", with: "dynamic_agent_client")))
        do { _ = try await invalid.waitForCallback(); XCTFail("Invalid bound callback published") }
        catch { XCTAssertEqual(error as? NativeChatGPTLoopbackError, .invalidCallback) }
        XCTAssertEqual(invalid.cleanupState, .settled)
    }

    func testUncertainCloseNeverRetriesOrPublishesSuccess() async throws {
        let closes = LoopbackCloseProbe(reportFailure: true)
        let listener = try makeListener(close: { closes.close($0) })
        _ = try await exchange(listener, request(listener, target: callbackTarget(listener)))
        do { _ = try await listener.waitForCallback(); XCTFail("Uncertain cleanup published success") }
        catch { XCTAssertEqual(error as? NativeChatGPTLoopbackError, .cleanupIncomplete) }
        let count = closes.values.count
        let reused = Darwin.open("/dev/null", O_RDONLY)
        guard reused >= 0 else { XCTFail("Could not open unrelated descriptor"); return }
        defer { _ = Darwin.close(reused) }
        let result = await listener.cancelAndDrain()
        XCTAssertEqual(result, .ownershipUnknown)
        XCTAssertEqual(closes.values.count, count)
        XCTAssertGreaterThanOrEqual(fcntl(reused, F_GETFD), 0)
    }

    private func makeListener(connectionTimeout: Duration = .seconds(2),
                              now: @escaping @Sendable () -> Date = { Date() },
                              instant: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
                              close: @escaping @Sendable (Int32) -> Int32 = { Darwin.close($0) }) throws -> NativeChatGPTLoopbackCallback {
        let listener = try NativeChatGPTLoopbackCallback(timeout: .seconds(5), connectionTimeout: connectionTimeout, now: now, instant: instant,
                                         closeDescriptor: close) { redirect in
            try NativeChatGPTAuthorizationAttempt(hostID: "urn:uuid:45D47790-8C43-4C3D-A09D-749FD314DBA2",
                redirectURI: redirect, state: String(repeating: "s", count: 43), nonce: String(repeating: "n", count: 43),
                codeVerifier: String(repeating: "v", count: 43), expiresAt: now().addingTimeInterval(300), instant: instant())
        }
        addTeardownBlock { _ = await listener.cancelAndDrain() }
        return listener
    }

    private func callbackTarget(_ listener: NativeChatGPTLoopbackCallback) -> String {
        "/auth/callback?state=" + listener.authorizationAttempt.state + "&code=synthetic-code&client_id=oaiapp_fixture"
    }
    private func request(_ listener: NativeChatGPTLoopbackCallback, target: String) -> String {
        "GET \(target) HTTP/1.1\r\nHost: 127.0.0.1:\(listener.redirectURI.port!)\r\n\r\n"
    }
    private func exchange(_ listener: NativeChatGPTLoopbackCallback, _ request: String) async throws -> String {
        let port = try XCTUnwrap(listener.redirectURI.port)
        return try await Task.detached {
            let socket = try LoopbackTestSocket(port: port)
            try socket.send(request)
            return try socket.response()
        }.value
    }
}

private final class LoopbackTestSocket {
    private let fd: Int32
    init(port: Int) throws {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw NativeChatGPTLoopbackError.unavailable }
        var timeout = timeval(tv_sec: 2, tv_usec: 0), yes: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1"); address.sin_port = UInt16(port).bigEndian
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { _ = Darwin.close(descriptor); throw NativeChatGPTLoopbackError.unavailable }
        fd = descriptor
    }
    deinit { _ = Darwin.close(fd) }
    func send(_ text: String) throws {
        let bytes = Data(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!.advanced(by: offset), bytes.count - offset, 0) }
            guard count > 0 else { throw NativeChatGPTLoopbackError.unavailable }
            offset += count
        }
    }
    func response() throws -> String {
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = Darwin.recv(fd, &buffer, buffer.count, 0)
            if count == 0 { return String(decoding: bytes, as: UTF8.self) }
            if count < 0 {
                if errno == ECONNRESET { return String(decoding: bytes, as: UTF8.self) }
                throw NativeChatGPTLoopbackError.unavailable
            }
            bytes.append(contentsOf: buffer.prefix(count))
            guard bytes.count < 8192 else { throw NativeChatGPTLoopbackError.unavailable }
        }
    }
}

private final class LoopbackCloseProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptors: [Int32] = []
    private let reportFailure: Bool
    init(reportFailure: Bool = false) { self.reportFailure = reportFailure }
    var values: [Int32] { lock.withLock { descriptors } }
    func close(_ fd: Int32) -> Int32 {
        lock.withLock { descriptors.append(fd) }
        let result = Darwin.close(fd)
        if reportFailure { errno = EINTR; return -1 }
        return result
    }
}

private final class LoopbackTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var wall = Date(), monotonic = ContinuousClock.now
    var date: Date { lock.withLock { wall } }
    var instant: ContinuousClock.Instant { lock.withLock { monotonic } }
    func advanceMonotonicAndRollBackWall() {
        lock.withLock { monotonic = monotonic.advanced(by: .seconds(300)); wall = wall.addingTimeInterval(-86_400) }
    }
}
