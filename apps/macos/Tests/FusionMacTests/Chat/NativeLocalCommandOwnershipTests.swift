import Foundation
import FusionCore
import XCTest
@testable import FusionMac

#if DEBUG
@MainActor
final class NativeLocalCommandOwnershipTests: XCTestCase {
    func testPendingNativeHandleSelfRetainsUntilExactConfirmation() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let control = NativeAgentCommandSettlementTestControl()
        await fixture.commands.setSettlementTestControl(control)
        var ownership: NativeLocalCommandOwnership? = .init(
            publicationFence: fixture.binding.publicationFence
        )
        let weakOwnership = WeakOwnership(try XCTUnwrap(ownership))
        let token = UUID()
        let handle = try await execute(
            fixture,
            ownership: try XCTUnwrap(ownership),
            token: token
        )

        XCTAssertEqual(handle.state, .pending)
        ownership?.closeRegistrationAfterHandlerJoin()
        XCTAssertEqual(ownership?.state, .pending)
        ownership = nil
        XCTAssertNotNil(weakOwnership.value)
        XCTAssertTrue(fixture.store.isApplying)
        XCTAssertEqual(fixture.releases, 0)

        control.releaseNativeSettlement()
        let confirmed = await handle.waitForSettlement()
        XCTAssertTrue(confirmed)
        try await waitUntil { weakOwnership.value == nil }
        XCTAssertFalse(fixture.store.isApplying)
        XCTAssertEqual(fixture.releases, 1)
    }

    func testCancellationBeforeLateRegistrationCancelsExactHandle() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let control = NativeAgentCommandSettlementTestControl()
        await fixture.commands.setSettlementTestControl(control)
        let ownership = NativeLocalCommandOwnership(
            publicationFence: fixture.binding.publicationFence
        )
        let token = UUID()
        let handle = try await execute(
            fixture,
            ownership: ownership,
            token: token,
            beforeRegistration: {
                XCTAssertFalse(control.cancellationRequested)
                ownership.cancelNative()
                XCTAssertFalse(control.cancellationRequested)
            }
        )

        XCTAssertTrue(control.cancellationRequested)
        XCTAssertEqual(handle.state, .pending)
        ownership.closeRegistrationAfterHandlerJoin()
        XCTAssertEqual(ownership.state, .pending)
        control.releaseNativeSettlement()
        let confirmed = await handle.waitForSettlement()
        XCTAssertTrue(confirmed)
        try await waitUntil { ownership.state == .settled }
    }

    func testMismatchedArgumentsAreRetainedUnknownAndNeverCancelled() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let control = NativeAgentCommandSettlementTestControl()
        await fixture.commands.setSettlementTestControl(control)
        let ownership = NativeLocalCommandOwnership(
            publicationFence: fixture.binding.publicationFence
        )
        let token = UUID()
        let expected = fixture.call(command: "printf expected > changed.txt")
        let actual = fixture.call(
            command: "printf actual > changed.txt",
            callID: expected.callID
        )
        var handle: NativeAgentCommandAccessSettlement? = try await execute(
            fixture,
            ownership: ownership,
            token: token,
            expected: expected,
            actual: actual
        )
        weak var weakHandle = handle

        ownership.cancelNative()
        XCTAssertFalse(control.cancellationRequested)
        ownership.closeRegistrationAfterHandlerJoin()
        XCTAssertEqual(ownership.state, .ownershipUnknown)
        control.releaseNativeSettlement()
        let confirmed = await handle?.waitForSettlement()
        XCTAssertEqual(confirmed, true)
        handle = nil
        XCTAssertNotNil(weakHandle, "The mismatched native handle must stay retained")
        XCTAssertEqual(ownership.state, .ownershipUnknown)
    }

    func testSameGrantForeignFenceCannotSettleOrReceiveCancellation() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let control = NativeAgentCommandSettlementTestControl()
        await fixture.commands.setSettlementTestControl(control)
        let foreignFence = try NativeWorkspacePublicationFence(
            grantID: fixture.binding.publicationFence.grantID
        )
        let ownership = NativeLocalCommandOwnership(publicationFence: foreignFence)
        let handle = try await execute(
            fixture,
            ownership: ownership,
            token: UUID()
        )

        XCTAssertFalse(handle.publicationFence === foreignFence)
        ownership.cancelNative()
        XCTAssertFalse(control.cancellationRequested)
        ownership.closeRegistrationAfterHandlerJoin()
        XCTAssertEqual(ownership.state, .ownershipUnknown)
        control.releaseNativeSettlement()
        let confirmed = await handle.waitForSettlement()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(ownership.state, .ownershipUnknown)
    }

    func testMissingAndDuplicateSettlementProofAreStickyUnknown() async throws {
        let missingFixture = try await Fixture()
        defer { missingFixture.cleanUp() }
        let missing = NativeLocalCommandOwnership(
            publicationFence: missingFixture.binding.publicationFence
        )
        _ = try await execute(
            missingFixture,
            ownership: missing,
            token: UUID(),
            register: false
        )
        missing.closeRegistrationAfterHandlerJoin()
        XCTAssertEqual(missing.state, .ownershipUnknown)

        let duplicateFixture = try await Fixture()
        defer { duplicateFixture.cleanUp() }
        let duplicate = NativeLocalCommandOwnership(
            publicationFence: duplicateFixture.binding.publicationFence
        )
        _ = try await execute(
            duplicateFixture,
            ownership: duplicate,
            token: UUID(),
            registerTwice: true
        )
        duplicate.closeRegistrationAfterHandlerJoin()
        XCTAssertEqual(duplicate.state, .ownershipUnknown)
    }

    func testExecutionAdmissionAfterHandlerJoinIsStickyUnknown() throws {
        let grantID = UUID().uuidString.lowercased()
        let fence = try NativeWorkspacePublicationFence(grantID: grantID)
        let ownership = NativeLocalCommandOwnership(publicationFence: fence)
        let token = UUID()
        let call = NativeWorkspaceToolCall(
            callID: UUID().uuidString.lowercased(),
            grantID: grantID,
            toolName: "runCommand",
            arguments: .init(path: ".", command: "printf too-late")
        )
        try ownership.beginCall(call, token: token)
        ownership.handlerJoined(token: token)
        XCTAssertThrowsError(try ownership.beganExecution(token: token)) {
            XCTAssertEqual($0 as? NativeRuntimeError, .unsafeCapabilities)
        }
        ownership.closeRegistrationAfterHandlerJoin()
        XCTAssertEqual(ownership.state, .ownershipUnknown)
    }

    func testLostNativeSettlementIsStickyUnknown() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanUp() }
        let control = NativeAgentCommandSettlementTestControl()
        await fixture.commands.setSettlementTestControl(control)
        let ownership = NativeLocalCommandOwnership(
            publicationFence: fixture.binding.publicationFence
        )
        let handle = try await execute(
            fixture,
            ownership: ownership,
            token: UUID()
        )
        ownership.closeRegistrationAfterHandlerJoin()
        control.releaseNativeSettlement(simulateLostOwnership: true)
        let confirmed = await handle.waitForSettlement()
        XCTAssertFalse(confirmed)
        XCTAssertEqual(handle.state, .lost)
        XCTAssertEqual(ownership.state, .ownershipUnknown)
        control.releaseNativeSettlement()
        XCTAssertEqual(ownership.state, .ownershipUnknown)
    }

    func testExternalDockerClientSettlementAllowsContinuationOnlyAfterNativeConfirmation() async throws {
        let grantID = UUID().uuidString.lowercased()
        let fence = try NativeWorkspacePublicationFence(grantID: grantID)
        let ownership = NativeLocalCommandOwnership(publicationFence: fence)
        let call = NativeWorkspaceToolCall(
            callID: UUID().uuidString.lowercased(),
            grantID: grantID,
            toolName: "runCommand",
            arguments: .init(path: ".", command: "docker build -t fixture/calculator .")
        )
        let token = UUID()
        try ownership.beginCall(call, token: token)
        try ownership.beganExecution(token: token)
        let client = NativeAgentDockerActionCancellation()
        let handle = NativeAgentCommandAccessSettlement(
            call: call,
            publicationFence: fence,
            process: .init(operation: client)
        )
        ownership.register(handle, token: token)
        ownership.handlerJoined(token: token)
        ownership.closeRegistrationAfterHandlerJoin()

        XCTAssertEqual(handle.state, .pending)
        XCTAssertEqual(ownership.state, .pending)
        client.markSettled(true)
        let confirmed = await handle.waitForSettlement()
        XCTAssertTrue(confirmed)
        try await waitUntil { ownership.state == .settled }
    }

    private func execute(
        _ fixture: Fixture,
        ownership: NativeLocalCommandOwnership,
        token: UUID,
        expected: NativeWorkspaceToolCall? = nil,
        actual: NativeWorkspaceToolCall? = nil,
        register: Bool = true,
        registerTwice: Bool = false,
        beforeRegistration: @escaping @Sendable () -> Void = {}
    ) async throws -> NativeAgentCommandAccessSettlement {
        let actual = actual ?? fixture.call()
        try ownership.beginCall(expected ?? actual, token: token)
        let recorder = SettlementRecorder()
        let context = NativeWorkspaceToolExecutionContext(
            beginApproval: {},
            endApproval: {},
            beginExecution: { try ownership.beganExecution(token: token) },
            registerCommandSettlement: { value in
                recorder.record(value)
                beforeRegistration()
                if register {
                    ownership.register(value, token: token)
                    if registerTwice { ownership.register(value, token: token) }
                }
            }
        )
        let task = Task { await fixture.binding.handler(actual, context) }
        try await fixture.approve()
        let result = await task.value
        XCTAssertTrue(result.success, result.output)
        ownership.handlerJoined(token: token)
        return try XCTUnwrap(recorder.handle)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(condition(), "Expected exact local command ownership transition")
    }

    @MainActor
    private final class Fixture {
        let root: URL
        let host: NativeAgentWorkspaceHost
        let commands: NativeAgentCommandHost
        let store = NativeAgentWorkspaceAccessStore()
        let binding: NativeWorkspaceRunBinding
        var releases = 0

        init() async throws {
            root = URL(
                fileURLWithPath: "/private/tmp/FusionLocalCommandOwnership-" + UUID().uuidString,
                isDirectory: true
            )
            try FileManager.default.createDirectory(
                at: root,
                withIntermediateDirectories: false
            )
            host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
            commands = try NativeAgentCommandHost(
                rootURL: root,
                grantID: host.grantID
            )
            let selection = ProjectSelectionContext(
                requestID: UUID(),
                windowID: UUID(),
                profileID: LocalProfileID(),
                grantID: ProjectGrantID(),
                grantRevision: 1,
                rootIdentity: host.rootIdentity,
                displayName: host.displayName,
                persistence: .sessionOnly
            )
            await store.replaceHost(host, selection: selection, commands: commands)
            store.requireApprovalForSession()
            binding = try XCTUnwrap(
                store.binding(selection: selection, isCurrent: { true })
            )
            store.acquireCommandLease = { [weak self] _ in
                NativeAgentEditorMutationLease { self?.releases += 1 }
            }
        }

        func call(
            command: String = "printf local-command > changed.txt",
            callID: String = UUID().uuidString.lowercased()
        ) -> NativeWorkspaceToolCall {
            .init(
                callID: callID,
                grantID: host.grantID,
                toolName: "runCommand",
                arguments: .init(path: ".", command: command)
            )
        }

        func approve() async throws {
            for _ in 0..<300 {
                if let review = store.pendingCommandReview {
                    store.resolveReview(id: review.id, approved: true)
                    return
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw NativeAgentCommandFailure.unavailable
        }

        func cleanUp() {
            store.disconnect()
            try? FileManager.default.removeItem(at: root)
        }
    }
}

private final class SettlementRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var value: NativeAgentCommandAccessSettlement?
    var handle: NativeAgentCommandAccessSettlement? { lock.withLock { value } }
    func record(_ handle: NativeAgentCommandAccessSettlement) {
        lock.withLock { value = handle }
    }
}

private final class WeakOwnership: @unchecked Sendable {
    weak var value: NativeLocalCommandOwnership?
    init(_ value: NativeLocalCommandOwnership) { self.value = value }
}
#endif
