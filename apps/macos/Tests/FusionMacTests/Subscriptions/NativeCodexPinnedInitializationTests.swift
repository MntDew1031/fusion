import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexPinnedInitializationTests: XCTestCase {
    /// Explicit opt-in only: starts the verified vendor process in fresh disposable
    /// state and exchanges initialize/initialized. No account, login, models or turn.
    func testPinnedVendorInitializationOnlyWhenExplicitlyEnabled() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_TEST_CODEX_INITIALIZE_ONLY"] == "1" else {
            throw XCTSkip("Set FUSION_TEST_CODEX_INITIALIZE_ONLY=1 for the pinned vendor initialization-only smoke.")
        }
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-codex-initialize-only-" + UUID().uuidString, isDirectory: true)
        // prepare creates the fresh private hierarchy. No existing vendor HOME is used.
        let launch = try NativeCodexAccountLaunch.prepare(stateRoot: root)
        let client = NativeCodexAccountClient(launch: launch)
        do {
            try await client.prepare()
        } catch {
            let drained = await client.disconnect()
            if drained { try? FileManager.default.removeItem(at: root) }
            throw error
        }
        let drained = await client.disconnect()
        XCTAssertTrue(drained, "Pinned vendor did not stop; disposable state retained at \(root.path)")
        if drained { try FileManager.default.removeItem(at: root) }
    }
    func testPinnedVendorReinitializesExistingStateAndCannotReadSkillsWhenExplicitlyEnabled() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_TEST_CODEX_INITIALIZE_ONLY"] == "1" else {
            throw XCTSkip("Set FUSION_TEST_CODEX_INITIALIZE_ONLY=1 for the pinned vendor reconnect smoke.")
        }
        let root = URL(fileURLWithPath: "/private/tmp/fusion-codex-reconnect-" + UUID().uuidString)
        // Reuse the exact vendor-written state, including artifacts left by the
        // supervisor's real shutdown. No account/login/model/turn is requested.
        for _ in 0..<3 { try await initializeAndStop(root) }
        try NativeCodexAccountLaunch.validatePrivateTree(root)
        for forbidden in [root, URL(fileURLWithPath: "/tmp")] {
            XCTAssertThrowsError(try NativeCodexAccountLaunch.prepare(stateRoot: root, forbiddenRoots: [forbidden])) {
                XCTAssertEqual($0 as? NativeCodexTransportError, .invalidRequest)
            }
        }
        let launch = try NativeCodexAccountLaunch.prepare(stateRoot: root)
        let skill = root.appendingPathComponent("home/.codex/skills/.system/fusion-fixture/SKILL.md")
        try FileManager.default.createDirectory(at: skill.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("synthetic denied skill".utf8).write(to: skill)
        let control = root.appendingPathComponent("neutral/control.txt")
        try Data("synthetic allowed control".utf8).write(to: control)
        let end = try XCTUnwrap(launch.arguments.firstIndex(of: NativeCodexAccountLaunch.executable.path))
        for (url, shouldSucceed) in [(skill, false), (control, true)] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            process.arguments = Array(launch.arguments[..<end]) + ["/bin/cat", url.path]
            process.environment = launch.environment; process.currentDirectoryURL = launch.directory
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus == 0, shouldSucceed)
        }
        try FileManager.default.removeItem(at: root)
    }
    private func initializeAndStop(_ root: URL) async throws {
        let launch = try NativeCodexAccountLaunch.prepare(stateRoot: root)
        let client = NativeCodexAccountClient(launch: launch)
        do { try await client.prepare() }
        catch { _ = await client.disconnect(); throw error }
        let drained = await client.disconnect()
        XCTAssertTrue(drained)
        guard drained else { throw NativeCodexTransportError.childExited }
    }

    /// Real vendor transport, deliberately invalid code, no browser or real account.
    /// The expected rejection proves certificate verification and token endpoint
    /// transport complete; it does not claim successful sign-in.
    func testPinnedVendorRejectsSyntheticCodeAfterVerifiedTLSWhenExplicitlyEnabled() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_TEST_CODEX_INVALID_TOKEN_EXCHANGE"] == "1" else {
            throw XCTSkip("Set FUSION_TEST_CODEX_INVALID_TOKEN_EXCHANGE=1 for a synthetic invalid-code transport probe.")
        }
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-codex-invalid-token-" + UUID().uuidString, isDirectory: true)
        let launch = try NativeCodexAccountLaunch.prepare(stateRoot: root)
        let client = NativeCodexAccountClient(launch: launch)
        do {
            let events = await client.events()
            try await client.prepare()
            let challenge = try await client.login()
            let authQuery = try XCTUnwrap(URLComponents(url: challenge.url, resolvingAgainstBaseURL: false)?.queryItems)
            let state = try XCTUnwrap(authQuery.first(where: { $0.name == "state" })?.value)
            let redirect = try XCTUnwrap(authQuery.first(where: { $0.name == "redirect_uri" })?.value)
            var callback = try XCTUnwrap(URLComponents(string: redirect))
            guard callback.scheme == "http", ["localhost", "127.0.0.1"].contains(callback.host ?? ""),
                  callback.user == nil, callback.password == nil, callback.port != nil else {
                throw NativeCodexTransportError.invalidRequest
            }
            callback.queryItems = [.init(name: "code", value: "fusion-synthetic-invalid-code-never-issued"), .init(name: "state", value: state)]
            var request = URLRequest(url: try XCTUnwrap(callback.url)); request.timeoutInterval = 15
            // Request targets only the fresh vendor's nonce-bound callback. The
            // browser is never opened and no existing account is read.
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            _ = try await session.data(for: request)
            let failure = try await withThrowingTaskGroup(of: NativeCodexLoginFailure?.self) { group in
                group.addTask {
                    for await event in events {
                        if case .loginCompleted(let id, let success, let failure) = event, id == challenge.id {
                            guard !success else { throw NativeCodexTransportError.unexpectedResponse }
                            return failure
                        }
                    }
                    throw NativeCodexTransportError.childExited
                }
                group.addTask { try await Task.sleep(for: .seconds(10)); throw NativeCodexTransportError.timedOut }
                defer { group.cancelAll() }
                return try await group.next() ?? nil
            }
            XCTAssertEqual(failure, .tokenExchangeRejected)
        } catch {
            let drained = await client.disconnect()
            if drained { try? FileManager.default.removeItem(at: root) }
            throw error
        }
        let drained = await client.disconnect(); XCTAssertTrue(drained)
        if drained { try FileManager.default.removeItem(at: root) }
    }

}
