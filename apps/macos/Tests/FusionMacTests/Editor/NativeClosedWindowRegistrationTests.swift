import AppKit
import XCTest
@testable import FusionMac

@MainActor
final class NativeClosedWindowRegistrationTests: XCTestCase {
    private enum Failure: Error { case timeout }
    private func until(_ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while !condition() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.timeout }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }
    func testFailedClosedCleanupKeepsOwnerAfterViewReferencesDropUntilExactUnregister() async throws {
        let coordinator = NativeQuitCoordinator { _, reply in reply(.dontSave) }, id = UUID()
        var owner: NSObject? = NSObject()
        weak var retained = owner
        let registration = coordinator.register(id: id, owner: try XCTUnwrap(owner)) { nil }
        coordinator.retainClosedWindow(id: id, registrationID: registration, owner: try XCTUnwrap(owner)) { false }
        owner = nil
        try await until { coordinator.errorMessage != nil }
        XCTAssertNotNil(retained)
        coordinator.unregister(id: id, registrationID: UUID())
        XCTAssertNotNil(retained)
        coordinator.unregister(id: id, registrationID: registration)
        try await until { retained == nil }
    }

    func testLateSuccessfulCleanupCannotUnregisterReplacement() async throws {
        let coordinator = NativeQuitCoordinator { _, reply in reply(.dontSave) }, id = UUID(), gate = Gate()
        var old: NSObject? = NSObject()
        weak var retired = old
        let original = coordinator.register(id: id, owner: try XCTUnwrap(old)) { nil }
        coordinator.retainClosedWindow(id: id, registrationID: original, owner: try XCTUnwrap(old)) {
            await gate.wait(); return true
        }
        try await until { gate.entered }
        let replacement = NSObject()
        var prepared = false
        coordinator.register(id: id, owner: replacement) {
            prepared = true
            return NativeQuitPreparation(hasUnsavedChanges: false, isCurrent: { true }, freeze: { true }, cancel: {}, drain: { true })
        }
        old = nil; gate.release()
        try await until { retired == nil }
        var accepted: Bool?
        XCTAssertEqual(coordinator.requestTermination { accepted = $0 }, .terminateLater)
        try await until { accepted != nil }
        XCTAssertTrue(prepared); XCTAssertEqual(accepted, true)
    }

    func testForeignOwnerOrStaleRegistrationCannotAcquireRetention() async throws {
        let coordinator = NativeQuitCoordinator { _, reply in reply(.dontSave) }, id = UUID()
        var owner: NSObject? = NSObject()
        weak var retained = owner
        let registration = coordinator.register(id: id, owner: try XCTUnwrap(owner)) { nil }
        var invoked = false
        coordinator.retainClosedWindow(id: id, registrationID: registration, owner: NSObject()) { invoked = true; return false }
        coordinator.retainClosedWindow(id: id, registrationID: UUID(), owner: try XCTUnwrap(owner)) { invoked = true; return false }
        owner = nil
        XCTAssertNil(retained); XCTAssertFalse(invoked)
    }

    @MainActor private final class Gate {
        var entered = false
        private var continuation: CheckedContinuation<Void, Never>?
        func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
        func release() { continuation?.resume(); continuation = nil }
    }
}
