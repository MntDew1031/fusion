import Foundation
import XCTest
import FusionCore
@testable import FusionMac

private extension NativeTerminalSession {
    func queueAndHoldRegistryTest(_ bytes: Data, attempt: UUID) throws {
        try write(bytes, identity: identity)
        try holdInput(identity: identity, attemptID: attempt)
    }
}

@MainActor
final class WorkspaceTerminalRegistryTests: XCTestCase {
    private typealias Registry = WorkspaceTerminalRegistry
    private enum TestFailure: Error { case timeout, missingHelper, injectedLaunchFailure }
    private var helper: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/FusionTerminalBootstrap")
    }
    private func directory() throws -> URL {
        let url = URL(fileURLWithPath: "/private/tmp/fusion-terminal-registry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
    private func project(_ directory: URL) throws -> Registry.InitialProject {
        .init(project: try NativeChatProjectReference(key: String(repeating: "a", count: 64), displayName: "Original"),
              grantID: .init(), directory: directory)
    }
    private func until(_ condition: () async throws -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while ProcessInfo.processInfo.systemUptime < deadline {
            if try await condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw TestFailure.timeout
    }
    private func read(_ session: NativeTerminalSession, marker: String) async throws -> Data {
        var bytes = Data()
        try await until {
            if let batch = try await session.peekOutput(identity: session.identity) {
                bytes.append(batch.bytes)
                try await session.acknowledgeOutput(identity: session.identity, sequence: batch.sequence)
            }
            if bytes.count > 256 * 1024 { throw TestFailure.timeout }
            return bytes.range(of: Data(marker.utf8)) != nil
        }
        return bytes
    }
    private func ready(_ registry: Registry, _ binding: Registry.Binding) async throws -> NativeTerminalSession {
        let session = try XCTUnwrap(registry.session(for: binding))
        try await until { await session.snapshot().state == .running }
        try await session.write(Data("PS1='REGISTRY> '; stty -echo; printf '\\nREGISTRY_READY\\n'\n".utf8), identity: session.identity)
        _ = try await read(session, marker: "\r\nREGISTRY_READY\r\n")
        return session
    }
    private func withRegistry(launcher: Registry.Launcher? = nil,
                              _ body: (Registry, URL) async throws -> Void) async throws {
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw TestFailure.missingHelper }
        let root = try directory()
        let registry = Registry(windowID: UUID(), helper: helper, launcher: launcher)
        do {
            try await body(registry, root)
        } catch {
            try? Data().write(to: root.appendingPathComponent("release-job"))
            for binding in registry.capture().bindings {
                _ = try? await registry.stop(binding: binding)
                try? await until { try await registry.status(for: binding).isSettled }
            }
            throw error
        }
        for binding in registry.capture().bindings {
            _ = try await registry.stop(binding: binding)
            try await until { try await registry.status(for: binding).isSettled }
        }
    }
    private func rejects(_ operation: () async throws -> Void,
                         file: StaticString = #filePath, line: UInt = #line) async {
        do { try await operation(); XCTFail("unexpected admission", file: file, line: line) }
        catch is Registry.Failure { }
        catch { XCTFail("unexpected rejection \(error)", file: file, line: line) }
    }

    func testAssociationAndOwnerPersistUntilExplicitSettledRemoval() async throws {
        try await withRegistry { registry, root in
            XCTAssertEqual(registry.occupiedCount, 0) // Construction/restoration launches nothing.
            let association = try self.project(root), pane = UUID()
            let binding = try await registry.launch(paneID: pane, project: association)
            let session = try await self.ready(registry, binding)
            let receipt = registry.capture()
            try await session.write(Data("mkdir child; cd child; export KEPT='café 🌱'; printf 'MOVED=%s\\n' $KEPT\n".utf8), identity: binding.identity)
            _ = try await self.read(session, marker: "MOVED=café 🌱\r\n")
            XCTAssertTrue(registry.matches(receipt))
            XCTAssertEqual(binding.initialProject, association)
            XCTAssertTrue(try registry.session(for: binding) === session)
            await self.rejects { try await registry.removeSettled(binding: binding) }
            _ = try await registry.stop(binding: binding)
            try await self.until { try await registry.status(for: binding).isSettled }
            XCTAssertEqual(registry.occupiedCount, 1)
            XCTAssertTrue(registry.matches(receipt))
            try await registry.removeSettled(binding: binding)
            XCTAssertEqual(registry.occupiedCount, 0)
            XCTAssertFalse(registry.matches(receipt))
        }
    }

    func testPendingLaunchesReserveAllFourSlotsAndFailedSlotsNeedExplicitRemoval() async throws {
        let gate = Gate()
        try await withRegistry(launcher: { helper, root, identity, _ in
            await gate.wait()
            return try await NativeTerminalSession.launch(helper: helper, directory: root, identity: identity)
        }) { registry, root in
            defer { gate.release() }
            let association = try self.project(root)
            var launches: [Task<Registry.Binding, Error>] = []
            for index in 1...4 {
                launches.append(Task { try await registry.launch(paneID: UUID(), project: association) })
                try await self.until { registry.occupiedCount == index }
            }
            let receipt = registry.capture(), first = try XCTUnwrap(receipt.bindings.first)
            await self.rejects { _ = try await registry.launch(paneID: UUID(), project: association) }
            await self.rejects { _ = try await registry.launch(paneID: first.paneID, project: association) }
            await self.rejects { try await registry.removeSettled(binding: first) }
            XCTAssertEqual(registry.occupiedCount, 4)
            // Cancellation races the gate release. Whether launch is rejected
            // before spawn or returns an owned child, settlement retains its slot.
            launches.forEach { $0.cancel() }
            gate.release()
            for launch in launches { _ = try? await launch.value }
            try await self.until {
                for binding in receipt.bindings {
                    if !(try await registry.status(for: binding).isSettled) { return false }
                }
                return true
            }
            XCTAssertTrue(registry.matches(receipt))
            for binding in receipt.bindings { try await registry.removeSettled(binding: binding) }
            XCTAssertEqual(registry.occupiedCount, 0)
        }
    }

    func testCancelledCallerStillAdoptsReturnedRealActorBeforeStop() async throws {
        let gate = Gate()
        try await withRegistry(launcher: { helper, root, identity, _ in
            let session = try await NativeTerminalSession.launch(helper: helper, directory: root, identity: identity)
            await gate.wait() // Real child exists, registry has not yet adopted.
            return session
        }) { registry, root in
            defer { gate.release() }
            let launch = Task { try await registry.launch(paneID: UUID(), project: try self.project(root)) }
            try await self.until { gate.entered }
            let reserved = try XCTUnwrap(registry.capture().bindings.first)
            launch.cancel(); gate.release()
            _ = try? await launch.value
            try await self.until { try await registry.status(for: reserved).session != nil }
            let adopted = try XCTUnwrap(registry.session(for: reserved))
            XCTAssertEqual(adopted.identity, reserved.identity)
            try await self.until { try await registry.status(for: reserved).isSettled }
            XCTAssertEqual(registry.occupiedCount, 1)
            try await registry.removeSettled(binding: reserved)
            XCTAssertEqual(registry.occupiedCount, 0)
        }
    }

    func testExactHoldReleasePreservesQueuedInputAndBlocksLaunchAdmission() async throws {
        try await withRegistry { registry, root in
            let binding = try await registry.launch(paneID: UUID(), project: try self.project(root))
            let session = try await self.ready(registry, binding)
            let receipt = registry.capture(), attempt = UUID()
            try registry.beginHold(receipt: receipt, attemptID: attempt)
            let queued = Data("printf '%s\\n' 'café 🌱' > held-result; printf 'HELD_RELEASED\\n'\n".utf8)
            try await session.queueAndHoldRegistryTest(queued, attempt: attempt)
            let acquired = try await registry.acquireInputHolds(receipt: receipt, attemptID: attempt)
            XCTAssertTrue(acquired)
            let held = await session.snapshot()
            XCTAssertEqual(held.pendingInputBytes, queued.count)
            XCTAssertEqual(held.inputHoldAttemptID, attempt)
            await self.rejects { _ = try await registry.launch(paneID: UUID(), project: try self.project(root)) }
            await self.rejects { try registry.beginHold(receipt: receipt, attemptID: UUID()) }
            await self.rejects { try await registry.releaseInputHolds(receipt: receipt, attemptID: UUID()) }
            XCTAssertTrue(registry.isLaunchAdmissionClosed)
            try await registry.releaseInputHolds(receipt: receipt, attemptID: attempt)
            _ = try await self.read(session, marker: "HELD_RELEASED\r\n")
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("held-result")), Data("café 🌱\n".utf8))
            XCTAssertFalse(registry.isLaunchAdmissionClosed)
        }
    }

    func testLaterForeignHoldFailureRetainsPartialOwnershipUntilRollback() async throws {
        try await withRegistry { registry, root in
            let first = try await registry.launch(paneID: self.pane(1), project: try self.project(root))
            let second = try await registry.launch(paneID: self.pane(2), project: try self.project(root))
            let a = try await self.ready(registry, first), b = try await self.ready(registry, second)
            let receipt = registry.capture(), attempt = UUID(), foreign = UUID()
            try await b.holdInput(identity: b.identity, attemptID: foreign)
            try registry.beginHold(receipt: receipt, attemptID: attempt)
            let acquired = try await registry.acquireInputHolds(receipt: receipt, attemptID: attempt)
            XCTAssertFalse(acquired)
            let firstHeld = await a.snapshot(), secondHeld = await b.snapshot()
            XCTAssertEqual(firstHeld.inputHoldAttemptID, attempt)
            XCTAssertEqual(secondHeld.inputHoldAttemptID, foreign)
            XCTAssertTrue(registry.isLaunchAdmissionClosed)
            await self.rejects { _ = try await registry.commitStopAndDrain(receipt: receipt, attemptID: attempt) }
            try await registry.releaseInputHolds(receipt: receipt, attemptID: attempt)
            let firstReleased = await a.snapshot(), foreignPreserved = await b.snapshot()
            XCTAssertNil(firstReleased.inputHoldAttemptID)
            XCTAssertEqual(foreignPreserved.inputHoldAttemptID, foreign)
            XCTAssertEqual(firstReleased.state, .running)
            XCTAssertEqual(foreignPreserved.state, .running)
            try await b.releaseInputHold(identity: b.identity, attemptID: foreign)
        }
    }

    func testRollbackDuringPendingAdoptionWaitsAndCannotLeakLateHold() async throws {
        let gate = Gate()
        try await withRegistry(launcher: { helper, root, identity, _ in
            let session = try await NativeTerminalSession.launch(helper: helper, directory: root, identity: identity)
            await gate.wait()
            return session
        }) { registry, root in
            defer { gate.release() }
            let launch = Task { try await registry.launch(paneID: UUID(), project: try self.project(root)) }
            try await self.until { gate.entered }
            let receipt = registry.capture(), attempt = UUID()
            try registry.beginHold(receipt: receipt, attemptID: attempt)
            let acquire = Task { try await registry.acquireInputHolds(receipt: receipt, attemptID: attempt) }
            try await self.until { registry.activeHoldPhase == .acquiring }
            var released = false
            let release = Task {
                try await registry.releaseInputHolds(receipt: receipt, attemptID: attempt)
                released = true
            }
            try await self.until { registry.activeHoldPhase == .releasing }
            XCTAssertFalse(released)
            XCTAssertTrue(registry.isLaunchAdmissionClosed)
            await self.rejects { _ = try await registry.acquireInputHolds(receipt: receipt, attemptID: attempt) }
            gate.release()
            let binding = try await launch.value
            _ = try await acquire.value
            try await release.value
            let session = try await self.ready(registry, binding)
            let snapshot = await session.snapshot()
            XCTAssertNil(snapshot.inputHoldAttemptID)
            XCTAssertFalse(snapshot.inputFrozen)
            XCTAssertEqual(snapshot.state, .running)
            XCTAssertFalse(registry.isLaunchAdmissionClosed)
            XCTAssertTrue(registry.matches(receipt))
        }
    }

    func testCommittedDrainStopsEveryOwnerAndRetainsResistantJobForRetry() async throws {
        try await withRegistry { registry, root in
            let first = try await registry.launch(paneID: self.pane(1), project: try self.project(root))
            let second = try await registry.launch(paneID: self.pane(2), project: try self.project(root))
            let a = try await self.ready(registry, first), b = try await self.ready(registry, second)
            let job = try await NativeTerminalJobFixture.compile(in: root)
            let release = root.appendingPathComponent("release-job")
            let command = NativeTerminalJobFixture.shellCommand(
                executable: job, arguments: ["resistant", release.path])
            try await a.write(Data("\(command) &\n".utf8), identity: a.identity)
            _ = try await self.read(a, marker: "SID=\(a.originalPID)\r\n")
            let receipt = registry.capture(), attempt = UUID()
            try registry.beginHold(receipt: receipt, attemptID: attempt)
            let acquired = try await registry.acquireInputHolds(receipt: receipt, attemptID: attempt)
            XCTAssertTrue(acquired)
            let drain = Task { try await registry.commitStopAndDrain(receipt: receipt, attemptID: attempt) }
            // Second exits while first's resistant attached job still blocks
            // settlement, proving the registry does not drain one before Stop two.
            try await self.until { await b.snapshot().state == .exited }
            let firstUnsettled = await a.snapshot()
            XCTAssertNotEqual(firstUnsettled.state, .exited)
            let outcome = try await drain.value
            XCTAssertFalse(outcome.isSettled)
            XCTAssertEqual(outcome.statuses.count, 2)
            XCTAssertEqual(registry.occupiedCount, 2)
            XCTAssertTrue(registry.matches(receipt))
            XCTAssertEqual(registry.activeHoldPhase, .committed)
            await self.rejects { _ = try await registry.acquireInputHolds(receipt: receipt, attemptID: attempt) }
            await self.rejects { try registry.beginHold(receipt: receipt, attemptID: attempt) }
            await self.rejects { try await registry.removeSettled(binding: first) }
            try Data().write(to: release)
            try await self.until { await a.snapshot().state == .exited }
            let retried = try await registry.commitStopAndDrain(receipt: receipt, attemptID: attempt)
            XCTAssertTrue(retried.isSettled)
            for binding in receipt.bindings { try await registry.removeSettled(binding: binding) }
            XCTAssertEqual(registry.occupiedCount, 0)
            XCTAssertTrue(registry.isLaunchAdmissionClosed)
            // Receipt membership is now stale, but its exact own rollback/final
            // release must still clear registry admission without actor thaw.
            try await registry.releaseInputHolds(receipt: receipt, attemptID: attempt)
            XCTAssertFalse(registry.isLaunchAdmissionClosed)
        }
    }

    func testStaleBindingAndReceiptCannotAffectReplacementOrOtherWindow() async throws {
        try await withRegistry { registry, root in
            let pane = UUID(), association = try self.project(root)
            let old = try await registry.launch(paneID: pane, project: association)
            _ = try await self.ready(registry, old)
            let stale = registry.capture()
            _ = try await registry.stop(binding: old)
            try await self.until { try await registry.status(for: old).isSettled }
            try await registry.removeSettled(binding: old)
            let replacement = try await registry.launch(paneID: pane, project: association)
            let session = try await self.ready(registry, replacement)
            XCTAssertNotEqual(old.identity, replacement.identity)
            await self.rejects { _ = try registry.session(for: old) }
            await self.rejects { _ = try await registry.stop(binding: old) }
            await self.rejects { try registry.beginHold(receipt: stale, attemptID: UUID()) }
            let other = Registry(windowID: UUID(), helper: self.helper)
            XCTAssertFalse(other.matches(registry.capture()))
            await self.rejects { _ = try await other.stop(binding: replacement) }
            try await session.write(Data("printf 'REPLACEMENT_LIVE\\n'\n".utf8), identity: replacement.identity)
            _ = try await self.read(session, marker: "REPLACEMENT_LIVE\r\n")
        }
    }

    func testDirectStopSupersedesHoldAndShutdownAdmissionNeverReopens() async throws {
        try await withRegistry { registry, root in
            let binding = try await registry.launch(paneID: UUID(), project: try self.project(root))
            let session = try await self.ready(registry, binding)
            let receipt = registry.capture(), attempt = UUID()
            try registry.beginHold(receipt: receipt, attemptID: attempt)
            _ = try await registry.acquireInputHolds(receipt: receipt, attemptID: attempt)
            registry.closeLaunchAdmission()
            _ = try await registry.stop(binding: binding)
            try await registry.releaseInputHolds(receipt: receipt, attemptID: attempt)
            let snapshot = await session.snapshot()
            XCTAssertTrue(snapshot.inputFrozen)
            XCTAssertNil(snapshot.inputHoldAttemptID)
            XCTAssertTrue(registry.isLaunchAdmissionClosed)
            await self.rejects { _ = try await registry.launch(paneID: UUID(), project: try self.project(root)) }
            try await self.until { try await registry.status(for: binding).isSettled }
            let settled = registry.capture(), next = UUID()
            try registry.beginHold(receipt: settled, attemptID: next)
            let acquired = try await registry.acquireInputHolds(receipt: settled, attemptID: next)
            XCTAssertTrue(acquired) // No actor hold is attempted on an exited owner.
            let drained = try await registry.commitStopAndDrain(receipt: settled, attemptID: next)
            XCTAssertTrue(drained.isSettled)
            try await registry.removeSettled(binding: binding)
            try await registry.releaseInputHolds(receipt: settled, attemptID: next)
            XCTAssertTrue(registry.isLaunchAdmissionClosed)
        }
    }

    func testFailedLaunchRemainsReadableWithoutInventingSessionOrRestart() async throws {
        try await withRegistry(launcher: { _, _, _, _ in throw TestFailure.injectedLaunchFailure }) { registry, root in
            do {
                _ = try await registry.launch(paneID: UUID(), project: try self.project(root))
                XCTFail("fixture launch succeeded")
            } catch TestFailure.injectedLaunchFailure { }
            let binding = try XCTUnwrap(registry.capture().bindings.first)
            let status = try await registry.status(for: binding)
            XCTAssertEqual(status.launchState, .failed)
            XCTAssertNil(status.session)
            XCTAssertNil(try registry.session(for: binding))
            XCTAssertTrue(status.isSettled)
            XCTAssertEqual(registry.occupiedCount, 1)
            try await registry.removeSettled(binding: binding)
            XCTAssertEqual(registry.occupiedCount, 0)
        }
    }

    func testAlreadyFrozenRunningOwnerCanParticipateWithoutBeingThawed() async throws {
        try await withRegistry { registry, root in
            let binding = try await registry.launch(paneID: UUID(), project: try self.project(root))
            let session = try await self.ready(registry, binding)
            try await session.freezeForClose(identity: session.identity)
            let receipt = registry.capture(), attempt = UUID()
            try registry.beginHold(receipt: receipt, attemptID: attempt)
            let acquired = try await registry.acquireInputHolds(receipt: receipt, attemptID: attempt)
            XCTAssertTrue(acquired)
            try await registry.releaseInputHolds(receipt: receipt, attemptID: attempt)
            let snapshot = await session.snapshot()
            XCTAssertEqual(snapshot.state, .running)
            XCTAssertTrue(snapshot.inputFrozen)
            XCTAssertNil(snapshot.inputHoldAttemptID)
        }
    }

    func testUnexpectedFactoryIdentityIsRetainedAndStoppedBeforeRemoval() async throws {
        try await withRegistry(launcher: { helper, root, _, _ in
            try await NativeTerminalSession.launch(helper: helper, directory: root, identity: .init())
        }) { registry, root in
            do {
                _ = try await registry.launch(paneID: UUID(), project: try self.project(root))
                XCTFail("wrong factory identity was admitted")
            } catch Registry.Failure.launchIdentityMismatch { }
            let binding = try XCTUnwrap(registry.capture().bindings.first)
            let status = try await registry.status(for: binding)
            XCTAssertEqual(status.launchState, .identityMismatch)
            XCTAssertNotNil(status.session)
            XCTAssertNotEqual(status.session?.identity, binding.identity)
            await self.rejects { _ = try registry.session(for: binding) }
            try await self.until { try await registry.status(for: binding).isSettled }
            XCTAssertEqual(registry.occupiedCount, 1)
            try await registry.removeSettled(binding: binding)
            XCTAssertEqual(registry.occupiedCount, 0)
        }
    }

    private func pane(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", number))!
    }
    @MainActor private final class Gate {
        var entered = false
        private var released = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            entered = true
            if !released { await withCheckedContinuation { waiters.append($0) } }
        }
        func release() {
            released = true
            let pending = waiters; waiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }
}
