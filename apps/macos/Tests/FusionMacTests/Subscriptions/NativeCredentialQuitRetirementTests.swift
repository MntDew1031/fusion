import AppKit
import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeCredentialQuitRetirementTests: XCTestCase {
    func testQuitRetiresUnansweredCredentialReadAndLateResultCannotPublish() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-credential-quit-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let backend = UnansweredQuitCredentialBackend()
        defer { backend.release(); try? FileManager.default.removeItem(at: root) }
        let services = NativeChatGPTConnectionServices(rootURL: root, transport: UnusedQuitTransport(),
            vault: NativeChatGPTCredentialVault(backend: backend))
        let created = try await services.createRegistration()
        let lease = try NativeChatGPTNamespaceLease(rootURL: root, createRoot: false)
        _ = try await NativeChatGPTRegistrationStore(lease: lease).markActive(id: created.creation.id)
        XCTAssertEqual(lease.releaseAfterOwnedDrain(), .settled)
        let store = NativeChatGPTConnectionStore(backend: .init(services), openBrowser: { _ in
            XCTFail("Credential restoration must not open a browser"); return false
        })
        store.restoreOnce()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !backend.entered && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(backend.entered)
        let delegate = NativeApplicationDelegate()
        delegate.bindChatGPTConnections(store)
        var reply: Bool?
        let started = ContinuousClock.now
        XCTAssertEqual(delegate.quitCoordinator.requestTermination { reply = $0 }, .terminateLater)
        // One second is a user-visible Quit budget, twenty times the read's cancellation polling interval.
        let quitDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        while reply == nil && ContinuousClock.now < quitDeadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(reply, true, "Quit must settle while the credential backend remains unanswered")
        print("Unanswered credential Quit settlement: \(started.duration(to: ContinuousClock.now))")
        if reply == true {
            let reopened = try NativeChatGPTNamespaceLease(rootURL: root, createRoot: false)
            XCTAssertEqual(reopened.releaseAfterOwnedDrain(), .settled, "Cancelled read must release its factory namespace")
        }
        let state = store.subscription?.state
        let status = store.status
        let diagnostic = store.connectionDiagnostic
        backend.release()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(store.subscription?.state, state)
        XCTAssertEqual(store.status, status)
        XCTAssertEqual(store.connectionDiagnostic, diagnostic)
        XCTAssertEqual(store.registrationID, created.creation.id)
        XCTAssertEqual(backend.mutations, 0)
        XCTAssertNil(store.catalogGeneration(for: created.creation.id))
    }
}

private final class UnansweredQuitCredentialBackend: NativeKeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var started = false
    private var writes = 0
    var entered: Bool { lock.withLock { started } }
    var mutations: Int { lock.withLock { writes } }
    func read(account: String) throws -> Data? {
        lock.withLock { started = true }
        gate.wait()
        // A late malformed result would otherwise publish a protected-storage failure.
        return Data("synthetic-late-result".utf8)
    }
    func write(_ data: Data, account: String) throws { lock.withLock { writes += 1 } }
    func remove(account: String) throws { lock.withLock { writes += 1 } }
    func release() { gate.signal() }
}

private struct UnusedQuitTransport: NativeHTTPTransport {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult { throw URLError(.unsupportedURL) }
}
