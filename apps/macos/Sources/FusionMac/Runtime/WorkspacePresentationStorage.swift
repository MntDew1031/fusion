import Darwin
import CryptoKit
import Foundation
import FusionCore

/// Two generations keep the preceding private arrangement reachable if the
/// primary replacement fails after publishing the next sidecar record.
private struct WorkspaceAgentTabsSidecar: Codable {
    static let version = 1
    let schemaVersion: Int
    let records: [Record]

    struct Record: Codable {
        let profileID: LocalProfileID
        let revision: UInt64
        let primarySHA256: Data
        let scenes: [Scene]

        func matches(_ document: WorkspacePresentationDocument, bytes: Data) -> Bool {
            profileID == document.profileID && revision == document.revision &&
                primarySHA256 == Data(SHA256.hash(data: bytes))
        }
    }

    struct Scene: Codable {
        let sceneID: UUID
        let layout: WorkspaceAgentBrowserLayoutSnapshot
    }

    static func record(for document: WorkspacePresentationDocument, bytes: Data) -> Record? {
        let scenes = document.scenes.compactMap { scene -> Scene? in
            guard !scene.layout.agentBrowserOwners.isEmpty else { return nil }
            return .init(sceneID: scene.sceneID, layout: .init(layout: scene.layout))
        }
        guard !scenes.isEmpty else { return nil }
        return .init(profileID: document.profileID, revision: document.revision,
            primarySHA256: Data(SHA256.hash(data: bytes)), scenes: scenes)
    }

    static func decode(_ bytes: Data?) throws -> Self? {
        guard let bytes else { return nil }
        guard bytes.count <= WorkspaceSnapshotName.agentTabs.maximumBytes else {
            throw WorkspacePresentationStorageError.unsafeStorage
        }
        try StrictLocalJSONDocument.validate(bytes)
        let value = try JSONDecoder().decode(Self.self, from: bytes)
        guard value.schemaVersion == version, value.records.count <= 2,
              Set(value.records.map { $0.primarySHA256 }).count == value.records.count,
              value.records.allSatisfy({ $0.revision > 0 && $0.primarySHA256.count == 32 &&
                  $0.scenes.count <= WorkspacePresentationDocument.maximumScenes &&
                  Set($0.scenes.map(\.sceneID)).count == $0.scenes.count }) else {
            throw WorkspacePresentationStorageError.unsafeStorage
        }
        return value
    }

    static func restoringIfValid(_ base: WorkspacePresentationDocument, primaryBytes: Data,
                                 sidecarBytes: Data?) -> WorkspacePresentationDocument {
        guard let sidecar = try? decode(sidecarBytes) else { return base }
        return (try? sidecar.restoring(base, bytes: primaryBytes)) ?? base
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(self)
        guard bytes.count <= WorkspaceSnapshotName.agentTabs.maximumBytes else {
            throw WorkspacePresentationStorageError.unsafeStorage
        }
        return bytes
    }

    func restoring(_ base: WorkspacePresentationDocument, bytes: Data) throws -> WorkspacePresentationDocument {
        guard let record = records.first(where: { $0.matches(base, bytes: bytes) }) else { return base }
        let entries = Dictionary(uniqueKeysWithValues: record.scenes.map { ($0.sceneID, $0.layout) })
        guard Set(entries.keys).isSubset(of: Set(base.scenes.map(\.sceneID))) else {
            throw WorkspacePresentationStorageError.unsafeStorage
        }
        let scenes = try base.scenes.map { scene -> WorkspaceScenePresentation in
            guard let snapshot = entries[scene.sceneID] else { return scene }
            let layout = try snapshot.restoring(base: scene.layout)
            return try WorkspaceScenePresentation(sceneID: scene.sceneID, revision: scene.revision,
                layout: layout, chatSelections: scene.chatSelections, composerDrafts: scene.composerDrafts,
                retainedEditorDrafts: scene.retainedEditorDrafts, projectSelection: scene.projectSelection,
                editorRecoveryReserved: scene.editorRecoveryReserved,
                editorRecoveryReference: scene.editorRecoveryReference)
        }
        return try WorkspacePresentationDocument(profileID: base.profileID, revision: base.revision,
            preferredSceneID: base.preferredSceneID, scenes: scenes, projectLayouts: base.projectLayouts)
    }

    init(records: [Record]) {
        schemaVersion = Self.version
        self.records = records
    }
}

protocol WorkspacePresentationStoring: Sendable {
    func load() async throws -> WorkspacePresentationDocument?
    func loadForStartup(ownerID: LocalProfileID) async throws -> WorkspacePresentationStartup
    func replace(_ document: WorkspacePresentationDocument,
                 expecting prior: WorkspacePresentationDocument?) async throws -> Bool
    func loadComposerAttachments(snapshotIDs: Set<UUID>) async throws -> [UUID: Data]
    func replace(_ document: WorkspacePresentationDocument,
                 expecting prior: WorkspacePresentationDocument?, composerAttachments: [UUID: Data]) async throws -> Bool
}

struct WorkspacePresentationStartup: Sendable {
    let document: WorkspacePresentationDocument?
    var recovered = false
    var recoveryUnavailable = false
}

extension WorkspacePresentationStoring {
    func loadForStartup(ownerID: LocalProfileID) async throws -> WorkspacePresentationStartup {
        .init(document: try await load())
    }

    func loadComposerAttachments(snapshotIDs: Set<UUID>) async throws -> [UUID: Data] { [:] }

    func replace(_ document: WorkspacePresentationDocument,
                 expecting prior: WorkspacePresentationDocument?, composerAttachments: [UUID: Data]) async throws -> Bool {
        guard composerAttachments.isEmpty else { throw WorkspacePresentationStorageError.unavailable }
        return try await replace(document, expecting: prior)
    }
}

enum WorkspacePresentationStorageError: Error, Equatable, LocalizedError, Sendable {
    case unavailable, unsafeStorage, lockTimedOut, ownerConflict, invalidRevision, commitUncertain

    var errorDescription: String? {
        switch self {
        case .unavailable: "Workspace presentation could not be saved or loaded."
        case .unsafeStorage: "Workspace presentation storage has unexpected ownership, permissions, or links."
        case .lockTimedOut: "Another Fusion process is updating workspace presentation."
        case .ownerConflict: "Workspace presentation belongs to a different local profile."
        case .invalidRevision: "Workspace presentation has an invalid replacement revision."
        case .commitUncertain: "The workspace presentation write could not be verified."
        }
    }
}

/// Checked, atomic private storage for layouts and composer drafts.
actor WorkspacePresentationFileStorage: WorkspacePresentationStoring {
    typealias Checkpoint = WorkspacePrivateSnapshotStorage.Checkpoint
    private let io: WorkspacePrivateSnapshotStorage
    init(rootURL: URL, budget: ProjectResourceBudget = ProjectResourceBudget(),
         checkpoint: @escaping @Sendable (Checkpoint) throws -> Void = { _ in }) {
        io = .init(rootURL: rootURL, budget: budget, checkpoint: checkpoint)
    }

    func load() async throws -> WorkspacePresentationDocument? {
        try io.transaction(create: false) { directory, _ in
            guard let bytes = try io.read(.presentation, directory: directory) else { return nil }
            let base = try WorkspacePresentationDocument.decode(bytes)
            let sidecarBytes = try io.read(.agentTabs, directory: directory)
            return WorkspaceAgentTabsSidecar.restoringIfValid(base, primaryBytes: bytes, sidecarBytes: sidecarBytes)
        }
    }

    func loadComposerAttachments(snapshotIDs: Set<UUID>) async throws -> [UUID: Data] {
        guard !snapshotIDs.isEmpty else { return [:] }
        return try io.transaction(create: false) { directory, _ in
            var result: [UUID: Data] = [:]
            for id in snapshotIDs {
                try Task.checkCancellation()
                do { result[id] = try io.read(.composerAttachments(id), directory: directory) }
                catch is CancellationError { throw CancellationError() }
                catch { /* Keep the draft and its missing-attachment warning usable. */ }
            }
            return result
        }
    }

    func loadForStartup(ownerID: LocalProfileID) async throws -> WorkspacePresentationStartup {
        try io.transaction(create: false) { directory, lock in
            guard let directory, let lock else { return .init(document: nil) }
            let bytes = try io.read(.presentation, directory: directory)
            var valid: WorkspacePresentationDocument?
            if let bytes {
                do { valid = try WorkspacePresentationDocument.decode(bytes) }
                catch WorkspacePresentationError.invalid {
                    // Recognizable ownership and newer formats stay protected even if another field is malformed.
                    let header = try? JSONDecoder().decode(Header.self, from: bytes)
                    if let owner = header?.profileID, owner != ownerID { throw WorkspacePresentationStorageError.ownerConflict }
                    if header?.unsupportedSchema == true { throw WorkspacePresentationError.unsupportedSchema }
                }
            }
            if let valid, valid.profileID != ownerID { throw WorkspacePresentationStorageError.ownerConflict }
            if let base = valid, let bytes {
                let sidecarBytes = try io.read(.agentTabs, directory: directory)
                valid = WorkspaceAgentTabsSidecar.restoringIfValid(base, primaryBytes: bytes, sidecarBytes: sidecarBytes)
            }
            let backup: Data?
            let drafts: WorkspacePresentationDocument?
            do {
                backup = try io.read(.drafts, directory: directory)
                drafts = try backup.map(WorkspacePresentationDocument.decode)
                if let drafts, drafts.profileID != ownerID { throw WorkspacePresentationStorageError.ownerConflict }
                if let valid, let bytes {
                    // Seed older installs and finish an interrupted two-file save.
                    try syncDrafts(valid, primary: bytes, backup: backup, directory: directory, lock: lock)
                    return .init(document: valid)
                }
            } catch {
                // A damaged secondary copy cannot hide the drafts in a valid primary.
                guard let valid else { throw error }
                return .init(document: valid, recoveryUnavailable: true)
            }
            if let bytes {
                let damaged = WorkspaceSnapshotName.damaged(UUID())
                try io.commit(bytes, to: damaged, prior: nil, directory: directory, lock: lock) {
                    guard try self.io.read(.presentation, directory: directory) == bytes else {
                        throw WorkspacePresentationStorageError.commitUncertain
                    }
                }
                let survivingDrafts = drafts ?? (try? recoverLegacyComposers(bytes, ownerID: ownerID))
                let replacement = try recoveryDocument(ownerID: ownerID, from: survivingDrafts)
                let repaired = try replacement.encoded()
                try io.commit(repaired, to: .presentation, prior: bytes, directory: directory, lock: lock) {
                    guard try self.io.read(damaged, directory: directory) == bytes,
                          try self.io.read(.drafts, directory: directory) == backup else {
                        throw WorkspacePresentationStorageError.commitUncertain
                    }
                }
                try syncDrafts(replacement, primary: repaired, backup: backup, directory: directory, lock: lock)
                return .init(document: replacement, recovered: true)
            }
            guard let drafts else { return .init(document: nil) }
            let restored = try recoveryDocument(ownerID: ownerID, from: drafts)
            try io.commit(restored.encoded(), to: .presentation, prior: nil, directory: directory, lock: lock)
            return .init(document: restored, recovered: true)
        }
    }

    private struct Header: Decodable {
        let profileID: LocalProfileID?
        let unsupportedSchema: Bool
        private enum CodingKeys: String, CodingKey { case profileID, schemaVersion, scenes, projectLayouts, layout }
        private struct LayoutVersion: Decodable {
            let schemaVersion: Int?
            init(from decoder: Decoder) {
                let fields = try? decoder.container(keyedBy: CodingKeys.self)
                schemaVersion = try? fields?.decode(Int.self, forKey: .schemaVersion)
            }
        }
        private struct SceneVersion: Decodable {
            let layout: LayoutVersion?
            init(from decoder: Decoder) {
                let fields = try? decoder.container(keyedBy: CodingKeys.self)
                layout = try? fields?.decode(LayoutVersion.self, forKey: .layout)
            }
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            profileID = try? values.decode(LocalProfileID.self, forKey: .profileID)
            let schema = try? values.decode(Int.self, forKey: .schemaVersion)
            let scenes = try? values.decode([SceneVersion].self, forKey: .scenes)
            let projects = try? values.decode([String: LayoutVersion].self, forKey: .projectLayouts)
            let versions = (scenes?.compactMap { $0.layout?.schemaVersion } ?? []) +
                (projects?.values.compactMap(\.schemaVersion) ?? [])
            unsupportedSchema = (schema.map { !(1...WorkspacePresentationDocument.currentSchemaVersion).contains($0) } ?? false) ||
                versions.contains { !(1...WorkspaceLayout.currentSchemaVersion).contains($0) }
        }
    }

    /// Pre-370 layouts had no independent copy. Decode only inert composer records when the old JSON is intact.
    private func recoverLegacyComposers(_ data: Data, ownerID: LocalProfileID) throws -> WorkspacePresentationDocument {
        struct Legacy: Decodable {
            struct Scene: Decodable {
                let sceneID: UUID
                let composerDrafts: [WorkspaceComposerDraft]
            }
            let profileID: LocalProfileID
            let schemaVersion: Int
            let preferredSceneID: UUID?
            let scenes: [Scene]
        }
        try StrictLocalJSONDocument.validate(data)
        let old = try JSONDecoder().decode(Legacy.self, from: data)
        guard (2...5).contains(old.schemaVersion), old.profileID == ownerID,
              old.scenes.count <= WorkspacePresentationDocument.maximumScenes else { throw WorkspacePresentationError.invalid }
        let scenes: [WorkspaceScenePresentation] = try old.scenes.compactMap { scene in
            guard !scene.composerDrafts.isEmpty else { return nil }
            var seen = Set<UUID>()
            let selections = scene.composerDrafts.compactMap { draft in
                seen.insert(draft.paneID).inserted ? WorkspaceChatSelection(paneID: draft.paneID, threadID: draft.threadID) : nil
            }
            let panes = selections.map { PaneInstance(id: $0.paneID, kind: .chat) }
            let layout = try WorkspaceLayout(panes: panes, focusedPaneID: panes[0].id)
            return try .init(sceneID: scene.sceneID, revision: 1, layout: layout,
                chatSelections: selections, composerDrafts: scene.composerDrafts)
        }
        let preferred = scenes.first { $0.sceneID == old.preferredSceneID } ?? scenes.last
        return try .init(profileID: ownerID, revision: 1, preferredSceneID: preferred?.sceneID, scenes: scenes)
    }

    private func recoveryDocument(ownerID: LocalProfileID, from document: WorkspacePresentationDocument?, addDefaultChat: Bool = true) throws -> WorkspacePresentationDocument {
        let scenes: [WorkspaceScenePresentation] = try (document?.scenes ?? []).compactMap { scene in
            guard !scene.composerDrafts.isEmpty || !scene.retainedEditorDrafts.isEmpty else { return nil }
            let chatIDs = Set(scene.composerDrafts.map(\.paneID))
            var chats = scene.layout.panes.filter { chatIDs.contains($0.id) }
            let editorIDs = Set(scene.retainedEditorDrafts.map(\.paneID))
            var editors = scene.layout.panes.filter { $0.kind == .code && editorIDs.contains($0.id) }
            if editors.isEmpty, !editorIDs.isEmpty,
               let unused = scene.layout.panes.first(where: { !chatIDs.contains($0.id) }) {
                editors = [PaneInstance(id: unused.id, kind: .code)]
            }
            if chats.isEmpty, addDefaultChat {
                chats = [PaneInstance(kind: .chat)]
                editors = Array(editors.prefix(WorkspaceLayout.maximumPaneCount - 1))
            }
            let panes = chats + editors
            guard let primary = panes.first else { throw WorkspacePresentationError.invalid }
            let selections = chats.map { pane in
                let matching = scene.composerDrafts.filter { $0.paneID == pane.id }
                let selected = scene.chatSelections.first { $0.paneID == pane.id }?.threadID
                let threadID = matching.contains { $0.threadID == selected } ? selected : matching.first?.threadID
                return WorkspaceChatSelection(paneID: pane.id, threadID: threadID)
            }
            return try WorkspaceScenePresentation(sceneID: scene.sceneID, revision: 1,
                layout: WorkspaceLayout(panes: panes, focusedPaneID: primary.id), chatSelections: selections,
                composerDrafts: scene.composerDrafts, retainedEditorDrafts: scene.retainedEditorDrafts)
        }
        let preferred = scenes.first { $0.sceneID == document?.preferredSceneID } ?? scenes.last
        return try .init(profileID: ownerID, revision: 1, preferredSceneID: preferred?.sceneID, scenes: scenes)
    }

    private func syncDrafts(_ document: WorkspacePresentationDocument, primary: Data, backup: Data?,
                            directory: PresentationDescriptor, lock: PresentationDescriptor) throws {
        // A draft-free workspace needs no recovery file until it first holds text.
        let hasDrafts = document.scenes.contains { !$0.composerDrafts.isEmpty || !$0.retainedEditorDrafts.isEmpty }
        guard hasDrafts || backup != nil else { return }
        let recovery = try recoveryDocument(ownerID: document.profileID, from: document, addDefaultChat: false)
        let recoveryBytes = try recovery.encoded()
        guard recoveryBytes != backup else { return }
        try io.commit(recoveryBytes, to: .drafts, prior: backup, directory: directory, lock: lock) {
            guard try self.io.read(.presentation, directory: directory) == primary else {
                throw WorkspacePresentationStorageError.commitUncertain
            }
        }
    }

    func replace(_ document: WorkspacePresentationDocument,
                 expecting prior: WorkspacePresentationDocument?) async throws -> Bool {
        try await replace(document, expecting: prior, composerAttachments: [:])
    }

    func replace(_ document: WorkspacePresentationDocument,
                 expecting prior: WorkspacePresentationDocument?, composerAttachments: [UUID: Data]) async throws -> Bool {
        let data = try document.encoded()
        let base = try WorkspacePresentationDocument.decode(data)
        let nextRecord = WorkspaceAgentTabsSidecar.record(for: document, bytes: data)
        let verified = try nextRecord.map { try WorkspaceAgentTabsSidecar(records: [$0]).restoring(base, bytes: data) } ?? base
        guard verified == document else { throw WorkspacePresentationStorageError.unsafeStorage }
        guard Set(composerAttachments.keys).isSubset(of: document.attachmentSnapshotIDs),
              composerAttachments.allSatisfy({ $0.value.count <= WorkspaceSnapshotName.composerAttachments($0.key).maximumBytes }) else {
            throw WorkspacePresentationStorageError.unavailable
        }
        if let prior {
            guard document.profileID == prior.profileID else { throw WorkspacePresentationStorageError.ownerConflict }
            guard prior.revision < UInt64.max, document.revision == prior.revision + 1 else {
                throw WorkspacePresentationStorageError.invalidRevision
            }
        } else if document.revision != 1 { throw WorkspacePresentationStorageError.invalidRevision }
        return try io.transaction(create: true) { directory, lock in
            guard let directory, let lock else { throw WorkspacePresentationStorageError.unavailable }
            let bytes = try io.read(.presentation, directory: directory)
            let currentBase = try bytes.map(WorkspacePresentationDocument.decode)
            let priorSidecarBytes = try io.read(.agentTabs, directory: directory)
            let priorSidecar = try? WorkspaceAgentTabsSidecar.decode(priorSidecarBytes)
            let current = currentBase.map { base in
                WorkspaceAgentTabsSidecar.restoringIfValid(base, primaryBytes: bytes!, sidecarBytes: priorSidecarBytes)
            }
            if let current, current.profileID != document.profileID { throw WorkspacePresentationStorageError.ownerConflict }
            guard current == prior else { return false }
            let backup = try io.read(.drafts, directory: directory)
            let recovery = try backup.map(WorkspacePresentationDocument.decode)
            if let recovery {
                guard recovery.profileID == document.profileID else {
                    throw WorkspacePresentationStorageError.ownerConflict
                }
                guard current != nil else { throw WorkspacePresentationStorageError.commitUncertain }
            }
            let previousIDs = (current?.attachmentSnapshotIDs ?? []).union(recovery?.attachmentSnapshotIDs ?? [])
            let revalidateReferences = {
                guard try self.io.read(.presentation, directory: directory) == bytes,
                      try self.io.read(.drafts, directory: directory) == backup else {
                    throw WorkspacePresentationStorageError.commitUncertain
                }
            }
            // UUID payloads are immutable. Missing old payloads remain a local warning,
            // while a newly introduced reference must be backed by verified bytes.
            let requiredIDs = document.attachmentSnapshotIDs.subtracting(previousIDs).union(composerAttachments.keys)
            for id in requiredIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
                let name = WorkspaceSnapshotName.composerAttachments(id)
                let existing = try io.read(name, directory: directory)
                if let payload = composerAttachments[id] {
                    if let existing {
                        guard existing == payload else { throw WorkspacePresentationStorageError.unsafeStorage }
                    } else {
                        try io.commit(payload, to: name, prior: nil, directory: directory, lock: lock,
                                      revalidate: revalidateReferences)
                    }
                } else if existing == nil { throw WorkspacePresentationStorageError.unavailable }
            }
            var publishedSidecarBytes = priorSidecarBytes
            if let nextRecord {
                let previousRecord: WorkspaceAgentTabsSidecar.Record? = currentBase.flatMap { base in
                    guard let priorSidecar, let bytes,
                          (try? priorSidecar.restoring(base, bytes: bytes)) != nil else { return nil }
                    return priorSidecar.records.first { $0.matches(base, bytes: bytes) }
                }
                let records = [nextRecord] + (previousRecord.map { [$0] } ?? [])
                let nextSidecarBytes = try WorkspaceAgentTabsSidecar(records: records).encoded()
                if nextSidecarBytes != priorSidecarBytes {
                    try io.commit(nextSidecarBytes, to: .agentTabs, prior: priorSidecarBytes,
                                  directory: directory, lock: lock, revalidate: revalidateReferences)
                }
                publishedSidecarBytes = nextSidecarBytes
            }
            try io.commit(data, to: .presentation, prior: bytes, directory: directory, lock: lock) {
                try revalidateReferences()
                guard try self.io.read(.agentTabs, directory: directory) == publishedSidecarBytes else {
                    throw WorkspacePresentationStorageError.commitUncertain
                }
                for id in requiredIDs {
                    guard let stored = try self.io.read(.composerAttachments(id), directory: directory),
                          composerAttachments[id].map({ $0 == stored }) ?? true else {
                        throw WorkspacePresentationStorageError.commitUncertain
                    }
                }
            }
            try syncDrafts(document, primary: data, backup: backup, directory: directory, lock: lock)
            // Keep the preceding generation too: an uncertain earlier publication
            // or recovery retry must not lose its only attachment payload.
            guard try io.read(.presentation, directory: directory) == data else {
                throw WorkspacePresentationStorageError.commitUncertain
            }
            let actualRecovery = try io.read(.drafts, directory: directory).map(WorkspacePresentationDocument.decode)
            guard actualRecovery == nil || actualRecovery?.profileID == document.profileID else {
                throw WorkspacePresentationStorageError.commitUncertain
            }
            let retained = document.attachmentSnapshotIDs.union(previousIDs).union(actualRecovery?.attachmentSnapshotIDs ?? [])
            try? io.pruneComposerAttachments(keeping: retained, directory: directory, lock: lock)
            return true
        }
    }

}
