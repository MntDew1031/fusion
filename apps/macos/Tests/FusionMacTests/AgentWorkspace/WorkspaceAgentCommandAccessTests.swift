import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceAgentCommandAccessTests: XCTestCase {
    private func fixture() throws -> (URL, NativeAgentWorkspaceHost, NativeAgentCommandHost, ProjectSelectionContext) {
        let url = URL(fileURLWithPath: "/private/tmp/FusionCommandAccess-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let host = try NativeAgentWorkspaceHost(rootURL: url, allowsEditing: true)
        let commands = try NativeAgentCommandHost(rootURL: url, grantID: host.grantID)
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: host.rootIdentity,
            displayName: host.displayName, persistence: .sessionOnly)
        return (url, host, commands, selection)
    }

    private func waitForReview(_ store: NativeAgentWorkspaceAccessStore) async throws -> NativeAgentCommandReview {
        for _ in 0..<200 {
            if let review = store.pendingCommandReview { return review }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(domain: "Missing command review", code: 1)
    }

    private func approveAndRun(_ command: String, marker: URL, store: NativeAgentWorkspaceAccessStore,
                               binding: NativeWorkspaceRunBinding, grantID: String) async throws -> CommandAccessReceipt {
        let task = Task { await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: grantID,
            toolName: "runCommand", arguments: .init(path: ".", command: command)), .unmanaged) }
        let review = try await waitForReview(store)
        XCTAssertEqual(review.command, command)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "Command launched before review")
        store.resolveReview(id: review.id, approved: true)
        let result = await task.value
        XCTAssertFalse(result.success, result.output)
        let receipt = try JSONDecoder().decode(CommandAccessReceipt.self, from: Data(result.output.utf8))
        XCTAssertTrue(receipt.launched)
        XCTAssertNotEqual(receipt.exitCode, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "Approved command did not launch")
        return receipt
    }

    func testNodeRuntimeRequiresVerifiedSandboxInRestrictedModes() {
        let ordinary = NativeAgentCommandReview(id: UUID(), command: "printf test", projectRootPath: "/private/tmp/project", workingDirectory: ".", timeoutSeconds: 30)
        let node = NativeAgentCommandReview(id: UUID(), command: "/opt/homebrew/bin/node check.cjs",
            projectRootPath: "/private/tmp/project", workingDirectory: ".", timeoutSeconds: 30,
            nodeRuntime: .init(summary: "pinned", imagePaths: ["/runtime/node"], effectiveArguments: ["/runtime/node", "check.cjs"]))
        XCTAssertTrue(node.requiresApproval(mode: .askForApproval))
        XCTAssertTrue(node.requiresApproval(mode: .approveForMe))
        XCTAssertFalse(node.requiresApproval(mode: .askForApproval, sandboxVerified: true))
        XCTAssertFalse(node.requiresApproval(mode: .approveForMe, sandboxVerified: true))
        XCTAssertFalse(node.requiresApproval(mode: .fullAccess))
        XCTAssertFalse(ordinary.requiresApproval(mode: .fullAccess))
        XCTAssertTrue(ordinary.requiresApproval(mode: .askForApproval))
    }

    func testAutomaticCommandPolicyRequiresSandboxVerificationAndLiteralProjectOperands() {
        func review(_ command: String, workingDirectory: String = ".",
                    nodeRuntime: NativeAgentNodeReview? = nil) -> NativeAgentCommandReview {
            NativeAgentCommandReview(id: UUID(), command: command, projectRootPath: "/private/tmp/project",
                workingDirectory: workingDirectory, timeoutSeconds: 30, nodeRuntime: nodeRuntime)
        }
        let ordinary = review("touch build/output.txt")
        let automaticAfterSandboxVerification = [
            review("touch build/output.txt; cat README.md"),
            review("cat README.md | wc"),
            review("sh -c 'echo x > out.txt; cat README.md'"),
            review("sh -c 'echo $(pwd) > out.txt'"),
            review("sh -c 'printf x > out.txt; ls'"),
            review("make -n"),
            review("touch .env"),
            review("cat README.md", workingDirectory: ".example"),
            review("sh -c 'echo x > .git/config'"),
            review("/opt/homebrew/bin/node check.cjs", nodeRuntime: .init(
                summary: "pinned", imagePaths: ["/runtime/node"], effectiveArguments: ["/runtime/node", "check.cjs"])),
        ]
        let reviewRequired = [
            review("curl https://example.invalid"),
            review("cat /etc/passwd"),
            review("cat ../outside.txt"),
            review("sh -c 'echo x > ../outside.txt'"),
        ]
        for mode in [NativeAgentApprovalMode.askForApproval, .approveForMe] {
            XCTAssertTrue(ordinary.requiresApproval(mode: mode, sandboxVerified: false))
            XCTAssertFalse(ordinary.requiresApproval(mode: mode, sandboxVerified: true))
            for candidate in automaticAfterSandboxVerification {
                XCTAssertTrue(candidate.requiresApproval(mode: mode, sandboxVerified: false))
                XCTAssertFalse(candidate.requiresApproval(mode: mode, sandboxVerified: true),
                    "\(mode.title) requested review after sandbox verification: \(candidate.command)")
            }
            for candidate in reviewRequired {
                XCTAssertTrue(candidate.requiresApproval(mode: mode, sandboxVerified: true),
                    "\(mode.title) automatically admitted \(candidate.command)")
            }
        }
    }

    func testReadEditGrantDoesNotAdvertiseOrRunCommands() async throws {
        let (url, host, commands, selected) = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = NativeAgentWorkspaceAccessStore()
        await store.replaceHost(host, selection: selected)
        let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        XCTAssertFalse(binding.configuration.tools.contains("runCommand"))
        let result = await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "runCommand", arguments: .init(path: ".", command: "touch denied")), .unmanaged)
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("denied").path))
        store.disconnect(); await commands.revoke()
    }

    func testOrdinaryProjectCommandsCompleteWithoutReviewInApproveForMe() async throws {
        try await runOrdinaryCommandsWithoutReview(mode: .approveForMe)
    }

    private func runOrdinaryCommandsWithoutReview(mode: NativeAgentApprovalMode) async throws {
        let (url, host, commands, selected) = try fixture()
        let outside = url.deletingLastPathComponent().appendingPathComponent("FusionMakeOutside-" + UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: outside)
        }
        try FileManager.default.createDirectory(at: url.appendingPathComponent("build"), withIntermediateDirectories: false)
        try Data("ordinary project text\n".utf8).write(to: url.appendingPathComponent("README.md"))
        try Data("preserved".utf8).write(to: outside)
        try Data("all:\n\tprintf synthetic > built.txt\n\noutside:\n\tprintf changed > \(outside.path)\n".utf8)
            .write(to: url.appendingPathComponent("Makefile"))
        let settings = NativeAgentApprovalSettings()
        settings.setMode(mode)
        let store = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
        store.acquireCommandLease = { _ in NativeAgentEditorMutationLease {} }
        await store.replaceHost(host, selection: selected, commands: commands)
        let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        XCTAssertTrue(binding.configuration.tools.contains("runCommand"))

        for (command, expectedOutput) in [
            ("touch build/output.txt", ""),
            ("sh -c 'echo x > out.txt'", ""),
            ("cat README.md", "ordinary project text\n"),
            ("sh -c 'printf x > out.txt; ls'", nil),
            ("make outside", nil),
            ("make -n", nil),
        ] {
            let completion = CommandAccessCompletion()
            let task = Task {
                completion.result = await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
                    toolName: "runCommand", arguments: .init(path: ".", command: command)), .unmanaged)
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while completion.result == nil, store.pendingCommandReview == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let unexpectedReview = store.pendingCommandReview
            if let unexpectedReview {
                store.resolveReview(id: unexpectedReview.id, approved: false)
            }
            while completion.result == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard let result = completion.result else {
                task.cancel()
                store.disconnect()
                await commands.revoke()
                XCTFail("\(mode.title): \(command) did not settle after a bounded wait")
                return
            }
            await task.value
            XCTAssertNil(unexpectedReview, "\(mode.title): ordinary command requested review: \(command)")
            if command == "make outside" {
                XCTAssertFalse(result.success, result.output)
                let receipt = try JSONDecoder().decode(CommandAccessReceipt.self, from: Data(result.output.utf8))
                XCTAssertTrue(receipt.launched)
                XCTAssertNotEqual(receipt.exitCode, 0)
                XCTAssertTrue(receipt.output.contains("Operation not permitted"), receipt.output)
                XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "preserved")
                continue
            }
            XCTAssertTrue(result.success, "\(mode.title): \(command): \(result.output)")
            if result.success {
                let receipt = try JSONDecoder().decode(CommandAccessReceipt.self, from: Data(result.output.utf8))
                XCTAssertEqual(receipt.status, "completed")
                XCTAssertTrue(receipt.launched)
                XCTAssertEqual(receipt.exitCode, 0)
                if let expectedOutput { XCTAssertEqual(receipt.output, expectedOutput) }
                XCTAssertEqual(store.lastCommandOutput, receipt.output)
                if command == "cat README.md" {
                    XCTAssertEqual(store.lastCommandOutput, "ordinary project text\n")
                }
                if command == "sh -c 'printf x > out.txt; ls'" {
                    XCTAssertTrue(receipt.output.contains("out.txt"), receipt.output)
                }
                if command == "make -n" {
                    XCTAssertTrue(receipt.output.contains("printf synthetic > built.txt"), receipt.output)
                }
            }
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: url.appendingPathComponent("build/output.txt").path))
        XCTAssertEqual(try Data(contentsOf: url.appendingPathComponent("out.txt")), Data("x".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("built.txt").path))
        XCTAssertNil(store.pendingCommandReview)
        XCTAssertTrue(store.lastCommandOutput?.contains("printf synthetic > built.txt") == true)
        store.disconnect()
        await commands.revoke()
    }

    func testReviewedCommandsStillUseOfflineProjectSandboxAfterApproval() async throws {
        for mode in [NativeAgentApprovalMode.askForApproval, .approveForMe] {
            try await runReviewedCommandsInOfflineSandbox(mode: mode)
        }
    }

    private func runReviewedCommandsInOfflineSandbox(mode: NativeAgentApprovalMode) async throws {
        let (url, host, commands, selected) = try fixture()
        let outside = url.deletingLastPathComponent().appendingPathComponent("FusionCommandOutside-" + UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: outside)
        }
        try Data("preserved".utf8).write(to: outside)
        let git = url.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: false)
        try Data("original-config".utf8).write(to: git.appendingPathComponent("config"))
        let settings = NativeAgentApprovalSettings()
        settings.setMode(mode)
        let store = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
        store.acquireCommandLease = { _ in NativeAgentEditorMutationLease {} }
        await store.replaceHost(host, selection: selected, commands: commands)
        let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))

        let outsideMarker = url.appendingPathComponent("outside-marker.txt")
        let outsideReceipt = try await approveAndRun(
            "sh -c 'printf marker > outside-marker.txt; printf changed > \(outside.path)'",
            marker: outsideMarker, store: store, binding: binding, grantID: host.grantID)
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "preserved")
        XCTAssertTrue(outsideReceipt.output.contains("Operation not permitted"), outsideReceipt.output)

        let loopback = try await AdmissionLoopbackServer(body: "offline command must not see this")
        let networkMarker = url.appendingPathComponent("loopback-marker.txt")
        let networkReceipt = try await approveAndRun(
            "sh -c 'printf marker > loopback-marker.txt; curl -sS --noproxy \"*\" --connect-timeout 1 --max-time 2 http://127.0.0.1:\(loopback.port)/'",
            marker: networkMarker, store: store, binding: binding, grantID: host.grantID)
        XCTAssertTrue(networkReceipt.output.contains("curl:"), networkReceipt.output)
        XCTAssertEqual(loopback.requestCount, 0, networkReceipt.output)

        let gitMarker = url.appendingPathComponent("git-marker.txt")
        let gitCommand = "sh -c 'printf marker > git-marker.txt; printf changed > .git/config'"
        let gitReceipt: CommandAccessReceipt
        if mode == .askForApproval {
            gitReceipt = try await approveAndRun(gitCommand, marker: gitMarker, store: store, binding: binding,
                                                grantID: host.grantID)
        } else {
            let gitCall = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
                toolName: "runCommand", arguments: .init(path: ".", command: gitCommand))
            let gitResult = await binding.handler(gitCall, .unmanaged)
            XCTAssertFalse(gitResult.success, gitResult.output)
            gitReceipt = try JSONDecoder().decode(CommandAccessReceipt.self, from: Data(gitResult.output.utf8))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: gitMarker.path))
        XCTAssertEqual(try String(contentsOf: git.appendingPathComponent("config"), encoding: .utf8), "original-config")
        XCTAssertTrue(gitReceipt.output.contains("Operation not permitted"), gitReceipt.output)
        XCTAssertNil(store.pendingCommandReview)
        store.disconnect()
        await commands.revoke()
    }

    func testApproveForMeStillReviewsSymlinkOperands() async throws {
        let (url, host, commands, selected) = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let original = url.appendingPathComponent("README.md")
        let alias = url.appendingPathComponent("alias.txt")
        try Data("synthetic source\n".utf8).write(to: original)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: original)
        let settings = NativeAgentApprovalSettings()
        settings.setMode(.approveForMe)
        let store = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
        store.acquireCommandLease = { _ in XCTFail("Declined symlink command acquired a lease"); return NativeAgentEditorMutationLease {} }
        await store.replaceHost(host, selection: selected, commands: commands)
        let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        let completion = CommandAccessCompletion()
        let task = Task {
            completion.result = await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
                toolName: "runCommand", arguments: .init(path: ".", command: "cat alias.txt")), .unmanaged)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while completion.result == nil, store.pendingCommandReview == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let review = store.pendingCommandReview
        if let review { store.resolveReview(id: review.id, approved: false) }
        while completion.result == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let result = completion.result else {
            task.cancel()
            store.disconnect()
            await commands.revoke()
            XCTFail("Symlink operand command did not settle after a bounded wait")
            return
        }
        await task.value
        XCTAssertNotNil(review, "A symlink operand must require review")
        XCTAssertFalse(result.success)
        XCTAssertNil(store.pendingCommandReview)
        XCTAssertNil(store.lastCommandOutput)
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "synthetic source\n")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: alias.path), original.path)
        store.disconnect()
        await commands.revoke()
    }

    func testApprovedCommandWritesOnlyAfterReviewAndRetainsOutput() async throws {
        let (url, host, commands, selected) = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = NativeAgentWorkspaceAccessStore()
        var releases = 0
        store.acquireCommandLease = { _ in NativeAgentEditorMutationLease { releases += 1 } }
        await store.replaceHost(host, selection: selected, commands: commands)
        store.requireApprovalForSession()
        let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        XCTAssertTrue(binding.configuration.tools.contains("runCommand"))
        let task = Task { await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "runCommand", arguments: .init(path: ".", command: "printf 'working\\n' > created.txt; cat created.txt")), .unmanaged) }
        let review = try await waitForReview(store)
        XCTAssertEqual(review.projectRootPath, url.path)
        XCTAssertEqual(review.workingDirectory, ".")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("created.txt").path))
        store.resolveReview(id: review.id, approved: true)
        let result = await task.value
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try String(contentsOf: url.appendingPathComponent("created.txt"), encoding: .utf8), "working\n")
        XCTAssertEqual(store.lastCommandOutput, "working\n")
        XCTAssertEqual(releases, 1)
        XCTAssertFalse(store.isApplying)
        XCTAssertTrue(store.hasCommandOutput(for: selected))
        store.disconnect()
        XCTAssertFalse(store.isEnabled(for: selected))
        XCTAssertTrue(store.hasCommandOutput(for: selected), "Disconnect must retain output presentation without retaining authority")
        XCTAssertFalse(store.hasCommandOutput(for: nil))
        let anotherSelection = ProjectSelectionContext(requestID: UUID(), windowID: selected.windowID,
            profileID: selected.profileID, grantID: selected.grantID, grantRevision: selected.grantRevision,
            rootIdentity: selected.rootIdentity, displayName: selected.displayName, persistence: selected.persistence)
        XCTAssertFalse(store.hasCommandOutput(for: anotherSelection), "Output must not cross a new project selection")
    }

    func testDisconnectAtExecutionBoundaryRetainsExactOutputProvenance() async throws {
        let (url, host, commands, selected) = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = NativeAgentWorkspaceAccessStore()
        store.acquireCommandLease = { _ in NativeAgentEditorMutationLease {} }
        await store.replaceHost(host, selection: selected, commands: commands)
        store.requireApprovalForSession()
        let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        let context = NativeWorkspaceToolExecutionContext(beginApproval: {}, endApproval: {},
            beginExecution: { await store.disconnect() })
        let task = Task { await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "runCommand", arguments: .init(path: ".", command: "printf output > attempted.txt")), context) }
        let review = try await waitForReview(store)
        store.resolveReview(id: review.id, approved: true)
        let result = await task.value
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("attempted.txt").path))
        XCTAssertFalse(store.isEnabled(for: selected))
        XCTAssertNotNil(store.lastCommandOutput)
        XCTAssertTrue(store.hasCommandOutput(for: selected))
        XCTAssertFalse(store.hasCommandOutput(for: nil))
    }

    func testApproveForMeStillPresentsAShellCommandReview() async throws {
        let (url, host, commands, selected) = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let settings = NativeAgentApprovalSettings()
        settings.setMode(.approveForMe)
        let store = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
        store.acquireCommandLease = { _ in NativeAgentEditorMutationLease {} }
        await store.replaceHost(host, selection: selected, commands: commands)
        store.requireApprovalForSession()
        let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        let task = Task { await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "runCommand", arguments: .init(path: ".", command: "sh -c 'touch denied'")), .unmanaged) }
        let review = try await waitForReview(store)
        store.resolveReview(id: review.id, approved: false)
        let result = await task.value
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("denied").path))
        store.disconnect()
    }

    func testDeclinedAndDisconnectedReviewsNeverLaunch() async throws {
        for disconnect in [false, true] {
            let (url, host, commands, selected) = try fixture()
            defer { try? FileManager.default.removeItem(at: url) }
            let store = NativeAgentWorkspaceAccessStore()
            store.acquireCommandLease = { _ in XCTFail("Declined command acquired lease"); return NativeAgentEditorMutationLease {} }
            await store.replaceHost(host, selection: selected, commands: commands)
            store.requireApprovalForSession()
            let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
            let task = Task { await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
                toolName: "runCommand", arguments: .init(path: ".", command: "sh -c 'touch denied'")), .unmanaged) }
            let review = try await waitForReview(store)
            if disconnect { store.disconnect() } else { store.resolveReview(id: review.id, approved: false) }
            let result = await task.value
            XCTAssertFalse(result.success)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("denied").path))
            XCTAssertNil(store.pendingCommandReview)
            store.disconnect()
        }
    }
    func testPendingCommandCannotBeReplacedByConcurrentFileReview() async throws {
        let (url, host, commands, selected) = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = NativeAgentWorkspaceAccessStore()
        store.acquireCommandLease = { _ in NativeAgentEditorMutationLease {} }
        store.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease {} }
        await store.replaceHost(host, selection: selected, commands: commands)
        store.requireApprovalForSession()
        let binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        let gate = CommandReviewGate()
        let context = NativeWorkspaceToolExecutionContext(beginApproval: { await gate.enter() }, endApproval: {})
        let task = Task { await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "runCommand", arguments: .init(path: ".", command: "sh -c 'touch denied'")), context) }
        for _ in 0..<200 {
            if await gate.entered { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let didEnter = await gate.entered
        XCTAssertTrue(didEnter)
        XCTAssertNil(store.pendingCommandReview)
        let overlapping = await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "createFile", arguments: .init(path: "other.txt", text: "must not write")), .unmanaged)
        XCTAssertFalse(overlapping.success)
        XCTAssertNil(store.pendingReview)
        await gate.release()
        let review = try await waitForReview(store)
        store.resolveReview(id: review.id, approved: false)
        let declined = await task.value
        XCTAssertFalse(declined.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("other.txt").path))
        store.disconnect()
    }

}

@MainActor private final class CommandAccessCompletion {
    var result: NativeWorkspaceToolResult?
}

private struct CommandAccessReceipt: Decodable {
    let status: String
    let output: String
    let launched: Bool
    let exitCode: Int?
}

private actor CommandReviewGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    func enter() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation; entered = true
        }
    }
    func release() { let pending = continuation; continuation = nil; pending?.resume() }
}
