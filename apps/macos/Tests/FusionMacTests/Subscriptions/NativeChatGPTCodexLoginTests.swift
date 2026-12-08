import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeChatGPTCodexLoginTests: XCTestCase {
    func testSyntheticCallbackCompletesSignInAndRetirementKeepsSavedCredentials() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        let callback = try makeCallback(fixture)
        addTeardownBlock { _ = await callback.cancelAndDrain() }
        let events = ChatGPTLoginEventProbe()
        let owner = ChatGPTRetirementProbe()
        let account = makeAccount(fixture, authorization: .init(callback: { callback }, didAuthorize: {
            owner.authorized()
        }), retirement: owner)
        addTeardownBlock { _ = await account.disconnectState() }
        try await account.prepare()
        let before = try await account.readAccount()
        XCTAssertNil(before)
        let observer = Task {
            for await event in await account.events() { events.record(event) }
        }
        let challenge = try await account.login()
        XCTAssertEqual(challenge.url, callback.authorizationURL)
        let response = try await sendCallback(callback)
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 200 OK"))
        try await waitUntil { events.values.contains(.loginCompleted(id: challenge.id, success: true)) }
        let after = try await account.readAccount()
        XCTAssertNil(after?.plan)
        XCTAssertEqual(owner.authorizationCount, 1)
        let stop = await account.disconnectState()
        await observer.value
        let state = await fixture.session.state
        let requests = await fixture.transport.requests
        XCTAssertEqual(stop, .settled)
        XCTAssertEqual(state, .retired)
        XCTAssertNotNil(fixture.persistence.saved)
        XCTAssertFalse(requests.contains { $0.url?.path == "/revoke" })
    }

    func testCancelLoginDrainsListenerWithoutCompletingSignIn() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        let callback = try makeCallback(fixture)
        addTeardownBlock { _ = await callback.cancelAndDrain() }
        let events = ChatGPTLoginEventProbe(), owner = ChatGPTRetirementProbe()
        let account = makeAccount(fixture, authorization: .init(callback: { callback }, didAuthorize: {
            owner.authorized()
        }), retirement: owner)
        addTeardownBlock { _ = await account.disconnectState() }
        try await account.prepare()
        let observer = Task {
            for await event in await account.events() { events.record(event) }
        }
        let challenge = try await account.login()
        await account.cancelLogin(id: challenge.id)
        XCTAssertEqual(callback.cleanupState, .settled)
        XCTAssertEqual(owner.authorizationCount, 0)
        XCTAssertTrue(events.values.isEmpty)
        let stop = await account.disconnectState()
        await observer.value
        let state = await fixture.session.state
        XCTAssertEqual(stop, .settled)
        XCTAssertEqual(state, .retired)
        XCTAssertNil(fixture.persistence.saved)
        XCTAssertTrue(events.values.isEmpty)
    }

    func testDisconnectWaitsForHeldModelCatalogBeforeOwnerRetires() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        _ = try await fixture.signIn()
        let owner = ChatGPTRetirementProbe()
        let account = makeAccount(fixture, retirement: owner)
        addTeardownBlock { _ = await account.disconnectState() }
        try await account.prepare()
        await fixture.transport.holdNext(path: "/v1/models")
        let models = Task { try await account.models() }
        await fixture.transport.waitUntilHeld()
        let disconnect = Task { await account.disconnectState() }
        try await fixture.waitForState(.retiring)
        XCTAssertEqual(owner.startCount, 1)
        XCTAssertEqual(owner.finishCount, 0)
        await fixture.transport.release()
        do { _ = try await models.value; XCTFail("Retired catalog returned models") }
        catch { }
        let stop = await disconnect.value
        let state = await fixture.session.state
        let requests = await fixture.transport.requests
        XCTAssertEqual(stop, .settled)
        XCTAssertEqual(owner.finishCount, 1)
        XCTAssertEqual(state, .retired)
        XCTAssertNotNil(fixture.persistence.saved)
        XCTAssertFalse(requests.contains { $0.url?.path == "/revoke" })
    }

    func testListenerConstructionUncertaintyCannotRetireNamespaceOrBecomeSettled() async throws {
        let fixture = try NativeChatGPTSessionFixture(), owner = ChatGPTRetirementProbe()
        let account = makeAccount(fixture, authorization: .init(callback: {
            throw NativeChatGPTLoopbackError.cleanupIncomplete
        }, didAuthorize: { XCTFail("Uncertain listener authorized") }), retirement: owner)
        try await account.prepare()
        do { _ = try await account.login(); XCTFail("Uncertain listener returned a challenge") }
        catch { XCTAssertEqual(error as? NativeChatGPTLoopbackError, .cleanupIncomplete) }
        let before = await account.cleanupState
        let first = await account.disconnectState(), second = await account.disconnectState()
        XCTAssertEqual(before, .ownershipUnknown)
        XCTAssertEqual(first, .ownershipUnknown); XCTAssertEqual(second, .ownershipUnknown)
        XCTAssertEqual(owner.startCount, 0, "Cannot release the namespace after an uncertain listener close")
        let requests = await fixture.transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    private func makeAccount(_ fixture: NativeChatGPTSessionFixture,
                             authorization: NativeChatGPTCodexAccount.Authorization? = nil,
                             retirement: ChatGPTRetirementProbe) -> NativeChatGPTCodexAccount {
        let session = fixture.session
        return NativeChatGPTCodexAccount(session: session, checkOwnership: {}, authorization: authorization,
            retireOwner: {
                retirement.started()
                do {
                    try await session.retire()
                    retirement.finished()
                    return .settled
                } catch {
                    retirement.finished()
                    return .ownershipUnknown
                }
            }, makeLaunch: { _, _, _ in throw NativeCodexTransportError.capabilityNotAdmitted })
    }

    private func makeCallback(_ fixture: NativeChatGPTSessionFixture) throws -> NativeChatGPTLoopbackCallback {
        let clock = fixture.clock, state = fixture.state, nonce = fixture.nonce, verifier = fixture.verifier
        return try NativeChatGPTLoopbackCallback(timeout: .seconds(5), now: { clock.now() }) { redirect in
            try NativeChatGPTAuthorizationAttempt(hostID: "urn:uuid:45D47790-8C43-4C3D-A09D-749FD314DBA2",
                redirectURI: redirect, state: state, nonce: nonce, codeVerifier: verifier,
                expiresAt: clock.now().addingTimeInterval(300))
        }
    }

    private func sendCallback(_ callback: NativeChatGPTLoopbackCallback) async throws -> String {
        let port = try XCTUnwrap(callback.redirectURI.port)
        let state = callback.authorizationAttempt.state
        return try await Task.detached {
            let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard socket >= 0 else { throw NativeChatGPTLoopbackError.unavailable }
            defer { _ = Darwin.close(socket) }
            var timeout = timeval(tv_sec: 2, tv_usec: 0), yes: Int32 = 1
            _ = setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            address.sin_port = UInt16(port).bigEndian
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else { throw NativeChatGPTLoopbackError.unavailable }
            let request = "GET /auth/callback?state=\(state)&code=fixture%2Bcode%26value&client_id=oaiapp_fixture HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n"
            let bytes = Data(request.utf8)
            var offset = 0
            while offset < bytes.count {
                let sent = bytes.withUnsafeBytes { Darwin.send(socket, $0.baseAddress!.advanced(by: offset), bytes.count - offset, 0) }
                guard sent > 0 else { throw NativeChatGPTLoopbackError.unavailable }
                offset += sent
            }
            var received = Data(), buffer = [UInt8](repeating: 0, count: 1024)
            while true {
                let count = Darwin.recv(socket, &buffer, buffer.count, 0)
                if count == 0 { return String(decoding: received, as: UTF8.self) }
                guard count > 0, received.count + count <= 8192 else { throw NativeChatGPTLoopbackError.unavailable }
                received.append(contentsOf: buffer.prefix(count))
            }
        }.value
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw NativeChatGPTSessionError.unavailable }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

private final class ChatGPTLoginEventProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [NativeCodexAccountEvent] = []
    var values: [NativeCodexAccountEvent] { lock.withLock { events } }
    func record(_ event: NativeCodexAccountEvent) { lock.withLock { events.append(event) } }
}

private final class ChatGPTRetirementProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var starts = 0, finishes = 0, authorizations = 0
    var startCount: Int { lock.withLock { starts } }
    var finishCount: Int { lock.withLock { finishes } }
    var authorizationCount: Int { lock.withLock { authorizations } }
    func started() { lock.withLock { starts += 1 } }
    func finished() { lock.withLock { finishes += 1 } }
    func authorized() { lock.withLock { authorizations += 1 } }
}
