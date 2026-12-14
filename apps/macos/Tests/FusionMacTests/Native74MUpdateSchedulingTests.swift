import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class Native74MUpdateSchedulingTests: XCTestCase {
    func testActivationCompletingBeforeStartupDoesNotDuplicateLaunchCheck() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let updates = fixture.controller()
        await updates.checkIfDue() // The first key-window activation can precede SwiftUI's task.
        XCTAssertEqual(Update74MProtocol.count, 1)
        await updates.startAutomaticChecks()
        await fixture.waitForCompletion(1, updates: updates)
        XCTAssertEqual(Update74MProtocol.count, 1, "Startup must not repeat a completed activation check")
        fixture.time.advance(21_600)
        await fixture.waitForCompletion(2, updates: updates)
        updates.checksAutomatically = false
    }

    func test77BLaunchChecksDespiteRecentSuccessThenRunsEverySixHoursWithoutFocus() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.defaults.set(fixture.time.now, forKey: "fusion.native.updates.lastSuccessfulCheck")
        let updates = fixture.controller()
        await updates.startAutomaticChecks()
        XCTAssertEqual(Update74MProtocol.count, 1, "Launch checks even after a recent success")
        await fixture.waitForCompletion(1, updates: updates)
        fixture.time.advance(300)
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(Update74MProtocol.count, 1, "The retired five-minute timer must not run")
        fixture.time.advance(21_299)
        XCTAssertEqual(fixture.time.pendingSleepCount, 1)
        XCTAssertEqual(Update74MProtocol.count, 1)
        fixture.time.advance(1)
        await fixture.waitForCompletion(2, updates: updates)
        XCTAssertEqual(Update74MProtocol.count, 2, "Running app checks at six hours without focus")
        XCTAssertEqual(updates.lastCheck, fixture.time.now)
        updates.checksAutomatically = false
    }

    func testTimerHonorsFailureBackoffAndResumesSixHoursAfterSuccess() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        Update74MProtocol.failure = true
        let updates = fixture.controller()
        await updates.startAutomaticChecks()
        await fixture.waitForCompletion(1, updates: updates)
        fixture.time.advance(3_599)
        XCTAssertEqual(fixture.time.pendingSleepCount, 1)
        XCTAssertEqual(Update74MProtocol.count, 1)
        fixture.time.advance(1)
        await fixture.waitForCompletion(2, updates: updates)
        XCTAssertEqual(Update74MProtocol.count, 2)
        Update74MProtocol.failure = false
        fixture.time.advance(7_199)
        XCTAssertEqual(fixture.time.pendingSleepCount, 1)
        XCTAssertEqual(Update74MProtocol.count, 2)
        fixture.time.advance(1)
        await fixture.waitForCompletion(3, updates: updates)
        XCTAssertEqual(Update74MProtocol.count, 3)
        XCTAssertEqual(updates.lastCheck, fixture.time.now)
        fixture.time.advance(21_600)
        await fixture.waitForCompletion(4, updates: updates)
        XCTAssertEqual(Update74MProtocol.count, 4)
        updates.checksAutomatically = false
    }

    func testEnablingAutomaticChecksHonorsLegacyPendingRetryImmediately() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.defaults.set(fixture.time.now, forKey: "fusion.native.updates.lastSuccessfulCheck")
        fixture.defaults.set(true, forKey: "fusion.native.updates.retryPending")
        fixture.defaults.set(false, forKey: "fusion.native.updates.automatic")
        let updates = fixture.controller()
        await updates.startAutomaticChecks()
        XCTAssertEqual(Update74MProtocol.count, 0)
        updates.checksAutomatically = true
        await fixture.waitForCompletion(1, updates: updates)
        XCTAssertEqual(Update74MProtocol.count, 1, "Legacy pending retry is due when automatic checks are enabled")
        updates.checksAutomatically = false
    }

    func testFocusUsesSixHourSuccessAge() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let updates = fixture.controller()
        await updates.checkNow()
        fixture.time.advance(21_599)
        await updates.checkIfDue()
        XCTAssertEqual(Update74MProtocol.count, 1)
        fixture.time.advance(1)
        await updates.checkIfDue()
        XCTAssertEqual(Update74MProtocol.count, 2)
    }

    func testFailureBackoffSurvivesRelaunchAndSuccessResetsIt() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        Update74MProtocol.failure = true
        var updates = fixture.controller()
        await updates.checkNow()
        for (index, hours) in [1, 2, 4, 6, 6].enumerated() {
            let priorCount = Update74MProtocol.count
            updates = fixture.controller()
            await updates.startAutomaticChecks()
            await updates.checkIfDue()
            XCTAssertEqual(Update74MProtocol.count, priorCount, "Relaunch/focus must honor backoff #\(index)")
            updates.checksAutomatically = false
            fixture.time.advance(Double(hours) * 3_600 - 1)
            updates.checksAutomatically = true
            await updates.checkIfDue()
            XCTAssertEqual(Update74MProtocol.count, priorCount)
            fixture.time.advance(1)
            await updates.checkIfDue()
            XCTAssertEqual(Update74MProtocol.count, priorCount + 1)
            updates.checksAutomatically = false
        }
        Update74MProtocol.failure = false
        await updates.checkNow() // A user's explicit retry bypasses backoff and resets it on success.
        let successfulCount = Update74MProtocol.count
        updates.checksAutomatically = true
        fixture.time.advance(21_599)
        await updates.checkIfDue()
        XCTAssertEqual(Update74MProtocol.count, successfulCount)
        fixture.time.advance(1)
        await updates.checkIfDue()
        XCTAssertEqual(Update74MProtocol.count, successfulCount + 1)
        Update74MProtocol.failure = true
        await updates.checkNow()
        let failedAgainCount = Update74MProtocol.count
        fixture.time.advance(3_600)
        await updates.checkIfDue()
        XCTAssertEqual(Update74MProtocol.count, failedAgainCount + 1, "Success resets the next failure to one hour")
        updates.checksAutomatically = false
    }

    func testAutomaticOffSuppressesLaunchFocusAndTimerButAllowsManual() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let updates = fixture.controller()
        updates.checksAutomatically = false
        await updates.startAutomaticChecks()
        fixture.time.advance(24 * 3_600)
        await updates.checkIfDue()
        XCTAssertEqual(fixture.time.pendingSleepCount, 0)
        XCTAssertEqual(Update74MProtocol.count, 0)
        await updates.checkNow()
        XCTAssertEqual(Update74MProtocol.count, 1)
        updates.checksAutomatically = true
        await fixture.waitForCompletion(1, updates: updates)
        fixture.time.advance(21_600)
        await fixture.waitForCompletion(2, updates: updates)
        XCTAssertEqual(Update74MProtocol.count, 2)
        updates.checksAutomatically = false
        await fixture.waitFor("automatic timer cancelled") { fixture.time.pendingSleepCount == 0 }
        fixture.time.advance(21_600)
        await updates.checkIfDue()
        XCTAssertEqual(Update74MProtocol.count, 2)
    }

    func testHeldManualCheckCancelsPreviouslyArmedTimerAndRearmsAfterCompletion() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let updates = fixture.controller()
        await updates.startAutomaticChecks()
        await fixture.waitForCompletion(1, updates: updates)
        Update74MProtocol.hold = true
        let manual = Task { await updates.checkNow() }
        defer { manual.cancel() }
        await fixture.waitFor("held manual request cancels the armed timer") {
            updates.isChecking && Update74MProtocol.count == 2 && fixture.time.pendingSleepCount == 0
        }
        fixture.time.advance(21_600) // The previous automatic timer would have fired here.
        await updates.checkIfDue()
        await updates.checkNow()
        await updates.startAutomaticChecks()
        XCTAssertEqual(Update74MProtocol.count, 2)
        XCTAssertNil(updates.readyPresentation)
        Update74MProtocol.hold = false
        Update74MProtocol.finishHeld()
        await manual.value
        await fixture.waitForCompletion(2, updates: updates)
        fixture.time.advance(21_600)
        await fixture.waitForCompletion(3, updates: updates)
        XCTAssertEqual(updates.lastCheck, fixture.time.now)
        updates.checksAutomatically = false
    }

    func testConcurrentLaunchFocusTimerAndManualAreSingleFlight() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        Update74MProtocol.hold = true
        let updates = fixture.controller()
        let first = Task { await updates.startAutomaticChecks() }
        defer { first.cancel() }
        await fixture.waitFor("held launch request") { updates.isChecking && Update74MProtocol.count == 1 }
        XCTAssertTrue(updates.isChecking)
        await updates.startAutomaticChecks()
        await updates.checkIfDue()
        await updates.checkNow()
        fixture.time.advance(21_600)
        XCTAssertEqual(fixture.time.pendingSleepCount, 0)
        XCTAssertEqual(Update74MProtocol.count, 1)
        XCTAssertNil(updates.readyPresentation)
        Update74MProtocol.finishHeld()
        await first.value
        XCTAssertFalse(updates.isChecking)
        XCTAssertNil(updates.readyPresentation)
        updates.checksAutomatically = false
    }
}

@MainActor private final class Fixture {
    let suite = "Fusion74MUpdate-\(UUID())"
    let defaults: UserDefaults
    let time = Update74MFakeClock()
    init() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        Update74MProtocol.reset()
    }
    func controller() -> NativeUpdateController {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Update74MProtocol.self]
        let root = FileManager.default.temporaryDirectory
        return NativeUpdateController(feed: NativeUpdateFeed(configuration: configuration),
            feedURL: URL(string: "https://fusion-update-74m.invalid/manifest"), installedAppURL: root,
            stagingParent: root, updaterScript: nil, defaults: defaults, currentBuild: 999,
            clock: NativeUpdateClock(now: { self.time.now }, sleep: { try await self.time.sleep($0) }),
            terminate: { XCTFail("A check must never install or terminate") })
    }
    func waitForCompletion(_ requests: Int, updates: NativeUpdateController,
                           file: StaticString = #filePath, line: UInt = #line) async {
        await waitFor("\(requests) completed requests and one armed timer", file: file, line: line) {
            Update74MProtocol.count == requests && !updates.isChecking && self.time.pendingSleepCount == 1
        }
    }
    func waitFor(_ description: String, file: StaticString = #filePath, line: UInt = #line,
                 condition: () -> Bool) async {
        // Bound URLSession/cancellation delivery by a real timeout; fake scheduling time advances only explicitly.
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(condition(), "Timed out waiting for \(description)", file: file, line: line)
    }
    func close() { defaults.removePersistentDomain(forName: suite) }
}

@MainActor private final class Update74MFakeClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var waiters: [UUID: (Date, CheckedContinuation<Void, Error>)] = [:]
    var pendingSleepCount: Int { waiters.count }
    func advance(_ seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
        for (id, waiter) in waiters where waiter.0 <= now {
            waiters.removeValue(forKey: id)?.1.resume()
        }
    }
    func sleep(_ seconds: TimeInterval) async throws {
        if seconds <= 0 { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                waiters[id] = (now.addingTimeInterval(seconds), continuation)
            }
        } onCancel: {
            Task { @MainActor in self.waiters.removeValue(forKey: id)?.1.resume(throwing: CancellationError()) }
        }
    }
}

private final class Update74MProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests = 0
    nonisolated(unsafe) private static var failing = false
    nonisolated(unsafe) private static var holding = false
    nonisolated(unsafe) private static var held: Update74MProtocol?
    static var count: Int { lock.withLock { requests } }
    static var failure: Bool { get { lock.withLock { failing } } set { lock.withLock { failing = newValue } } }
    static var hold: Bool { get { lock.withLock { holding } } set { lock.withLock { holding = newValue } } }
    static func reset() { lock.withLock { requests = 0; failing = false; holding = false; held = nil } }
    static func finishHeld() {
        let pending = lock.withLock { let pending = held; held = nil; return pending }
        pending?.respond(failure: false)
    }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "fusion-update-74m.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (failure, hold) = Self.lock.withLock {
            Self.requests += 1
            if Self.holding { Self.held = self }
            return (Self.failing, Self.holding)
        }
        if !hold { respond(failure: failure) }
    }
    private func respond(failure: Bool) {
        if failure { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return }
        let body = Data(#"{"version":"0.1.399","build":431,"dmg_url":"https://example.com/update.dmg","dmg_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","dmg_size":1,"minimum_macos":"14.0","release_notes":""}"#.utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
