import XCTest
@testable import FusionCore

final class NativeChatResponseBufferTests: XCTestCase {
    private let maximum = NativeChatLibraryLimits.maximumMessageBytes

    func testAppendsExactComposedAndDecomposedUTF8WithoutNormalization() throws {
        var buffer = NativeChatResponseBuffer()
        let decomposed = "e\u{301}"
        let composed = "\u{e9}"

        XCTAssertEqual(try buffer.append(decomposed), .appended)
        XCTAssertEqual(try buffer.append(composed), .appended)
        XCTAssertEqual(Array(buffer.snapshot.content.utf8), Array((decomposed + composed).utf8))
        XCTAssertEqual(buffer.snapshot.sequence, 2)
        XCTAssertFalse(buffer.snapshot.isTruncated)
        XCTAssertFalse(buffer.isFrozen)
    }

    func testSnapshotEqualityUsesExactUTF8AndSplitCombiningScalarRemainsExact() throws {
        let decomposed = "e\u{301}"
        let composed = "\u{e9}"
        XCTAssertEqual(decomposed, composed, "Swift String equality is intentionally canonical")

        var decomposedBuffer = NativeChatResponseBuffer()
        var composedBuffer = NativeChatResponseBuffer()
        _ = try decomposedBuffer.append(decomposed)
        _ = try composedBuffer.append(composed)
        XCTAssertEqual(decomposedBuffer.snapshot.sequence, composedBuffer.snapshot.sequence)
        XCTAssertNotEqual(decomposedBuffer.snapshot, composedBuffer.snapshot)

        var split = NativeChatResponseBuffer()
        _ = try split.append("e")
        _ = try split.append("\u{301}")
        XCTAssertEqual(Array(split.snapshot.content.utf8), Array(decomposed.utf8))
        XCTAssertEqual(split.snapshot.sequence, 2)
        XCTAssertFalse(split.snapshot.isTruncated)
    }

    func testOverflowKeepsLongestScalarAlignedEmojiPrefixWithoutOvershoot() throws {
        var buffer = NativeChatResponseBuffer()
        XCTAssertEqual(try buffer.append(String(repeating: "a", count: maximum - 5)), .appended)

        XCTAssertEqual(try buffer.append("a😀x"), .overflowedAndFrozen)
        XCTAssertEqual(buffer.snapshot.content.utf8.count, maximum)
        XCTAssertTrue(buffer.snapshot.content.hasSuffix("a😀"))
        XCTAssertFalse(buffer.snapshot.content.hasSuffix("x"))
        XCTAssertEqual(buffer.snapshot.sequence, 2)
        XCTAssertTrue(buffer.snapshot.isTruncated)
        XCTAssertTrue(buffer.isFrozen)
    }

    func testOverflowBeforeFourByteScalarLeavesOnlyScalarAlignedCapacity() throws {
        var buffer = NativeChatResponseBuffer()
        XCTAssertEqual(try buffer.append(String(repeating: "a", count: maximum - 3)), .appended)
        XCTAssertEqual(try buffer.append("😀tail"), .overflowedAndFrozen)

        XCTAssertEqual(buffer.snapshot.content.utf8.count, maximum - 3)
        XCTAssertFalse(buffer.snapshot.content.contains("😀"))
        XCTAssertTrue(buffer.snapshot.isTruncated)
    }

    func testHugeIncomingDeltaRetainsOnlyTheFixedBoundAndFreezes() throws {
        var buffer = NativeChatResponseBuffer()
        let huge = String(repeating: "z", count: maximum * 128)

        XCTAssertEqual(try buffer.append(huge), .overflowedAndFrozen)
        XCTAssertEqual(buffer.snapshot.content.utf8.count, maximum)
        XCTAssertEqual(buffer.snapshot.content, String(repeating: "z", count: maximum))
        XCTAssertTrue(buffer.snapshot.isTruncated)
        XCTAssertTrue(buffer.isFrozen)
    }

    func testEmptyDeltaDoesNotChangeSequenceTextOrFreezeState() throws {
        var buffer = NativeChatResponseBuffer()
        let before = buffer.snapshot

        XCTAssertEqual(try buffer.append(""), .unchanged)
        XCTAssertEqual(buffer.snapshot, before)
        XCTAssertFalse(buffer.isFrozen)
    }

    func testExplicitFreezeIsIdempotentAndRejectsEveryLateAppend() throws {
        var buffer = NativeChatResponseBuffer()
        XCTAssertEqual(try buffer.append("visible"), .appended)
        let first = buffer.freeze()
        let second = buffer.freeze()

        XCTAssertEqual(first, second)
        XCTAssertEqual(buffer.snapshot, first)
        XCTAssertTrue(buffer.isFrozen)
        for late in ["late", ""] {
            XCTAssertThrowsError(try buffer.append(late)) {
                XCTAssertEqual($0 as? NativeChatResponseBuffer.Rejection, .frozen)
            }
            XCTAssertEqual(buffer.snapshot, first)
        }
    }

    func testExactMaximumRemainsOpenUntilNextScalarFreezesWithoutOvershoot() throws {
        var buffer = NativeChatResponseBuffer()
        let exact = String(repeating: "x", count: maximum)

        XCTAssertEqual(try buffer.append(exact), .appended)
        XCTAssertEqual(buffer.snapshot.content, exact)
        XCTAssertFalse(buffer.snapshot.isTruncated)
        XCTAssertFalse(buffer.isFrozen)

        XCTAssertEqual(try buffer.append("y"), .overflowedAndFrozen)
        XCTAssertEqual(buffer.snapshot.content, exact)
        XCTAssertEqual(buffer.snapshot.content.utf8.count, maximum)
        XCTAssertEqual(buffer.snapshot.sequence, 2)
        XCTAssertTrue(buffer.snapshot.isTruncated)
        XCTAssertTrue(buffer.isFrozen)
    }

    func testSequenceOverflowRejectsBeforeMutationAndNeverWraps() throws {
        var buffer = NativeChatResponseBuffer(initialSequence: UInt64.max)
        let before = buffer.snapshot

        XCTAssertEqual(try buffer.append(""), .unchanged)
        XCTAssertThrowsError(try buffer.append("visible")) {
            XCTAssertEqual($0 as? NativeChatResponseBuffer.Rejection, .sequenceOverflow)
        }
        XCTAssertEqual(buffer.snapshot, before)
        XCTAssertFalse(buffer.isFrozen)
    }
}
