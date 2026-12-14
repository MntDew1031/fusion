import Foundation

public enum WorkspacePresentationError: Error, Equatable, Sendable {
    case invalid
    case unsupportedSchema
    case byteLimit
}

/// Inert composer text. These identities correlate presentation with a library;
/// neither restoration nor a pending message identity authorizes a Send.
public struct WorkspaceComposerDraft: Codable, Equatable, Sendable {
    public static let maximumTextBytes = 512 * 1_024
    public let ownerID: LocalProfileID
    public let paneID: UUID
    public let threadID: UUID?
    public let revision: UUID
    public let text: String
    public let hasAttachments: Bool
    public let attachmentSnapshotID: UUID?
    public let pendingUserMessageID: UUID?

    public var key: String {
        "\(ownerID.rawValue.uuidString)/\(paneID.uuidString)/\(threadID?.uuidString ?? "new")"
    }

    public init(ownerID: LocalProfileID, paneID: UUID, threadID: UUID?, revision: UUID,
                text: String, pendingUserMessageID: UUID? = nil, hasAttachments: Bool = false,
                attachmentSnapshotID: UUID? = nil) throws {
        guard (!text.isEmpty || hasAttachments), text.utf8.count <= Self.maximumTextBytes,
              pendingUserMessageID == nil || threadID != nil,
              attachmentSnapshotID == nil || hasAttachments else { throw WorkspacePresentationError.invalid }
        self.ownerID = ownerID; self.paneID = paneID; self.threadID = threadID
        self.revision = revision; self.text = text; self.pendingUserMessageID = pendingUserMessageID
        self.hasAttachments = hasAttachments
        self.attachmentSnapshotID = attachmentSnapshotID
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ownerID == rhs.ownerID && lhs.paneID == rhs.paneID && lhs.threadID == rhs.threadID &&
            lhs.revision == rhs.revision && lhs.pendingUserMessageID == rhs.pendingUserMessageID &&
            lhs.text.utf8.elementsEqual(rhs.text.utf8) && lhs.hasAttachments == rhs.hasAttachments &&
            lhs.attachmentSnapshotID == rhs.attachmentSnapshotID
    }

    private enum CodingKeys: String, CodingKey {
        case ownerID, paneID, threadID, revision, text, pendingUserMessageID, hasAttachments, attachmentSnapshotID
    }

    public init(from decoder: Decoder) throws {
        try rejectUnexpectedKeys(in: decoder,
            allowing: ["ownerID", "paneID", "threadID", "revision", "text", "pendingUserMessageID", "hasAttachments", "attachmentSnapshotID"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard values.contains(.threadID), values.contains(.pendingUserMessageID) else {
            throw WorkspacePresentationError.invalid
        }
        try self.init(ownerID: values.decode(LocalProfileID.self, forKey: .ownerID),
            paneID: values.decode(UUID.self, forKey: .paneID),
            threadID: values.decodeIfPresent(UUID.self, forKey: .threadID),
            revision: values.decode(UUID.self, forKey: .revision),
            text: values.decode(String.self, forKey: .text),
            pendingUserMessageID: values.decodeIfPresent(UUID.self, forKey: .pendingUserMessageID),
            hasAttachments: values.decodeIfPresent(Bool.self, forKey: .hasAttachments) ?? false,
            attachmentSnapshotID: values.decodeIfPresent(UUID.self, forKey: .attachmentSnapshotID))
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(ownerID, forKey: .ownerID); try values.encode(paneID, forKey: .paneID)
        try values.encode(threadID, forKey: .threadID); try values.encode(revision, forKey: .revision)
        try values.encode(text, forKey: .text)
        try values.encode(pendingUserMessageID, forKey: .pendingUserMessageID)
        if hasAttachments { try values.encode(true, forKey: .hasAttachments) }
        try values.encodeIfPresent(attachmentSnapshotID, forKey: .attachmentSnapshotID)
    }
}

/// A restored chat selection carries identity only. It grants no runtime,
/// project, file, account, or credential authority.
public struct WorkspaceChatSelection: Codable, Equatable, Sendable {
    public let paneID: UUID
    public let threadID: UUID?

    public init(paneID: UUID, threadID: UUID?) {
        self.paneID = paneID
        self.threadID = threadID
    }

    private enum CodingKeys: String, CodingKey { case paneID, threadID }

    public init(from decoder: Decoder) throws {
        do {
            try rejectUnexpectedKeys(in: decoder, allowing: ["paneID", "threadID"])
            let values = try decoder.container(keyedBy: CodingKeys.self)
            paneID = try values.decode(UUID.self, forKey: .paneID)
            // This key is deliberately required even when the selection is empty.
            guard values.contains(.threadID) else { throw WorkspacePresentationError.invalid }
            threadID = try values.decodeIfPresent(UUID.self, forKey: .threadID)
        } catch let error as WorkspacePresentationError { throw error }
        catch { throw WorkspacePresentationError.invalid }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(paneID, forKey: .paneID)
        if let threadID { try values.encode(threadID, forKey: .threadID) }
        else { try values.encodeNil(forKey: .threadID) }
    }
}

/// A scene selects a previously approved device grant. It stores no URL or bookmark.
public enum WorkspaceProjectSelection: Codable, Equatable, Sendable {
    case sessionOnly
    case remembered(grantID: ProjectGrantID, reference: NativeChatProjectReference)

    private enum CodingKeys: String, CodingKey { case grantID, reference }

    public init(from decoder: Decoder) throws {
        try rejectUnexpectedKeys(in: decoder, allowing: ["grantID", "reference"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if values.allKeys.isEmpty { self = .sessionOnly }
        else {
            self = .remembered(grantID: try values.decode(ProjectGrantID.self, forKey: .grantID),
                               reference: try values.decode(NativeChatProjectReference.self, forKey: .reference))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        if case let .remembered(id, reference) = self {
            try values.encode(id, forKey: .grantID)
            try values.encode(reference, forKey: .reference)
        }
    }
}

/// A private draft copy carries no source path, bookmark, or permission.
public struct WorkspaceRetainedEditorDraft: Codable, Equatable, Sendable, Identifiable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let paneID: UUID
    public let name: String
    public let bytes: Data
    public let format: EditorTextFormat

    public init(id: UUID, paneID: UUID, name: String, bytes: Data, format: EditorTextFormat) throws {
        guard !name.isEmpty, name.utf8.count <= 1_024,
              !name.unicodeScalars.contains(where: { $0.value < 32 || (127...159).contains($0.value) }) else {
            throw WorkspacePresentationError.invalid
        }
        let owned = bytes.withUnsafeBytes { Data($0) }
        _ = try EditorTextCodec.decodeOwnedSubmittedBytes(owned, format: format)
        self.id = id; self.paneID = paneID; self.name = name; self.bytes = owned; self.format = format
    }

    public var description: String { "WorkspaceRetainedEditorDraft([redacted])" }
    public var debugDescription: String { description }

    private enum CodingKeys: String, CodingKey { case id, paneID, name, bytes, format }

    public init(from decoder: Decoder) throws {
        try rejectUnexpectedKeys(in: decoder, allowing: ["id", "paneID", "name", "bytes", "format"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: values.decode(UUID.self, forKey: .id), paneID: values.decode(UUID.self, forKey: .paneID),
                      name: values.decode(String.self, forKey: .name), bytes: values.decode(Data.self, forKey: .bytes),
                      format: values.decode(EditorTextFormat.self, forKey: .format))
    }

    package func makeDocument() throws -> EditorDocument {
        try EditorDocument(keptDraftID: id, snapshot: EditorTextCodec.decodeOwnedSubmittedBytes(bytes, format: format))
    }
}

public struct WorkspaceScenePresentation: Codable, Equatable, Sendable {
    public let sceneID: UUID
    public let revision: UInt64
    public let layout: WorkspaceLayout
    public let chatSelections: [WorkspaceChatSelection]
    public let composerDrafts: [WorkspaceComposerDraft]
    public let retainedEditorDrafts: [WorkspaceRetainedEditorDraft]
    public let projectSelection: WorkspaceProjectSelection?
    public let editorRecoveryReserved: Bool
    public let editorRecoveryReference: WorkspaceEditorRecoveryReference?

    public init(
        sceneID: UUID,
        revision: UInt64,
        layout: WorkspaceLayout,
        chatSelections: [WorkspaceChatSelection],
        composerDrafts: [WorkspaceComposerDraft] = [],
        retainedEditorDrafts: [WorkspaceRetainedEditorDraft] = [],
        projectSelection: WorkspaceProjectSelection? = nil,
        editorRecoveryReserved: Bool = false,
        editorRecoveryReference: WorkspaceEditorRecoveryReference? = nil
    ) throws {
        guard revision > 0, editorRecoveryReference == nil || editorRecoveryReserved else { throw WorkspacePresentationError.invalid }
        let paneIDs = layout.panes.map(\.id)
        guard Set(paneIDs).count == paneIDs.count else { throw WorkspacePresentationError.invalid }
        let selectionIDs = chatSelections.map(\.paneID)
        guard Set(selectionIDs).count == selectionIDs.count else { throw WorkspacePresentationError.invalid }
        let chatPaneIDs = Set(layout.panes.lazy.filter { $0.kind == .chat }.map(\.id))
        guard Set(selectionIDs) == chatPaneIDs else { throw WorkspacePresentationError.invalid }
        guard composerDrafts.count <= WorkspacePresentationDocument.maximumDrafts,
              Set(composerDrafts.map(\.key)).count == composerDrafts.count,
              composerDrafts.allSatisfy({ chatPaneIDs.contains($0.paneID) }) else {
            throw WorkspacePresentationError.invalid
        }
        self.sceneID = sceneID
        self.revision = revision
        self.layout = layout
        self.chatSelections = chatSelections
        guard retainedEditorDrafts.count <= WorkspacePresentationDocument.maximumDrafts,
              Set(retainedEditorDrafts.map(\.id)).count == retainedEditorDrafts.count else {
            throw WorkspacePresentationError.invalid
        }
        self.composerDrafts = composerDrafts
        self.retainedEditorDrafts = retainedEditorDrafts
        self.projectSelection = projectSelection
        self.editorRecoveryReserved = editorRecoveryReserved
        self.editorRecoveryReference = editorRecoveryReference
    }

    private enum CodingKeys: String, CodingKey { case sceneID, revision, layout, chatSelections, composerDrafts, retainedEditorDrafts, editorRecoveryReserved, editorRecoveryReference, projectSelection }

    public init(from decoder: Decoder) throws {
        try self.init(from: decoder, schema: WorkspacePresentationDocument.currentSchemaVersion)
    }

    fileprivate init(from decoder: Decoder, schema: Int) throws {
        do {
            var keys: Set<String> = ["sceneID", "revision", "layout", "chatSelections"]
            if schema >= 2 { keys.insert("composerDrafts") }
            if schema >= 3 { keys.formUnion(["editorRecoveryReserved", "editorRecoveryReference"]) }
            if schema >= 4 { keys.insert("projectSelection") }
            if schema >= 6 { keys.insert("retainedEditorDrafts") }
            try rejectUnexpectedKeys(in: decoder, allowing: keys)
            let values = try decoder.container(keyedBy: CodingKeys.self)
            guard schema < 3 || values.contains(.editorRecoveryReference) else { throw WorkspacePresentationError.invalid }
            try self.init(
                sceneID: values.decode(UUID.self, forKey: .sceneID),
                revision: values.decode(UInt64.self, forKey: .revision),
                layout: values.decode(WorkspaceLayout.self, forKey: .layout),
                chatSelections: values.decode([WorkspaceChatSelection].self, forKey: .chatSelections),
                composerDrafts: schema == 1 ? [] : values.decode([WorkspaceComposerDraft].self, forKey: .composerDrafts),
                retainedEditorDrafts: try values.decodeIfPresent([WorkspaceRetainedEditorDraft].self, forKey: .retainedEditorDrafts) ?? [],
                projectSelection: try values.decodeIfPresent(WorkspaceProjectSelection.self, forKey: .projectSelection),
                editorRecoveryReserved: schema < 3 ? false : values.decode(Bool.self, forKey: .editorRecoveryReserved),
                editorRecoveryReference: schema < 3 ? nil : values.decodeIfPresent(WorkspaceEditorRecoveryReference.self, forKey: .editorRecoveryReference)
            )
        } catch let error as WorkspacePresentationError { throw error }
        catch { throw WorkspacePresentationError.invalid }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(sceneID, forKey: .sceneID); try values.encode(revision, forKey: .revision)
        try values.encode(layout, forKey: .layout); try values.encode(chatSelections, forKey: .chatSelections)
        try values.encode(composerDrafts, forKey: .composerDrafts)
        if !retainedEditorDrafts.isEmpty { try values.encode(retainedEditorDrafts, forKey: .retainedEditorDrafts) }
        try values.encodeIfPresent(projectSelection, forKey: .projectSelection)
        try values.encode(editorRecoveryReserved, forKey: .editorRecoveryReserved)
        try values.encode(editorRecoveryReference, forKey: .editorRecoveryReference)
    }
}

public struct WorkspacePresentationDocument: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 7
    private static let schemaBeforeAttachments = 6
    public static let maximumBytes = 4 * 1_024 * 1_024
    public static let maximumScenes = 64
    public static let maximumProjectLayouts = 128
    public static let maximumDrafts = 256

    public let schemaVersion: Int
    public let profileID: LocalProfileID
    public let revision: UInt64
    public let preferredSceneID: UUID?
    public let scenes: [WorkspaceScenePresentation]
    public let projectLayouts: [ProjectGrantID: WorkspaceLayout]

    public var attachmentSnapshotIDs: Set<UUID> {
        Set(scenes.flatMap { $0.composerDrafts.compactMap(\.attachmentSnapshotID) })
    }

    public init(
        profileID: LocalProfileID,
        revision: UInt64,
        preferredSceneID: UUID?,
        scenes: [WorkspaceScenePresentation],
        projectLayouts: [ProjectGrantID: WorkspaceLayout] = [:]
    ) throws {
        guard revision > 0, scenes.count <= Self.maximumScenes,
              projectLayouts.count <= Self.maximumProjectLayouts,
              projectLayouts.values.allSatisfy({ $0.poppedPanes.isEmpty }) else {
            throw WorkspacePresentationError.invalid
        }
        let sceneIDs = scenes.map(\.sceneID)
        guard Set(sceneIDs).count == sceneIDs.count else { throw WorkspacePresentationError.invalid }
        if let preferredSceneID, !sceneIDs.contains(preferredSceneID) {
            throw WorkspacePresentationError.invalid
        }
        let paneIDs = scenes.flatMap { $0.layout.panes.map(\.id) }
        guard Set(paneIDs).count == paneIDs.count else { throw WorkspacePresentationError.invalid }
        let drafts = scenes.flatMap(\.composerDrafts)
        guard drafts.count <= Self.maximumDrafts, drafts.allSatisfy({ $0.ownerID == profileID }) else {
            throw WorkspacePresentationError.invalid
        }
        let editorDrafts = scenes.flatMap(\.retainedEditorDrafts)
        guard editorDrafts.count <= Self.maximumDrafts,
              Set(editorDrafts.map(\.id)).count == editorDrafts.count,
              editorDrafts.reduce(0, { $0 + $1.bytes.count }) <= Self.maximumBytes else {
            throw WorkspacePresentationError.byteLimit
        }
        self.schemaVersion = Self.currentSchemaVersion
        self.profileID = profileID
        self.revision = revision
        self.preferredSceneID = preferredSceneID
        self.scenes = scenes
        self.projectLayouts = projectLayouts
    }

    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= Self.maximumBytes else { throw WorkspacePresentationError.byteLimit }
        do {
            try StrictLocalJSONDocument.validate(data)
            return try JSONDecoder().decode(Self.self, from: data)
        } catch let error as WorkspacePresentationError { throw error }
        catch { throw WorkspacePresentationError.invalid }
    }

    public func encoded() throws -> Data {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(self)
            guard data.count <= Self.maximumBytes else { throw WorkspacePresentationError.byteLimit }
            return data
        } catch let error as WorkspacePresentationError { throw error }
        catch { throw WorkspacePresentationError.invalid }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, profileID, revision, preferredSceneID, scenes, projectLayouts
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        // Keep files without sidecar references readable by build 474.
        try values.encode(attachmentSnapshotIDs.isEmpty ? Self.schemaBeforeAttachments : schemaVersion, forKey: .schemaVersion)
        try values.encode(profileID, forKey: .profileID)
        try values.encode(revision, forKey: .revision)
        try values.encodeIfPresent(preferredSceneID, forKey: .preferredSceneID)
        try values.encode(scenes, forKey: .scenes)
        if !projectLayouts.isEmpty {
            let keyedLayouts = Dictionary(uniqueKeysWithValues: projectLayouts.map {
                ($0.key.rawValue.uuidString.lowercased(), $0.value)
            })
            try values.encode(keyedLayouts, forKey: .projectLayouts)
        }
    }

    public init(from decoder: Decoder) throws {
        do {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let schema = try values.decode(Int.self, forKey: .schemaVersion)
            guard (1...Self.currentSchemaVersion).contains(schema) else {
                throw WorkspacePresentationError.unsupportedSchema
            }
            var fields: Set<String> = ["schemaVersion", "profileID", "revision", "preferredSceneID", "scenes"]
            if schema >= 5 { fields.insert("projectLayouts") }
            try rejectUnexpectedKeys(in: decoder, allowing: fields)
            var records = try values.nestedUnkeyedContainer(forKey: .scenes)
            var scenes: [WorkspaceScenePresentation] = []
            while !records.isAtEnd {
                guard scenes.count < Self.maximumScenes else { throw WorkspacePresentationError.invalid }
                scenes.append(try WorkspaceScenePresentation(from: records.superDecoder(), schema: schema))
            }
            if schema <= Self.schemaBeforeAttachments, scenes.contains(where: {
                $0.composerDrafts.contains(where: { $0.attachmentSnapshotID != nil })
            }) { throw WorkspacePresentationError.invalid }
            let keyedLayouts = try values.decodeIfPresent([String: WorkspaceLayout].self, forKey: .projectLayouts) ?? [:]
            guard keyedLayouts.count <= Self.maximumProjectLayouts else { throw WorkspacePresentationError.invalid }
            var projectLayouts: [ProjectGrantID: WorkspaceLayout] = [:]
            for (key, layout) in keyedLayouts {
                guard let id = UUID(uuidString: key), key == id.uuidString.lowercased() else {
                    throw WorkspacePresentationError.invalid
                }
                projectLayouts[ProjectGrantID(id)] = layout
            }
            try self.init(
                profileID: values.decode(LocalProfileID.self, forKey: .profileID),
                revision: values.decode(UInt64.self, forKey: .revision),
                preferredSceneID: values.decodeIfPresent(UUID.self, forKey: .preferredSceneID),
                scenes: scenes,
                projectLayouts: projectLayouts
            )
        } catch let error as WorkspacePresentationError { throw error }
        catch { throw WorkspacePresentationError.invalid }
    }
}
