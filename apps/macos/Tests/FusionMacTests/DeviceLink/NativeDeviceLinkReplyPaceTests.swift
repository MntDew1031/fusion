import XCTest
@testable import FusionMac

@MainActor
final class NativeDeviceLinkReplyPaceTests: XCTestCase {
    func testEveryChatGetsItsIntervalFromTheRelaysLimits() {
        let seconds = { (link: Int, all: Int) in NativeDeviceLinkHost.replyInterval(chatsOnLink: link, allChats: all) }
        XCTAssertEqual(seconds(1, 1), .milliseconds(1_600))
        XCTAssertEqual(seconds(1, 3), .milliseconds(2_250))
        XCTAssertEqual(seconds(3, 3), .milliseconds(4_500))
        XCTAssertEqual(seconds(2, 6), .milliseconds(4_500))
        XCTAssertEqual(seconds(6, 6), .seconds(9))
    }
}
