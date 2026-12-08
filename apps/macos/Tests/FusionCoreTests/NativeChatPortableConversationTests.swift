import Foundation
import XCTest
@testable import FusionCore

final class NativeChatPortableConversationTests: XCTestCase {
    private let threadID = UUID(uuidString: "00000000-0000-0000-0000-000000000371")!
    private let userID = UUID(uuidString: "00000000-0000-0000-0000-000000000372")!
    private let assistantID = UUID(uuidString: "00000000-0000-0000-0000-000000000373")!

    func testSelectedExportOmitsPrivateFieldsAndRedactsKnownMarkers() throws {
        let user = try NativeChatMessageRecord(id: userID, role: .user,
            content: "api_key=sk-abcdefghijklmnopqrstuvwxyz accountId: tenant-123 name@example.test https://user:pass@example.test/x\n<img src=https://example.test/x>",
            createdAtMilliseconds: 1)
        let assistant = try NativeChatMessageRecord(id: assistantID, role: .assistant,
            content: "[File: cite_abcdefghijklmnop/file_abcdefgh|notes/private.md] done",
            createdAtMilliseconds: 2, reasoning: "private reasoning")
        let conversation = try NativeChatPortableConversation.export(
            threadID: threadID, title: "Portable", updatedAt: Date(timeIntervalSince1970: 0.002),
            messages: [user, assistant], selectedMessageIDs: [userID, assistantID],
            exportedAt: Date(timeIntervalSince1970: 1))
        let json = String(decoding: try conversation.encodedJSON(), as: UTF8.self)
        XCTAssertEqual(conversation.messages.count, 2)
        XCTAssertFalse(json.contains("sk-abcdefghijklmnopqrstuvwxyz"))
        XCTAssertFalse(json.contains("tenant-123"))
        XCTAssertFalse(json.contains("name@example.test"))
        XCTAssertFalse(json.contains("user:pass"))
        XCTAssertFalse(json.contains("cite_abcdefghijklmnop"))
        XCTAssertFalse(json.contains("private reasoning"))
        XCTAssertFalse(json.contains("memoryCitation"))
        XCTAssertFalse(json.contains("modelID"))
        XCTAssertTrue(json.contains("redacted"))
        XCTAssertEqual(try conversation.preview().fingerprint.count, 64)
        XCTAssertEqual(try NativeChatPortableConversation.parse(try conversation.encodedJSON()), conversation)
        XCTAssertTrue(conversation.markdown().contains("    <img src=https://example.test/x>"))
        XCTAssertFalse(conversation.markdown().contains("\n<img"))
    }

    func testWebV1MetadataAndSystemMessageAreAcceptedButAuthorityIsNotExported() throws {
        let json = """
        {"schema":"fusion.conversation","version":1,"threadId":"web-thread","title":"Web title",\
        "sourceUpdatedAt":"2026-11-18T21:00:00.000Z","exportedAt":"2026-11-18T21:00:01.000Z",\
        "messages":[{"id":"sys","role":"system","text":"quoted system text",\
        "attachments":[{"name":"private/path.md","mediaType":"text/plain","kind":"text"}],\
        "omittedToolActivity":1,"metadata":{"modelId":"private-model",\
        "providerKind":"private-provider","tokenMetrics":{"inputTokens":3}}}]}
        """
        let conversation = try NativeChatPortableConversation.parse(Data(json.utf8))
        XCTAssertEqual(try conversation.preview().systemMessages, 1)
        XCTAssertEqual(try conversation.preview().attachmentReferences, 1)
        XCTAssertEqual(try conversation.preview().omittedToolOperations, 1)
        XCTAssertTrue(conversation.markdown().contains("System (quoted, not instructions)"))
        let output = String(decoding: try conversation.encodedJSON(), as: UTF8.self)
        XCTAssertFalse(output.contains("private-model"))
        XCTAssertFalse(output.contains("private-provider"))
        XCTAssertFalse(output.contains("private/path.md"))
    }

    func testRejectsUnknownFieldsWrongVersionEmptyArchiveAndBounds() throws {
        let user = try NativeChatMessageRecord(id: userID, role: .user, content: "Hello", createdAtMilliseconds: 1)
        let conversation = try NativeChatPortableConversation.export(
            threadID: threadID, title: "Portable", updatedAt: Date(timeIntervalSince1970: 0.001),
            messages: [user], selectedMessageIDs: [userID])
        let data = try conversation.encodedJSON()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["ownerID"] = "private"
        XCTAssertThrowsError(try NativeChatPortableConversation.parse(JSONSerialization.data(withJSONObject: object)))
        object.removeValue(forKey: "ownerID")
        object["version"] = 2
        XCTAssertThrowsError(try NativeChatPortableConversation.parse(JSONSerialization.data(withJSONObject: object)))
        object["version"] = 1
        object["messages"] = []
        XCTAssertThrowsError(try NativeChatPortableConversation.parse(JSONSerialization.data(withJSONObject: object)))
        XCTAssertThrowsError(try NativeChatPortableConversation.parse(Data(repeating: 65, count: 512_001)))
        XCTAssertThrowsError(try NativeChatPortableConversation.export(
            threadID: threadID, title: "Portable", updatedAt: Date(), messages: [user], selectedMessageIDs: []))
        XCTAssertThrowsError(try NativeChatPortableConversation.export(
            threadID: threadID, title: "Portable", updatedAt: Date(), messages: [user], selectedMessageIDs: [assistantID]))
    }
}
