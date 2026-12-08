import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeAgent74ECommandConsentTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/private/tmp/Fusion74ECommand-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func testExactLoopbackReadRunsOnceAfterNativeReview() async throws {
        let server = try await AdmissionLoopbackServer(body: "74e-response")
        let host = try NativeAgentCommandHost(rootURL: root, grantID: UUID().uuidString.lowercased())
        let review = try await host.prepare(command: "curl http://127.0.0.1:\(server.port)/")
        XCTAssertTrue(review.requiresApproval(mode: .askForApproval, sandboxVerified: true))
        let fence = try NativeWorkspacePublicationFence(grantID: host.grantID)
        let result = await host.execute(reviewID: review.id, authorization: fence)
        XCTAssertTrue(result.success, result.output)
        XCTAssertTrue(result.output.contains("74e-response"), result.output)
        XCTAssertEqual(server.requestCount, 1)
        XCTAssertFalse(server.sawAuthorization)
        XCTAssertFalse(server.text.lowercased().contains("cookie:"))
        XCTAssertEqual(review.networkRequest?.destination, "http://127.0.0.1:\(server.port)/")
        let replay = await host.execute(reviewID: review.id, authorization: fence)
        XCTAssertFalse(replay.success)
        XCTAssertEqual(server.requestCount, 1)
    }

    func testOnlyLiteralLoopbackHealthHeadQualifiesForAutomaticReview() throws {
        let lowRisk = try XCTUnwrap(NativeAgentCommandNetworkRequest.prepare(command: "curl -I http://127.0.0.1:1234/health", workingDirectory: "."))
        XCTAssertFalse(lowRisk.needsExplicitReview)
        let review = NativeAgentCommandReview(id: UUID(), command: "curl -I http://127.0.0.1:1234/health",
            projectRootPath: root.path, workingDirectory: ".", timeoutSeconds: 5, networkRequest: lowRisk)
        XCTAssertTrue(review.requiresApproval(mode: .askForApproval))
        XCTAssertFalse(review.requiresApproval(mode: .approveForMe))
        for command in ["curl http://127.0.0.1:1234/health", "curl -I http://localhost:1234/health",
                        "curl -I https://example.com/health", "curl -I http://127.0.0.1:1234/action"] {
            XCTAssertTrue(try XCTUnwrap(NativeAgentCommandNetworkRequest.prepare(command: command, workingDirectory: ".")).needsExplicitReview)
        }
        XCTAssertTrue(try XCTUnwrap(NativeAgentCommandNetworkRequest.prepare(command: "curl -I http://127.0.0.1:1234/health",
            workingDirectory: ".private")).needsExplicitReview)
    }

    func testNativeNetworkRedirectNeverReachesSecondDestination() async throws {
        let destination = try await AdmissionLoopbackServer(body: "must-not-arrive")
        let source = try await AdmissionLoopbackServer(body: "", redirect: URL(string: "http://127.0.0.1:\(destination.port)/")!)
        let host = try NativeAgentCommandHost(rootURL: root, grantID: UUID().uuidString.lowercased())
        let review = try await host.prepare(command: "curl http://127.0.0.1:\(source.port)/")
        let outcome = await host.executeWithSettlement(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertFalse(outcome.result.success)
        XCTAssertTrue(outcome.result.output.contains("redirectRefused"), outcome.result.output)
        XCTAssertEqual(destination.requestCount, 0)
        XCTAssertEqual(outcome.settlement.state, .confirmed)
    }

    func testNativeNetworkBoundsOutputAndRevocationPreventsDispatch() async throws {
        let server = try await AdmissionLoopbackServer(body: String(repeating: "x", count: 70_000))
        let host = try NativeAgentCommandHost(rootURL: root, grantID: UUID().uuidString.lowercased())
        let review = try await host.prepare(command: "curl http://127.0.0.1:\(server.port)/")
        let outcome = await host.executeWithSettlement(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertFalse(outcome.result.success)
        XCTAssertTrue(outcome.result.output.contains("outputLimit"), outcome.result.output)
        XCTAssertLessThan(outcome.result.output.utf8.count, 70_000)
        XCTAssertEqual(outcome.settlement.state, .confirmed)
        let next = try await host.prepare(command: "curl http://127.0.0.1:\(server.port)/")
        let fence = try NativeWorkspacePublicationFence(grantID: host.grantID)
        fence.revoke()
        let refused = await host.execute(reviewID: next.id, authorization: fence)
        XCTAssertFalse(refused.success)
        XCTAssertEqual(server.requestCount, 1)
    }

    func testNativeNetworkTimeoutAndCancellationConfirmTransportSettlement() async throws {
        let server = try Command74EStallSocket()
        let host = try NativeAgentCommandHost(rootURL: root, grantID: UUID().uuidString.lowercased())
        let review = try await host.prepare(command: "curl http://127.0.0.1:\(server.port)/", timeoutSeconds: 1)
        let outcome = await host.executeWithSettlement(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertFalse(outcome.result.success)
        XCTAssertEqual(outcome.settlement.state, .confirmed)
        let next = try await host.prepare(command: "curl http://127.0.0.1:\(server.port)/", timeoutSeconds: 5)
        let task = Task { await host.executeWithSettlement(reviewID: next.id, authorization: try .init(grantID: host.grantID)) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        let cancelled = try await task.value
        XCTAssertFalse(cancelled.result.success)
        XCTAssertTrue(cancelled.result.output.contains("\"cancelled\":true"), cancelled.result.output)
        XCTAssertEqual(cancelled.settlement.state, .confirmed)
        withExtendedLifetime(server) { }
    }

    func testUnsupportedNetworkGrammarIsNeverAdmittedToNativeHTTPTransport() throws {
        for command in ["curl --location http://127.0.0.1:1/", "curl http://127.0.0.1:1/; printf extra",
                        "curl --upload-file fixture http://127.0.0.1:1/", "curl $DESTINATION",
                        "curl http://user:pass@127.0.0.1/", "curl http://127.0.0.1/?secret=value",
                        "curl http://127.0.0.1/#fragment", "curl http://2130706433/", "curl http://0177.0.0.1/",
                        "curl http://0x7f000001/", "curl http://0x7f.0.0.1/", "curl http://0x7f.0.0.0x1/"] {
            XCTAssertThrowsError(try NativeAgentCommandNetworkRequest.prepare(command: command, workingDirectory: "."),
                                 "Unsupported native HTTP grammar was admitted: \(command)")
        }
    }

    func testProjectShellCannotWriteProtectedMetadataDirectories() async throws {
        for name in [".git", ".agents", ".codex", ".aws"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
            try Data("original".utf8).write(to: root.appendingPathComponent(name + "/fixture"))
        }
        let host = try NativeAgentCommandHost(rootURL: root, grantID: UUID().uuidString.lowercased())
        let command = [".git", ".agents", ".codex", ".aws"].map {
            "if printf changed > \($0)/fixture; then exit 21; fi"
        }.joined(separator: "\n") + "\nprintf ordinary > ordinary.txt"
        let review = try await host.prepare(command: command)
        let result = await host.execute(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertTrue(result.success, result.output)
        for name in [".git", ".agents", ".codex", ".aws"] {
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(name + "/fixture"), encoding: .utf8), "original")
        }
    }

    func testAdmittedOrdinaryNodeDoesNotRequireCategoricalApproval() throws {
        let executable = NativeAgentNodeAdmission.requestedExecutable
        let command = executable + " scripts/check.cjs"
        XCTAssertEqual(try NativeAgentNodeAdmission.scriptArgument(command), "scripts/check.cjs")
        let review = NativeAgentCommandReview(id: UUID(), command: command, projectRootPath: root.path,
            workingDirectory: ".", timeoutSeconds: 30,
            nodeRuntime: .init(summary: "admitted", imagePaths: [], effectiveArguments: [executable, root.appendingPathComponent("scripts/check.cjs").path]))
        XCTAssertFalse(review.requiresApproval(mode: .askForApproval, sandboxVerified: true))
        XCTAssertFalse(review.requiresApproval(mode: .approveForMe, sandboxVerified: true))
        XCTAssertTrue(review.requiresApproval(mode: .askForApproval, sandboxVerified: false))
    }

    func testNestedGitCommonDirectoryOutsideInstalledDenialsRefusesLaunch() async throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("nested/.git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("shared"), withIntermediateDirectories: true)
        try Data("../../shared\n".utf8).write(to: root.appendingPathComponent("nested/.git/commondir"))
        try Data("original".utf8).write(to: root.appendingPathComponent("shared/fixture"))
        let host = try NativeAgentCommandHost(rootURL: root, grantID: UUID().uuidString.lowercased())
        let review = try await host.prepare(command: "printf changed > shared/fixture")
        let result = await host.execute(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertFalse(result.success)
        XCTAssertTrue(result.output.contains("\"launched\":false"), result.output)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("shared/fixture"), encoding: .utf8), "original")
    }

    func testCommandCannotCreateNewNestedGitMetadata() async throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("nested"), withIntermediateDirectories: true)
        let host = try NativeAgentCommandHost(rootURL: root, grantID: UUID().uuidString.lowercased())
        let review = try await host.prepare(command: "if mkdir nested/.git; then exit 23; fi; printf ordinary > result")
        let result = await host.execute(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertTrue(result.success, result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("nested/.git").path))
    }
}

/// A disposable loopback listener which deliberately sends no response. The
/// kernel owns its backlog; no helper process, network thread, or timer survives.
private final class Command74EStallSocket {
    let descriptor: Int32
    let port: UInt16
    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard bound == 0, named == 0, listen(descriptor, 4) == 0 else {
            close(descriptor); throw CocoaError(.fileReadUnknown)
        }
        self.descriptor = descriptor
        self.port = UInt16(bigEndian: address.sin_port)
    }
    deinit { close(descriptor) }
}
