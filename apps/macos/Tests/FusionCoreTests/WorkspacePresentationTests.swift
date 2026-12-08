import Foundation
import XCTest
@testable import FusionCore

final class WorkspacePresentationTests: XCTestCase {
    private let profileID = LocalProfileID(UUID(uuidString: "10000000-0000-4000-8000-000000000001")!)

    func testCanonicalRoundTripPreservesExplicitEmptyChatSelection() throws {
        let fixture = try document()
        let encoded = try fixture.encoded()
        XCTAssertEqual(try WorkspacePresentationDocument.decode(encoded), fixture)
        XCTAssertEqual(encoded, try fixture.encoded(), "Canonical encoding must be stable")

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["schemaVersion", "profileID", "revision", "preferredSceneID", "scenes"])
        let scene = try XCTUnwrap((object["scenes"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(scene.keys), ["sceneID", "revision", "layout", "chatSelections", "composerDrafts", "editorRecoveryReserved", "editorRecoveryReference"])
        XCTAssertTrue(try XCTUnwrap(scene["composerDrafts"] as? [Any]).isEmpty)
        XCTAssertEqual(scene["editorRecoveryReserved"] as? Bool, false)
        XCTAssertTrue(scene["editorRecoveryReference"] is NSNull)
        let selections = try XCTUnwrap(scene["chatSelections"] as? [[String: Any]])
        XCTAssertEqual(Set(try XCTUnwrap(selections.first).keys), ["paneID", "threadID"])
        XCTAssertTrue(try XCTUnwrap(selections.first)["threadID"] is NSNull)

        let rendered = String(decoding: encoded, as: UTF8.self)
        XCTAssertLessThan(try XCTUnwrap(rendered.range(of: "\"profileID\"")?.lowerBound),
                          try XCTUnwrap(rendered.range(of: "\"revision\"")?.lowerBound))
    }

    func testProjectSelectorRejectsUnknownKeysAndPre365LayoutsDecodeWithoutASelector() throws {
        let reference = try NativeChatProjectReference(key: String(repeating: "a", count: 64), displayName: "Example")
        let selector = WorkspaceProjectSelection.remembered(grantID: ProjectGrantID(), reference: reference)
        let encoded = try JSONEncoder().encode(selector)
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceProjectSelection.self, from: encoded), selector)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        fields["path"] = "unexpected"
        XCTAssertThrowsError(try JSONDecoder().decode(WorkspaceProjectSelection.self,
            from: JSONSerialization.data(withJSONObject: fields)))
        let sessionOnly = try JSONEncoder().encode(WorkspaceProjectSelection.sessionOnly)
        XCTAssertEqual(String(decoding: sessionOnly, as: UTF8.self), "{}")
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: document().encoded()) as? [String: Any])
        legacy["schemaVersion"] = 3
        let restored = try WorkspacePresentationDocument.decode(JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(try XCTUnwrap(restored.scenes.first).projectSelection)
    }

    func testLegacyVersionsHaveNoEditorReservationOrReference() throws {
        let encoded = try document().encoded()
        for version in [1, 2] {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            object["schemaVersion"] = version
            var scenes = try XCTUnwrap(object["scenes"] as? [[String: Any]])
            for index in scenes.indices {
                scenes[index].removeValue(forKey: "editorRecoveryReserved")
                scenes[index].removeValue(forKey: "editorRecoveryReference")
                if version == 1 { scenes[index].removeValue(forKey: "composerDrafts") }
            }
            object["scenes"] = scenes
            let restored = try WorkspacePresentationDocument.decode(JSONSerialization.data(withJSONObject: object))
            XCTAssertEqual(restored.schemaVersion, WorkspacePresentationDocument.currentSchemaVersion)
            XCTAssertTrue(restored.scenes.allSatisfy { !$0.editorRecoveryReserved && $0.editorRecoveryReference == nil })
        }
    }

    func testSchemaThreeRequiresExplicitRecoveryFieldsAndReservedReference() throws {
        let encoded = try document().encoded()
        for key in ["editorRecoveryReserved", "editorRecoveryReference"] {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            var scenes = try XCTUnwrap(object["scenes"] as? [[String: Any]])
            scenes[0].removeValue(forKey: key); object["scenes"] = scenes
            XCTAssertThrowsError(try WorkspacePresentationDocument.decode(JSONSerialization.data(withJSONObject: object)))
        }
        let first = try XCTUnwrap(document().scenes.first)
        let reference = try WorkspaceEditorRecoveryReference(snapshotID: UUID(), revision: 1, slot: .a,
            sha256: String(repeating: "a", count: 64), editorLayoutFingerprint: String(repeating: "b", count: 64))
        XCTAssertThrowsError(try WorkspaceScenePresentation(sceneID: first.sceneID, revision: 1, layout: first.layout,
            chatSelections: first.chatSelections, editorRecoveryReference: reference))
        let reserved = try WorkspaceScenePresentation(sceneID: first.sceneID, revision: 1, layout: first.layout,
            chatSelections: first.chatSelections, editorRecoveryReserved: true, editorRecoveryReference: reference)
        XCTAssertEqual(reserved.editorRecoveryReference, reference, "A changed layout retains its inert old reference")
    }

    func testSceneRequiresExactlyOneSelectionForEachChatPane() throws {
        let firstChat = PaneInstance(id: UUID(), kind: .chat)
        let code = PaneInstance(id: UUID(), kind: .code)
        let secondChat = PaneInstance(id: UUID(), kind: .chat)
        let layout = try WorkspaceLayout(panes: [firstChat, code, secondChat], focusedPaneID: firstChat.id)
        let valid = [
            WorkspaceChatSelection(paneID: firstChat.id, threadID: nil),
            WorkspaceChatSelection(paneID: secondChat.id, threadID: UUID())
        ]
        XCTAssertEqual(try WorkspaceScenePresentation(
            sceneID: UUID(), revision: 1, layout: layout, chatSelections: valid
        ).chatSelections, valid)

        for selections in [
            Array(valid.dropLast()),
            valid + [valid[0]],
            valid + [WorkspaceChatSelection(paneID: code.id, threadID: nil)],
            [WorkspaceChatSelection(paneID: UUID(), threadID: nil), valid[1]]
        ] {
            XCTAssertThrowsError(try WorkspaceScenePresentation(
                sceneID: UUID(), revision: 1, layout: layout, chatSelections: selections
            )) { XCTAssertEqual($0 as? WorkspacePresentationError, .invalid) }
        }
        XCTAssertThrowsError(try WorkspaceScenePresentation(
            sceneID: UUID(), revision: 0, layout: layout, chatSelections: valid
        )) { XCTAssertEqual($0 as? WorkspacePresentationError, .invalid) }
    }

    func testDocumentRejectsDuplicateSceneAndGlobalPaneIdentitiesAndUnknownPreferredScene() throws {
        let sharedSceneID = UUID()
        let first = try scene(sceneID: sharedSceneID)
        let secondWithSceneCollision = try scene(sceneID: sharedSceneID)
        XCTAssertThrowsError(try WorkspacePresentationDocument(
            profileID: profileID, revision: 1, preferredSceneID: nil,
            scenes: [first, secondWithSceneCollision]
        )) { XCTAssertEqual($0 as? WorkspacePresentationError, .invalid) }

        let sharedPaneID = first.layout.panes[0].id
        let secondLayout = try WorkspaceLayout(
            panes: [PaneInstance(id: sharedPaneID, kind: .code)], focusedPaneID: sharedPaneID
        )
        let secondWithPaneCollision = try WorkspaceScenePresentation(
            sceneID: UUID(), revision: 1, layout: secondLayout, chatSelections: []
        )
        XCTAssertThrowsError(try WorkspacePresentationDocument(
            profileID: profileID, revision: 1, preferredSceneID: nil,
            scenes: [first, secondWithPaneCollision]
        )) { XCTAssertEqual($0 as? WorkspacePresentationError, .invalid) }

        XCTAssertThrowsError(try WorkspacePresentationDocument(
            profileID: profileID, revision: 1, preferredSceneID: UUID(), scenes: [first]
        )) { XCTAssertEqual($0 as? WorkspacePresentationError, .invalid) }
        XCTAssertThrowsError(try WorkspacePresentationDocument(
            profileID: profileID, revision: 0, preferredSceneID: nil, scenes: [first]
        )) { XCTAssertEqual($0 as? WorkspacePresentationError, .invalid) }
        XCTAssertEqual(try WorkspacePresentationDocument(
            profileID: profileID, revision: 1, preferredSceneID: nil, scenes: []
        ).scenes, [])
    }

    func testMaximumSceneCountIsClosedAtSixtyFour() throws {
        let maximum = try (0..<WorkspacePresentationDocument.maximumScenes).map { _ in try scene() }
        XCTAssertEqual(try WorkspacePresentationDocument(
            profileID: profileID, revision: 1, preferredSceneID: maximum[0].sceneID, scenes: maximum
        ).scenes.count, 64)
        XCTAssertThrowsError(try WorkspacePresentationDocument(
            profileID: profileID, revision: 1, preferredSceneID: nil,
            scenes: maximum + [try scene()]
        )) { XCTAssertEqual($0 as? WorkspacePresentationError, .invalid) }
    }

    func testStrictDecodeRejectsUnknownMissingAndDuplicateKeysAtEveryNewLayer() throws {
        let canonical = String(decoding: try document().encoded(), as: UTF8.self)
        let corruptions = [
            canonical.replacingOccurrences(of: "{", with: "{\"authority\":true,", options: [], range: canonical.startIndex..<canonical.index(after: canonical.startIndex)),
            canonical.replacingOccurrences(of: "\"sceneID\":", with: "\"future\":1,\"sceneID\":"),
            canonical.replacingOccurrences(of: "\"paneID\":", with: "\"grantID\":null,\"paneID\":"),
            canonical.replacingOccurrences(of: ",\"threadID\":null", with: ""),
            canonical.replacingOccurrences(of: "\"revision\":7", with: "\"revision\":7,\"revision\":8"),
            canonical.replacingOccurrences(of: "\"threadID\":null", with: "\"threadID\":null,\"thread\\u0049D\":null")
        ]
        for source in corruptions {
            XCTAssertThrowsError(try WorkspacePresentationDocument.decode(Data(source.utf8))) {
                XCTAssertEqual($0 as? WorkspacePresentationError, .invalid)
            }
        }
    }

    func testSchemaTypesMappingsAndNestedLayoutRemainStrict() throws {
        try assertMutation(.unsupportedSchema) { $0["schemaVersion"] = WorkspacePresentationDocument.currentSchemaVersion + 1 }
        try assertMutation(.invalid) { $0["schemaVersion"] = true }
        try assertMutation(.invalid) { $0["revision"] = 0 }
        try assertMutation(.invalid) { $0["revision"] = -1 }
        try assertMutation(.invalid) { $0["revision"] = 1.5 }
        try assertSceneMutation(.invalid) { $0["revision"] = 0 }
        try assertSceneMutation(.invalid) { $0.removeValue(forKey: "chatSelections") }
        try assertSceneMutation(.invalid) { scene in
            var layout = scene["layout"] as! [String: Any]
            layout["untrustedAuthority"] = true
            scene["layout"] = layout
        }
        try assertMutation(.invalid) { $0["preferredSceneID"] = UUID().uuidString }
    }

    func testDecodeByteCeilingAcceptsExactWhitespaceAndRejectsOneMoreByte() throws {
        let document = try document()
        let encoded = try document.encoded()
        let exact = encoded + Data(repeating: 32, count: WorkspacePresentationDocument.maximumBytes - encoded.count)
        XCTAssertEqual(exact.count, WorkspacePresentationDocument.maximumBytes)
        XCTAssertEqual(try WorkspacePresentationDocument.decode(exact), document)
        XCTAssertThrowsError(try WorkspacePresentationDocument.decode(exact + Data([32]))) {
            XCTAssertEqual($0 as? WorkspacePresentationError, .byteLimit)
        }
    }

    private func document() throws -> WorkspacePresentationDocument {
        let scene = try scene()
        return try WorkspacePresentationDocument(
            profileID: profileID, revision: 7, preferredSceneID: scene.sceneID, scenes: [scene]
        )
    }

    private func scene(sceneID: UUID = UUID()) throws -> WorkspaceScenePresentation {
        let chat = PaneInstance(id: UUID(), kind: .chat)
        let code = PaneInstance(id: UUID(), kind: .code)
        let layout = try WorkspaceLayout(panes: [chat, code], focusedPaneID: chat.id)
        return try WorkspaceScenePresentation(
            sceneID: sceneID,
            revision: 3,
            layout: layout,
            chatSelections: [WorkspaceChatSelection(paneID: chat.id, threadID: nil)]
        )
    }

    private func assertMutation(
        _ expected: WorkspacePresentationError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ mutate: (inout [String: Any]) -> Void
    ) throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: document().encoded()) as? [String: Any])
        mutate(&object)
        let data = try JSONSerialization.data(withJSONObject: object)
        XCTAssertThrowsError(try WorkspacePresentationDocument.decode(data), file: file, line: line) {
            XCTAssertEqual($0 as? WorkspacePresentationError, expected, file: file, line: line)
        }
    }

    private func assertSceneMutation(
        _ expected: WorkspacePresentationError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ mutate: (inout [String: Any]) -> Void
    ) throws {
        try assertMutation(expected, file: file, line: line) { object in
            var scenes = object["scenes"] as! [[String: Any]]
            mutate(&scenes[0])
            object["scenes"] = scenes
        }
    }
}
