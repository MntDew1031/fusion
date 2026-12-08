import XCTest
@testable import FusionCore

final class ProjectLimitsTests: XCTestCase {
    func testEveryFrozenCeilingIsAvailableToSharedRuntimeOwners() {
        XCTAssertEqual(ProjectLimits.maximumRememberedGrants, 128)
        XCTAssertEqual(ProjectLimits.maximumBookmarkBytes, 65_536)
        XCTAssertEqual(ProjectLimits.maximumDocumentBytes, 8_388_608)
        XCTAssertEqual(ProjectLimits.maximumGrantDisplayNameBytes, 4096)
        XCTAssertEqual(ProjectLimits.maximumActiveEnumerationsPerWindow, 2)
        XCTAssertEqual(ProjectLimits.maximumActiveEnumerations, 4)
        XCTAssertEqual(ProjectLimits.maximumQueuedEnumerationsPerWindow, 8)
        XCTAssertEqual(ProjectLimits.maximumQueuedEnumerations, 32)
        XCTAssertEqual(ProjectLimits.maximumActiveRootScopes, 32)
        XCTAssertEqual(ProjectLimits.maximumCursorsPerWindow, 8)
        XCTAssertEqual(ProjectLimits.maximumCursors, 32)
        XCTAssertEqual(ProjectLimits.maximumFileDescriptors, 96)
        XCTAssertEqual(ProjectLimits.maximumPathDepth, 64)
        XCTAssertEqual(ProjectLimits.maximumNameBytes, 1024)
        XCTAssertEqual(ProjectLimits.maximumRelativePathBytes, 16_384)
        XCTAssertEqual(ProjectLimits.maximumPageEntries, 256)
        XCTAssertEqual(ProjectLimits.maximumRawEntriesPerPage, 4096)
        XCTAssertEqual(ProjectLimits.pageWorkBudgetMilliseconds, 50)
        XCTAssertEqual(ProjectLimits.cancellationCheckStride, 64)
        XCTAssertEqual(ProjectLimits.maximumLoadedNodesPerWindow, 20_000)
        XCTAssertEqual(ProjectLimits.maximumLoadedNodes, 60_000)
        XCTAssertEqual(ProjectLimits.maximumRetainedPayloadBytes, 67_108_864)
    }
}
