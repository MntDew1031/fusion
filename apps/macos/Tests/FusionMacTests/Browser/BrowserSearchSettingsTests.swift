import Foundation
import XCTest
@testable import FusionMac

final class BrowserSearchSettingsTests: XCTestCase {
    func testSearchAndAddressResolveWithoutTreatingLocalPreviewAsSearch() throws {
        XCTAssertEqual(try BrowserSearchEngine.duckDuckGo.resolve("two words").get().absoluteString,
                       "https://duckduckgo.com/?q=two%20words")
        XCTAssertEqual(try BrowserSearchEngine.google.resolve("swift webkit").get().absoluteString,
                       "https://www.google.com/search?q=swift%20webkit")
        XCTAssertEqual(try BrowserSearchEngine.duckDuckGo.resolve("what is example.com").get().absoluteString,
                       "https://duckduckgo.com/?q=what%20is%20example.com")
        XCTAssertEqual(try BrowserSearchEngine.google.resolve("Swift 6.2 examples").get().absoluteString,
                       "https://www.google.com/search?q=Swift%206.2%20examples")
        XCTAssertEqual(try BrowserSearchEngine.duckDuckGo.resolve("localhost:3000").get().absoluteString,
                       "http://localhost:3000")
        XCTAssertEqual(try BrowserSearchEngine.duckDuckGo.resolve("example.com/path").get().absoluteString,
                       "https://example.com/path")
        XCTAssertEqual(try BrowserSearchEngine.duckDuckGo.resolve("http://intranet/path").get().absoluteString,
                       "http://intranet/path")
    }

    func testSearchCannotTurnUnsafeAddressIntoQuery() {
        for input in ["file:///etc/passwd", "javascript:alert(1)", "https://user:secret@example.com", "hello\nworld"] {
            guard case .failure = BrowserSearchEngine.duckDuckGo.resolve(input) else {
                return XCTFail("Unsafe browser input accepted: \(input)")
            }
        }
    }
}
