import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatSubscriptionMemoryTests: XCTestCase {
    func testCompletedScalarResponseAcceptsHalfSecondRemainingButNewAdmissionDoesNot() throws {
        XCTAssertNoThrow(try NativeChatPaneStore.validateSubscriptionSummaryTimeRemaining(
            .milliseconds(500), startingRequest: false))
        XCTAssertThrowsError(try NativeChatPaneStore.validateSubscriptionSummaryTimeRemaining(
            .milliseconds(500), startingRequest: true))
        XCTAssertNoThrow(try NativeChatPaneStore.validateSubscriptionSummaryTimeRemaining(
            .seconds(1), startingRequest: true))
        for remaining in [Duration.zero, .milliseconds(-1)] {
            XCTAssertThrowsError(try NativeChatPaneStore.validateSubscriptionSummaryTimeRemaining(
                remaining, startingRequest: false))
            XCTAssertThrowsError(try NativeChatPaneStore.validateSubscriptionSummaryTimeRemaining(
                remaining, startingRequest: true))
        }
    }
}

@MainActor
func settleSubscriptionFixtureService(_ service: NativeChatLibraryService) async -> Bool {
    service.beginShutdown()
    return await service.drainShutdown()
}
