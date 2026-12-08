import XCTest
@testable import FusionMac

final class NativeRuntimeRunRegistryTests: XCTestCase {
    func testCapacityCannotEvictPendingAdmissionOrReleaseUnknownOwner() throws {
        let registry = NativeRuntimeRunRegistry(capacity: 1)
        let first = try registry.reserve("first", legacy: false)
        XCTAssertThrowsError(try registry.reserve("second", legacy: false)) {
            XCTAssertEqual($0 as? NativeRuntimeError, .busy)
        }
        first.close()
        XCTAssertFalse(registry.acknowledge(first))
        XCTAssertTrue(registry.contains(first))
        XCTAssertThrowsError(try registry.reserve("first", legacy: false)) {
            XCTAssertEqual($0 as? NativeRuntimeError, .busy)
        }
    }

    func testLegacyCancellationOverflowClosesLegacyAdmissionWithoutForgettingIDs() throws {
        let registry = NativeRuntimeRunRegistry(capacity: 2)
        XCTAssertNil(registry.legacyCancellation("cancelled-a"))
        XCTAssertNil(registry.legacyCancellation("cancelled-b"))
        XCTAssertNil(registry.legacyCancellation("cancelled-c"))
        for id in ["cancelled-a", "cancelled-b", "cancelled-c", "unseen-legacy"] {
            XCTAssertThrowsError(try registry.reserve(id, legacy: true)) {
                XCTAssertEqual($0 as? NativeRuntimeError, .cancelled)
            }
        }
        // Explicit tickets reserve before cancellation and need no tombstones.
        let explicit = try registry.reserve("explicit", legacy: false)
        XCTAssertTrue(registry.contains(explicit))
    }
}
