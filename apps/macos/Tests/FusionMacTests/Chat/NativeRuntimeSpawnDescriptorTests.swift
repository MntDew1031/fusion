import Darwin
import XCTest
@testable import FusionMac

final class NativeRuntimeSpawnDescriptorTests: XCTestCase {
    func testOwnedDuplicatesCloseOnceIncludingPartialSpawnPreparation() throws {
        let owner = NativeRuntimeSpawnDescriptorOwner()
        XCTAssertEqual(owner.state, .settled)
        let descriptor = Darwin.open("/dev/null", O_RDONLY)
        XCTAssertGreaterThanOrEqual(descriptor, 3)
        guard descriptor >= 3 else { return }
        owner.adopt(descriptor)
        XCTAssertEqual(owner.state, .pending)
        owner.closeAll()
        XCTAssertEqual(owner.state, .settled)
        XCTAssertEqual(Darwin.fcntl(descriptor, F_GETFD), -1)
        XCTAssertEqual(errno, EBADF)
        // Open another descriptor (which may reuse the numeric slot). Repeated
        // cleanup must leave this unrelated descriptor open.
        let replacement = Darwin.open("/dev/null", O_RDONLY)
        XCTAssertGreaterThanOrEqual(replacement, 3)
        guard replacement >= 3 else { return }
        defer { Darwin.close(replacement) }
        owner.closeAll()
        XCTAssertGreaterThanOrEqual(Darwin.fcntl(replacement, F_GETFD), 0)
    }

    func testUncertainCloseNeverRetriesOrBecomesSettled() throws {
        let calls = SpawnCloseCount()
        let owner = NativeRuntimeSpawnDescriptorOwner { descriptor in
            calls.increment()
            _ = Darwin.close(descriptor)
            // Simulate an uncertain close result after releasing the descriptor.
            return -1
        }
        let descriptor = Darwin.open("/dev/null", O_RDONLY)
        XCTAssertGreaterThanOrEqual(descriptor, 3)
        guard descriptor >= 3 else { return }
        owner.adopt(descriptor)
        owner.closeAll()
        XCTAssertEqual(owner.state, .ownershipUnknown)
        let replacement = Darwin.open("/dev/null", O_RDONLY)
        XCTAssertGreaterThanOrEqual(replacement, 3)
        guard replacement >= 3 else { return }
        defer { Darwin.close(replacement) }
        owner.closeAll()
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(owner.state, .ownershipUnknown)
        XCTAssertGreaterThanOrEqual(Darwin.fcntl(replacement, F_GETFD), 0)
    }
}

private final class SpawnCloseCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
