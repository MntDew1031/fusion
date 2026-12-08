import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeSubscriptionAdapterSerializationTests: XCTestCase {
    func testReceiptBearingFolderPurposeSurvivesBothNativeSerializersByteForByte() throws {
        let receipt = "Native facts: write \\\"report\\\" succeeded; cafe\u{301} remains pending."
        let threadID = UUID(), boundary = UUID()
        let source = ["inspect_manifest e\u{301} was proposed.", "Correction: it never started.",
                      "Historical text\n" + String(repeating: "\t", count: 16_000),
                      "Later user correction after the escaping-heavy source.",
                      "Later assistant acknowledgement; still not native verification."]
        let quotations = try source.enumerated().map { index, text in
            NativeChatCoveredSourceContext.Quotation(context: try NativeChatRetrievedContext(
                sourceID: "thread:\(threadID.uuidString)/message:\(index == source.count - 1 ? boundary.uuidString : UUID().uuidString)",
                sourceDigest: Data(SHA256.hash(data: Data(text.utf8))),
                content: "source-utf16-range: 0,\(text.utf16.count)\n\(text)"),
                originalRole: index == 1 || index == 4 ? .assistant : .user)
        }
        let packed = try XCTUnwrap(NativeChatContextAssembly.conversationMessages(for: quotations,
            throughMessageID: boundary))
        XCTAssertEqual(packed.count, 3, "Packing resumes after the escaping-heavy legacy record")
        XCTAssertTrue(packed[0].content.contains("representation: ordered-source-json-v1"))
        XCTAssertFalse(packed[1].content.contains("representation: ordered-source-json-v1"))
        XCTAssertTrue(packed[2].content.contains("representation: ordered-source-json-v1"))
        let decodedOriginals = try decodedSourceQuotations(in: packed)
        XCTAssertEqual(decodedOriginals.count, source.count)
        for (decoded, original) in zip(decodedOriginals, quotations) {
            XCTAssertEqual(decoded.source, original.context.sourceID)
            XCTAssertEqual(decoded.originalRole, original.originalRole.rawValue)
            XCTAssertEqual(decoded.sourceSHA256, original.context.sourceDigest
                .map { String(format: "%02x", $0) }.joined())
            XCTAssertEqual(Data(decoded.content.utf8), Data(original.context.content.utf8))
        }
        let history = [NativeChatHistoryMessage(role: .assistant, content: "Lossy caf\u{e9} orientation"),
                       .init(role: .assistant, content: receipt)] + packed
            + [.init(role: .user, content: "Earlier \\\"quoted\\\" question")]
        let normalizedPrompt = "Next \\\"quoted\\\" question; cafe\u{301} 😀"
        XCTAssertNotEqual(Data(receipt.utf8), Data(receipt.precomposedStringWithCanonicalMapping.utf8))

        for kind in [NativeLocalProviderKind.codex, .claude] {
            let requestID = "serialized-" + kind.rawValue
            let purpose = try NativeSubscriptionRequestContract.folderPurpose(requestID: requestID,
                history: history, expectation: .init(version: 1, historyIndex: 1, receiptCount: 1))
            let request = try NativeRuntimeGenerateRequest(requestID: requestID,
                prompt: " \t" + normalizedPrompt + "\n", history: history,
                provider: .init(kind: kind, providerId: kind.rawValue,
                                modelId: kind == .claude ? "default" : "choice-a", baseUrl: ""),
                subscriptionConnectionID: UUID().uuidString, subscriptionPurpose: purpose)
            XCTAssertEqual(Data(request.prompt.utf8), Data(normalizedPrompt.utf8))

            if kind == .codex {
                let wire = try NativeCodexChatRuntime.transcript(request)
                let decoded = try JSONDecoder().decode([NativeChatHistoryMessage].self, from: Data(wire.utf8))
                XCTAssertEqual(decoded.map(\.role), history.map(\.role) + [.user])
                for (actual, expected) in zip(decoded, history + [.init(role: .user, content: normalizedPrompt)]) {
                    XCTAssertEqual(Data(actual.content.utf8), Data(expected.content.utf8))
                }
            } else {
                let wire = try NativeClaudeTextProtocol.input(request)
                let frame = try NativeClaudeTextProtocol.object(Data(wire.dropLast()))
                let message = try XCTUnwrap(frame["message"] as? [String: Any])
                let content = try XCTUnwrap(message["content"] as? String)
                let context = try JSONSerialization.data(withJSONObject: history.map {
                    ["role": $0.role.rawValue, "content": $0.content]
                }, options: [.sortedKeys])
                let expected = "Earlier conversation (JSON data):\n" + String(decoding: context, as: UTF8.self)
                    + "\n\nCurrent user message:\n" + normalizedPrompt
                let contentBytes = Data(content.utf8)
                XCTAssertEqual(contentBytes, Data(expected.utf8))
                let header = Data("Earlier conversation (JSON data):\n".utf8)
                let footer = Data(("\n\nCurrent user message:\n" + normalizedPrompt).utf8)
                XCTAssertTrue(contentBytes.starts(with: header))
                XCTAssertTrue(contentBytes.suffix(footer.count).elementsEqual(footer))
                let actualContext = Data(contentBytes.dropFirst(header.count).dropLast(footer.count))
                let actualHistory = try JSONDecoder().decode([NativeChatHistoryMessage].self, from: actualContext)
                XCTAssertEqual(actualHistory.map(\.role), history.map(\.role))
                for (actual, expected) in zip(actualHistory, history) {
                    XCTAssertEqual(Data(actual.content.utf8), Data(expected.content.utf8))
                }
            }
        }
    }
}
