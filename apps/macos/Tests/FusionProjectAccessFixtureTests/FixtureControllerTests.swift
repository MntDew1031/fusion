import AppKit
import XCTest
@testable import FusionProjectAccessFixture

@MainActor
final class FixtureControllerTests: XCTestCase {
    private func input() throws -> FixtureInput {
        let id = UUID(uuidString: "ABCDEF01-2345-6789-ABCD-EF0123456789")!
        return try FixtureInput(fixtureID: id,
            selectedPath: "/Users/synthetic/checkout/apps/macos/.build/project-access-fixture-inputs/FusionProjectAccessFixture-\(id.uuidString)/selected",
            selectedDevice: 1, selectedInode: 2)
    }

    func testPickerValidatorRejectsParentSiblingAndOthersBeforeOpenWithoutShowingPanel() throws {
        let input = try input(), validator = FixturePickerValidator(input: input)
        XCTAssertTrue(validator.responds(to: #selector(NSOpenSavePanelDelegate.panel(_:validate:))))
        XCTAssertNoThrow(try validator.panel(NSObject(), validate: input.selectedURL))
        for url in [input.selectedURL.deletingLastPathComponent(), URL(fileURLWithPath: input.siblingPath),
                    URL(fileURLWithPath: "/other/selected"), URL(string: "https://example.invalid/selected")!] {
            XCTAssertThrowsError(try validator.panel(NSObject(), validate: url)) { error in
                XCTAssertEqual((error as NSError).domain, "FusionProjectAccessFixture.Picker")
                XCTAssertFalse(error.localizedDescription.contains("/Users/"))
            }
        }
    }

    func testClosingWaitsForBusyActionThenUnconditionalBarrierAndIgnoresLateSnapshot() async {
        let session = GatedFixtureSession(holdRead: true, holdClose: true)
        let controller = FixtureController(input: nil, session: session)
        let action = Task { await controller.perform(.readSelected) }
        await session.wait(for: "read-start")
        let close = controller.beginClosing()
        XCTAssertTrue(controller.closing)
        XCTAssertFalse(controller.canAct)
        await controller.perform(.probeReadOnly)
        let beforeRelease = await session.events()
        XCTAssertEqual(beforeRelease, ["read-start"])
        await session.releaseRead()
        await session.wait(for: "close-start")
        XCTAssertFalse(controller.closed)
        await controller.perform(.readSibling)
        await session.releaseClose()
        let completed = await close.value
        await action.value
        XCTAssertTrue(completed); XCTAssertTrue(controller.closed)
        XCTAssertNil(controller.snapshot.selection)
        XCTAssertEqual(controller.snapshot.counters.active, 0)
        let events = await session.events()
        XCTAssertEqual(events, ["read-start", "read-end", "close-start", "close-end"])
    }

    func testQueuedActionCannotStartAfterSynchronousClosingClaim() async {
        let session = GatedFixtureSession(holdClose: true)
        let controller = FixtureController(input: nil, session: session)
        let lateAction = Task { await controller.perform(.readSelected) }
        let close = controller.beginClosing() // No suspension between enqueue and claim.
        XCTAssertTrue(controller.closing)
        await session.wait(for: "close-start")
        await lateAction.value
        let events = await session.events()
        XCTAssertEqual(events, ["close-start"])
        await session.releaseClose()
        let completed = await close.value
        XCTAssertTrue(completed)
    }

    func testDuplicateClosingJoinsOneBarrierAndLatePickerCallbackIsIgnored() async throws {
        let input = try input(), session = GatedFixtureSession(holdClose: true)
        let controller = FixtureController(input: input, session: session)
        let first = controller.beginClosing(), second = controller.beginClosing()
        XCTAssertFalse(controller.acceptPickerCallback(input.selectedURL))
        await session.wait(for: "close-start")
        let events = await session.events()
        XCTAssertEqual(events, ["close-start"])
        await session.releaseClose()
        let firstComplete = await first.value, secondComplete = await second.value
        XCTAssertTrue(firstComplete); XCTAssertTrue(secondComplete)
        XCTAssertFalse(controller.acceptPickerCallback(input.selectedURL))
        XCTAssertFalse(controller.invalidIsolation)
    }

    func testUnexpectedAcceptedURLPoisonsFurtherIsolationProbesAndSurvivesClose() async throws {
        let input = try input(), session = GatedFixtureSession()
        let controller = FixtureController(input: input, session: session)
        XCTAssertFalse(controller.acceptPickerCallback(input.selectedURL.deletingLastPathComponent()))
        XCTAssertTrue(controller.invalidIsolation)
        XCTAssertFalse(controller.acceptPickerCallback(input.selectedURL))
        await controller.perform(.probeReadOnly)
        await controller.perform(.readSibling)
        let beforeClose = await session.events()
        XCTAssertTrue(beforeClose.isEmpty)
        await controller.perform(.close) // Visible cleanup remains permitted.
        XCTAssertTrue(controller.snapshot.events.contains { $0.contains("INVALID ISOLATION") })
        let close = controller.beginClosing()
        let completed = await close.value
        XCTAssertTrue(completed)
        XCTAssertTrue(controller.snapshot.events.contains { $0.contains("INVALID ISOLATION") })
    }

    func testUnbalancedCloseDoesNotAuthorizeWindowOrAppTermination() async {
        let session = GatedFixtureSession(unbalancedClose: true)
        let controller = FixtureController(input: nil, session: session)
        let completed = await controller.beginClosing().value
        XCTAssertFalse(completed); XCTAssertFalse(controller.closed)
        XCTAssertTrue(controller.closing)
        XCTAssertFalse(controller.canAct)
        XCTAssertTrue(controller.snapshot.events.contains { $0.contains("termination was not approved") })
    }
}

/// Controllable session, no filesystem, NSOpenPanel, native scope or sleeps.
private actor GatedFixtureSession: FixtureSessionServing {
    private var holdRead: Bool
    private var holdClose: Bool
    private let unbalancedClose: Bool
    private var log: [String] = []
    private var readContinuation: CheckedContinuation<Void, Never>?
    private var closeContinuation: CheckedContinuation<Void, Never>?
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    init(holdRead: Bool = false, holdClose: Bool = false, unbalancedClose: Bool = false) {
        self.holdRead = holdRead; self.holdClose = holdClose; self.unbalancedClose = unbalancedClose
    }
    func events() -> [String] { log }
    func wait(for name: String) async {
        if log.contains(name) { return }
        await withCheckedContinuation { waiters[name, default: []].append($0) }
    }
    func releaseRead() { holdRead = false; readContinuation?.resume(); readContinuation = nil }
    func releaseClose() { holdClose = false; closeContinuation?.resume(); closeContinuation = nil }
    func perform(_ action: FixtureAction) async -> FixtureSnapshot {
        switch action {
        case .readSelected:
            entered("read-start")
            if holdRead { await withCheckedContinuation { readContinuation = $0 } }
            entered("read-end")
            return FixtureSnapshot(counters: .init(attempts: 1, starts: 1), selection: "synthetic-old-selection")
        case .close:
            entered("close-start")
            if holdClose { await withCheckedContinuation { closeContinuation = $0 } }
            entered("close-end")
            return FixtureSnapshot(counters: .init(attempts: 1, starts: 1, stops: unbalancedClose ? 0 : 1))
        default:
            entered("unexpected-action")
            return FixtureSnapshot()
        }
    }
    private func entered(_ name: String) {
        log.append(name)
        for waiter in waiters.removeValue(forKey: name) ?? [] { waiter.resume() }
    }
}
