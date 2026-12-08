import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

#if DEBUG
@MainActor
final class WorkspaceAgentFullAccessTests: XCTestCase {
    func testChatModesKeepExistingReadOnlyAndEditOnlyGrantCapabilities() async throws {
        for editing in [false, true] {
            let h = try await FullAccessFixture(editing: editing, mode: .askForApproval)
            defer { h.remove() }
            h.store.selectChatApprovalMode(.approveForMe)
            XCTAssertEqual(h.store.allowsEditing, editing)
            XCTAssertFalse(h.store.allowsCommands)
            XCTAssertTrue(h.binding.publicationFence.authorize(grantID: h.host.grantID))
            XCTAssertEqual(h.binding.configuration.tools.contains("createFile"), editing)
            XCTAssertFalse(h.binding.configuration.tools.contains("runCommand"))
        }
    }

    func testChatModeChangeCancelsPendingReviewAndKeepsTheGrant() async throws {
        let h = try await FullAccessFixture(editing: true, mode: .askForApproval)
        defer { h.remove() }
        h.store.selectChatApprovalMode(.askForApproval)
        h.store.requireApprovalForSession()
        h.binding = try XCTUnwrap(h.store.binding(selection: h.selection, isCurrent: { true }))
        let task = Task {
            await h.binding.handler(h.call("createFile", .init(path: ".env", text: "synthetic")), .unmanaged)
        }
        defer { task.cancel(); h.store.resolveReview(approved: false) }
        let review = try await h.waitForMutationReview()
        XCTAssertEqual(review.path, ".env")
        h.store.selectChatApprovalMode(.approveForMe)
        let cancelled = await task.value
        XCTAssertFalse(cancelled.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent(".env").path))
        XCTAssertTrue(h.binding.publicationFence.authorize(grantID: h.host.grantID))
        let next = try await h.perform("createFile", .init(path: "fresh.txt", text: "new policy"))
        XCTAssertTrue(next.success, next.output)
        XCTAssertEqual(try String(contentsOf: h.root.appendingPathComponent("fresh.txt"), encoding: .utf8), "new policy")
    }

    func testExplicitAskModeReviewsAnOrdinaryProjectEditBeforeApplying() async throws {
        let h = try await FullAccessFixture(editing: true, mode: .askForApproval)
        defer { h.remove() }
        h.store.selectChatApprovalMode(.askForApproval)
        let target = h.root.appendingPathComponent("ordinary.txt")
        let result = try await h.perform("createFile", .init(path: "ordinary.txt", text: "granted"),
            beforeApproval: { XCTAssertFalse(FileManager.default.fileExists(atPath: target.path)) })
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "granted")
    }

    func testChangingChatModeDuringCommandHandoffPreventsAnOldReviewFromLaunching() async throws {
        let h = try await FullAccessFixture(editing: true, commands: true, mode: .askForApproval)
        defer { h.remove() }
        h.store.requireApprovalForSession()
        h.binding = try XCTUnwrap(h.store.binding(selection: h.selection, isCurrent: { true }))
        let gate = FullAccessApprovalGate()
        let task = Task {
            await h.binding.handler(h.call("runCommand", .init(path: ".", command: "printf unexpected > .late.txt")),
                .init(beginApproval: {}, endApproval: {}, beginExecution: { await gate.enter() }))
        }
        defer { task.cancel(); h.store.resolveReview(approved: false); Task { await gate.release() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while h.store.pendingCommandReview == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let review = try XCTUnwrap(h.store.pendingCommandReview)
        h.store.resolveReview(id: review.id, approved: true)
        while !(await gate.hasEntered), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard await gate.hasEntered else { throw NativeRuntimeError.timedOut }
        h.store.selectChatApprovalMode(.approveForMe)
        await gate.release()
        let result = await task.value
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent(".late.txt").path))
        XCTAssertTrue(h.binding.publicationFence.authorize(grantID: h.host.grantID))
    }

    func testFullAccessReviewsFileContentAndAutoAppliesFolderCreationAndMoves() async throws {
        let h = try await FullAccessFixture(editing: true, mode: .fullAccess)
        defer { h.remove() }
        let phases = FullAccessPhaseProbe(store: h.store)
        let context = phases.context()

        let create = try await h.perform("createFile", .init(path: "created.txt", text: "created bytes"),
            context: context)
        XCTAssertTrue(create.success, create.output)
        XCTAssertEqual(try String(contentsOf: h.root.appendingPathComponent("created.txt"), encoding: .utf8), "created bytes")

        let replace = try await h.perform("replaceFile", .init(path: "value.txt", text: "replacement bytes", expectedHash: digest("original bytes")),
            context: context)
        XCTAssertTrue(replace.success, replace.output)
        XCTAssertEqual(try String(contentsOf: h.root.appendingPathComponent("value.txt"), encoding: .utf8), "replacement bytes")

        let directory = try await h.perform("createDirectory", .init(path: "Sources"), context: context)
        XCTAssertTrue(directory.success, directory.output)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("Sources").path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)

        let move = try await h.perform("movePath", .init(path: "created.txt", destination: "Sources/moved.txt"), context: context)
        XCTAssertTrue(move.success, move.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("created.txt").path))
        XCTAssertEqual(try String(contentsOf: h.root.appendingPathComponent("Sources/moved.txt"), encoding: .utf8), "created bytes")

        XCTAssertNil(h.store.pendingReview)
        XCTAssertNil(h.store.pendingCommandReview)
        XCTAssertEqual(phases.approvals, 4)
        XCTAssertEqual(phases.approvalCompletions, 4)
        XCTAssertEqual(h.releases, 4)
    }

    func testFullAccessDoesNotWidenAReadOnlyGrant() async throws {
        let h = try await FullAccessFixture(editing: false, mode: .fullAccess)
        defer { h.remove() }

        XCTAssertEqual(h.binding.configuration.tools, NativeAgentWorkspaceHost.advertisedToolNames)
        XCTAssertFalse(h.binding.configuration.tools.contains("createFile"))
        XCTAssertFalse(h.binding.configuration.tools.contains("runCommand"))
        XCTAssertFalse(h.store.allowsEditing)
        XCTAssertFalse(h.store.allowsCommands)

        let result = try await h.perform("createFile", .init(path: "denied.txt", text: "must not write"))
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("denied.txt").path))
        XCTAssertEqual(h.releases, 0)
        XCTAssertNil(h.store.pendingReview)
    }

    func testApproveForMeAppliesProjectFileContentWithoutPrompt() async throws {
        let h = try await FullAccessFixture(editing: true, mode: .approveForMe)
        defer { h.remove() }

        let create = try await h.perform("createFile", .init(path: "approved.txt", text: "saved"))
        XCTAssertTrue(create.success, create.output)
        let replace = try await h.perform("replaceFile", .init(path: "value.txt", text: "new contents",
            expectedHash: digest("original bytes")))
        XCTAssertTrue(replace.success, replace.output)
        XCTAssertEqual(try String(contentsOf: h.root.appendingPathComponent("approved.txt"), encoding: .utf8), "saved")
        XCTAssertEqual(try String(contentsOf: h.root.appendingPathComponent("value.txt"), encoding: .utf8), "new contents")
        XCTAssertNil(h.store.pendingReview)
        XCTAssertEqual(h.releases, 2)
    }

    func testApproveForMeAppliesAllHunksWithoutPresentingAChoice() async throws {
        let h = try await FullAccessFixture(editing: true, mode: .approveForMe)
        defer { h.remove() }
        let middle = (1...20).map { "unchanged line \($0)" }.joined(separator: "\n")
        let original = "original header\n" + middle + "\noriginal footer\n"
        let updated = "updated header\n" + middle + "\nupdated footer\n"
        let plan = try NativeAgentMutationHunkPlan(originalText: original, proposedText: updated)
        XCTAssertEqual(plan.hunks.count, 2)
        let target = h.root.appendingPathComponent("multi-hunk.txt")
        try Data(original.utf8).write(to: target)

        let result = try await h.perform("replaceFile", .init(path: "multi-hunk.txt", text: updated,
            expectedHash: digest(original)))
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), updated)
        XCTAssertNil(h.store.pendingHunkPlan)
        XCTAssertEqual(h.releases, 1)
    }

    func testApproveForMeStillReviewsSensitiveOutsideFileContent() async throws {
        let h = try await FullAccessFixture(editing: true, mode: .approveForMe)
        defer { h.remove() }
        let outside = h.root.deletingLastPathComponent().appendingPathComponent(h.root.lastPathComponent + "-outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        defer { try? FileManager.default.trashItem(at: outside, resultingItemURL: nil) }
        var choices = 0
        h.store.outsideEditChoiceOverride = { folder, done in
            XCTAssertEqual(folder.path, outside.path)
            choices += 1
            done(nil)
        }

        for name in [".env", "API-TOKEN.txt", "private.PEM", "password.json", "apiKey.json", "secretStore.json"] {
            let target = outside.appendingPathComponent(name)
            let result = await h.binding.handler(h.call("createFile", .init(path: target.path, text: "fixture only")), .unmanaged)
            XCTAssertFalse(result.success)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        }
        XCTAssertEqual(choices, 6)
        XCTAssertEqual(h.releases, 0)
    }

    func testReviewModeStillWaitsForADeclineAndDoesNotWrite() async throws {
        let h = try await FullAccessFixture(editing: true, mode: .reviewChanges, forceReview: true)
        defer { h.remove() }
        let call = h.call("createFile", .init(path: "declined.txt", text: "must not write"))
        let task = Task { await h.binding.handler(call, .unmanaged) }
        defer { task.cancel(); h.store.resolveReview(approved: false) }

        let review = try await h.waitForMutationReview()
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("declined.txt").path))
        h.store.resolveReview(id: review.id, approved: false)

        let result = await task.value
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("declined.txt").path))
        XCTAssertEqual(h.releases, 0)
        XCTAssertNil(h.store.pendingReview)
    }

    func testUpgradeDeclinesPendingReviewRevokesOldBindingAndNewBindingUsesFullAccess() async throws {
        let h = try await FullAccessFixture(editing: true, mode: .reviewChanges, forceReview: true)
        defer { h.remove() }
        let oldBinding = h.binding
        let task = Task { await oldBinding.handler(h.call("createFile", .init(path: "old.txt", text: "stale")), .unmanaged) }
        defer { task.cancel(); h.store.resolveReview(approved: false) }

        _ = try await h.waitForMutationReview()
        h.store.selectChatApprovalMode(.fullAccess)
        XCTAssertFalse(oldBinding.publicationFence.authorize(grantID: h.host.grantID))
        XCTAssertNil(h.store.pendingReview)

        let stale = await task.value
        XCTAssertFalse(stale.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("old.txt").path))

        h.binding = try XCTUnwrap(h.store.binding(selection: h.selection, isCurrent: { true }))
        let fresh = try await h.perform("createFile", .init(path: "fresh.txt", text: "current"))
        XCTAssertTrue(fresh.success, fresh.output)
        XCTAssertEqual(try String(contentsOf: h.root.appendingPathComponent("fresh.txt"), encoding: .utf8), "current")
    }

    func testDowngradeRevokesFullBindingAndFreshBindingRequiresReview() async throws {
        let h = try await FullAccessFixture(editing: true, mode: .fullAccess)
        defer { h.remove() }
        let oldBinding = h.binding

        h.store.selectChatApprovalMode(.reviewChanges)
        XCTAssertFalse(oldBinding.publicationFence.authorize(grantID: h.host.grantID))
        let stale = await oldBinding.handler(h.call("createFile", .init(path: "old-full.txt", text: "stale")), .unmanaged)
        XCTAssertFalse(stale.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("old-full.txt").path))

        h.store.requireApprovalForSession()
        h.binding = try XCTUnwrap(h.store.binding(selection: h.selection, isCurrent: { true }))
        let task = Task { await h.binding.handler(h.call("createFile", .init(path: "reviewed.txt", text: "review me")), .unmanaged) }
        defer { task.cancel(); h.store.resolveReview(approved: false) }
        let review = try await h.waitForMutationReview()
        h.store.resolveReview(id: review.id, approved: false)
        let declined = await task.value
        XCTAssertFalse(declined.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("reviewed.txt").path))
    }

    func testModeChangeWhileApprovalHookIsSuspendedCannotAutoAcceptCapturedWork() async throws {
        let h = try await FullAccessFixture(editing: true, mode: .reviewChanges)
        defer { h.remove() }
        let gate = FullAccessApprovalGate()
        let task = Task {
            await h.binding.handler(h.call("createFile", .init(path: "captured.txt", text: "must not write")),
                .init(beginApproval: { await gate.enter() }, endApproval: {}))
        }
        defer { task.cancel(); h.store.resolveReview(approved: false); Task { await gate.release() } }

        let gateDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await gate.hasEntered), ContinuousClock.now < gateDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard await gate.hasEntered else {
            task.cancel()
            await gate.release()
            throw NativeRuntimeError.timedOut
        }
        h.settings.setMode(.fullAccess)
        await gate.release()
        let result = await task.value

        XCTAssertFalse(result.success)
        XCTAssertNil(h.store.pendingReview)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("captured.txt").path))
        XCTAssertEqual(h.releases, 0)
    }

    func testPerChatDowngradeSynchronouslyRevokesPendingWorkspaceAuthority() async throws {
        let fixture = try await FullAccessFixture(editing: true, mode: .reviewChanges)
        defer { fixture.remove() }
        fixture.store.selectChatApprovalMode(.fullAccess)
        let old = try XCTUnwrap(fixture.store.binding(selection: fixture.selection, isCurrent: { true }))
        let gate = FullAccessApprovalGate()
        let target = fixture.root.appendingPathComponent("pending-note.txt")
        let operation = Task {
            await old.handler(fixture.call("createFile", .init(path: "pending-note.txt", text: "fixture")),
                .init(beginApproval: { await gate.enter() }, endApproval: {}))
        }
        defer { operation.cancel(); Task { await gate.release() } }

        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await gate.hasEntered), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard await gate.hasEntered else { throw NativeRuntimeError.timedOut }

        fixture.store.selectChatApprovalMode(.askForApproval)
        XCTAssertFalse(old.publicationFence.authorize(grantID: fixture.host.grantID))
        XCTAssertThrowsError(try old.publicationFence.performAuthorized(grantID: fixture.host.grantID) {
            XCTFail("Revoked permission must not reach an effect")
        })
        await gate.release()
        let result = await operation.value
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(fixture.releases, 0)
        let current = try XCTUnwrap(fixture.store.binding(selection: fixture.selection, isCurrent: { true }))
        XCTAssertNotEqual(current.configuration.allowsOutsidePaths, true)
        XCTAssertTrue(current.publicationFence.authorize(grantID: fixture.host.grantID))
    }

    func testDisconnectSynchronouslyPreventsWritesFromRetainedFullAccessBinding() async throws {
        let h = try await FullAccessFixture(editing: true, mode: .fullAccess)
        defer { h.remove() }
        let retained = h.binding

        h.store.disconnect()
        XCTAssertFalse(retained.publicationFence.authorize(grantID: h.host.grantID))
        let result = await retained.handler(h.call("createFile", .init(path: "after-disconnect.txt", text: "denied")), .unmanaged)

        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("after-disconnect.txt").path))
        XCTAssertEqual(h.releases, 0)
    }

    func testFullAccessCommandThroughSubscriptionSessionCompletesAllNativePhasesWithoutReview() async throws {
        let h = try await FullAccessFixture(editing: true, commands: true, mode: .fullAccess)
        defer { h.remove() }
        let accountDescriptor = Darwin.open(h.root.appendingPathComponent("account.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(accountDescriptor, 0)
        guard accountDescriptor >= 0 else { throw NativeSubscriptionToolError.invalidPhase }
        let accountLease = NativeCodexStateLease(accountDescriptor)
        guard flock(accountDescriptor, LOCK_EX | LOCK_NB) == 0 else { throw NativeSubscriptionToolError.invalidPhase }
        let ownership = try NativeSubscriptionCommandOwnership(lease: accountLease, publicationFence: h.binding.publicationFence)
        let scope = NativeSubscriptionVendorScope.codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn"))
        let receipts = FullAccessReceipts()
        let session = try NativeSubscriptionToolSession(binding: .init(requestID: UUID().uuidString,
            subscriptionConnectionID: UUID().uuidString, workspace: h.binding, isCurrent: { true }), scope: scope,
            capability: .init(provider: .codex, verifiedVersion: NativeCodexProtocol.supportedVersion, transfer: .init(frameBytes: 4_194_304,
                replyBytesPerTurn: 16_777_216, maximumProjectedTextUTF16Units: 2_097_152), workspaceCapability: .reviewedCommands),
            publisher: .init(prepare: { try .encode(identity: $0, projection: $1) }, publish: { reply, admission in
                try admission.perform { receipts.append(reply.bytes) }
            }, cancelAndDrain: { true }), deadline: .init(remaining: .seconds(10)), commandOwnership: ownership)
        let vendor = NativeSubscriptionVendorCall(identity: .init(scope: scope, rpc: .integer(1), call: try .init("full-command"),
            message: nil, outerControl: nil), nativeToolName: "runCommand",
            argumentsJSON: try JSONEncoder().encode(NativeWorkspaceToolArguments(path: ".", command: "printf full-access > command.txt; cat command.txt")))
        let completion = FullAccessSessionCompletion()
        let task = Task {
            do { try await session.submit(vendor); completion.result = .success(()) }
            catch { completion.result = .failure(error) }
        }
        defer { task.cancel(); session.cancelAdmission(); h.store.resolveReview(approved: false) }

        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while completion.result == nil, h.store.pendingCommandReview == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        if let review = h.store.pendingCommandReview {
            XCTFail("Full Access published a command review")
            h.store.resolveReview(id: review.id, approved: false)
        }
        if completion.result == nil {
            task.cancel(); session.cancelAdmission()
            XCTFail("Full Access command did not settle within the bounded wait")
        }
        await task.value
        switch completion.result {
        case .success?: break
        case .failure(let error)?: XCTFail("Full Access command session failed: \(error)")
        case nil: break
        }

        XCTAssertNil(h.store.pendingCommandReview)
        XCTAssertEqual(try String(contentsOf: h.root.appendingPathComponent("command.txt"), encoding: .utf8), "full-access")
        XCTAssertEqual(receipts.count, 1)
        XCTAssertEqual(h.releases, 1)
        XCTAssertFalse(h.store.isApplying)
        ownership.vendorDrained(true)
        try await session.finishVendorTurn()
        XCTAssertTrue(ownership.settled)
    }
}

@MainActor
private final class FullAccessFixture {
    let root: URL
    let host: NativeAgentWorkspaceHost
    let commandHost: NativeAgentCommandHost?
    let selection: ProjectSelectionContext
    let settings: NativeAgentApprovalSettings
    let store: NativeAgentWorkspaceAccessStore
    var binding: NativeWorkspaceRunBinding
    private let releaseProbe = FullAccessReleaseProbe()
    var releases: Int { releaseProbe.count }

    init(editing: Bool, commands: Bool = false, mode: NativeAgentApprovalMode, forceReview: Bool = false) async throws {
        root = URL(fileURLWithPath: "/private/tmp/FusionFullAccess-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("original bytes".utf8).write(to: root.appendingPathComponent("value.txt"))
        host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: editing)
        commandHost = commands ? try NativeAgentCommandHost(rootURL: root, grantID: host.grantID) : nil
        selection = .init(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(), grantID: ProjectGrantID(),
            grantRevision: 1, rootIdentity: host.rootIdentity, displayName: host.displayName, persistence: .sessionOnly)
        settings = NativeAgentApprovalSettings()
        settings.setMode(mode)
        store = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
        if mode == .fullAccess { store.selectChatApprovalMode(.fullAccess) }
        let probe = releaseProbe
        store.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease { probe.count += 1 } }
        store.acquireCommandLease = { _ in NativeAgentEditorMutationLease { probe.count += 1 } }
        await store.replaceHost(host, selection: selection, commands: commandHost)
        if forceReview { store.requireApprovalForSession() }
        binding = try XCTUnwrap(store.binding(selection: selection, isCurrent: { true }))
    }

    func call(_ tool: String, _ arguments: NativeWorkspaceToolArguments) -> NativeWorkspaceToolCall {
        .init(callID: UUID().uuidString.lowercased(), grantID: host.grantID, toolName: tool, arguments: arguments)
    }

    func perform(_ tool: String, _ arguments: NativeWorkspaceToolArguments,
                 context: NativeWorkspaceToolExecutionContext = .unmanaged,
                 beforeApproval: (() throws -> Void)? = nil) async throws -> NativeWorkspaceToolResult {
        let completion = FullAccessMutationCompletion()
        let task = Task { completion.result = await binding.handler(call(tool, arguments), context) }
        defer { task.cancel(); store.resolveReview(approved: false) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while completion.result == nil, store.pendingReview == nil, store.pendingCommandReview == nil,
              ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        if let review = store.pendingReview {
            if let beforeApproval {
                try beforeApproval()
                store.resolveReview(id: review.id, approved: true)
            } else {
                XCTFail("Unexpected mutation review for \(tool)")
                store.resolveReview(id: review.id, approved: false)
            }
        } else if beforeApproval != nil {
            XCTFail("A file content mutation completed without review")
        }
        if let review = store.pendingCommandReview {
            XCTFail("Full Access unexpectedly published command review for \(tool)")
            store.resolveReview(id: review.id, approved: false)
        }
        while completion.result == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        if completion.result == nil {
            task.cancel(); store.disconnect()
            _ = await task.value
            throw NativeRuntimeError.timedOut
        }
        await task.value
        return try XCTUnwrap(completion.result)
    }

    func waitForMutationReview() async throws -> NativeAgentMutationReview {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while store.pendingReview == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        return try XCTUnwrap(store.pendingReview)
    }

    func remove() {
        store.disconnect()
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor private final class FullAccessReleaseProbe { var count = 0 }
@MainActor private final class FullAccessMutationCompletion { var result: NativeWorkspaceToolResult? }
@MainActor private final class FullAccessSessionCompletion { var result: Result<Void, Error>? }

@MainActor
private final class FullAccessPhaseProbe {
    private weak var store: NativeAgentWorkspaceAccessStore?
    private(set) var approvals = 0
    private(set) var approvalCompletions = 0

    init(store: NativeAgentWorkspaceAccessStore) { self.store = store }

    func context() -> NativeWorkspaceToolExecutionContext {
        .init(beginApproval: {
            await MainActor.run {
                self.approvals += 1
                XCTAssertNil(self.store?.pendingReview)
                XCTAssertNil(self.store?.pendingCommandReview)
            }
        }, endApproval: {
            await MainActor.run {
                self.approvalCompletions += 1
                XCTAssertNil(self.store?.pendingReview)
                XCTAssertNil(self.store?.pendingCommandReview)
            }
        })
    }
}

private actor FullAccessApprovalGate {
    private var entered = false
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    var hasEntered: Bool { entered }

    func enter() async {
        entered = true
        if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
    }

    func release() {
        released = true
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters.removeAll()
    }
}

private final class FullAccessReceipts: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Data] = []
    var count: Int { lock.withLock { values.count } }
    func append(_ value: Data) { lock.withLock { values.append(value) } }
}

private func digest(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}
#endif
