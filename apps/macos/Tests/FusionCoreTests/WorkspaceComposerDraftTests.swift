import Foundation
import XCTest
@testable import FusionCore

final class WorkspaceComposerDraftTests: XCTestCase {
    func testAttachmentOnlyMarkerRoundTripsWithoutBytesAndOldDraftDefaultsFalse() throws {
        let owner = LocalProfileID(), pane = UUID(), thread = UUID()
        let marker = try WorkspaceComposerDraft(ownerID: owner, paneID: pane, threadID: thread,
            revision: UUID(), text: "", hasAttachments: true)
        let encoded = try JSONEncoder().encode(marker)
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceComposerDraft.self, from: encoded), marker)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("attachmentBytes"))

        let text = try draft(owner, pane, thread, UUID(), "Old draft")
        var oldJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(text)) as? [String: Any])
        oldJSON.removeValue(forKey: "hasAttachments")
        let restored = try JSONDecoder().decode(WorkspaceComposerDraft.self,
            from: JSONSerialization.data(withJSONObject: oldJSON))
        XCTAssertEqual(restored.text, "Old draft")
        XCTAssertFalse(restored.hasAttachments)
    }

    func testByteDistinctCanonicallyEquivalentTextChangesWholeDocumentEquality() throws {
        let owner = LocalProfileID(), pane = UUID(), thread = UUID(), revision = UUID(), scene = UUID()
        let first = try draft(owner, pane, thread, revision, "e\u{301}")
        let second = try draft(owner, pane, thread, revision, "é")
        XCTAssertEqual(first.text, second.text, "The fixture exercises Swift canonical equivalence")
        XCTAssertNotEqual(first, second)
        let a = try document(owner, pane, scene, [first]), b = try document(owner, pane, scene, [second])
        XCTAssertNotEqual(a, b, "Storage CAS/readback must not accept byte-different draft content")
        let restored = try WorkspacePresentationDocument.decode(a.encoded())
        XCTAssertEqual(Array(restored.scenes[0].composerDrafts[0].text.utf8), Array(first.text.utf8))
    }

    func testLegacySchemaRestoresNoDraftsAndVersionTwoRequiresDraftField() throws {
        let owner = LocalProfileID(), pane = UUID()
        let original = try document(owner, pane, UUID(), [])
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: original.encoded()) as? [String: Any])
        var scenes = try XCTUnwrap(json["scenes"] as? [[String: Any]])
        scenes[0].removeValue(forKey: "composerDrafts")
        scenes[0].removeValue(forKey: "editorRecoveryReserved")
        scenes[0].removeValue(forKey: "editorRecoveryReference")
        json["scenes"] = scenes; json["schemaVersion"] = 1
        let legacy = try WorkspacePresentationDocument.decode(JSONSerialization.data(withJSONObject: json))
        XCTAssertTrue(legacy.scenes[0].composerDrafts.isEmpty)
        json["schemaVersion"] = 2
        XCTAssertThrowsError(try WorkspacePresentationDocument.decode(JSONSerialization.data(withJSONObject: json)))
    }

    func testRequiredNilFieldsAndUniqueOwnerPaneChatKey() throws {
        let owner = LocalProfileID(), pane = UUID()
        let value = try draft(owner, pane, nil, UUID(), " \n new draft \n")
        let doc = try document(owner, pane, UUID(), [value])
        XCTAssertEqual(try WorkspacePresentationDocument.decode(doc.encoded()), doc)
        XCTAssertThrowsError(try document(owner, pane, UUID(), [value, value]))
        XCTAssertThrowsError(try document(LocalProfileID(), pane, UUID(), [value]))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
        json.removeValue(forKey: "threadID")
        XCTAssertThrowsError(try JSONDecoder().decode(WorkspaceComposerDraft.self,
            from: JSONSerialization.data(withJSONObject: json)))
    }

    func testRawAndEncodedBoundsAreIndependentAndNeverTruncate() throws {
        let owner = LocalProfileID(), pane = UUID()
        let text = String(repeating: "\u{0}", count: WorkspaceComposerDraft.maximumTextBytes)
        let first = try draft(owner, pane, UUID(), UUID(), text)
        let single = try document(owner, pane, UUID(), [first])
        XCTAssertEqual(try WorkspacePresentationDocument.decode(single.encoded()).scenes[0].composerDrafts[0].text.utf8.count,
                       WorkspaceComposerDraft.maximumTextBytes)
        XCTAssertThrowsError(try draft(owner, pane, nil, UUID(), text + "x"))
        let second = try draft(owner, pane, UUID(), UUID(), text)
        XCTAssertThrowsError(try document(owner, pane, UUID(), [first, second]).encoded())
        let tooMany = try (0...WorkspacePresentationDocument.maximumDrafts).map { _ in
            try draft(owner, pane, UUID(), UUID(), "x")
        }
        XCTAssertThrowsError(try document(owner, pane, UUID(), tooMany))
    }

    private func draft(_ owner: LocalProfileID, _ pane: UUID, _ thread: UUID?, _ revision: UUID,
                       _ text: String) throws -> WorkspaceComposerDraft {
        try .init(ownerID: owner, paneID: pane, threadID: thread, revision: revision, text: text)
    }

    private func document(_ owner: LocalProfileID, _ pane: UUID, _ scene: UUID,
                          _ drafts: [WorkspaceComposerDraft]) throws -> WorkspacePresentationDocument {
        let layout = try WorkspaceLayout(panes: [PaneInstance(id: pane, kind: .chat)], focusedPaneID: pane)
        return try .init(profileID: owner, revision: 1, preferredSceneID: scene, scenes: [
            .init(sceneID: scene, revision: 1, layout: layout,
                  chatSelections: [.init(paneID: pane, threadID: nil)], composerDrafts: drafts)
        ])
    }
}
