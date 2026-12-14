import Foundation
import XCTest
@testable import FusionMac

@MainActor final class NativeFormatterAvailabilityTests: XCTestCase {
    func testSwiftProbeIsOffMainOnceAndCheckingDisablesOnlySwift() async throws {
        let recorder = FormatterProbeRecorder()
        defer { recorder.release() }
        let availability = NativeSwiftFormatAvailability(probe: { recorder.run() })
        XCTAssertEqual(availability.status, .unknown)
        XCTAssertEqual(NativeDocumentFormatter.unavailableReason(fileName: "file.swift", text: "let x=1",
            availability: availability), "Checking for Swift formatter…")
        XCTAssertNil(NativeDocumentFormatter.unavailableReason(fileName: "file.json", text: "{}",
            availability: availability))

        availability.startIfNeeded()
        availability.startIfNeeded()
        XCTAssertEqual(availability.status, .checking)
        for _ in 0..<100 where recorder.calls == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(recorder.calls, 1)
        XCTAssertFalse(recorder.wasMainThread)
        recorder.release()
        for _ in 0..<100 where availability.status != .available {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(availability.status, .available)
        XCTAssertNil(NativeDocumentFormatter.unavailableReason(fileName: "file.swift", text: "let x=1",
            availability: availability))
        availability.startIfNeeded()
        XCTAssertEqual(recorder.calls, 1)
    }

    func testFailedProbeExplainsUnavailableToolchainWithoutRetrying() async throws {
        let recorder = FormatterProbeRecorder(result: false)
        let availability = NativeSwiftFormatAvailability(probe: { recorder.run() })
        availability.startIfNeeded()
        for _ in 0..<100 where availability.status != .unavailable {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(availability.status, .unavailable)
        XCTAssertEqual(NativeDocumentFormatter.unavailableReason(fileName: "file.swift", text: "let x=1",
            availability: availability), "Swift formatting requires an installed Swift toolchain.")
        availability.startIfNeeded()
        XCTAssertEqual(recorder.calls, 1)
    }
}

private final class FormatterProbeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private let result: Bool
    private var count = 0
    private var ranOnMain = false
    init(result: Bool = true) { self.result = result }
    var calls: Int { lock.withLock { count } }
    var wasMainThread: Bool { lock.withLock { ranOnMain } }
    func run() -> Bool {
        lock.withLock { count += 1; ranOnMain = Thread.isMainThread }
        if result { gate.wait() }
        return result
    }
    func release() { gate.signal() }
}
