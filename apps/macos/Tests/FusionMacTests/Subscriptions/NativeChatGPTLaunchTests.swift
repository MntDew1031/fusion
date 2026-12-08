import Foundation
import XCTest
@testable import FusionMac

final class NativeChatGPTLaunchTests: XCTestCase {

    func testEphemeralCompletionCannotSatisfyManagedOAuthOrCarryIdentityOrFailure() throws {
        let method = "account/login/completed"
        let observed: [String: Any] = [
            "loginId": NSNull(), "success": true, "error": NSNull(), "onboardingEntrypoint": NSNull()
        ]
        func frame(_ params: [String: Any]) throws -> Data {
            try NativeCodexProtocol.encode(["method": method, "params": params])
        }
        let accepted = try frame(observed)
        XCTAssertTrue(NativeCodexAccountEvent.isEphemeralLoginCompletion(accepted))
        XCTAssertThrowsError(try NativeCodexAccountEvent.decode(method: method, frame: accepted))
        let rejected: [(String, Any)] = [("loginId", UUID().uuidString), ("success", 1),
            ("success", false), ("error", "fixture-error"), ("onboardingEntrypoint", "fixture-entrypoint"),
            ("threadId", "fixture-thread")]
        for (key, value) in rejected {
            var params = observed
            params[key] = value
            XCTAssertFalse(NativeCodexAccountEvent.isEphemeralLoginCompletion(try frame(params)), key)
        }
    }

    func testPinnedChatGPTChildInitializesAndAcknowledgesSyntheticCredentialWithoutNetwork() async throws {
        guard getenv("FUSION_TEST_PINNED_PROJECT_CATALOG") != nil else {
            throw XCTSkip("Select the isolated pinned vendor startup tests explicitly.")
        }
        let fixture = try NativeChatGPTSessionFixture(accessToken: "synthetic-offline-launch-credential")
        _ = try await fixture.signIn()
        let admission = try await fixture.session.prepareRun(modelID: "new-model", minimumValidity: 10)
        let credential = try await fixture.session.consumeLaunchCredential(admission)
        let root = URL(fileURLWithPath: "/private/tmp/fusion-pinned-chatgpt-" + UUID().uuidString)
        let launch = try NativeCodexAccountLaunch.prepareChatGPT(stateRoot: root, credential: credential)
        var arguments = launch.arguments
        let profile = try XCTUnwrap(arguments.firstIndex(of: "-p")) + 1
        arguments[profile] += "\n(deny network*)"
        let program = try XCTUnwrap(launch.program)
        let wrapped = try NativeVendorExec.wrapperArguments(arguments, program: program.executable)
        let marker = try XCTUnwrap(wrapped.firstIndex(of: NativeVendorExec.switchName))
        XCTAssertEqual(URL(fileURLWithPath: wrapped[marker - 1]).lastPathComponent, "FusionMac")
        let client = NativeCodexAppServerClient(allowTextOperations: true)
        let initialization: Result<Void, Error>
        do {
            try await client.start(executable: URL(fileURLWithPath: "/usr/bin/sandbox-exec"),
                arguments: arguments, directory: launch.directory, version: launch.version,
                environment: launch.environment, lifetime: launch.lease,
                chatGPTCredential: credential, vendorProgram: program)
            _ = try await client.request(.initialize)
            initialization = .success(())
        } catch { initialization = .failure(error) }
        await client.cancel()
        let cleanup = await client.cleanupState
        guard cleanup == .settled else {
            XCTFail("Original child and pipes must settle before releasing scratch")
            return
        }
        XCTAssertEqual(launch.lease.releaseAfterOwnedDrain(), .settled)
        try FileManager.default.removeItem(at: root)
        if case .success = initialization {
            XCTAssertThrowsError(try credential.takeAccessTokenForSpawn(), "Initialize must include the one-shot pipe handoff")
        }
        await fixture.session.settle(admission.id, confirmed: cleanup == .settled)
        try initialization.get()
    }

    func testFreshLaunchPinsProviderAndKeepsCredentialOutOfArgumentsAndOrdinaryEnvironment() async throws {
        let fixture = try NativeChatGPTSessionFixture(accessToken: "synthetic-launch-secret")
        _ = try await fixture.signIn()
        let admission = try await fixture.session.prepareRun(modelID: "new-model", minimumValidity: 10)
        let credential = try await fixture.session.consumeLaunchCredential(admission)
        let root = try disposablePath("fusion-siwc-launch")
        let program = try codexLaunchFixture()
        let launch = try NativeCodexAccountLaunch.prepareChatGPTFixture(stateRoot: root, credential: credential, program: program)

        XCTAssertTrue(launch.chatGPTCredential === credential)
        XCTAssertTrue(launch.lease.isHeld)
        XCTAssertEqual(launch.directory.path, root.appendingPathComponent("neutral").path)
        XCTAssertEqual(Set(launch.environment.keys), ["HOME", "TMPDIR", "PATH", "LANG"])
        XCTAssertFalse(launch.arguments.joined(separator: " ").contains("synthetic-launch-secret"))
        XCTAssertFalse(launch.environment.values.contains("synthetic-launch-secret"))
        XCTAssertEqual(Array(launch.arguments.suffix(6)), [
            "-c", "model_provider=\"openai_chatgpt_plan\"", "-c",
            "model_providers.openai_chatgpt_plan={name=\"ChatGPT plan\",base_url=\"https://api.openai.com/v1\",wire_api=\"responses\",requires_openai_auth=true,supports_websockets=false}",
            "-c", "cli_auth_credentials_store=\"ephemeral\""
        ])
        XCTAssertTrue(launch.arguments.contains(program.executable.path))
        XCTAssertTrue(launch.arguments.contains("--stdio"))
        XCTAssertTrue(launch.arguments.contains("--strict-config"))
        XCTAssertEqual(launch.arguments.filter { $0.hasPrefix("cli_auth_credentials_store=") },
                       ["cli_auth_credentials_store=\"ephemeral\""])
        XCTAssertLessThanOrEqual((launch.arguments + ["-c", "tool_output_token_limit=524288"]).count, 64)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("home/.codex/auth.json").path))
        await fixture.session.settle(admission.id, confirmed: true)
    }

    func testFreshLaunchRejectsReuseSymlinkAndProjectOverlap() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        _ = try await fixture.signIn()
        let admission = try await fixture.session.prepareRun(modelID: "new-model", minimumValidity: 10)
        let credential = try await fixture.session.consumeLaunchCredential(admission)
        let base = try disposablePath("fusion-siwc-root")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let root = base.appendingPathComponent("state")
        let program = try codexLaunchFixture()
        let launch = try NativeCodexAccountLaunch.prepareChatGPTFixture(stateRoot: root, credential: credential, program: program)
        XCTAssertTrue(launch.lease.isHeld)
        XCTAssertThrowsError(try NativeCodexAccountLaunch.prepareChatGPTFixture(stateRoot: root, credential: credential, program: program)) {
            XCTAssertEqual($0 as? NativeCodexAccountLaunchError, .privateStateUnavailable)
        }

        let alias = base.appendingPathComponent("state-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        XCTAssertThrowsError(try NativeCodexAccountLaunch.prepareChatGPTFixture(stateRoot: alias, credential: credential, program: program)) {
            XCTAssertEqual($0 as? NativeCodexAccountLaunchError, .privateStateUnavailable)
        }
        let project = base.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let forbidden = project.appendingPathComponent("state")
        XCTAssertThrowsError(try NativeCodexAccountLaunch.prepareChatGPTFixture(stateRoot: forbidden,
            credential: credential, forbiddenRoots: [project], program: program)) {
            XCTAssertEqual($0 as? NativeCodexTransportError, .invalidRequest)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: forbidden.path))
        await fixture.session.settle(admission.id, confirmed: true)
    }

    func testManagedAccountEntryPointsRefuseTypedCredentialBeforeSpawn() async throws {
        let fixture = try NativeChatGPTSessionFixture(accessToken: "synthetic-refusal-secret")
        _ = try await fixture.signIn()
        let admission = try await fixture.session.prepareRun(modelID: "new-model", minimumValidity: 10)
        let credential = try await fixture.session.consumeLaunchCredential(admission)
        let root = try disposablePath("fusion-siwc-refusal")
        let prepared = try NativeCodexAccountLaunch.prepareChatGPTFixture(stateRoot: root, credential: credential,
                                                                          program: codexLaunchFixture())
        // Empty argv and a nonexistent executable keep this test vendor-free if a
        // refusal regresses; the expected error must still be the early guard.
        let guarded = NativeCodexAccountLaunch(arguments: [], directory: prepared.directory,
            environment: prepared.environment, lease: prepared.lease, chatGPTCredential: credential)
        let account = NativeCodexOwnedAccountTransport()
        do { try await account.prepare(launch: guarded); XCTFail("Managed account accepted SIWC credential") }
        catch { XCTAssertEqual(error as? NativeCodexTransportError, .invalidRequest) }

        let client = NativeCodexAppServerClient(allowAccountOperations: true)
        do {
            try await client.start(executable: try disposablePath("nonexistent-siwc"),
                arguments: [], directory: prepared.directory, version: NativeCodexProtocol.supportedVersion,
                environment: prepared.environment, lifetime: prepared.lease, chatGPTCredential: credential)
            XCTFail("Managed app-server accepted SIWC credential")
        } catch { XCTAssertEqual(error as? NativeCodexTransportError, .invalidRequest) }
        XCTAssertEqual(try credential.takeAccessTokenForSpawn(), "synthetic-refusal-secret",
            "Early refusals must leave the captured credential unused")
        await fixture.session.settle(admission.id, confirmed: true)
    }
}

extension XCTestCase {
    /// Only launch configuration and the child sandbox are under test here.
    /// The fixture never executes a vendor binary or uses a vendor installation.
    func codexLaunchFixture() throws -> NativeVendorProgram {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-codex-launch-fixture-\(UUID())", isDirectory: true)
        let template = NativeVendorPackage.codex
        let executable = root.appendingPathComponent(template.executable)
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: executable.path)
        let snapshot = try template.inspect(from: root, version: template.version) { path, team in
            path.path == executable.path && team == template.team
        }
        return .init(executable: executable, version: snapshot.version, origin: "Synthetic launch fixture", packageSnapshot: snapshot)
    }
}
