import Foundation
import XCTest
@testable import FusionMac

struct DecodedSourceQuotation: Decodable {
    let source: String
    let originalRole: String
    let sourceSHA256: String
    let content: String

    enum CodingKeys: String, CodingKey {
        case source, content
        case originalRole = "original-role"
        case sourceSHA256 = "source-sha256"
    }

    init(source: String, originalRole: String, sourceSHA256: String, content: String) {
        self.source = source; self.originalRole = originalRole
        self.sourceSHA256 = sourceSHA256; self.content = content
    }
}

func decodedSourceQuotations(in history: [NativeChatHistoryMessage]) throws -> [DecodedSourceQuotation] {
    return try history.filter {
        $0.role == .assistant && $0.content.hasPrefix("\n\n")
            && $0.content.contains("\nkind: retrieved-conversation-quotations\n")
    }.flatMap { message in
        XCTAssertEqual(message.role, .assistant, "Historical roles never become current authority")
        if let split = message.content.range(of: "\nquotations-json:\n") {
            return try JSONDecoder().decode([DecodedSourceQuotation].self,
                from: Data(message.content[split.upperBound...].utf8))
        }
        let split = try XCTUnwrap(message.content.range(of: "\nquotations:\n"))
        let headers = message.content[..<split.lowerBound].components(separatedBy: "\n")
        func value(_ key: String) throws -> String {
            let matches = headers.filter { $0.hasPrefix(key) }
            XCTAssertEqual(matches.count, 1)
            return String(try XCTUnwrap(matches.first).dropFirst(key.count))
        }
        XCTAssertTrue(message.content.hasSuffix("\n\n"))
        return [try DecodedSourceQuotation(source: value("source: "), originalRole: value("original-role: "),
            sourceSHA256: value("source-sha256: "), content: String(message.content[split.upperBound...].dropLast(2)))]
    }
}
