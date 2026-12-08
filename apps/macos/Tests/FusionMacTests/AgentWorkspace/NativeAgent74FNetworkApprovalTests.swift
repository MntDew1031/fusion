import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeAgent74FNetworkApprovalTests: XCTestCase {
    func testAskApprovesTheExactShellOnceWithoutExpandingFilesystemOrEnvironment() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.trashItem(at: fixture.root, resultingItemURL: nil) }
        let registry = try await AdmissionLoopbackServer(body: "synthetic-package")
        let host = try NativeAgentWorkspaceHost(rootURL: fixture.project, allowsEditing: true)
        let commands = try NativeAgentCommandHost(rootURL: fixture.project, grantID: host.grantID)
        let selected = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: host.rootIdentity,
            displayName: "Synthetic registry", persistence: .sessionOnly)
        let store = NativeAgentWorkspaceAccessStore(approvalSettings: NativeAgentApprovalSettings())
        store.acquireCommandLease = { _ in NativeAgentEditorMutationLease {} }
        await store.replaceHost(host, selection: selected, commands: commands)
        store.selectChatApprovalMode(.askForApproval)
        defer { store.disconnect() }
        let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        let parentEnvironment = "FUSION_74F_SYNTHETIC_PARENT_FLAG"
        setenv(parentEnvironment, "parent-only", 1)
        defer { unsetenv(parentEnvironment) }
        let outside = fixture.root.appendingPathComponent("outside.txt")
        let denied = [".git", ".agents", ".codex", ".aws"]
        try Data("outside-original".utf8).write(to: outside)
        for name in denied {
            let directory = fixture.project.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try Data("original".utf8).write(to: directory.appendingPathComponent("fixture.txt"))
        }
        let command = ([
            "/usr/bin/curl -fsS http://127.0.0.1:\(registry.port)/package | cat > fetched.txt",
            "test -s fetched.txt || exit 21",
            "test -z \"$\(parentEnvironment)\" || exit 22",
        ] + denied.map { "if (printf changed > \($0)/fixture.txt); then exit 23; fi" } + [
            "if (printf changed > '\(outside.path)'); then exit 24; fi",
            "if cat '\(outside.path)' >&2; then exit 25; fi",
            "printf allowed > \"$TMPDIR/work\"",
        ]).joined(separator: "\n")
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "runCommand", arguments: .init(path: ".", command: command))
        let task = Task { await binding.handler(call, .unmanaged) }
        defer { task.cancel(); store.resolveReview(approved: false) }
        for _ in 0..<125 where store.pendingCommandReview == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let review = try XCTUnwrap(store.pendingCommandReview)
        XCTAssertEqual(review.command, command)
        XCTAssertEqual(registry.requestCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.project.appendingPathComponent("fetched.txt").path))
        store.resolveReview(id: review.id, approved: true)
        let result = await task.value
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(registry.requestCount, 1)
        XCTAssertFalse(registry.sawAuthorization)
        XCTAssertEqual(try String(contentsOf: fixture.project.appendingPathComponent("fetched.txt"), encoding: .utf8), "synthetic-package")
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "outside-original")
        for name in denied {
            XCTAssertEqual(try String(contentsOf: fixture.project.appendingPathComponent(name + "/fixture.txt"), encoding: .utf8), "original")
        }
        XCTAssertFalse(result.output.contains("outside-original"))
        let replay = await commands.execute(reviewID: review.id, authorization: binding.publicationFence)
        XCTAssertFalse(replay.success)
        XCTAssertEqual(registry.requestCount, 1)
    }

    func testApproveForMeAutoChecksLiteralRegistryFetchWithoutSendingIt() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.trashItem(at: fixture.root, resultingItemURL: nil) }
        let host = try NativeAgentCommandHost(rootURL: fixture.project, grantID: UUID().uuidString.lowercased())
        let known = try await host.prepare(command: "/usr/bin/curl -fsS https://registry.npmjs.org/synthetic-fixture")
        XCTAssertTrue(known.requiresApproval(mode: .askForApproval, sandboxVerified: true))
        XCTAssertFalse(known.requiresApproval(mode: .approveForMe, sandboxVerified: true))
        XCTAssertTrue(known.requiresApproval(mode: .approveForMe, sandboxVerified: false))
        await host.cancelPending(reviewID: known.id)
        let combined = try await host.prepare(command: "curl -fsS https://registry.npmjs.org/synthetic-fixture | cat")
        XCTAssertTrue(combined.requiresApproval(mode: .approveForMe, sandboxVerified: true))
        await host.cancelPending(reviewID: combined.id)

        let install = "python3 -I -m pip --isolated install --index-url https://pypi.org/simple --only-binary=:all: --no-deps --no-cache-dir --disable-pip-version-check --target packages example-fixture==1.2.3"
        let package = try await host.prepare(command: install, requestsNetwork: true)
        XCTAssertFalse(package.requiresApproval(mode: .approveForMe, sandboxVerified: true))
        XCTAssertTrue(package.requiresApproval(mode: .askForApproval, sandboxVerified: true))
        await host.cancelPending(reviewID: package.id)
        for command in [
            install.replacingOccurrences(of: "--no-deps ", with: ""),
            install.replacingOccurrences(of: "--target packages", with: "--target ../outside"),
            "curl -fsS https://registry.npmjs.org.example.invalid/synthetic-fixture",
            "curl -fsS https://registry.npmjs.org:8443/synthetic-fixture",
            "curl -fsS https://registry.npmjs.org/*",
        ] {
            let unsafe = try await host.prepare(command: command, requestsNetwork: true)
            XCTAssertTrue(unsafe.requiresApproval(mode: .approveForMe, sandboxVerified: true), command)
            await host.cancelPending(reviewID: unsafe.id)
        }
    }

    func testExplicitNetworkRequestHandlesShellCompositionAndDoesNotAffectOrdinaryRun() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.trashItem(at: fixture.root, resultingItemURL: nil) }
        let server = try await AdmissionLoopbackServer(body: "local-fixture")
        let host = try NativeAgentCommandHost(rootURL: fixture.project, grantID: UUID().uuidString.lowercased())
        let fence = try NativeWorkspacePublicationFence(grantID: host.grantID)
        let command = "printf 'one\\n' >> attempts.txt; /usr/bin/curl -fsS --max-time 3 http://localhost:\(server.port)/"
        let offline = try await host.prepare(command: command)
        XCTAssertNil(offline.shellNetwork)
        let denied = await host.execute(reviewID: offline.id, authorization: fence)
        XCTAssertFalse(denied.success, denied.output)
        XCTAssertEqual(server.requestCount, 0)
        let online = try await host.prepare(command: command, requestsNetwork: true)
        XCTAssertNotNil(online.shellNetwork)
        XCTAssertTrue(online.requiresApproval(mode: .askForApproval))
        let result = await host.execute(reviewID: online.id, authorization: fence)
        XCTAssertTrue(result.success, result.output)
        XCTAssertTrue(result.output.contains("local-fixture"))
        XCTAssertEqual(server.requestCount, 1)
        XCTAssertEqual(try String(contentsOf: fixture.project.appendingPathComponent("attempts.txt"), encoding: .utf8), "one\none\n")
    }

    func testAutomaticLoopbackHealthCommandUsesTheShellProfileAndOneDispatch() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.trashItem(at: fixture.root, resultingItemURL: nil) }
        let server = try await AdmissionLoopbackServer(body: "")
        let host = try NativeAgentCommandHost(rootURL: fixture.project, grantID: UUID().uuidString.lowercased())
        let command = "curl -fsSI http://127.0.0.1:\(server.port)/health"
        let review = try await host.prepare(command: command, requestsNetwork: true)
        XCTAssertNotNil(review.shellNetwork)
        XCTAssertNil(review.networkRequest)
        let verified = await host.verifyAutomaticSandbox(reviewID: review.id)
        XCTAssertTrue(verified)
        XCTAssertFalse(review.requiresApproval(mode: .approveForMe, sandboxVerified: verified))
        let fence = try NativeWorkspacePublicationFence(grantID: host.grantID)
        let result = await host.execute(reviewID: review.id, authorization: fence)
        XCTAssertTrue(result.success, result.output)
        XCTAssertTrue(result.output.contains("outbound IP networking in this one run"), result.output)
        XCTAssertEqual(server.requestCount, 1)

        let next = try await host.prepare(command: command, requestsNetwork: true)
        fence.revoke()
        let revoked = await host.execute(reviewID: next.id, authorization: fence)
        XCTAssertFalse(revoked.success)
        XCTAssertEqual(server.requestCount, 1)
    }

    func testDeclaredCommandsAndVerificationHostsStayOffline() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.trashItem(at: fixture.root, resultingItemURL: nil) }
        for policy in [NativeAgentCommandTimeoutPolicy.declaredLocalWorkerCommand, .projectVerification] {
            let host = try NativeAgentCommandHost(rootURL: fixture.project, grantID: UUID().uuidString.lowercased(), timeoutPolicy: policy)
            do {
                _ = try await host.prepare(command: "curl http://127.0.0.1:1/", requestsNetwork: true)
                XCTFail("The non-chat host admitted a network request")
            } catch NativeAgentCommandFailure.networkNotAvailable {}
        }
    }

    private func makeFixture() throws -> (root: URL, project: URL) {
        let root = URL(fileURLWithPath: "/private/tmp/Fusion74FNetwork-" + UUID().uuidString, isDirectory: true)
        let project = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        return (root, project)
    }
}
