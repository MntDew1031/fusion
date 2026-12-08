import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeAgentDockerPolicyTests: XCTestCase {
    func testExplicitLoopbackRunProducesExactLoopbackPublishArgument() async throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let host = try fixture.host()
        let prepared = try await host.prepare(command: "docker run --rm -p 127.0.0.1:8000:8080 fixture/calculator:1")
        let review = try XCTUnwrap(prepared)
        let publish = try XCTUnwrap(review.arguments.firstIndex(of: "--publish"))
        XCTAssertEqual(review.arguments[publish + 1], "127.0.0.1:8000:8080")
        XCTAssertEqual(review.arguments.last, "sha256:" + String(repeating: "e", count: 64))
        XCTAssertFalse(review.requiresApproval(in: .approveForMe))
        XCTAssertTrue(review.requiresApproval(in: .askForApproval))
        XCTAssertFalse(review.requiresApproval(in: .fullAccess))
        XCTAssertNotNil(review.automaticApprovalReason)
        XCTAssertTrue(review.command.contains("127.0.0.1:8000:8080"))
        await host.cancelPending(reviewID: review.id)
    }

    func testNamedLoopbackRunKeepsOneNameAndOwnershipInReviewedArgv() async throws {
        for nameOption in ["--name fixture-api", "--name=fixture-api"] {
            let fixture = try Fixture()
            defer { fixture.trash() }
            let host = try fixture.host()
            let prepared = try await host.prepare(command: "docker run \(nameOption) -p 127.0.0.1:8000:8080 fixture/calculator:1")
            let review = try XCTUnwrap(prepared)
            XCTAssertEqual(review.kind, .run, nameOption)
            XCTAssertEqual(review.arguments.filter { $0 == "--name" }.count, 1, nameOption)
            let nameIndex = try XCTUnwrap(review.arguments.firstIndex(of: "--name"))
            XCTAssertEqual(review.arguments[nameIndex + 1], "fixture-api", nameOption)
            XCTAssertFalse(review.arguments.contains { $0.hasPrefix("--name=") }, nameOption)
            XCTAssertEqual(review.arguments.filter { $0 == "--label" }.count, 1, nameOption)
            let labelIndex = try XCTUnwrap(review.arguments.firstIndex(of: "--label"))
            XCTAssertTrue(review.arguments[labelIndex + 1].hasPrefix("com.fusion.project="), nameOption)
            XCTAssertEqual(review.arguments.last, "sha256:" + String(repeating: "e", count: 64), nameOption)
            XCTAssertTrue(review.requiresApproval(in: .askForApproval), nameOption)
            XCTAssertFalse(review.requiresApproval(in: .approveForMe), nameOption)
            XCTAssertFalse(review.requiresApproval(in: .fullAccess), nameOption)
            await host.cancelPending(reviewID: review.id)
        }
    }

    func testNamedExpandedRunKeepsOneNameAndOwnershipInReviewedArgv() async throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let host = try fixture.host()
        let prepared = try await host.prepare(command: "docker run --name fixture-api --init fixture/calculator:1")
        let review = try XCTUnwrap(prepared)
        XCTAssertEqual(review.kind, .direct)
        XCTAssertEqual(review.arguments.filter { $0 == "--name" }.count, 1)
        let nameIndex = try XCTUnwrap(review.arguments.firstIndex(of: "--name"))
        XCTAssertEqual(review.arguments[nameIndex + 1], "fixture-api")
        XCTAssertEqual(review.arguments.filter { $0 == "--label" }.count, 1)
        let labelIndex = try XCTUnwrap(review.arguments.firstIndex(of: "--label"))
        XCTAssertTrue(review.arguments[labelIndex + 1].hasPrefix("com.fusion.project="))
        XCTAssertEqual(review.arguments.last, "sha256:" + String(repeating: "e", count: 64))
        XCTAssertTrue(review.requiresApproval(in: .askForApproval))
        XCTAssertTrue(review.requiresApproval(in: .approveForMe))
        XCTAssertFalse(review.requiresApproval(in: .fullAccess))
        await host.cancelPending(reviewID: review.id)
    }

    func testExplicitBroaderBindRetainsExactPublishArgumentForReview() async throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let host = try fixture.host()
        let prepared = try await host.prepare(command: "docker run -p 0.0.0.0:8000:8080 fixture/calculator")
        let review = try XCTUnwrap(prepared)
        let publish = try XCTUnwrap(review.arguments.firstIndex(of: "--publish"))
        XCTAssertEqual(review.arguments[publish + 1], "0.0.0.0:8000:8080")
        XCTAssertTrue(review.requiresApproval(in: .approveForMe))
        XCTAssertTrue(review.requiresApproval(in: .askForApproval))
        XCTAssertFalse(review.requiresApproval(in: .fullAccess))
        XCTAssertNil(review.automaticApprovalReason)
        XCTAssertTrue(review.approvalReason.contains("beyond loopback"))
        await host.cancelPending(reviewID: review.id)
    }

    func testDangerousLaunchOptionsRemainUnsupportedEvenWithLoopback() {
        for option in ["--privileged", "--network host", "--device /dev/null", "-v /:/host", "--mount type=bind,src=/,dst=/host", "-v /var/run/docker.sock:/var/run/docker.sock"] {
            let parsed = NativeAgentDockerAction.parse(command: "docker run \(option) -p 127.0.0.1:8000:8080 fixture/calculator")
            switch parsed {
            case .failure(let error): XCTAssertTrue(error.localizedDescription.contains("unavailable"))
            case .success: XCTFail("Unsupported option admitted: \(option)")
            }
        }
    }

    func testBuildRequiresDockerfileAndFreezesDefaultAndCustomDockerfile() async throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let host = try fixture.host()
        do {
            _ = try await host.prepare(command: "docker build -t fixture/calculator .")
            XCTFail("Missing Dockerfile was accepted")
        } catch { }
        for file in ["Dockerfile", "custom.Dockerfile"] {
            let source = fixture.project.appendingPathComponent(file)
            try Data("FROM scratch\nLABEL revision=one\n".utf8).write(to: source)
            let option = file == "Dockerfile" ? "" : " -f custom.Dockerfile"
            let prepared = try await host.prepare(command: "docker build -t fixture/calculator\(option) .")
            let review = try XCTUnwrap(prepared)
            XCTAssertFalse(review.requiresApproval(in: .approveForMe))
            XCTAssertTrue(review.requiresApproval(in: .askForApproval))
            XCTAssertFalse(review.requiresApproval(in: .fullAccess))
            let flag = try XCTUnwrap(review.arguments.firstIndex(of: "--file"))
            let snapshotFile = URL(fileURLWithPath: review.arguments[flag + 1])
            XCTAssertTrue(snapshotFile.path.hasPrefix(fixture.snapshots.path + "/"))
            XCTAssertEqual(snapshotFile.lastPathComponent, file)
            try Data("FROM scratch\nLABEL revision=two\n".utf8).write(to: source)
            XCTAssertEqual(try String(contentsOf: snapshotFile, encoding: .utf8), "FROM scratch\nLABEL revision=one\n")
            await host.cancelPending(reviewID: review.id)
            XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotFile.path))
        }
    }

    func testStubCLIReceivesExactArgvAndCredentialFreeEnvironment() async throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let host = try fixture.host()
        let prepared = try await host.prepare(command: "docker run -p 127.0.0.1:8000:8080 fixture/calculator")
        let review = try XCTUnwrap(prepared)
        let fence = try NativeWorkspacePublicationFence(grantID: host.grantID)
        let outcome = await host.executeWithSettlement(reviewID: review.id, authorization: fence)
        let receipt = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(outcome.result.output.utf8)) as? [String: Any])
        XCTAssertTrue(outcome.result.success)
        XCTAssertEqual(outcome.settlement.state, .confirmed)
        let output = try XCTUnwrap(receipt["output"] as? String)
        let lines = output.components(separatedBy: "\n")
        XCTAssertTrue(output.contains("HOST=unix:///var/run/docker.sock\n"))
        XCTAssertTrue(output.contains(#"CONFIG_CONTENT={"auths":{"fusion.invalid":{}}}"#))
        XCTAssertTrue(output.contains("PATH=/usr/bin:/bin\n"))
        XCTAssertTrue(output.contains("AUTH=unset\nCONTEXT=unset\n"))
        let cliHome = try XCTUnwrap(lines.first { $0.hasPrefix("HOME=") }).dropFirst(5)
        let config = try XCTUnwrap(lines.first { $0.hasPrefix("CONFIG=") }).dropFirst(7)
        XCTAssertEqual(cliHome, config)
        XCTAssertTrue(String(cliHome).contains("FusionDockerCLI-"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: String(cliHome)))
        XCTAssertEqual(lines.filter { $0.hasPrefix("ARG=") }.map { String($0.dropFirst(4)) }, review.arguments)
        XCTAssertEqual(receipt["externalEffect"] as? String, "present")
    }

    func testStubCLINeverRunsAfterFenceRevokeOrWrongGrantOrHostRevoke() async throws {
        for mode in ["revokedFence", "wrongGrant", "revokedHost"] {
            let fixture = try Fixture()
            defer { fixture.trash() }
            let host = try fixture.host()
            let prepared = try await host.prepare(command: "docker run -p 127.0.0.1:8000:8080 fixture/calculator")
            let review = try XCTUnwrap(prepared)
            let fence = try NativeWorkspacePublicationFence(grantID: mode == "wrongGrant" ? UUID().uuidString.lowercased() : host.grantID)
            if mode == "revokedFence" { fence.revoke() }
            if mode == "revokedHost" { await host.revoke() }
            let outcome = await host.executeWithSettlement(reviewID: review.id, authorization: fence)
            let receipt = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(outcome.result.output.utf8)) as? [String: Any])
            XCTAssertFalse(outcome.result.success)
            XCTAssertEqual(receipt["launched"] as? Bool, false)
            XCTAssertEqual(outcome.settlement.state, .confirmed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.project.appendingPathComponent("stub-ran").path))
        }
    }

    func testBuildRejectsLinkedDockerfile() async throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let host = try fixture.host()
        let source = fixture.project.appendingPathComponent("Dockerfile")
        let target = fixture.root.appendingPathComponent("other")
        try Data("FROM scratch\n".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: source, withDestinationURL: target)
        do {
            _ = try await host.prepare(command: "docker build -t fixture/calculator .")
            XCTFail("Linked Dockerfile admitted")
        } catch { }
    }

    func testStoreAppliesAllApprovalModesToSafeBuildAndLoopbackRun() async throws {
        for mode in [NativeAgentApprovalMode.askForApproval, .approveForMe, .fullAccess] {
            for command in ["docker build -t fixture/calculator .", "docker run -p 127.0.0.1:8000:8080 fixture/calculator"] {
                let fixture = try Fixture()
                defer { fixture.trash() }
                try Data("FROM scratch\n".utf8).write(to: fixture.project.appendingPathComponent("Dockerfile"))
                let workspace = try NativeAgentWorkspaceHost(rootURL: fixture.project, allowsEditing: true)
                let commands = try NativeAgentCommandHost(rootURL: fixture.project, grantID: workspace.grantID)
                let docker = try NativeAgentDockerActionHost(rootURL: fixture.project, grantID: workspace.grantID,
                    configuration: .testing(executableURL: fixture.executable, snapshotRoot: fixture.snapshots))
                let selected = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
                    grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: workspace.rootIdentity,
                    displayName: "Synthetic Docker", persistence: .sessionOnly)
                let settings = NativeAgentApprovalSettings()
                settings.setMode(mode)
                let store = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
                if mode == .fullAccess { store.selectChatApprovalMode(.fullAccess) }
                await store.replaceHost(workspace, selection: selected, commands: commands, docker: docker)
                defer { store.resolveReview(approved: false); store.disconnect() }
                let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
                let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: workspace.grantID,
                    toolName: "runCommand", arguments: .init(path: ".", command: command))
                var completed = false
                let task = Task {
                    let value = await binding.handler(call, .unmanaged)
                    completed = true
                    return value
                }
                defer { task.cancel(); store.resolveReview(approved: false) }
                for _ in 0..<200 {
                    if completed || store.pendingExternalActionReview != nil { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                if mode == .askForApproval {
                    XCTAssertNotNil(store.pendingExternalActionReview)
                    store.resolveReview(approved: false)
                } else {
                    XCTAssertNil(store.pendingExternalActionReview, "Safe action unexpectedly reviewed in \(mode)")
                    store.resolveReview(approved: false)
                }
                let result = await task.value
                XCTAssertEqual(result.success, mode != .askForApproval, result.output)
                if mode == .approveForMe {
                    let status = try XCTUnwrap(store.mutationStatus)
                    XCTAssertTrue(status.hasPrefix("Auto-approved."), status)
                }
            }
        }
    }

    private struct Fixture {
        let root: URL
        let project: URL
        let snapshots: URL
        let executable: URL
        init() throws {
            root = URL(fileURLWithPath: "/private/tmp/FusionDockerSynthetic-" + UUID().uuidString, isDirectory: true)
            project = root.appendingPathComponent("project")
            snapshots = root.appendingPathComponent("snapshots")
            executable = root.appendingPathComponent("synthetic-docker")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            let script = #"""
            #!/bin/sh
            if [ "$1" = image ] && [ "$2" = inspect ]; then
                printf '%s\n' '{"id":"sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","unsafeEnvironment":false}'
                exit 0
            fi
            : > stub-ran
            printf 'HOST=%s\nHOME=%s\nCONFIG=%s\nAUTH=%s\nCONTEXT=%s\n' "$DOCKER_HOST" "$HOME" "$DOCKER_CONFIG" "${DOCKER_AUTH_CONFIG-unset}" "${DOCKER_CONTEXT-unset}"
            printf 'PATH=%s\nCONFIG_CONTENT=' "$PATH"
            /bin/cat "$DOCKER_CONFIG/config.json"
            printf '\n'
            for arg in "$@"; do printf 'ARG=%s\n' "$arg"; done
            """#
            try Data(script.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }
        func host() throws -> NativeAgentDockerActionHost {
            try NativeAgentDockerActionHost(rootURL: project, grantID: UUID().uuidString.lowercased(),
                configuration: .testing(executableURL: executable, snapshotRoot: snapshots))
        }
        func trash() { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
    }

}
