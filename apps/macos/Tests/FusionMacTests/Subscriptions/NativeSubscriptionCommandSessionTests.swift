import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

#if DEBUG
@MainActor
final class NativeSubscriptionCommandSessionTests: XCTestCase {
    func testCommandCapabilityRequiresOriginalProviderAndFenceOwnership() throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-command-admission-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["runCommand"])
            let binding = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
                XCTFail("Rejected construction must never execute a tool")
                return .init(success: false, output: "unreachable")
            }
            let scope: NativeSubscriptionVendorScope = provider == .codex
                ? .codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn")) : .claude(session: UUID())
            let capability = try NativeSubscriptionReadCapability(provider: provider,
                verifiedVersion: provider == .codex ? NativeCodexProtocol.supportedVersion : "2.1.133",
                transfer: .init(frameBytes: 4096, replyBytesPerTurn: 4096, maximumProjectedTextUTF16Units: 4096),
                workspaceCapability: .reviewedCommands)
            func construct(_ owner: NativeSubscriptionCommandOwnership?) throws -> NativeSubscriptionToolSession {
                try .init(binding: .init(requestID: UUID().uuidString, subscriptionConnectionID: UUID().uuidString,
                    workspace: binding, isCurrent: { true }), scope: scope, capability: capability,
                    publisher: .init(prepare: { try .encode(identity: $0, projection: $1) },
                        publish: { _, _ in XCTFail("Rejected construction must never publish") }, cancelAndDrain: { true }),
                    deadline: .init(remaining: .seconds(30)), commandOwnership: owner)
            }
            XCTAssertThrowsError(try construct(nil)) { XCTAssertEqual($0 as? NativeSubscriptionToolError, .invalidPhase) }
            for foreignProvider in [false, true] {
                let descriptor = Darwin.open(root.appendingPathComponent(UUID().uuidString).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
                guard descriptor >= 0 else { throw NativeSubscriptionToolError.invalidPhase }
                let leaseProvider: NativeSubscriptionReadCapability.Provider = foreignProvider
                    ? (provider == .codex ? .claude : .codex) : provider
                let lease: NativeSubscriptionCommandOwnership.AccountLease = leaseProvider == .codex
                    ? .codex(NativeCodexStateLease(descriptor)) : .claude(NativeClaudeStateLease(descriptor))
                XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
                let fence = foreignProvider ? binding.publicationFence : NativeWorkspacePublicationFence(configuration: configuration)
                let owner = try NativeSubscriptionCommandOwnership(lease: lease, publicationFence: fence)
                defer { owner.closeRegistrationAfterHandlerJoin(); owner.vendorDrained(true) }
                XCTAssertThrowsError(try construct(owner)) { XCTAssertEqual($0 as? NativeSubscriptionToolError, .invalidPhase) }
                XCTAssertTrue(binding.publicationFence.authorize(grantID: configuration.grantId))
            }
        }
    }

    func testReviewedRealCommandPublishesExactNativeOutputThenPermitsNextCommand() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let h = try await Harness(provider: provider); defer { h.remove() }
            for index in 1...2 {
                let task = Task { try await h.session.submit(h.call(Int64(index), command: "printf command-\(index) > result.txt; cat result.txt")) }
                try await h.review(approved: true)
                try await task.value
                XCTAssertEqual(try String(contentsOf: h.root.appendingPathComponent("result.txt"), encoding: .utf8), "command-\(index)")
                XCTAssertFalse(h.store.isApplying)
            }
            XCTAssertEqual(h.receipts.values.count, 2)
            XCTAssertTrue(h.receipts.values[0].contains("command-1"))
            XCTAssertEqual(h.releases, 2)
            let ledger = await h.session.ledger
            XCTAssertEqual(ledger.calls, 2); XCTAssertEqual(ledger.readBytes, 0)
            h.ownership.vendorDrained(true)
            try await h.session.finishVendorTurn()
            XCTAssertTrue(h.ownership.settled)
            XCTAssertTrue(h.binding.publicationFence.authorize(grantID: h.host.grantID))
        }
    }

    func testReviewedCommandPersistsExitAndOutputAcrossRestartForBothAccounts() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let history = try ProjectDirectoryFixture()
            var settled = false
            defer {
                if settled && (testRun?.failureCount ?? 1) == 0 { try? history.remove() }
                else { print("SUBSCRIPTION-COMMAND-HISTORY fixture retained: \(history.root.path)") }
            }
            let profile = NativeDeviceProfileStore(rootURL: history.root)
            let ownerID = try await profile.bootstrap()
            let storage = NativeChatFolderThreadStorage(rootURL: history.root, owner: ownerID)
            let library = NativeChatLibraryService(ownerID: ownerID, profile: profile, storage: storage)
            await library.load()
            let thread = try await library.createThread()
            let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
                selectionGeneration: 1, requestID: "command-\(UUID().uuidString.lowercased())")
            try library.reserveRun(owner)
            _ = try await library.beginExecution(prompt: "Run one reviewed fixture command",
                userMessageID: UUID(), assistantMessageID: UUID(),
                provider: .init(kind: provider == .codex ? .codex : .claude,
                    providerId: provider == .codex ? "codex" : "claude", modelId: "fixture", baseUrl: ""), owner: owner)
            let h = try await Harness(provider: provider,
                history: (library: library, owner: owner, profile: ownerID))
            defer { h.remove() }
            let task = Task { try await h.session.submit(h.call(1)) }
            try await h.review(approved: true)
            try await task.value
            XCTAssertEqual(try String(contentsOf: h.root.appendingPathComponent("result.txt"), encoding: .utf8),
                "native-output")
            XCTAssertEqual(h.receipts.values.count, 1)
            let record = try XCTUnwrap(library.thread(id: thread.id)?.toolHistory?.records.first)
            XCTAssertEqual(record.toolName, "runCommand")
            XCTAssertEqual(record.review?.disposition, .acceptedForThisAttempt)
            XCTAssertEqual(record.outcome?.status, .completed)
            XCTAssertEqual(record.outcome?.exitCode, 0)
            XCTAssertEqual(record.outcome?.output, NativeChatToolOutput(observedUTF8: "native-output"))
            XCTAssertEqual(record.delivery, .delivered)
            h.ownership.vendorDrained(true)
            try await h.session.finishVendorTurn()
            _ = try await library.completeExecution(text: "Fixture command completed", finishReason: "stop", usage: nil, owner: owner)
            library.releaseRun(owner)
            let drained = await library.drain()
            XCTAssertTrue(drained)
            let historyFile = history.root.appendingPathComponent("chats-v2/\(thread.id.uuidString)/messages.jsonl")
            let before = try Data(contentsOf: historyFile)
            let reopened = NativeChatLibraryService(ownerID: ownerID, profile: profile, storage: storage)
            await reopened.load()
            XCTAssertEqual(reopened.thread(id: thread.id)?.toolHistory?.records, [record])
            XCTAssertEqual(reopened.thread(id: thread.id)?.toolHistory?.records.first?.review?.disposition,
                .acceptedForThisAttempt)
            XCTAssertEqual(try Data(contentsOf: historyFile), before)
            settled = await reopened.drain()
            XCTAssertTrue(settled)
        }
    }

    func testDeclinedCommandPublishesRefusalWithoutExecutionOrEditorLease() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let h = try await Harness(provider: provider); defer { h.remove() }
            let task = Task { try await h.session.submit(h.call(1)) }
            try await h.review(approved: false)
            try await task.value
            XCTAssertEqual(h.releases, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("result.txt").path))
            XCTAssertEqual(h.receipts.values.count, 1)
            XCTAssertTrue(h.receipts.values[0].contains("declined"))
            h.ownership.vendorDrained(true)
            try await h.session.finishVendorTurn()
            XCTAssertTrue(h.ownership.settled)
        }
    }

    func testPendingNativeCleanupRefusesPublicationAndSettlesOnlyAfterLateEditorRelease() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let h = try await Harness(provider: provider); defer { h.remove() }
            let control = NativeAgentCommandSettlementTestControl()
            await h.commands.setSettlementTestControl(control)
            let task = Task { try await h.session.submit(h.call(1)) }
            try await h.review(approved: true)
            do { try await task.value; XCTFail("Pending native cleanup was published as settled") } catch {}
            XCTAssertTrue(control.hasNativeSettlement)
            XCTAssertTrue(h.receipts.values.isEmpty)
            XCTAssertTrue(h.store.isApplying); XCTAssertEqual(h.releases, 0)
            let pending = await h.session.cancelAndDrain()
            XCTAssertEqual(pending, .cleanupIncomplete)
            XCTAssertFalse(h.ownership.settled)
            control.releaseNativeSettlement()
            for _ in 0..<300 where !h.ownership.settled { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(h.ownership.settled)
            XCTAssertEqual(h.releases, 1)
            let settled = await h.session.cancelAndDrain()
            XCTAssertEqual(settled, .settled)
            XCTAssertTrue(h.receipts.values.isEmpty)
        }
    }

    func testCancellationAfterDiskWriteKeepsNativeEvidenceAndSuppressesProviderReply() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let h = try await Harness(provider: provider); defer { h.remove() }
            let task = Task { try await h.session.submit(h.call(1, command: "printf changed > result.txt; printf retained-output; sleep 30")) }
            try await h.review(approved: true)
            for _ in 0..<300 {
                if FileManager.default.fileExists(atPath: h.root.appendingPathComponent("result.txt").path) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("result.txt").path))
            task.cancel()
            do { try await task.value; XCTFail("Cancelled command published") } catch {}
            let settled = await h.session.cancelAndDrain()
            XCTAssertEqual(settled, .settled)
            XCTAssertEqual(h.store.lastCommandOutput, "retained-output")
            XCTAssertEqual(h.releases, 1)
            XCTAssertTrue(h.receipts.values.isEmpty)
        }
    }
}

@MainActor private final class Harness {
    let root: URL
    let host: NativeAgentWorkspaceHost
    let commands: NativeAgentCommandHost
    let store = NativeAgentWorkspaceAccessStore()
    let binding: NativeWorkspaceRunBinding
    let ownership: NativeSubscriptionCommandOwnership
    let session: NativeSubscriptionToolSession
    let scope: NativeSubscriptionVendorScope
    let receipts = CommandReceipts()
    private let releaseProbe = ReleaseProbe()
    var releases: Int { releaseProbe.count }

    init(provider: NativeSubscriptionReadCapability.Provider = .codex,
         history: (library: NativeChatLibraryService, owner: NativeChatRunOwner, profile: LocalProfileID)? = nil) async throws {
        root = URL(fileURLWithPath: "/private/tmp/fusion-command-session-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        commands = try NativeAgentCommandHost(rootURL: root, grantID: host.grantID)
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: history?.profile ?? LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: host.rootIdentity,
            displayName: host.displayName, persistence: .sessionOnly)
        let probe = releaseProbe
        store.acquireCommandLease = { _ in NativeAgentEditorMutationLease { probe.count += 1 } }
        await store.replaceHost(host, selection: selection, commands: commands)
        store.requireApprovalForSession()
        var selectedBinding = try XCTUnwrap(store.binding(selection: selection, isCurrent: { true }))
        if let history {
            selectedBinding = selectedBinding.withChatHistoryBridge(NativeChatToolHistoryCapture.bridge(
                library: history.library, owner: history.owner, tracksPublication: true))
        }
        binding = selectedBinding
        let descriptor = Darwin.open(root.appendingPathComponent("account.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw NativeSubscriptionToolError.invalidPhase }
        let lease: NativeSubscriptionCommandOwnership.AccountLease = provider == .codex
            ? .codex(NativeCodexStateLease(descriptor)) : .claude(NativeClaudeStateLease(descriptor))
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw NativeSubscriptionToolError.invalidPhase }
        ownership = try .init(lease: lease, publicationFence: binding.publicationFence)
        scope = provider == .codex ? .codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn"))
            : .claude(session: UUID())
        let receipts = receipts
        session = try .init(binding: .init(requestID: history?.owner.requestID ?? UUID().uuidString, subscriptionConnectionID: UUID().uuidString,
            workspace: binding, isCurrent: { true }), scope: scope,
            capability: .init(provider: provider, verifiedVersion: provider == .codex ? NativeCodexProtocol.supportedVersion : "2.1.133", transfer: .init(frameBytes: 4_194_304,
                replyBytesPerTurn: 16_777_216, maximumProjectedTextUTF16Units: 2_097_152), workspaceCapability: .reviewedCommands),
            publisher: .init(prepare: { try .encode(identity: $0, projection: $1) }, publish: { reply, admission in
                try admission.perform { receipts.append(reply.bytes) }
            }, cancelAndDrain: { true }), deadline: .init(remaining: .seconds(30)), commandOwnership: ownership)
    }

    func call(_ index: Int64, command: String = "printf native-output > result.txt; cat result.txt") throws -> NativeSubscriptionVendorCall {
        .init(identity: .init(scope: scope, rpc: .integer(index), call: try .init("call-\(index)"), message: try scope.claudeMessage(index), outerControl: try scope.claudeControl(index)),
            nativeToolName: "runCommand", argumentsJSON: try JSONEncoder().encode(NativeWorkspaceToolArguments(path: ".", command: command)))
    }

    func review(approved: Bool) async throws {
        for _ in 0..<300 {
            if let pending = store.pendingCommandReview { store.resolveReview(id: pending.id, approved: approved); return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Command review did not arrive")
        throw NativeSubscriptionToolError.invalidPhase
    }
    func remove() { session.cancelAdmission(); store.disconnect(); try? FileManager.default.removeItem(at: root) }
}
private extension NativeSubscriptionVendorScope {
    func claudeMessage(_ index: Int64) throws -> NativeSubscriptionOpaqueID? {
        if case .claude = self { return try .init("message-\(index)") }; return nil
    }
    func claudeControl(_ index: Int64) throws -> NativeSubscriptionOpaqueID? {
        if case .claude = self { return try .init("outer-\(index)") }; return nil
    }
}
@MainActor private final class ReleaseProbe { var count = 0 }
private final class CommandReceipts: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var values: [String] { lock.withLock { storage } }
    func append(_ data: Data) { lock.withLock { storage.append(String(decoding: data, as: UTF8.self)) } }
}
#endif
