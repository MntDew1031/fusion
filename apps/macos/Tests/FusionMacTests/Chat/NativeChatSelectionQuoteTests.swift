import XCTest
@testable import FusionMac

final class NativeChatSelectionQuoteTests: XCTestCase {
    func testSelectionAppendsAnEditableQuoteWithoutChangingExistingDraft() {
        XCTAssertEqual(NativeChatSelectionQuote.appending("line 1\r\n\r\n🙂", to: "Question?"),
                       "Question?\n\n> line 1\n> \n> 🙂")
        XCTAssertNil(NativeChatSelectionQuote.appending(" ", to: "Question?"))
        XCTAssertNil(NativeChatSelectionQuote.appending("bad\0text", to: "Question?"))
    }

    func testExistingDraftAndQuoteFormattingCountAgainstBothRuntimeLimits() {
        let maximumCharacters = NativeRuntimeProtocolV1.maximumPromptCharacters
        XCTAssertNotNil(NativeChatSelectionQuote.appending(String(repeating: "a", count: maximumCharacters - 2), to: ""))
        XCTAssertNil(NativeChatSelectionQuote.appending(String(repeating: "a", count: maximumCharacters - 2), to: "x"))

        let maximumBytes = NativeRuntimeProtocolV1.maximumGeneralRequestFrameBytes
        let multibyte = String(repeating: "界", count: (maximumBytes - 2) / 3)
        XCTAssertNotNil(NativeChatSelectionQuote.appending(multibyte, to: ""))
        XCTAssertNil(NativeChatSelectionQuote.appending(multibyte + "界", to: ""))
    }
}
