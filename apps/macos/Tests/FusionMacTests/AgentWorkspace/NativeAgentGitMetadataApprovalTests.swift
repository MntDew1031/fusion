import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeAgentGitMetadataApprovalTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let host: NativeAgentWorkspaceHost
        let commands: NativeAgentCommandHost
        let selection: ProjectSelectionContext
        let access: NativeAgentWorkspaceAccessStore
        let binding: NativeWorkspaceRunBinding
    }

    private struct Receipt: Decodable { let launched: Bool }

    private func fixture() async throws -> Fixture {
        let root = URL(fileURLWithPath: "/private/tmp/FusionAgentGitMetadata-" + UUID().uuidString,
            isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let support = root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + "-recovery")
        addTeardownBlock { try? FileManager.default.trashItem(at: support, resultingItemURL: nil) }
        let commands = try NativeAgentCommandHost(rootURL: root, grantID: host.grantID,
                                                  recoveryLocation: .custom(support))
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: host.rootIdentity,
            displayName: host.displayName, persistence: .sessionOnly)
        let settings = NativeAgentApprovalSettings()
        settings.setMode(.approveForMe)
        let access = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
        access.acquireCommandLease = { _ in NativeAgentEditorMutationLease {} }
        await access.replaceHost(host, selection: selection, commands: commands)
        let binding = try XCTUnwrap(access.binding(selection: selection, isCurrent: { true }))
        return .init(root: root, host: host, commands: commands, selection: selection, access: access, binding: binding)
    }

    private func call(_ fixture: Fixture, _ command: String) -> NativeWorkspaceToolCall {
        .init(callID: UUID().uuidString.lowercased(), grantID: fixture.host.grantID,
            toolName: "runCommand", arguments: .init(path: ".", command: command))
    }

    private func awaitReview(_ access: NativeAgentWorkspaceAccessStore) async throws -> NativeAgentCommandReview {
        for _ in 0..<300 {
            if let review = access.pendingCommandReview { return review }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NativeAgentCommandFailure.unavailable
    }

    private func context(_ audit: GitMetadataReviewAudit) -> NativeWorkspaceToolExecutionContext {
        .init(beginApproval: {}, endApproval: {}, reviewBridge: audit.bridge)
    }

    func testApproveForMeGitInitIsReviewedBeforeOneNativeLaunch() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.trashItem(at: f.root, resultingItemURL: nil) }
        let request = call(f, "git init")
        let audit = GitMetadataReviewAudit()
        let task = Task { await f.binding.handler(request, context(audit)) }
        defer { task.cancel(); f.access.resolveReview(approved: false); f.access.disconnect() }
        let review = try await awaitReview(f.access)
        XCTAssertEqual(review.command, request.arguments.command)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent(".git").path))
        f.access.resolveReview(id: review.id, approved: true)
        let result = await task.value
        XCTAssertTrue(result.success, result.output)
        XCTAssertTrue(try JSONDecoder().decode(Receipt.self, from: Data(result.output.utf8)).launched)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.root.appendingPathComponent(".git/HEAD").path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: f.root.path).contains {
            $0.hasPrefix(".fusion-agent-recovery-")
        })
    }

    func testDeclinedGitInitDoesNotCreateRepository() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.trashItem(at: f.root, resultingItemURL: nil) }
        let audit = GitMetadataReviewAudit()
        let task = Task { await f.binding.handler(call(f, "git init"), context(audit)) }
        defer { task.cancel(); f.access.resolveReview(approved: false); f.access.disconnect() }
        let review = try await awaitReview(f.access)
        f.access.resolveReview(id: review.id, approved: false)
        let result = await task.value
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent(".git").path))
    }

    func testGitInitRefusesForeignMetadataCreatedAfterReview() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.trashItem(at: f.root, resultingItemURL: nil) }
        let audit = GitMetadataReviewAudit()
        let task = Task { await f.binding.handler(call(f, "git init"), context(audit)) }
        defer { task.cancel(); f.access.resolveReview(approved: false); f.access.disconnect() }
        let review = try await awaitReview(f.access)
        let foreign = f.root.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: false)
        let marker = foreign.appendingPathComponent("foreign-marker")
        try Data("preserve".utf8).write(to: marker)
        f.access.resolveReview(id: review.id, approved: true)
        let result = await task.value
        XCTAssertFalse(result.success)
        XCTAssertFalse(try JSONDecoder().decode(Receipt.self, from: Data(result.output.utf8)).launched)
        XCTAssertEqual(try Data(contentsOf: marker), Data("preserve".utf8))
    }

    func testCompoundGitInitIsRefusedBeforeShellLaunch() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.trashItem(at: f.root, resultingItemURL: nil) }
        let result = await f.binding.handler(call(f, "git init && printf unexpected > marker"), .unmanaged)
        XCTAssertFalse(result.success)
        XCTAssertFalse(try JSONDecoder().decode(Receipt.self, from: Data(result.output.utf8)).launched)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent(".git").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("marker").path))
        f.access.disconnect()
    }

    func testGitInitWithoutDurableReviewCannotReachApprovalOrLaunch() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.trashItem(at: f.root, resultingItemURL: nil) }
        let result = await f.binding.handler(call(f, "git init"), .unmanaged)
        XCTAssertFalse(result.success)
        XCTAssertNil(f.access.pendingCommandReview)
        XCTAssertFalse(try JSONDecoder().decode(Receipt.self, from: Data(result.output.utf8)).launched)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent(".git").path))
        f.access.disconnect()
    }

    func testStandaloneCommitOffersGitChangesInsteadOfLaunchingShell() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.trashItem(at: f.root, resultingItemURL: nil) }
        let audit = GitMetadataReviewAudit()
        let task = Task { await f.binding.handler(call(f, "git commit -m 'Fixture message'"), context(audit)) }
        defer { task.cancel(); f.access.resolveReview(approved: false); f.access.disconnect() }
        let review = try await awaitReview(f.access)
        XCTAssertEqual(review.command, "git commit -m 'Fixture message'")
        XCTAssertEqual(review.gitCommitMessage, "Fixture message")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent(".git").path))
        f.access.resolveReview(id: review.id, approved: false)
        let result = await task.value
        XCTAssertFalse(result.success)
    }
}

private actor GitMetadataReviewAudit {
    private var saved: NativeChatToolReview?

    nonisolated var bridge: NativeChatToolReviewBridge {
        .init(prepare: { call, request in try await self.prepare(call, request) },
              decide: { review, decision in try await self.decide(review, decision) })
    }

    private func prepare(_ call: NativeWorkspaceToolCall, _ request: NativeChatToolReviewRequest) throws
        -> NativeChatToolReview {
        let selected = request.selection
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let value = try NativeChatToolReview(id: request.id, executionID: "git-metadata-review-fixture", callID: call.callID,
            binding: .init(profileID: selected.profileID, libraryIncarnation: UUID(), threadID: UUID(), paneID: UUID(),
                selectionGeneration: 1, windowID: selected.windowID, projectGrantID: selected.grantID,
                projectGrantRevision: selected.grantRevision,
                rootIdentitySHA256: Data(SHA256.hash(data: selected.rootIdentity.bytes)),
                hostGrantID: call.grantID, sessionEpoch: request.sessionEpoch),
            action: request.action, approvalMode: request.approvalMode.rawValue, reason: request.reason,
            preparedAtMilliseconds: now, expiresAtMilliseconds: now + 600_000)
        saved = value
        return value
    }

    private func decide(_ review: NativeChatToolReview, _ decision: NativeChatToolReviewDisposition) throws {
        guard saved == review else { throw NativeRuntimeError.cancelled }
        saved = try review.resolving(disposition: decision, atMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000))
    }
}
