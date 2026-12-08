import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeAgentDockerActionTests: XCTestCase {
    func testParserAcceptsOnlyConstrainedDockerBuildsAndPortMappedRuns() throws {
        let build = try XCTUnwrap(try NativeAgentDockerAction.parse(command: "docker build -t sample/calculator:1 .").get())
        XCTAssertEqual(build.kind, .build)
        XCTAssertEqual(build.image, "sample/calculator:1")
        XCTAssertEqual(build.contextPath, ".")
        XCTAssertNil(build.dockerfilePath)

        let dockerfile = try XCTUnwrap(try NativeAgentDockerAction.parse(command: "docker build -t sample/calculator -f docker/Dockerfile app").get())
        XCTAssertEqual(dockerfile.kind, .build)
        XCTAssertEqual(dockerfile.dockerfilePath, "docker/Dockerfile")
        XCTAssertEqual(dockerfile.contextPath, "app")

        let run = try XCTUnwrap(try NativeAgentDockerAction.parse(command: "docker run --rm -p 8000:8080 sample/calculator:1").get())
        XCTAssertEqual(run.kind, .run)
        XCTAssertEqual(run.hostPort, 8000)
        XCTAssertEqual(run.containerPort, 8080)

        for command in [
            "docker run -p 80:8080 sample/calculator",
            "docker run -p 8000:8080 -v /:/host sample/calculator",
            "docker run --privileged -p 8000:8080 sample/calculator",
            "docker run -p 8000:8080 --help",
            "docker build -t sample/calculator .; touch escaped",
            "docker build -t sample/calculator ../outside",
            "docker run -p 8000:8080 sample/calculator sh",
        ] {
            switch NativeAgentDockerAction.parse(command: command) {
            case .success(let request): XCTAssertNil(request, "Unexpected external Docker admission for: \(command)")
            case .failure: break
            }
        }
    }

    func testAskAndApproveForMePresentBroadBindingDockerReview() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/FusionDockerAccess-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let commands = try NativeAgentCommandHost(rootURL: root, grantID: workspace.grantID)
        let executable = root.appendingPathComponent("synthetic-docker")
        let imageID = "sha256:" + String(repeating: "e", count: 64)
        try Data("#!/bin/sh\nprintf '%s\\n' '{\"id\":\"\(imageID)\",\"unsafeEnvironment\":false}'\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let docker = try NativeAgentDockerActionHost(rootURL: root, grantID: workspace.grantID,
            configuration: .testing(executableURL: executable, snapshotRoot: root.appendingPathComponent("snapshots")))
        let selected = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: workspace.rootIdentity,
            displayName: "Docker fixture", persistence: .sessionOnly)
        let settings = NativeAgentApprovalSettings()
        let store = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
        await store.replaceHost(workspace, selection: selected, commands: commands, docker: docker)
        defer { store.resolveReview(approved: false); store.disconnect() }
        for mode in [NativeAgentApprovalMode.askForApproval, .approveForMe] {
            settings.setMode(mode)
            let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
            let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: workspace.grantID,
                toolName: "runCommand", arguments: .init(path: ".", command: "docker run -p 8000:8080 fixture/calculator"))
            let task = Task { await binding.handler(call, .unmanaged) }
            defer { task.cancel(); store.resolveReview(approved: false) }

            var review: NativeAgentDockerActionReview?
            for _ in 0..<200 {
                review = store.pendingExternalActionReview
                if review != nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let presented = try XCTUnwrap(review)
            XCTAssertTrue(presented.command.contains("--publish 8000:8080 " + imageID))
            XCTAssertNil(store.pendingCommandReview)
            store.resolveReview(id: presented.id, approved: false)
            let result = await task.value
            XCTAssertFalse(result.success)
            XCTAssertNil(store.pendingExternalActionReview)
        }
    }

    func testFullAccessSkipsApprovalForEveryAdmittedActionClass() {
        for action in [NativeAgentApprovalMode.Action.fileMutation, .command, .externalDocker] {
            XCTAssertFalse(NativeAgentApprovalMode.fullAccess.requiresApproval(for: action))
        }
        XCTAssertFalse(NativeAgentApprovalMode.approveForMe.requiresApproval(for: .fileMutation))
        XCTAssertTrue(NativeAgentApprovalMode.approveForMe.requiresApproval(for: .command))
        XCTAssertTrue(NativeAgentApprovalMode.approveForMe.requiresApproval(for: .externalDocker))
    }

    func testBuildCopiesAnApprovedSnapshotAndRejectsDockerfilesOutsideItsContext() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/FusionDockerSnapshot-" + UUID().uuidString, isDirectory: true)
        let app = root.appendingPathComponent("app", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dockerfile = app.appendingPathComponent("Dockerfile")
        let entrypoint = app.appendingPathComponent("entrypoint.sh")
        let asset = app.appendingPathComponent("asset.txt")
        try Data("FROM scratch\nLABEL revision=one\n".utf8).write(to: dockerfile)
        try Data("#!/bin/sh\necho ready\n".utf8).write(to: entrypoint)
        try Data("asset\n".utf8).write(to: asset)
        XCTAssertEqual(Darwin.chmod(entrypoint.path, 0o755), 0)
        XCTAssertEqual(Darwin.chmod(asset.path, 0o644), 0)
        try Data("FROM scratch\n".utf8).write(to: outside.appendingPathComponent("Dockerfile"))
        let sourceRoot = try AgentWorkspaceRoot(url: root)
        XCTAssertEqual(try sourceRoot.entries(path: "app").map(\.name), ["Dockerfile", "asset.txt", "entrypoint.sh"])
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked"),
                                                    withDestinationURL: outside)
        let snapshots = root.appendingPathComponent("snapshots")
        let workspace = try NativeAgentDockerActionHost(rootURL: root, grantID: UUID().uuidString.lowercased(),
            configuration: .testing(executableURL: URL(fileURLWithPath: "/nonexistent/synthetic-docker"), snapshotRoot: snapshots))

        await XCTAssertThrowsErrorAsync {
            _ = try await workspace.prepare(command: "docker build -t fixture/calculator -f linked/Dockerfile app")
        }

        let prepared = try await workspace.prepare(command: "docker build -t fixture/calculator .", workingDirectory: "app")
        let review = try XCTUnwrap(prepared)
        XCTAssertEqual(review.workingDirectory, "app")
        let snapshotPath = try XCTUnwrap(review.arguments.last)
        let stagedDockerfile = URL(fileURLWithPath: snapshotPath).appendingPathComponent("Dockerfile")
        XCTAssertEqual(try Data(contentsOf: stagedDockerfile), Data("FROM scratch\nLABEL revision=one\n".utf8))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: snapshotPath)[.posixPermissions] as? Int, 0o755)
        let stagedEntrypoint = URL(fileURLWithPath: snapshotPath).appendingPathComponent("entrypoint.sh")
        let stagedAsset = URL(fileURLWithPath: snapshotPath).appendingPathComponent("asset.txt")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: stagedEntrypoint.path)[.posixPermissions] as? Int, 0o755)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: stagedAsset.path)[.posixPermissions] as? Int, 0o644)
        try Data("FROM scratch\nLABEL revision=two\n".utf8).write(to: dockerfile)
        XCTAssertEqual(try Data(contentsOf: stagedDockerfile), Data("FROM scratch\nLABEL revision=one\n".utf8))
        await workspace.cancelPending(reviewID: review.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotPath))
    }

    func testTruncatedExternalDockerReceiptUsesOutputLimitAndPassesSubscriptionValidation() throws {
        let receipt = NativeAgentDockerActionReceipt(status: "outputLimit", output: "truncated build log", exitCode: 0,
            terminationSignal: nil, truncated: true, timedOut: false, cancelled: false, launched: true,
            cleanupIncomplete: false, workspaceChanged: false, message: "Docker finished with a truncated log.",
            externalEffect: "absent", resourceName: nil, capabilityLimits: nil)
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: UUID().uuidString.lowercased(),
            toolName: "runCommand", arguments: .init(path: ".", command: "docker build -t fixture/calculator ."))
        XCTAssertFalse(receipt.result.success)
        XCTAssertNoThrow(try NativeSubscriptionCommandReceipt.validate(result: receipt.result, call: call, commandExecuted: true))
    }

    func testUnsettledExternalDockerCleanupReceiptNeverInventsATerminationSignal() throws {
        let receipt = NativeAgentDockerActionReceipt(status: "cleanupIncomplete", output: "", exitCode: nil,
            terminationSignal: nil, truncated: false, timedOut: false, cancelled: false, launched: true,
            cleanupIncomplete: true, workspaceChanged: false, message: "Docker cleanup was not confirmed.",
            externalEffect: "unknown", resourceName: nil, capabilityLimits: nil)
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: UUID().uuidString.lowercased(),
            toolName: "runCommand", arguments: .init(path: ".", command: "docker build -t fixture/calculator ."))
        XCTAssertFalse(receipt.result.success)
        XCTAssertNoThrow(try NativeSubscriptionCommandReceipt.validate(result: receipt.result, call: call, commandExecuted: true))
    }
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @escaping () async throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected an error", file: file, line: line)
    } catch { }
}
