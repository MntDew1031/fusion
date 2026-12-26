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

    func testReplyTextLeavesTheRoomThatShortMessagesNeeded() {
        var traffic = NativeDeviceLinkTraffic()
        let pause = { traffic.replyPause(now: $0) / .milliseconds(1) }
        XCTAssertLessThan(pause(0), 1_600, "A quiet link keeps its usual pace")
        for time in 0..<14 { traffic.recordShortMessage(at: Int64(time) * 4_000) }
        // 48 a minute, less 14 used and 6 spare, leaves 28 pieces.
        XCTAssertEqual(pause(56_000), 60_000 / 28, accuracy: 1)
        XCTAssertLessThan(pause(120_000), 1_600, "Only the last minute counts")
        for _ in 0..<64 { traffic.recordShortMessage(at: 120_000) }
        XCTAssertEqual(pause(120_000), 5_000, accuracy: 1, "A burst slows the text down, and never stops it")
    }

    func testAShortMessageIsRetriedSoonerForAMinuteAndNotForHours() {
        var traffic = NativeDeviceLinkTraffic()
        XCTAssertFalse(traffic.shortMessageWaits(now: 0))
        traffic.queuedShortMessage(at: 1_000)
        XCTAssertTrue(traffic.shortMessageWaits(now: 61_000), "The relay's minute has ended by then")
        XCTAssertFalse(traffic.shortMessageWaits(now: 80_000), "The phone is away. Its next request counts as new")
        traffic.queuedShortMessage(at: 90_000)
        XCTAssertTrue(traffic.shortMessageWaits(now: 90_000))
        traffic.queueIsEmpty()
        XCTAssertFalse(traffic.shortMessageWaits(now: 90_000))
    }
}
