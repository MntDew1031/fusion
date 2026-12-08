import Darwin
import Foundation
import XCTest
@testable import FusionMac

@_silgen_name("mbr_uid_to_uuid")
private func nonMutationUIDToUUID(
    _ uid: uid_t,
    _ bytes: UnsafeMutablePointer<UInt8>
) -> Int32

/// S1c is deliberately headless and non-mutating. These rows exercise its real
/// descriptor/scoping stack against only a mkdtemp-owned tree and compare the
/// complete bounded tree before and after every terminal ordering.
@MainActor
final class ProjectFileWriteOperationNonMutationTests: XCTestCase {
    func testEveryS1cTerminalOrderingLeavesSourceMetadataAndFixtureTreeUnchanged() async throws {
        XCTAssertEqual(NonMutationScenario.allCases.count, 19)
        for scenario in NonMutationScenario.allCases {
            try await exercise(scenario)
        }
    }

    func testNonMutationOracleDetectsSourceAndArtifactMutation() throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let parent = try fixture.makeDirectory("selected")
        let source = parent.appendingPathComponent("source.swift")
        try Data("old source\n".utf8).write(to: source, options: .withoutOverwriting)
        let before = try NonMutationTreeObservation.capture(root: fixture.root)

        let descriptor = source.withUnsafeFileSystemRepresentation {
            $0.map { Darwin.open($0, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        if descriptor >= 0 {
            _ = Data("changed".utf8).withUnsafeBytes {
                Darwin.write(descriptor, $0.baseAddress, $0.count)
            }
            Darwin.close(descriptor)
        }
        let afterSourceMutation = try NonMutationTreeObservation.capture(root: fixture.root)
        XCTAssertNotEqual(before, afterSourceMutation)

        try Data().write(
            to: parent.appendingPathComponent("prepared.stage"),
            options: .withoutOverwriting)
        let afterArtifact = try NonMutationTreeObservation.capture(root: fixture.root)
        XCTAssertNotEqual(afterSourceMutation, afterArtifact)
        XCTAssertFalse(afterSourceMutation.containsForbiddenPersistentArtifact)
        XCTAssertTrue(afterArtifact.containsForbiddenPersistentArtifact)
    }

    func testAbsentACLRowIsCapturedSemantically() throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let parent = try fixture.makeDirectory("selected")
        let source = parent.appendingPathComponent("source.swift")
        try Data("old source\n".utf8).write(to: source, options: .withoutOverwriting)

        let acl = try NonMutationTreeObservation.aclObservation(on: source)
        XCTAssertEqual(acl, .absent)
        XCTAssertEqual(acl.entryCount, 0)
    }

    func testReproducibleNonemptyACLRowIsSemanticallyPreserved() async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        try NonMutationTreeObservation.seedAcceptedMetadata(on: h.sourceURL)
        let installed = try NonMutationTreeObservation.installReproducibleACL(on: h.sourceURL)
        guard case .present(let external, let entries, let globalFlags) = installed else {
            return XCTFail("Reproducible ACL was not semantically present")
        }
        XCTAssertGreaterThan(external.count, 0)
        XCTAssertLessThanOrEqual(external.count, 65_536)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].tag, Int32(ACL_EXTENDED_ALLOW.rawValue))
        XCTAssertEqual(entries[0].qualifier.count, MemoryLayout<uuid_t>.size)
        XCTAssertEqual(entries[0].permissions, UInt64(ACL_READ_DATA.rawValue))
        XCTAssertEqual(entries[0].flags, 0)
        XCTAssertEqual(globalFlags, 0)
        let before = try NonMutationTreeObservation.capture(root: h.fixture.root)

        let operation = try await makeOperation(h)
        XCTAssertTrue(operation.begin(expecting: operation.key))
        let terminal = try await operation.coordinate(
            expecting: operation.key, using: NonMutationPassThroughCoordinator()) { _ in }
        XCTAssertEqual(terminal.resolution, .completedWithoutCommit)
        XCTAssertFalse(terminal.cancellationRequested)
        XCTAssertFalse(terminal.commitMayHaveHappened)
        try await h.service.closeWindow(h.windowID)

        let after = try NonMutationTreeObservation.capture(root: h.fixture.root)
        XCTAssertEqual(after, before)
        XCTAssertEqual(try NonMutationTreeObservation.aclObservation(on: h.sourceURL), installed)
        assertBalanced(h, scenario: .normal, file: #filePath, line: #line)
    }

    func testACLSetupUnavailabilityClassificationIsExplicitAndNarrow() {
        XCTAssertTrue(NonMutationTreeObservation.isACLSetupUnavailable(
            stage: .write, systemCode: ENOTSUP))
        XCTAssertTrue(NonMutationTreeObservation.isACLSetupUnavailable(
            stage: .read, systemCode: ENOTSUP))
        XCTAssertTrue(NonMutationTreeObservation.isACLSetupUnavailable(
            stage: .resolvePrincipal, systemCode: ENOENT))
        XCTAssertTrue(NonMutationTreeObservation.isACLSetupUnavailable(
            stage: .resolvePrincipal, systemCode: ESRCH))
        for stage: NonMutationTreeObservation.ACLSetupStage in [
            .constructEntry, .setTag, .resolvePrincipal,
            .setQualifier, .setPermissions,
        ] {
            XCTAssertFalse(NonMutationTreeObservation.isACLSetupUnavailable(
                stage: stage, systemCode: ENOTSUP), "Unexpected ENOTSUP skip at \(stage)")
        }
        XCTAssertFalse(NonMutationTreeObservation.isACLSetupUnavailable(
            stage: .write, systemCode: EINVAL))
        XCTAssertFalse(NonMutationTreeObservation.isACLSetupUnavailable(
            stage: .constructEntry, systemCode: ENOMEM))
    }

    func testSemanticACLReadbackMismatchFailsInsteadOfSkipping() throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let parent = try fixture.makeDirectory("selected")
        let source = parent.appendingPathComponent("source.swift")
        try Data("old source\n".utf8).write(to: source, options: .withoutOverwriting)

        XCTAssertThrowsError(try NonMutationTreeObservation.installReproducibleACL(
            on: source, readback: { _ in .absent })) { error in
                XCTAssertFalse(error is XCTSkip,
                               "A semantic ACL readback mismatch must fail, not skip")
                XCTAssertTrue(NonMutationTreeObservation.isACLReadbackMismatch(error))
            }
    }

    func testObservationAbortsAtSixtyFifthDirectoryEntry() throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let directory = try fixture.makeDirectory("sixty-five")
        for index in 0..<64 {
            try Data().write(
                to: directory.appendingPathComponent(String(format: "entry-%02d", index)),
                options: .withoutOverwriting)
        }
        XCTAssertNoThrow(try NonMutationTreeObservation.capture(root: fixture.root))
        try Data().write(
            to: directory.appendingPathComponent("entry-64"),
            options: .withoutOverwriting)
        XCTAssertThrowsError(try NonMutationTreeObservation.capture(root: fixture.root))
    }

    private func exercise(
        _ scenario: NonMutationScenario,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let h = try await WriteAccessHarness(); defer { try? h.fixture.remove() }
        try NonMutationTreeObservation.seedAcceptedMetadata(on: h.sourceURL)
        let beforeClaim = try NonMutationTreeObservation.capture(root: h.fixture.root)
        XCTAssertFalse(beforeClaim.containsForbiddenPersistentArtifact,
                       "Unexpected baseline artifact for \(scenario.rawValue)",
                       file: file, line: line)

        if scenario == .dropped {
            var operation: ProjectFileWriteOperation? = try await makeOperation(h)
            _ = operation?.key
            operation = nil
            await waitForOperationDrain(h, scenario: scenario, file: file, line: line)
            try await h.service.closeWindow(h.windowID)
            try assertUnchanged(
                beforeClaim, after: h, scenario: scenario, file: file, line: line)
            assertBalanced(h, scenario: scenario, file: file, line: line)
            return
        }

        let operation = try await makeOperation(h)
        var expected = beforeClaim
        switch scenario {
        case .normal:
            XCTAssertTrue(operation.begin(expecting: operation.key), file: file, line: line)
            let terminal = try await operation.coordinate(
                expecting: operation.key, using: NonMutationPassThroughCoordinator()) { _ in }
            assertTerminal(terminal, is: .completedWithoutCommit,
                           scenario: scenario, file: file, line: line)

        case .cancelBeforeBegin:
            XCTAssertTrue(operation.requestCancellation(expecting: operation.key),
                          file: file, line: line)
            let terminal = await operation.terminalObservation()
            assertTerminal(terminal, is: .cancelledBeforeCommit,
                           scenario: scenario, file: file, line: line)

        case .cancelAfterBeginBeforeCoordination:
            XCTAssertTrue(operation.begin(expecting: operation.key), file: file, line: line)
            XCTAssertTrue(operation.requestCancellation(expecting: operation.key),
                          file: file, line: line)
            let terminal = await operation.terminalObservation()
            assertTerminal(terminal, is: .cancelledBeforeCommit,
                           scenario: scenario, file: file, line: line)

        case .cancelWhileCoordinating:
            XCTAssertTrue(operation.begin(expecting: operation.key), file: file, line: line)
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let task = Task.detached {
                try await operation.coordinate(
                    expecting: operation.key,
                    using: NonMutationPassThroughCoordinator()) { _ in
                        entered.signal()
                        _ = NonMutationSemaphore.wait(release)
                    }
            }
            let enteredResult = await Task.detached {
                NonMutationSemaphore.wait(entered)
            }.value
            XCTAssertEqual(enteredResult, .success, scenario.rawValue, file: file, line: line)
            XCTAssertTrue(operation.requestCancellation(expecting: operation.key),
                          file: file, line: line)
            release.signal()
            let terminal = try await task.value
            assertTerminal(terminal, is: .cancelledBeforeCommit,
                           scenario: scenario, file: file, line: line)

        case .coordinatorFailure:
            XCTAssertTrue(operation.begin(expecting: operation.key), file: file, line: line)
            let terminal = await expectCoordinationFailure(
                operation, using: NonMutationThrowingCoordinator(), scenario: scenario,
                file: file, line: line) { _ in
                    XCTFail("Coordinator failure reached body", file: file, line: line)
                }
            assertTerminal(terminal, is: .failedBeforeCommit,
                           scenario: scenario, file: file, line: line)

        case .bodyFailure:
            XCTAssertTrue(operation.begin(expecting: operation.key), file: file, line: line)
            let terminal = await expectCoordinationFailure(
                operation, using: NonMutationPassThroughCoordinator(), scenario: scenario,
                file: file, line: line) { _ in throw NonMutationFailure.injected }
            assertTerminal(terminal, is: .failedBeforeCommit,
                           scenario: scenario, file: file, line: line)

        case .swallowedBodyFailure:
            XCTAssertTrue(operation.begin(expecting: operation.key), file: file, line: line)
            let coordinator = NonMutationSwallowingCoordinator()
            let terminal = await expectCoordinationFailure(
                operation, using: coordinator, scenario: scenario,
                file: file, line: line) { _ in throw NonMutationFailure.injected }
            XCTAssertTrue(coordinator.swallowedFailure, scenario.rawValue, file: file, line: line)
            assertTerminal(terminal, is: .failedBeforeCommit,
                           scenario: scenario, file: file, line: line)

        case .postGateFailure:
            XCTAssertTrue(operation.begin(expecting: operation.key), file: file, line: line)
            let terminal = await expectCoordinationFailure(
                operation, using: NonMutationPassThroughCoordinator(), scenario: scenario,
                file: file, line: line) { gate in
                    guard gate.admitCommit() else { throw NonMutationFailure.gateRejected }
                    throw NonMutationFailure.injected
                }
            assertTerminal(terminal, is: .commitRisk,
                           scenario: scenario, file: file, line: line)

        case .postGateNormalReturn:
            XCTAssertTrue(operation.begin(expecting: operation.key), file: file, line: line)
            let terminal = try await operation.coordinate(
                expecting: operation.key,
                using: NonMutationPassThroughCoordinator()) { gate in
                    guard gate.admitCommit() else { throw NonMutationFailure.gateRejected }
                }
            assertTerminal(terminal, is: .commitRisk,
                           scenario: scenario, file: file, line: line)

        case .commitBeforeCancel:
            XCTAssertTrue(operation.begin(expecting: operation.key), file: file, line: line)
            let gateAdmitted = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let task = Task.detached {
                try await operation.coordinate(
                    expecting: operation.key,
                    using: NonMutationPassThroughCoordinator()) { gate in
                        guard gate.admitCommit() else { throw NonMutationFailure.gateRejected }
                        gateAdmitted.signal()
                        _ = NonMutationSemaphore.wait(release)
                    }
            }
            let admittedResult = await Task.detached {
                NonMutationSemaphore.wait(gateAdmitted)
            }.value
            XCTAssertEqual(admittedResult, .success, scenario.rawValue, file: file, line: line)
            XCTAssertTrue(operation.requestCancellation(expecting: operation.key),
                          file: file, line: line)
            release.signal()
            let terminal = try await task.value
            assertTerminal(terminal, is: .commitRisk, cancellationExpected: true,
                           scenario: scenario, file: file, line: line)

        case .swallowedPostGateFailure:
            XCTAssertTrue(operation.begin(expecting: operation.key), file: file, line: line)
            let coordinator = NonMutationSwallowingCoordinator()
            let terminal = await expectCoordinationFailure(
                operation, using: coordinator, scenario: scenario,
                file: file, line: line) { gate in
                    guard gate.admitCommit() else { throw NonMutationFailure.gateRejected }
                    throw NonMutationFailure.injected
                }
            XCTAssertTrue(coordinator.swallowedFailure, scenario.rawValue, file: file, line: line)
            assertTerminal(terminal, is: .commitRisk,
                           scenario: scenario, file: file, line: line)

        case .missingAccessor:
            XCTAssertTrue(operation.begin(expecting: operation.key), file: file, line: line)
            let terminal = await expectCoordinationFailure(
                operation, using: NonMutationMissingAccessorCoordinator(), scenario: scenario,
                file: file, line: line) { _ in
                    XCTFail("Missing accessor reached body", file: file, line: line)
                }
            assertTerminal(terminal, is: .failedBeforeCommit,
                           scenario: scenario, file: file, line: line)

        case .substitutedURL:
            XCTAssertTrue(operation.begin(expecting: operation.key), file: file, line: line)
            let terminal = await expectCoordinationFailure(
                operation,
                using: NonMutationSubstitutingCoordinator(
                    substitutedURL: h.rootURL.appendingPathComponent("not-selected.swift")),
                scenario: scenario, file: file, line: line) { _ in
                    XCTFail("Substituted URL reached body", file: file, line: line)
                }
            assertTerminal(terminal, is: .failedBeforeCommit,
                           scenario: scenario, file: file, line: line)

        case .repeatedAccessor:
            XCTAssertTrue(operation.begin(expecting: operation.key), file: file, line: line)
            let coordinator = NonMutationRepeatingCoordinator()
            let bodyCalls = NonMutationLockedValue(0)
            let terminal = await expectCoordinationFailure(
                operation, using: coordinator, scenario: scenario,
                file: file, line: line) { _ in
                    bodyCalls.set(bodyCalls.value + 1)
                }
            XCTAssertEqual(bodyCalls.value, 1, scenario.rawValue, file: file, line: line)
            XCTAssertTrue(coordinator.swallowedSecondFailure,
                          scenario.rawValue, file: file, line: line)
            assertTerminal(terminal, is: .failedBeforeCommit,
                           scenario: scenario, file: file, line: line)

        case .staleSource:
            XCTAssertTrue(operation.begin(expecting: operation.key), file: file, line: line)
            h.store.detachSource()
            let terminal = await expectValidationFailure(
                operation, scenario: scenario, file: file, line: line)
            assertTerminal(terminal, is: .failedBeforeCommit,
                           scenario: scenario, file: file, line: line)

        case .staleWindow:
            XCTAssertTrue(operation.begin(expecting: operation.key), file: file, line: line)
            try await h.service.closeWindow(h.windowID)
            let terminal = await expectValidationFailure(
                operation, scenario: scenario, file: file, line: line)
            assertTerminal(terminal, is: .failedBeforeCommit,
                           scenario: scenario, file: file, line: line)

        case .staleRoot:
            XCTAssertTrue(operation.begin(expecting: operation.key), file: file, line: line)
            let movedRoot = h.fixture.root.appendingPathComponent("moved-selected")
            try FileManager.default.moveItem(at: h.rootURL, to: movedRoot)
            try FileManager.default.createDirectory(
                at: h.rootURL, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            // The namespace substitution is adversarial setup. Re-freeze after
            // it so the equality oracle covers only operation behavior.
            expected = try NonMutationTreeObservation.capture(root: h.fixture.root)
            let terminal = await expectValidationFailure(
                operation, scenario: scenario, file: file, line: line)
            assertTerminal(terminal, is: .failedBeforeCommit,
                           scenario: scenario, file: file, line: line)

        case .staleProfile:
            XCTAssertTrue(operation.begin(expecting: operation.key), file: file, line: line)
            let recoveryID = UUID()
            try await h.service.beginProfileRecovery(recoveryID: recoveryID)
            let terminal = await expectValidationFailure(
                operation, scenario: scenario, file: file, line: line)
            assertTerminal(terminal, is: .failedBeforeCommit,
                           scenario: scenario, file: file, line: line)
            _ = try await h.service.drainProfileRecovery(recoveryID: recoveryID)

        case .dropped:
            XCTFail("Drop is handled before retaining the operation", file: file, line: line)
        }

        if scenario != .staleWindow, scenario != .staleProfile {
            try await h.service.closeWindow(h.windowID)
        }
        try assertUnchanged(expected, after: h, scenario: scenario, file: file, line: line)
        assertBalanced(h, scenario: scenario, file: file, line: line)
    }

    private func makeOperation(_ h: WriteAccessHarness) async throws
        -> ProjectFileWriteOperation {
        let lease = try await h.lease(authorization: h.authorization())
        return try await lease.claimOperation(expecting: lease.key)
    }

    private func expectCoordinationFailure(
        _ operation: ProjectFileWriteOperation,
        using coordinator: any ProjectFileWriteCoordinating,
        scenario: NonMutationScenario,
        file: StaticString,
        line: UInt,
        _ body: @escaping @Sendable (ProjectFileWriteCommitGate) throws -> Void
    ) async -> ProjectFileWriteOperation.TerminalObservation {
        do {
            _ = try await operation.coordinate(
                expecting: operation.key, using: coordinator, body)
            XCTFail("Coordination unexpectedly succeeded for \(scenario.rawValue)",
                    file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ProjectFileWriteOperationError, .coordinationFailed,
                           scenario.rawValue, file: file, line: line)
        }
        return await operation.terminalObservation()
    }

    private func expectValidationFailure(
        _ operation: ProjectFileWriteOperation,
        scenario: NonMutationScenario,
        file: StaticString,
        line: UInt
    ) async -> ProjectFileWriteOperation.TerminalObservation {
        let coordinator = NonMutationRecordingCoordinator()
        let terminal = await expectCoordinationFailure(
            operation, using: coordinator, scenario: scenario, file: file, line: line) { _ in
                XCTFail("Stale operation reached coordinator body", file: file, line: line)
            }
        XCTAssertEqual(coordinator.callCount, 0, scenario.rawValue, file: file, line: line)
        return terminal
    }

    private func assertTerminal(
        _ terminal: ProjectFileWriteOperation.TerminalObservation,
        is expected: ProjectFileWriteOperation.TerminalObservation.Resolution,
        cancellationExpected: Bool = false,
        scenario: NonMutationScenario,
        file: StaticString,
        line: UInt
    ) {
        XCTAssertEqual(terminal.resolution, expected, scenario.rawValue, file: file, line: line)
        XCTAssertEqual(terminal.commitMayHaveHappened, expected == .commitRisk,
                       scenario.rawValue, file: file, line: line)
        XCTAssertEqual(terminal.cancellationRequested,
                       expected == .cancelledBeforeCommit || cancellationExpected,
                       scenario.rawValue, file: file, line: line)
    }

    private func assertUnchanged(
        _ before: NonMutationTreeObservation,
        after h: WriteAccessHarness,
        scenario: NonMutationScenario,
        file: StaticString,
        line: UInt
    ) throws {
        let after = try NonMutationTreeObservation.capture(root: h.fixture.root)
        XCTAssertEqual(after, before,
                       "S1c mutated test-owned filesystem state for \(scenario.rawValue)",
                       file: file, line: line)
        XCTAssertFalse(after.containsForbiddenPersistentArtifact,
                       "S1c created a persistent artifact inside its disposable fixture for \(scenario.rawValue)",
                       file: file, line: line)
    }

    private func waitForOperationDrain(
        _ h: WriteAccessHarness,
        scenario: NonMutationScenario,
        file: StaticString,
        line: UInt
    ) async {
        for _ in 0..<500 {
            let snapshot = h.budget.snapshot()
            if snapshot.count(.activeSourceSave) == 0,
               snapshot.count(.retainedSourceSaveByte) == 0,
               snapshot.count(.fileDescriptor) == 1,
               snapshot.count(.rootScope) == 1 { return }
            await Task.yield()
        }
        XCTAssertEqual(h.budget.snapshot().count(.activeSourceSave), 0,
                       scenario.rawValue, file: file, line: line)
        XCTAssertEqual(h.budget.snapshot().count(.retainedSourceSaveByte), 0,
                       scenario.rawValue, file: file, line: line)
    }

    private func assertBalanced(
        _ h: WriteAccessHarness,
        scenario: NonMutationScenario,
        file: StaticString,
        line: UInt
    ) {
        XCTAssertEqual(h.budget.snapshot().reservations, 0,
                       scenario.rawValue, file: file, line: line)
        XCTAssertEqual(h.bookmarks.snapshot().starts, h.bookmarks.snapshot().stops,
                       scenario.rawValue, file: file, line: line)
        XCTAssertEqual(h.writeScopes.snapshot().starts, h.writeScopes.snapshot().stops,
                       scenario.rawValue, file: file, line: line)
    }
}

private enum NonMutationScenario: String, CaseIterable {
    case normal
    case cancelBeforeBegin
    case cancelAfterBeginBeforeCoordination
    case cancelWhileCoordinating
    case coordinatorFailure
    case bodyFailure
    case swallowedBodyFailure
    case postGateFailure
    case postGateNormalReturn
    case commitBeforeCancel
    case swallowedPostGateFailure
    case missingAccessor
    case substitutedURL
    case repeatedAccessor
    case staleSource
    case staleWindow
    case staleRoot
    case staleProfile
    case dropped
}

private enum NonMutationFailure: Error { case injected, gateRejected }

private enum NonMutationSemaphore {
    static func wait(
        _ semaphore: DispatchSemaphore,
        timeout: TimeInterval = 3
    ) -> DispatchTimeoutResult {
        semaphore.wait(timeout: .now() + timeout)
    }
}

private struct NonMutationPassThroughCoordinator: ProjectFileWriteCoordinating {
    func coordinate(
        writingItemAt selectedURL: URL,
        accessor: (URL) throws -> Void
    ) throws {
        try accessor(selectedURL)
    }
}

private struct NonMutationThrowingCoordinator: ProjectFileWriteCoordinating {
    func coordinate(
        writingItemAt selectedURL: URL,
        accessor: (URL) throws -> Void
    ) throws {
        _ = selectedURL
        _ = accessor
        throw NonMutationFailure.injected
    }
}

private struct NonMutationMissingAccessorCoordinator: ProjectFileWriteCoordinating {
    func coordinate(
        writingItemAt selectedURL: URL,
        accessor: (URL) throws -> Void
    ) throws {
        _ = selectedURL
        _ = accessor
    }
}

private struct NonMutationSubstitutingCoordinator: ProjectFileWriteCoordinating {
    let substitutedURL: URL

    func coordinate(
        writingItemAt selectedURL: URL,
        accessor: (URL) throws -> Void
    ) throws {
        _ = selectedURL
        try accessor(substitutedURL)
    }
}

private final class NonMutationSwallowingCoordinator: ProjectFileWriteCoordinating,
    @unchecked Sendable {
    private let lock = NSLock()
    private var swallowed = false
    var swallowedFailure: Bool { lock.lock(); defer { lock.unlock() }; return swallowed }

    func coordinate(
        writingItemAt selectedURL: URL,
        accessor: (URL) throws -> Void
    ) throws {
        do {
            try accessor(selectedURL)
        } catch {
            lock.lock(); swallowed = true; lock.unlock()
        }
    }
}

private final class NonMutationRepeatingCoordinator: ProjectFileWriteCoordinating,
    @unchecked Sendable {
    private let result = NonMutationLockedValue(false)
    var swallowedSecondFailure: Bool { result.value }

    func coordinate(
        writingItemAt selectedURL: URL,
        accessor: (URL) throws -> Void
    ) throws {
        try accessor(selectedURL)
        do {
            try accessor(selectedURL)
        } catch {
            result.set(true)
        }
    }
}

private final class NonMutationRecordingCoordinator: ProjectFileWriteCoordinating,
    @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var callCount: Int { lock.lock(); defer { lock.unlock() }; return calls }

    func coordinate(
        writingItemAt selectedURL: URL,
        accessor: (URL) throws -> Void
    ) throws {
        lock.lock(); calls += 1; lock.unlock()
        try accessor(selectedURL)
    }
}

private final class NonMutationLockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    func set(_ value: Value) {
        lock.lock(); stored = value; lock.unlock()
    }
}

private struct NonMutationTreeObservation: Equatable {
    private static let maximumEntries = 256
    private static let maximumEntriesPerDirectory = 64
    private static let maximumRegularBytes = 4_194_304
    private static let maximumAggregateBytes = 8_388_608
    private static let maximumACLBytes = 65_536
    private static let maximumACLEntries = min(Int(ACL_MAX_ENTRIES), 128)
    private static let maximumXattrNames = 64
    private static let maximumXattrListBytes = 8_192
    private static let maximumXattrValueBytes = 65_536
    private static let maximumXattrAggregateBytes = 262_144
    private static let metadataXattr = "com.fusion.s1c.nonmutation"
    private static let resourceFork = Data("com.apple.ResourceFork".utf8)
    private static let compressed = Data("com.apple.decmpfs".utf8)
    private static let forbiddenLeaves: Set<String> = [
        ".recovery.lock", "baseline.bin", "proposal.bin", "metadata.bin",
        "locator.v1.json", "intent.v1.json", "stage-ready.v1.json",
        "verified.v1.json", "prepared.stage", "trusted-selection.v1.json",
        "child-launch.v1.json", "source.swift.stage", "source.swift.backup",
        "source.swift.bak", ".fusion-recovery", "recovery", "backup",
        "application support",
    ]

    private let entries: [String: Node]

    var containsForbiddenPersistentArtifact: Bool {
        entries.keys.contains { path in
            guard path != "." else { return false }
            let leaf = path.split(separator: "/").last.map(String.init)?.lowercased() ?? ""
            return Self.forbiddenLeaves.contains(leaf)
        }
    }

    static func seedAcceptedMetadata(on sourceURL: URL) throws {
        let descriptor = try open(sourceURL, directory: false)
        defer { Darwin.close(descriptor) }
        guard Darwin.fchmod(descriptor, 0o640) == 0 else {
            throw Failure.system(errno)
        }
        let value = Data("retained-xattr".utf8)
        let result = value.withUnsafeBytes { bytes in
            metadataXattr.withCString { name in
                Darwin.fsetxattr(
                    descriptor, name, bytes.baseAddress, bytes.count, 0, 0)
            }
        }
        guard result == 0 else {
            if errno == ENOTSUP || errno == EACCES || errno == EPERM {
                throw XCTSkip("S1c T5 requires bounded user-xattr support on its mkdtemp fixture")
            }
            throw Failure.system(errno)
        }
    }

    static func aclObservation(on url: URL) throws -> ACLObservation {
        let descriptor = try open(url, directory: false)
        defer { Darwin.close(descriptor) }
        return try readACL(descriptor)
    }

    /// Installs one deterministic current-user allow/read-data entry. Only an
    /// explicitly classified platform capability failure is skippable. Every
    /// malformed, inconsistent or resource failure remains a hard test error.
    static func installReproducibleACL(
        on url: URL,
        readback: ((Int32) throws -> ACLObservation)? = nil
    ) throws -> ACLObservation {
        let descriptor = try open(url, directory: false)
        defer { Darwin.close(descriptor) }
        let observation: ACLObservation
        var expectedQualifier = Data()
        do {
            guard let initial = Darwin.acl_init(1) else {
                throw Failure.system(errno == 0 ? ENOMEM : errno)
            }
            var acl: acl_t? = initial
            defer {
                if let acl { Darwin.acl_free(UnsafeMutableRawPointer(acl)) }
            }
            var entry: acl_entry_t?
            guard Darwin.acl_create_entry(&acl, &entry) == 0 else {
                throw aclSetupError(stage: .constructEntry, systemCode: errno)
            }
            guard let entry else { throw Failure.unsupported }
            guard Darwin.acl_set_tag_type(entry, ACL_EXTENDED_ALLOW) == 0 else {
                throw aclSetupError(stage: .setTag, systemCode: errno)
            }
            var principal = UUID().uuid
            let principalResult = withUnsafeMutableBytes(of: &principal) { raw -> Int32 in
                guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else {
                    return EINVAL
                }
                return nonMutationUIDToUUID(Darwin.geteuid(), bytes)
            }
            guard principalResult == 0 else {
                throw aclSetupError(
                    stage: .resolvePrincipal, systemCode: principalResult)
            }
            expectedQualifier = withUnsafeBytes(of: &principal) { Data($0) }
            guard withUnsafeBytes(of: &principal, {
                Darwin.acl_set_qualifier(entry, $0.baseAddress)
            }) == 0 else {
                throw aclSetupError(stage: .setQualifier, systemCode: errno)
            }
            guard Darwin.acl_set_permset_mask_np(
                entry, acl_permset_mask_t(ACL_READ_DATA.rawValue)) == 0 else {
                throw aclSetupError(stage: .setPermissions, systemCode: errno)
            }
            guard let acl else { throw Failure.unsupported }
            guard Darwin.acl_valid(acl) == 0 else {
                throw Failure.system(errno == 0 ? EINVAL : errno)
            }
            guard Darwin.acl_set_fd_np(descriptor, acl, ACL_TYPE_EXTENDED) == 0 else {
                throw aclSetupError(stage: .write, systemCode: errno)
            }
            if let readback {
                observation = try readback(descriptor)
            } else {
                observation = try readACL(descriptor, unavailableStage: .read)
            }
        } catch is ACLSetupUnavailable {
            throw XCTSkip(
                "S1c T5 host cannot construct and read the reproducible test-owned ACL")
        }
        let expectedEntry = ACLEntry(
            tag: Int32(ACL_EXTENDED_ALLOW.rawValue),
            qualifier: expectedQualifier,
            permissions: UInt64(ACL_READ_DATA.rawValue),
            flags: 0)
        guard case .present(_, let entries, let globalFlags) = observation,
              entries == [expectedEntry], globalFlags == 0 else {
            throw Failure.changed
        }
        return observation
    }

    fileprivate enum ACLSetupStage {
        case constructEntry
        case setTag
        case resolvePrincipal
        case setQualifier
        case setPermissions
        case write
        case read
    }

    private enum ACLSetupUnavailableCode {
        case notSupported
        case principalUnavailable
    }

    private struct ACLSetupUnavailable: Error {
        let stage: ACLSetupStage
        let code: ACLSetupUnavailableCode
    }

    fileprivate static func isACLSetupUnavailable(
        stage: ACLSetupStage,
        systemCode: Int32
    ) -> Bool {
        aclSetupUnavailable(stage: stage, systemCode: systemCode) != nil
    }

    fileprivate static func isACLReadbackMismatch(_ error: Error) -> Bool {
        guard let failure = error as? Failure else { return false }
        if case .changed = failure { return true }
        return false
    }

    private static func aclSetupError(
        stage: ACLSetupStage,
        systemCode: Int32
    ) -> Error {
        aclSetupUnavailable(stage: stage, systemCode: systemCode)
            ?? Failure.system(systemCode == 0 ? EIO : systemCode)
    }

    private static func aclSetupUnavailable(
        stage: ACLSetupStage,
        systemCode: Int32
    ) -> ACLSetupUnavailable? {
        if systemCode == ENOTSUP {
            switch stage {
            case .write, .read:
                return ACLSetupUnavailable(stage: stage, code: .notSupported)
            case .constructEntry, .setTag, .resolvePrincipal,
                 .setQualifier, .setPermissions:
                break
            }
        }
        if stage == .resolvePrincipal,
           systemCode == ENOENT || systemCode == ESRCH {
            return ACLSetupUnavailable(stage: stage, code: .principalUnavailable)
        }
        return nil
    }

    static func capture(root: URL) throws -> Self {
        var entries: [String: Node] = [:]
        var aggregate = 0
        try capture(
            root, relativePath: ".", entries: &entries,
            aggregateRegularBytes: &aggregate)
        return Self(entries: entries)
    }

    private static func capture(
        _ url: URL,
        relativePath: String,
        entries: inout [String: Node],
        aggregateRegularBytes: inout Int
    ) throws {
        guard entries.count < maximumEntries else { throw Failure.oversized }
        var status = Darwin.stat()
        let result = url.withUnsafeFileSystemRepresentation {
            $0.map { Darwin.lstat($0, &status) } ?? -1
        }
        guard result == 0 else { throw Failure.system(errno) }
        let kind = try Kind(status.st_mode)
        let payload: Data?
        let xattrs: [Data: Data]
        let acl: ACLObservation
        switch kind {
        case .regular:
            guard status.st_size >= 0,
                  status.st_size <= maximumRegularBytes,
                  aggregateRegularBytes <= maximumAggregateBytes - Int(status.st_size) else {
                throw Failure.oversized
            }
            aggregateRegularBytes += Int(status.st_size)
            let descriptor = try open(url, directory: false)
            defer { Darwin.close(descriptor) }
            payload = try read(descriptor, expectedByteCount: Int(status.st_size))
            xattrs = try readXattrs(descriptor)
            acl = try readACL(descriptor)
        case .directory:
            let descriptor = try open(url, directory: true)
            defer { Darwin.close(descriptor) }
            payload = nil
            xattrs = try readXattrs(descriptor)
            acl = try readACL(descriptor)
        case .symbolicLink:
            payload = Data(try FileManager.default.destinationOfSymbolicLink(
                atPath: url.path).utf8)
            xattrs = [:]
            acl = .absent
        case .other:
            throw Failure.unsupported
        }
        entries[relativePath] = Node(
            kind: kind,
            device: UInt64(truncatingIfNeeded: status.st_dev),
            inode: UInt64(truncatingIfNeeded: status.st_ino),
            generation: UInt64(truncatingIfNeeded: status.st_gen),
            linkCount: UInt64(status.st_nlink),
            owner: UInt32(status.st_uid), group: UInt32(status.st_gid),
            mode: UInt32(status.st_mode & 0o7777), flags: UInt32(status.st_flags),
            byteCount: Int64(status.st_size),
            // atime is intentionally excluded: this observation reads every
            // regular payload and could itself advance a host's access time.
            // Mutation-sensitive mtime, ctime and birthtime remain exact.
            modified: Timestamp(status.st_mtimespec),
            changed: Timestamp(status.st_ctimespec),
            created: Timestamp(status.st_birthtimespec),
            acl: acl, xattrs: xattrs, payload: payload)

        guard kind == .directory else { return }
        try forEachChild(in: url) { child in
            let childPath = relativePath == "." ? child : "\(relativePath)/\(child)"
            try capture(
                url.appendingPathComponent(child), relativePath: childPath,
                entries: &entries, aggregateRegularBytes: &aggregateRegularBytes)
        }
    }

    private static func open(_ url: URL, directory: Bool) throws -> Int32 {
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | (directory ? O_DIRECTORY : 0)
        let descriptor = url.withUnsafeFileSystemRepresentation {
            $0.map { Darwin.open($0, flags) } ?? -1
        }
        guard descriptor >= 0 else { throw Failure.system(errno) }
        return descriptor
    }

    private static func read(_ descriptor: Int32, expectedByteCount: Int) throws -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var offset: off_t = 0
        while true {
            let count = Darwin.pread(descriptor, &buffer, buffer.count, offset)
            guard count >= 0 else { throw Failure.system(errno) }
            if count == 0 { break }
            guard result.count <= maximumRegularBytes - count else { throw Failure.oversized }
            result.append(buffer, count: count)
            offset += off_t(count)
        }
        guard result.count == expectedByteCount else { throw Failure.changed }
        return result
    }

    private static func readACL(
        _ descriptor: Int32,
        unavailableStage: ACLSetupStage? = nil
    ) throws -> ACLObservation {
        errno = 0
        guard let acl = Darwin.acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else {
            let code = errno == 0 ? EIO : errno
            guard code == ENOENT else {
                if let unavailableStage,
                   let unavailable = aclSetupUnavailable(
                       stage: unavailableStage, systemCode: code) {
                    throw unavailable
                }
                throw Failure.system(code)
            }
            return .absent
        }
        defer { Darwin.acl_free(UnsafeMutableRawPointer(acl)) }
        guard let validationCopy = Darwin.acl_dup(acl) else {
            throw Failure.system(errno)
        }
        defer { Darwin.acl_free(UnsafeMutableRawPointer(validationCopy)) }
        guard Darwin.acl_valid(validationCopy) == 0 else { throw Failure.unsupported }

        let externalSize = Darwin.acl_size(acl)
        guard externalSize > 0, externalSize <= maximumACLBytes else {
            throw Failure.oversized
        }
        var external = Data(count: Int(externalSize))
        let externalRead = external.withUnsafeMutableBytes {
            Darwin.acl_copy_ext_native($0.baseAddress, acl, externalSize)
        }
        guard externalRead == externalSize else { throw Failure.changed }

        let globalFlags = try aclFlags(
            UnsafeMutableRawPointer(acl),
            candidates: [ACL_FLAG_DEFER_INHERIT, ACL_FLAG_NO_INHERIT])
        var entries: [ACLEntry] = []
        entries.reserveCapacity(min(8, maximumACLEntries))
        var entry: acl_entry_t?
        var selector = Int32(ACL_FIRST_ENTRY.rawValue)
        while true {
            errno = 0
            let result = Darwin.acl_get_entry(acl, selector, &entry)
            if result != 0 {
                guard result == -1, errno == EINVAL else {
                    throw Failure.system(errno)
                }
                break
            }
            guard entries.count < maximumACLEntries, let entry else {
                throw Failure.oversized
            }
            var tag = ACL_UNDEFINED_TAG
            guard Darwin.acl_get_tag_type(entry, &tag) == 0,
                  tag == ACL_EXTENDED_ALLOW || tag == ACL_EXTENDED_DENY,
                  let qualifier = Darwin.acl_get_qualifier(entry) else {
                throw Failure.unsupported
            }
            let qualifierBytes = Data(
                bytes: qualifier, count: MemoryLayout<uuid_t>.size)
            Darwin.acl_free(qualifier)
            var permissions: acl_permset_mask_t = 0
            guard Darwin.acl_get_permset_mask_np(entry, &permissions) == 0 else {
                throw Failure.system(errno)
            }
            let flags = try aclFlags(
                UnsafeMutableRawPointer(entry),
                candidates: [
                    ACL_ENTRY_INHERITED,
                    ACL_ENTRY_FILE_INHERIT,
                    ACL_ENTRY_DIRECTORY_INHERIT,
                    ACL_ENTRY_LIMIT_INHERIT,
                    ACL_ENTRY_ONLY_INHERIT,
                ])
            entries.append(ACLEntry(
                tag: Int32(tag.rawValue), qualifier: qualifierBytes,
                permissions: UInt64(permissions), flags: flags))
            selector = Int32(ACL_NEXT_ENTRY.rawValue)
        }
        guard !entries.isEmpty else { throw Failure.unsupported }
        return .present(
            external: external, entries: entries, globalFlags: globalFlags)
    }

    private static func aclFlags(
        _ object: UnsafeMutableRawPointer,
        candidates: [acl_flag_t]
    ) throws -> UInt32 {
        var flagset: acl_flagset_t?
        guard Darwin.acl_get_flagset_np(object, &flagset) == 0, let flagset else {
            throw Failure.system(errno)
        }
        var result: UInt32 = 0
        for flag in candidates {
            let present = Darwin.acl_get_flag_np(flagset, flag)
            guard present >= 0 else { throw Failure.system(errno) }
            if present == 1 { result |= UInt32(flag.rawValue) }
        }
        return result
    }

    private static func forEachChild(
        in directory: URL,
        _ body: (String) throws -> Void
    ) throws {
        let descriptor = try open(directory, directory: true)
        guard let stream = Darwin.fdopendir(descriptor) else {
            let code = errno
            Darwin.close(descriptor)
            throw Failure.system(code)
        }
        var primaryFailure: Error?
        do {
            var count = 0
            while true {
                errno = 0
                guard let entry = Darwin.readdir(stream) else {
                    if errno != 0 { throw Failure.system(errno) }
                    break
                }
                let bytes = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(
                        to: CChar.self, capacity: Int(NAME_MAX) + 1
                    ) { Data(bytes: $0, count: Darwin.strlen($0)) }
                }
                if bytes == Data(".".utf8) || bytes == Data("..".utf8) { continue }
                count += 1
                guard count <= maximumEntriesPerDirectory,
                      let child = String(data: bytes, encoding: .utf8),
                      !child.isEmpty, child != ".", child != "..",
                      !child.contains("/") else { throw Failure.oversized }
                try body(child)
            }
        } catch {
            primaryFailure = error
        }
        let closeResult = Darwin.closedir(stream)
        if let primaryFailure { throw primaryFailure }
        guard closeResult == 0 else { throw Failure.system(errno) }
    }

    private static func readXattrs(_ descriptor: Int32) throws -> [Data: Data] {
        let size = Darwin.flistxattr(descriptor, nil, 0, 0)
        guard size >= 0, size <= maximumXattrListBytes else { throw Failure.oversized }
        if size == 0 { return [:] }
        var list = Data(count: size)
        let read = list.withUnsafeMutableBytes {
            Darwin.flistxattr(
                descriptor, $0.bindMemory(to: CChar.self).baseAddress, size, 0)
        }
        guard read == size, list.last == 0 else { throw Failure.changed }
        var names: [Data] = []
        var start = list.startIndex
        for index in list.indices where list[index] == 0 {
            let name = Data(list[start..<index])
            guard !name.isEmpty, name.count <= Int(XATTR_MAXNAMELEN),
                  !names.contains(name) else { throw Failure.unsupported }
            names.append(name)
            start = list.index(after: index)
        }
        guard start == list.endIndex, names.count <= maximumXattrNames else {
            throw Failure.oversized
        }
        if names.contains(resourceFork) || names.contains(compressed) {
            throw XCTSkip("S1c T5 mirrors accepted S0 policy and excludes resource forks/compression")
        }
        var result: [Data: Data] = [:]
        var aggregate = 0
        for name in names {
            let value = try withXattrName(name) { pointer -> Data in
                let valueSize = Darwin.fgetxattr(descriptor, pointer, nil, 0, 0, 0)
                guard valueSize >= 0, valueSize <= maximumXattrValueBytes else {
                    throw Failure.oversized
                }
                var value = Data(count: valueSize)
                let valueRead = value.withUnsafeMutableBytes {
                    Darwin.fgetxattr(
                        descriptor, pointer, $0.baseAddress, valueSize, 0, 0)
                }
                guard valueRead == valueSize else { throw Failure.changed }
                return value
            }
            guard aggregate <= maximumXattrAggregateBytes - value.count else {
                throw Failure.oversized
            }
            aggregate += value.count
            result[name] = value
        }
        return result
    }

    private static func withXattrName<T>(
        _ name: Data,
        _ body: (UnsafePointer<CChar>) throws -> T
    ) throws -> T {
        guard !name.isEmpty, !name.contains(0),
              name.count <= Int(XATTR_MAXNAMELEN) else { throw Failure.unsupported }
        var terminated = name
        terminated.append(0)
        return try terminated.withUnsafeBytes {
            try body($0.bindMemory(to: CChar.self).baseAddress!)
        }
    }

    private enum Failure: Error {
        case changed
        case oversized
        case unsupported
        case system(Int32)
    }

    private enum Kind: Equatable {
        case regular
        case directory
        case symbolicLink
        case other

        init(_ mode: mode_t) throws {
            switch mode & mode_t(S_IFMT) {
            case mode_t(S_IFREG): self = .regular
            case mode_t(S_IFDIR): self = .directory
            case mode_t(S_IFLNK): self = .symbolicLink
            default: self = .other
            }
        }
    }

    private struct Timestamp: Equatable {
        let seconds: Int64
        let nanoseconds: Int64

        init(_ value: timespec) {
            seconds = Int64(value.tv_sec)
            nanoseconds = Int64(value.tv_nsec)
        }
    }

    private struct Node: Equatable {
        let kind: Kind
        let device: UInt64
        let inode: UInt64
        let generation: UInt64
        let linkCount: UInt64
        let owner: UInt32
        let group: UInt32
        let mode: UInt32
        let flags: UInt32
        let byteCount: Int64
        let modified: Timestamp
        let changed: Timestamp
        let created: Timestamp
        let acl: ACLObservation
        let xattrs: [Data: Data]
        let payload: Data?
    }

    fileprivate struct ACLEntry: Equatable {
        let tag: Int32
        let qualifier: Data
        let permissions: UInt64
        let flags: UInt32
    }

    fileprivate enum ACLObservation: Equatable {
        case absent
        case present(external: Data, entries: [ACLEntry], globalFlags: UInt32)

        var isAbsent: Bool {
            if case .absent = self { return true }
            return false
        }

        var entryCount: Int {
            switch self {
            case .absent: return 0
            case .present(_, let entries, _): return entries.count
            }
        }
    }
}
