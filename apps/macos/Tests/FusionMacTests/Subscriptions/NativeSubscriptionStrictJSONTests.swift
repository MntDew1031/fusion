import Foundation
import XCTest
@testable import FusionMac

final class NativeSubscriptionStrictJSONTests: XCTestCase {
    func testRejectsDuplicateKeysBeforeLossyDecoding() throws {
        for text in [#"{"path":"a","path":"b"}"#, #"{"path":"a","p\u0061th":"b"}"#,
                     #"{"a":[{"path":1,"path":2}]}"#] {
            XCTAssertThrowsError(try NativeSubscriptionStrictJSON.validate(Data(text.utf8)))
        }
        try NativeSubscriptionStrictJSON.validate(Data(#"{"é":1,"e\u0301":2}"#.utf8))
    }
    func testSyntaxUnicodeAndDepthBounds() throws {
        for text in ["", "01", "+1", "NaN", "Infinity", "1.", "1e", "true false", "[1,]", "{\"a\":1,}",
                     #""\uD800""#, #""\uDC00""#, #""\uD800\u0041""#, "\u{FEFF}{}", "\"\u{0001}\""] {
            XCTAssertThrowsError(try NativeSubscriptionStrictJSON.validate(Data(text.utf8)), text)
        }
        XCTAssertThrowsError(try NativeSubscriptionStrictJSON.validate(Data([34, 255, 34])))
        for text in ["-12.3e+4", "true", "null", #""\uD83D\uDE00""#, "[\"😀\",false,{}]"] {
            try NativeSubscriptionStrictJSON.validate(Data(text.utf8))
        }
        try NativeSubscriptionStrictJSON.validate(Data((String(repeating: "[", count: 64) + "0" + String(repeating: "]", count: 64)).utf8))
        XCTAssertThrowsError(try NativeSubscriptionStrictJSON.validate(Data((String(repeating: "[", count: 65) + "0" + String(repeating: "]", count: 65)).utf8)))
        XCTAssertThrowsError(try NativeSubscriptionStrictJSON.validate(Data("{}".utf8), maximumBytes: 1))
    }
    func testIDsAreByteExactAndRPCTypeDistinct() throws {
        let first = try NativeSubscriptionOpaqueID("\u{e9}"), second = try NativeSubscriptionOpaqueID("e\u{301}")
        XCTAssertEqual(first.string, second.string, "Swift's canonical equality is precisely what the wrapper must avoid")
        XCTAssertNotEqual(first, second); XCTAssertEqual(Set([first, second]).count, 2)
        XCTAssertNotEqual(NativeSubscriptionRPCID.integer(0), .string(try .init("0")))
        XCTAssertThrowsError(try NativeSubscriptionOpaqueID(""))
        XCTAssertThrowsError(try NativeSubscriptionOpaqueID("x\n"))
        XCTAssertThrowsError(try NativeSubscriptionOpaqueID(String(repeating: "😀", count: 65)))
    }
}
