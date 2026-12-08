import Foundation
import XCTest
@testable import FusionMac

final class FakeLocalNetworkProbeConnection: NativeLocalNetworkProbeConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var started = 0
    private var cancelled = 0
    private var handler: (@Sendable (NativeLocalNetworkProbeResult) -> Void)?
    let initial: NativeLocalNetworkProbeResult?
    init(_ initial: NativeLocalNetworkProbeResult? = nil) { self.initial = initial }
    func start(queue: DispatchQueue, update: @escaping @Sendable (NativeLocalNetworkProbeResult) -> Void) {
        lock.lock(); started += 1; handler = update; lock.unlock()
        if let initial { update(initial) }
    }
    func cancel() { lock.lock(); cancelled += 1; lock.unlock() }
    func snapshot() -> (started: Int, cancelled: Int) {
        lock.lock(); defer { lock.unlock() }; return (started, cancelled)
    }
    func emit(_ result: NativeLocalNetworkProbeResult) {
        lock.lock(); let callback = handler; lock.unlock(); callback?(result)
    }
}

final class NativeLocalNetworkProbeTests: XCTestCase {
    private let url = URL(string: "http://10.168.1.146:31031/v1/models")!
    func testDeniedAndReadyFinishOnceAndAlwaysCancelConnection() async {
        for expected in [NativeLocalNetworkProbeResult.denied, .ready] {
            let connection = FakeLocalNetworkProbeConnection(expected)
            let probe = NativeLocalNetworkProbe(factory: { host, port in
                XCTAssertEqual(host, "10.168.1.146"); XCTAssertEqual(port, 31031)
                return connection
            })
            let result = await probe.check(url: url)
            XCTAssertEqual(result, expected)
            connection.emit(.inconclusive)
            XCTAssertEqual(connection.snapshot().started, 1)
            XCTAssertEqual(connection.snapshot().cancelled, 1)
        }
    }
    func testConnectivityWaitSurvivesTransientDenialAndStillHasBoundedCancellation() async throws {
        let connection = FakeLocalNetworkProbeConnection(.denied)
        let probe = NativeLocalNetworkProbe(factory: { _, _ in connection })
        let url = self.url
        let pending = Task { await probe.check(url: url, waitForConnectivity: true) }
        for _ in 0..<100 where connection.snapshot().started == 0 { try await Task.sleep(for: .milliseconds(5)) }
        connection.emit(.ready)
        let result = await pending.value
        XCTAssertEqual(result, .ready)
        XCTAssertEqual(connection.snapshot().cancelled, 1)

        let denied = FakeLocalNetworkProbeConnection(.denied)
        let start = ContinuousClock.now
        let timedOut = await NativeLocalNetworkProbe(factory: { _, _ in denied })
            .check(url: url, waitForConnectivity: true)
        XCTAssertEqual(timedOut, .inconclusive)
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        XCTAssertEqual(denied.snapshot().cancelled, 1)
    }
    func testSilentConnectionTimesOutWithinOneSecondBudget() async {
        let connection = FakeLocalNetworkProbeConnection()
        let start = ContinuousClock.now
        let result = await NativeLocalNetworkProbe(factory: { _, _ in connection }).check(url: url)
        XCTAssertEqual(result, .inconclusive)
        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(900))
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        XCTAssertEqual(connection.snapshot().cancelled, 1)
    }
    func testCancellationBeforeAndDuringProbeNeverLeaksConnection() async throws {
        let connection = FakeLocalNetworkProbeConnection()
        let probe = NativeLocalNetworkProbe(factory: { _, _ in connection })
        let url = self.url
        let before = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await probe.check(url: url)
        }
        let beforeResult = await before.value
        XCTAssertEqual(beforeResult, .cancelled)
        XCTAssertEqual(connection.snapshot().started, 0)
        let during = Task { await probe.check(url: url) }
        for _ in 0..<100 where connection.snapshot().started == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(connection.snapshot().started, 1)
        during.cancel()
        let duringResult = await during.value
        XCTAssertEqual(duringResult, .cancelled)
        XCTAssertEqual(connection.snapshot().cancelled, 1)
        connection.emit(.denied)
        XCTAssertEqual(connection.snapshot().cancelled, 1)
    }
    func testPublicAndCredentialBearingEndpointsCannotCreateAConnection() async {
        let connection = FakeLocalNetworkProbeConnection(.ready)
        let probe = NativeLocalNetworkProbe(factory: { _, _ in XCTFail("Forbidden endpoint reached adapter"); return connection })
        for value in ["https://example.com/v1", "https://8.8.8.8/v1", "http://user:secret@10.168.1.1/v1"] {
            let result = await probe.check(url: URL(string: value)!)
            XCTAssertEqual(result, .inconclusive)
        }
        XCTAssertEqual(connection.snapshot().started, 0)
    }
}
