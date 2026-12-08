import Foundation
import FusionCore

enum NativeVaultSyncError: Error, Equatable, Sendable {
    case consentRequired, serviceDisabled, noteMissing, checkpointMissing, cursorInvalid
    case archiveInvalid, archiveLimit
    case snapshotInvalid, snapshotLimit, operationExpired, operationIDConflict, operationCapacity
    case migrationConflict, feedGap, unauthorized, forbidden, updateRequired, invalidRequest, invalidResponse, unavailable
}

struct NativeVaultSyncNote: Decodable, Sendable {
    let path: String
    let size: Int
    let updatedAt: Int
    let content: String
    let revision: String

    func validate() throws {
        try nativeVaultSyncValidatePath(path)
        let bytes = Data(content.utf8)
        guard size == bytes.count, size <= 100_000, updatedAt >= 0,
              revision == NativeMemoryVaultPortability.digest(content)
        else { throw NativeVaultSyncError.invalidResponse }
    }
}

struct NativeVaultSyncFeed: Decodable, Sendable {
    struct Change: Decodable, Sendable {
        enum Kind: String, Decodable, Sendable { case create, update, rename, delete }
        let sequence: Int
        let kind: Kind
        let path: String
        let revision: String?
        let previousRevision: String?
        let fromPath: String?
        let occurredAt: Int
    }
    let changes: [Change]
    let cursor: String
    let hasMore: Bool

    func validate(afterSequence: Int?) throws {
        guard changes.count <= 100, (1...512).contains(cursor.utf8.count) else { throw NativeVaultSyncError.invalidResponse }
        var previous = afterSequence
        for change in changes {
            try nativeVaultSyncValidatePath(change.path)
            if let fromPath = change.fromPath { try nativeVaultSyncValidatePath(fromPath) }
            guard (1...9_007_199_254_740_991).contains(change.sequence),
                  previous.map({ $0 < 9_007_199_254_740_991 && change.sequence == $0 + 1 }) ?? true else { throw NativeVaultSyncError.feedGap }
            guard change.occurredAt >= 0,
                  (change.kind == .rename) == (change.fromPath != nil),
                  (change.kind == .create) == (change.previousRevision == nil),
                  (change.kind == .delete) == (change.revision == nil),
                  change.revision.map(Self.validRevision) ?? true,
                  change.previousRevision.map(Self.validRevision) ?? true
            else { throw NativeVaultSyncError.invalidResponse }
            previous = change.sequence
        }
        guard !hasMore || !changes.isEmpty else { throw NativeVaultSyncError.invalidResponse }
    }

    static func validRevision(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

enum NativeVaultSyncBatchChange: Codable, Equatable, Sendable {
    case write(path: String, expectedRevision: String?, content: String)
    case delete(path: String, expectedRevision: String)
    case rename(path: String, toPath: String, expectedRevision: String)

    private enum Keys: String, CodingKey { case kind, path, toPath, expectedRevision, content }

    init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: Keys.self)
        let path = try value.decode(String.self, forKey: .path)
        switch try value.decode(String.self, forKey: .kind) {
        case "write":
            guard value.contains(.expectedRevision), !value.contains(.toPath) else { throw NativeVaultSyncError.invalidRequest }
            self = try .write(path: path, expectedRevision: value.decodeIfPresent(String.self, forKey: .expectedRevision),
                              content: value.decode(String.self, forKey: .content))
        case "delete":
            guard !value.contains(.toPath), !value.contains(.content) else { throw NativeVaultSyncError.invalidRequest }
            self = try .delete(path: path, expectedRevision: value.decode(String.self, forKey: .expectedRevision))
        case "rename":
            guard !value.contains(.content) else { throw NativeVaultSyncError.invalidRequest }
            self = try .rename(path: path, toPath: value.decode(String.self, forKey: .toPath),
                               expectedRevision: value.decode(String.self, forKey: .expectedRevision))
        default: throw NativeVaultSyncError.invalidRequest
        }
        try validate()
    }
    func encode(to encoder: Encoder) throws {
        var value = encoder.container(keyedBy: Keys.self)
        switch self {
        case let .write(path, revision, content):
            try value.encode("write", forKey: .kind); try value.encode(path, forKey: .path)
            try value.encode(revision, forKey: .expectedRevision); try value.encode(content, forKey: .content)
        case let .delete(path, revision):
            try value.encode("delete", forKey: .kind); try value.encode(path, forKey: .path)
            try value.encode(revision, forKey: .expectedRevision)
        case let .rename(path, toPath, revision):
            try value.encode("rename", forKey: .kind); try value.encode(path, forKey: .path)
            try value.encode(toPath, forKey: .toPath); try value.encode(revision, forKey: .expectedRevision)
        }
    }

    func validate() throws {
        switch self {
        case let .write(path, revision, content):
            try nativeVaultSyncValidatePath(path)
            guard content.utf8.count <= 100_000, revision.map(NativeVaultSyncFeed.validRevision) ?? true else { throw NativeVaultSyncError.invalidRequest }
        case let .delete(path, revision):
            try nativeVaultSyncValidatePath(path)
            guard NativeVaultSyncFeed.validRevision(revision) else { throw NativeVaultSyncError.invalidRequest }
        case let .rename(path, toPath, revision):
            try nativeVaultSyncValidatePath(path)
            try nativeVaultSyncValidatePath(toPath)
            guard path != toPath, NativeVaultSyncFeed.validRevision(revision) else { throw NativeVaultSyncError.invalidRequest }
        }
    }
}

struct NativeVaultSyncBatchResult: Decodable, Sendable {
    struct Row: Decodable, Sendable {
        enum Status: String, Decodable, Sendable { case applied, conflict }
        struct Conflict: Decodable, Sendable {
            let code: String
            let path: String
            let expectedRevision: String?
            let currentRevision: String?
            let currentContent: String?
        }
        let index: Int
        let status: Status
        let revision: String?
        let conflict: Conflict?
    }
    let results: [Row]
    let settings: NativeVaultSyncSettings
    var sourceOfTruth: NativeVaultSyncSettings.SourceOfTruth { settings.sourceOfTruth }

    private enum CodingKeys: String, CodingKey { case results }
    init(from decoder: Decoder) throws {
        results = try decoder.container(keyedBy: CodingKeys.self).decode([Row].self, forKey: .results)
        settings = try NativeVaultSyncSettings(from: decoder)
    }

    func validate(changes: [NativeVaultSyncBatchChange], status: Int) throws {
        guard results.count == changes.count, status == 200 || status == 409,
              (status == 409) == results.allSatisfy({ $0.status == .conflict }) else { throw NativeVaultSyncError.invalidResponse }
        for (index, row) in results.enumerated() {
            guard row.index == index else { throw NativeVaultSyncError.invalidResponse }
            let source: String
            let expected: String?
            let appliedRevision: String?
            let destination: String?
            switch changes[index] {
            case let .write(path, revision, content):
                (source, expected, appliedRevision, destination) = (path, revision, NativeMemoryVaultPortability.digest(content), nil)
            case let .rename(path, toPath, revision):
                (source, expected, appliedRevision, destination) = (path, revision, revision, toPath)
            case let .delete(path, revision):
                (source, expected, appliedRevision, destination) = (path, revision, nil, nil)
            }
            if row.status == .applied {
                guard row.conflict == nil, row.revision == appliedRevision else { throw NativeVaultSyncError.invalidResponse }
            } else {
                guard row.revision == nil, let conflict = row.conflict, conflict.code == "revision_conflict",
                      conflict.currentRevision.map(NativeVaultSyncFeed.validRevision) ?? true, conflict.currentContent == nil
                else { throw NativeVaultSyncError.invalidResponse }
                let matchesSource = conflict.path.utf8.elementsEqual(source.utf8) && conflict.expectedRevision == expected
                let matchesDestination = destination.map { conflict.path.utf8.elementsEqual($0.utf8) } == true &&
                    conflict.expectedRevision == nil
                guard matchesSource || matchesDestination else { throw NativeVaultSyncError.invalidResponse }
            }
        }
    }
}

struct NativeVaultSyncWorkspaceMapping: Codable, Sendable {
    let sourceWorkspaceKey: String
    let targetWorkspaceKey: String
}

struct NativeVaultSyncExpectedRevision: Codable, Sendable {
    let path: String
    let revision: String
}

struct NativeVaultSyncMigrationPreview: Decodable, Sendable {
    struct Item: Decodable, Sendable {
        enum Status: String, Decodable, Sendable { case create, update, conflict, unchanged }
        let sourcePath: String
        let targetPath: String
        let status: Status
        let expectedRevision: String?
        let currentRevision: String?
        let incomingRevision: String
        let currentContent: String?
    }
    struct Counts: Decodable, Sendable {
        let create: Int
        let update: Int
        let conflict: Int
        let unchanged: Int
    }
    let planId: String
    let items: [Item]
    let counts: Counts
    let directoryConflicts: [String]
    let directories: Int
    let workspaceConfigs: Int
    let revisions: Int
}

struct NativeVaultSyncMigrationApply: Decodable, Sendable {
    let checkpointId: UUID?
    let created: Int
    let updated: Int
}

struct NativeVaultSyncMigrationUndo: Decodable, Sendable { let undone: Bool }

struct NativeVaultSyncClient: Sendable {
    private let grant: NativeSessionGrant
    private let handshake: NativeHostedHandshake
    private let handshakeIssuer: NativeIssuer
    private let transport: any NativeHTTPTransport
    private let now: @Sendable () -> Date
    private let authorize: @Sendable () throws -> Void
    private let verifySelection: @MainActor @Sendable () throws -> Void
    private static let path = "/api/native/v1/vault-sync"
    private static let maximumJSONBytes = 12_500_000

    init(grant: NativeSessionGrant, handshake: NativeHostedHandshake, handshakeIssuer: NativeIssuer,
         transport: any NativeHTTPTransport = CookieFreeNativeHTTPTransport(),
         now: @escaping @Sendable () -> Date = { Date() },
         verifySelection: @escaping @MainActor @Sendable () throws -> Void = {},
         authorize: @escaping @Sendable () throws -> Void = {}) {
        self.grant = grant; self.handshake = handshake; self.handshakeIssuer = handshakeIssuer
        self.transport = transport; self.now = now; self.authorize = authorize; self.verifySelection = verifySelection
    }

    func note(path: String) async throws -> NativeVaultSyncNote {
        try nativeVaultSyncValidatePath(path)
        let result = try await send(method: "GET", query: [URLQueryItem(name: "path", value: path)], maximumResponseBytes: 650_000)
        if result.statusCode == 404 { throw try mappedError(result, expected: "note_not_found", as: .noteMissing) }
        let note: NoteEnvelope = try decode(result)
        try note.note.validate()
        guard note.note.path.utf8.elementsEqual(path.utf8) else { throw NativeVaultSyncError.invalidResponse }
        try authorize()
        return note.note
    }

    func feed(cursor: String? = nil, limit: Int = 50, afterSequence: Int? = nil) async throws -> NativeVaultSyncFeed {
        guard (1...100).contains(limit), cursor.map({ (1...512).contains($0.utf8.count) }) ?? true,
              afterSequence.map({ (0...9_007_199_254_740_991).contains($0) }) ?? true
        else { throw NativeVaultSyncError.invalidRequest }
        var query = [URLQueryItem(name: "limit", value: String(limit)), URLQueryItem(name: "recovery", value: "snapshot")]
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        let result = try await send(method: "GET", query: query, maximumResponseBytes: 300_000)
        if result.statusCode == 409 {
            let failure: ErrorEnvelope = try decode(result, accepted: [409])
            if failure.error.code == "cursor_invalid" { throw NativeVaultSyncError.cursorInvalid }
            if failure.error.code == "feed_gap", failure.error.recovery == "full_resync" { throw NativeVaultSyncError.feedGap }
            throw NativeVaultSyncError.invalidResponse
        }
        let feed: NativeVaultSyncFeed = try decode(result)
        try feed.validate(afterSequence: afterSequence)
        if feed.changes.isEmpty, let cursor, !feed.cursor.utf8.elementsEqual(cursor.utf8) {
            throw NativeVaultSyncError.invalidResponse
        }
        try authorize()
        return feed
    }

    func snapshot(pageToken: String? = nil, limit: Int = 50) async throws -> NativeVaultSyncSnapshotPage {
        guard (1...100).contains(limit),
              pageToken.map({ (1...100).contains($0.utf8.count) }) ?? true else { throw NativeVaultSyncError.invalidRequest }
        var query = [URLQueryItem(name: "snapshot", value: "1"), URLQueryItem(name: "limit", value: String(limit))]
        if let pageToken { query.append(URLQueryItem(name: "pageToken", value: pageToken)) }
        let result = try await send(method: "GET", query: query, maximumResponseBytes: 1_000_000)
        if result.statusCode == 409 { throw try mappedError(result, expected: "snapshot_invalid", as: .snapshotInvalid) }
        if result.statusCode == 413 { throw try mappedError(result, expected: "snapshot_limit", as: .snapshotLimit) }
        let page: NativeVaultSyncSnapshotPage = try decode(result)
        try page.validate(limit: limit, requestedToken: pageToken)
        try authorize()
        return page
    }

    var archiveCaptureIdentity: NativeCredentialKey { grant.session.credentialKey }

    func verifyArchiveAuthorization() async throws {
        try Task.checkCancellation()
        guard grant.session.hasVaultSyncConsent, grant.session.expiresAt > now() else {
            throw NativeVaultSyncError.consentRequired
        }
        guard handshakeIssuer == grant.session.issuer, handshake.isCompatible,
              handshake.capabilities.contains("vault-sync-v1") else { throw NativeVaultSyncError.updateRequired }
        try await verifySelection()
        try authorize()
    }

    func archivePage(pageToken: String?) async throws -> NativeVaultSyncArchivePage {
        guard pageToken.map({ (1...100).contains($0.utf8.count) }) ?? true else {
            throw NativeVaultSyncError.invalidRequest
        }
        var query = [URLQueryItem(name: "archive", value: "1"), URLQueryItem(name: "limit", value: "100")]
        if let pageToken { query.append(.init(name: "pageToken", value: pageToken)) }
        let result = try await send(method: "GET", query: query, maximumResponseBytes: NativeVaultSyncArchivePage.maximumBytes)
        if result.statusCode == 409 { throw try mappedError(result, expected: "archive_invalid", as: .archiveInvalid) }
        if result.statusCode == 413 { throw try mappedError(result, expected: "archive_limit", as: .archiveLimit) }
        guard result.statusCode == 200 else { throw NativeVaultSyncError.invalidResponse }
        let page = try NativeVaultSyncArchivePage.decode(result.data)
        try authorize()
        return page
    }

    func settings() async throws -> NativeVaultSyncSettings {
        let result = try await send(method: "GET", query: [URLQueryItem(name: "settings", value: "1")],
                                    maximumResponseBytes: 4_096)
        let settings: NativeVaultSyncSettings = try decode(result)
        try authorize()
        return settings
    }

    func prepareBatch(_ changes: [NativeVaultSyncBatchChange]) throws -> NativeVaultSyncPreparedOperation {
        guard (1...100).contains(changes.count) else { throw NativeVaultSyncError.invalidRequest }
        try changes.forEach { try $0.validate() }
        return try prepare(.batch) { id in BatchPayload(action: .batch, operationId: id, changes: changes) }
    }

    func previewMigration(archive: NativeMemoryVaultPortability.Archive,
                          workspaceMappings: [NativeVaultSyncWorkspaceMapping],
                          expectedRevisions: [NativeVaultSyncExpectedRevision] = [],
                          importWorkspaceConfigs: Bool = false, importHistory: Bool = false) async throws -> NativeVaultSyncMigrationPreview {
        try NativeMemoryVaultPortability.validate(archive)
        try validateMigrationInput(workspaceMappings: workspaceMappings, expectedRevisions: expectedRevisions)
        let payload = MigrationPayload(action: "previewMigration", archive: archive, workspaceMappings: workspaceMappings,
                                       expectedRevisions: expectedRevisions, importWorkspaceConfigs: importWorkspaceConfigs,
                                       importHistory: importHistory, planId: nil, selectedPaths: nil, operationId: nil)
        let result = try await send(method: "POST", body: JSONEncoder().encode(payload), maximumResponseBytes: Self.maximumJSONBytes)
        let preview: NativeVaultSyncMigrationPreview = try decode(result)
        guard NativeVaultSyncFeed.validRevision(preview.planId), preview.items.count <= 500,
              preview.counts.create >= 0, preview.counts.update >= 0, preview.counts.conflict >= 0, preview.counts.unchanged >= 0,
              preview.counts.create == preview.items.filter({ $0.status == .create }).count,
              preview.counts.update == preview.items.filter({ $0.status == .update }).count,
              preview.counts.conflict == preview.items.filter({ $0.status == .conflict }).count,
              preview.counts.unchanged == preview.items.filter({ $0.status == .unchanged }).count,
              preview.directoryConflicts.count <= 500, preview.directories >= 0,
              preview.workspaceConfigs >= 0, preview.revisions >= 0 else { throw NativeVaultSyncError.invalidResponse }
        for item in preview.items {
            try NativeMemoryVaultPortability.validatePath(item.sourcePath, folder: false)
            try NativeMemoryVaultPortability.validatePath(item.targetPath, folder: false)
            guard NativeVaultSyncFeed.validRevision(item.incomingRevision),
                  item.expectedRevision.map(NativeVaultSyncFeed.validRevision) ?? true,
                  item.currentRevision.map(NativeVaultSyncFeed.validRevision) ?? true,
                  (item.currentContent?.utf8.count ?? 0) <= 100_000,
                  item.currentContent.map({ content in
                      NativeMemoryVaultPortability.digest(content) == item.currentRevision
                  }) ?? true else { throw NativeVaultSyncError.invalidResponse }
        }
        try authorize()
        return preview
    }

    func prepareMigrationApply(archive: NativeMemoryVaultPortability.Archive,
                               workspaceMappings: [NativeVaultSyncWorkspaceMapping],
                               expectedRevisions: [NativeVaultSyncExpectedRevision] = [],
                               importWorkspaceConfigs: Bool = false, importHistory: Bool = false,
                               planId: String, selectedPaths: [String]) throws -> NativeVaultSyncPreparedOperation {
        try validateMigrationApply(archive: archive, workspaceMappings: workspaceMappings, expectedRevisions: expectedRevisions,
                                   planId: planId, selectedPaths: selectedPaths)
        return try prepare(.applyMigration) { id in
            MigrationPayload(action: "applyMigration", archive: archive, workspaceMappings: workspaceMappings,
                             expectedRevisions: expectedRevisions, importWorkspaceConfigs: importWorkspaceConfigs,
                             importHistory: importHistory, planId: planId, selectedPaths: selectedPaths, operationId: id)
        }
    }

    func prepareMigrationUndo(checkpointId: UUID) throws -> NativeVaultSyncPreparedOperation {
        try prepare(.undoMigration) { id in
            UndoPayload(action: .undoMigration, operationId: id, checkpointId: checkpointId.uuidString.lowercased())
        }
    }

    func prepareSourceOfTruth(expected: NativeVaultSyncSettings.SourceOfTruth,
                              sourceOfTruth: NativeVaultSyncSettings.SourceOfTruth) throws -> NativeVaultSyncPreparedOperation {
        try prepare(.setSourceOfTruth) { id in
            SettingsPayload(action: .setSourceOfTruth, operationId: id, expectedSourceOfTruth: expected, sourceOfTruth: sourceOfTruth)
        }
    }

    func dispatch(_ operation: NativeVaultSyncPreparedOperation) async throws -> NativeVaultSyncOperationOutcome {
        let request = try readOperation(operation)
        let result = try await send(method: "POST", body: operation.body, maximumResponseBytes: 220_000)
        let value = try outcome(result: result, for: operation, request: request, isReceipt: false)
        try authorize()
        return value
    }

    func receipt(for operation: NativeVaultSyncPreparedOperation) async throws -> NativeVaultSyncOperationOutcome? {
        let request = try readOperation(operation)
        let result = try await send(method: "GET", query: [URLQueryItem(name: "operationId", value: operation.id)],
                                    maximumResponseBytes: 220_000)
        if result.statusCode == 404, try errorCode(result) == "operation_not_found" {
            try authorize()
            return nil
        }
        let value = try outcome(result: result, for: operation, request: request, isReceipt: true)
        try authorize()
        return value
    }

    func checkpoint(operationID: String) async throws -> UUID {
        guard NativeVaultSyncPreparedOperation.validID(operationID) else { throw NativeVaultSyncError.invalidRequest }
        let query = [URLQueryItem(name: "operationId", value: operationID), URLQueryItem(name: "checkpoint", value: "1")]
        let result = try await send(method: "GET", query: query, maximumResponseBytes: 4_096)
        if result.statusCode == 404 { throw try mappedError(result, expected: "checkpoint_not_found", as: .checkpointMissing) }
        let checkpoint: CheckpointEnvelope = try decode(result)
        guard checkpoint.operationId == operationID else { throw NativeVaultSyncError.invalidResponse }
        try authorize()
        return checkpoint.checkpointId
    }

    private func prepare<Payload: Encodable>(
        _ kind: NativeVaultSyncPreparedOperation.Kind, payload: (String) -> Payload
    ) throws -> NativeVaultSyncPreparedOperation {
        let milliseconds = now().timeIntervalSince1970 * 1_000
        guard (1_000_000_000_000...9_999_999_999_999).contains(milliseconds) else { throw NativeVaultSyncError.invalidRequest }
        let id = "\(Int64(milliseconds)):\(UUID().uuidString.lowercased())"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let body = try encoder.encode(payload(id))
        guard body.count <= Self.maximumJSONBytes else { throw NativeVaultSyncError.invalidRequest }
        return NativeVaultSyncPreparedOperation(id: id, kind: kind, body: body,
            issuer: grant.session.issuer.rawValue, owner: grant.session.account.ownerId)
    }

    private func readOperation(_ operation: NativeVaultSyncPreparedOperation) throws -> OperationRequest {
        guard operation.issuer.utf8.elementsEqual(grant.session.issuer.rawValue.utf8),
              operation.owner.utf8.elementsEqual(grant.session.account.ownerId.utf8),
              NativeVaultSyncPreparedOperation.validID(operation.id),
              (1...Self.maximumJSONBytes).contains(operation.body.count),
              let document = try? JSONDecoder().decode(OperationDocument.self, from: operation.body),
              document.action == operation.kind, document.operationId == operation.id
        else { throw NativeVaultSyncError.invalidRequest }
        let decoder = JSONDecoder()
        switch operation.kind {
        case .batch:
            guard let payload = try? decoder.decode(BatchPayload.self, from: operation.body),
                  (1...100).contains(payload.changes.count) else { throw NativeVaultSyncError.invalidRequest }
            return .batch(payload.changes)
        case .applyMigration:
            guard let payload = try? decoder.decode(MigrationPayload.self, from: operation.body),
                  let planId = payload.planId, let selectedPaths = payload.selectedPaths else { throw NativeVaultSyncError.invalidRequest }
            try validateMigrationApply(archive: payload.archive, workspaceMappings: payload.workspaceMappings,
                                       expectedRevisions: payload.expectedRevisions, planId: planId, selectedPaths: selectedPaths)
            return .applyMigration(selectedCount: selectedPaths.count)
        case .undoMigration:
            guard let payload = try? decoder.decode(UndoPayload.self, from: operation.body),
                  let checkpoint = UUID(uuidString: payload.checkpointId),
                  checkpoint.uuidString.lowercased() == payload.checkpointId
            else { throw NativeVaultSyncError.invalidRequest }
            return .undoMigration
        case .setSourceOfTruth:
            guard let payload = try? decoder.decode(SettingsPayload.self, from: operation.body)
            else { throw NativeVaultSyncError.invalidRequest }
            return .setSourceOfTruth(payload.sourceOfTruth)
        }
    }

    private func outcome(result: NativeHTTPResult, for operation: NativeVaultSyncPreparedOperation,
                         request: OperationRequest, isReceipt: Bool) throws -> NativeVaultSyncOperationOutcome {
        let status: Int
        if isReceipt {
            let envelope: ReceiptHeader = try decode(result)
            guard envelope.operationId == operation.id, envelope.status == "completed", [200, 404, 409].contains(envelope.httpStatus)
            else { throw NativeVaultSyncError.invalidResponse }
            status = envelope.httpStatus
        } else {
            status = result.statusCode
        }

        func body<T: Decodable>(_ type: T.Type) throws -> T {
            if isReceipt {
                let envelope: ReceiptBody<T> = try decode(result)
                return envelope.result
            }
            return try decode(result, accepted: [status])
        }

        switch request {
        case let .batch(changes) where status == 200 || status == 409:
            let value = try body(NativeVaultSyncBatchResult.self)
            try value.validate(changes: changes, status: status)
            return .batch(value)
        case let .applyMigration(selectedCount) where status == 200:
            let value = try body(NativeVaultSyncMigrationApply.self)
            guard (0...selectedCount).contains(value.created), value.updated == selectedCount - value.created,
                  selectedCount == 0 || value.checkpointId != nil else { throw NativeVaultSyncError.invalidResponse }
            return .migrationApplied(value)
        case .undoMigration where status == 200:
            guard try body(NativeVaultSyncMigrationUndo.self).undone else { throw NativeVaultSyncError.invalidResponse }
            return .migrationUndone
        case .undoMigration where status == 404:
            guard try body(ErrorEnvelope.self).error.code == "checkpoint_not_found" else { throw NativeVaultSyncError.invalidResponse }
            return .checkpointMissing
        case .applyMigration where status == 409, .undoMigration where status == 409:
            guard try body(ErrorEnvelope.self).error.code == "migration_conflict" else { throw NativeVaultSyncError.invalidResponse }
            return .migrationConflict(try body(NativeVaultSyncSettings.self))
        case let .setSourceOfTruth(expectedOutcome) where status == 200:
            let value = try body(NativeVaultSyncSettings.self)
            guard value.sourceOfTruth == expectedOutcome else { throw NativeVaultSyncError.invalidResponse }
            return .sourceOfTruth(value)
        case .setSourceOfTruth where status == 409:
            guard try body(ErrorEnvelope.self).error.code == "authority_conflict" else { throw NativeVaultSyncError.invalidResponse }
            return .authorityConflict(try body(NativeVaultSyncSettings.self))
        default:
            throw NativeVaultSyncError.invalidResponse
        }
    }

    private func send(method: String, query: [URLQueryItem] = [], body: Data? = nil,
                                    maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        guard grant.session.hasVaultSyncConsent, grant.session.expiresAt > now() else { throw NativeVaultSyncError.consentRequired }
        guard handshakeIssuer == grant.session.issuer, handshake.isCompatible,
              handshake.capabilities.contains("vault-sync-v1") else { throw NativeVaultSyncError.updateRequired }
        var components = URLComponents(url: grant.session.issuer.endpoint(Self.path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw NativeVaultSyncError.invalidRequest }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: CookieFreeNativeHTTPTransport.requestTimeout)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "X-Fusion-Hosted-Protocol")
        request.setValue("Bearer " + grant.accessToken.rawValue, forHTTPHeaderField: "Authorization")
        if let body {
            guard body.count <= Self.maximumJSONBytes else { throw NativeVaultSyncError.invalidRequest }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        try await verifySelection()
        try authorize()
        let result = try await transport.send(request, maximumResponseBytes: maximumResponseBytes)
        try Task.checkCancellation()
        try await verifySelection()
        guard grant.session.expiresAt > now() else { throw NativeVaultSyncError.consentRequired }
        try authorize()
        guard result.url == url, result.data.count <= maximumResponseBytes else { throw NativeVaultSyncError.invalidResponse }
        if result.statusCode == 503 { throw NativeVaultSyncError.unavailable }
        if result.statusCode == 404, method == "GET", result.mimeType?.lowercased() != "application/json" {
            throw NativeVaultSyncError.serviceDisabled
        }
        guard result.mimeType?.lowercased() == "application/json" else { throw NativeVaultSyncError.invalidResponse }
        switch result.statusCode {
        case 401: throw NativeVaultSyncError.unauthorized
        case 403: throw NativeVaultSyncError.forbidden
        case 404:
            if try errorCode(result) == "vault_sync_disabled" { throw NativeVaultSyncError.serviceDisabled }
        case 409:
            if (try? errorCode(result)) == "operation_id_conflict" { throw NativeVaultSyncError.operationIDConflict }
        case 410: throw try mappedError(result, expected: "operation_expired", as: .operationExpired)
        case 426: throw NativeVaultSyncError.updateRequired
        case 429: throw try mappedError(result, expected: "operation_capacity", as: .operationCapacity)
        default: break
        }
        return result
    }

    private func decode<T: Decodable>(_ result: NativeHTTPResult, accepted: Set<Int> = [200]) throws -> T {
        guard accepted.contains(result.statusCode), let value = try? JSONDecoder().decode(T.self, from: result.data) else {
            throw NativeVaultSyncError.invalidResponse
        }
        return value
    }

    private func errorCode(_ result: NativeHTTPResult) throws -> String {
        let envelope: ErrorEnvelope = try decode(result, accepted: [result.statusCode])
        return envelope.error.code
    }

    private func mappedError(_ result: NativeHTTPResult, expected: String, as error: NativeVaultSyncError) throws -> NativeVaultSyncError {
        guard try errorCode(result) == expected else { throw NativeVaultSyncError.invalidResponse }
        return error
    }

    private func validateMigrationInput(workspaceMappings: [NativeVaultSyncWorkspaceMapping],
                                        expectedRevisions: [NativeVaultSyncExpectedRevision]) throws {
        guard workspaceMappings.count <= 500, expectedRevisions.count <= 500 else { throw NativeVaultSyncError.invalidRequest }
        for mapping in workspaceMappings {
            guard NativeMemoryVault.validWorkspaceKey(mapping.sourceWorkspaceKey[...]),
                  NativeMemoryVault.validWorkspaceKey(mapping.targetWorkspaceKey[...]) else { throw NativeVaultSyncError.invalidRequest }
        }
        for expected in expectedRevisions {
            try NativeMemoryVaultPortability.validatePath(expected.path, folder: false)
            guard NativeVaultSyncFeed.validRevision(expected.revision) else { throw NativeVaultSyncError.invalidRequest }
        }
    }

    private func validateMigrationApply(archive: NativeMemoryVaultPortability.Archive,
                                        workspaceMappings: [NativeVaultSyncWorkspaceMapping],
                                        expectedRevisions: [NativeVaultSyncExpectedRevision],
                                        planId: String, selectedPaths: [String]) throws {
        try NativeMemoryVaultPortability.validate(archive)
        try validateMigrationInput(workspaceMappings: workspaceMappings, expectedRevisions: expectedRevisions)
        guard NativeVaultSyncFeed.validRevision(planId), selectedPaths.count <= 500,
              Set(selectedPaths).count == selectedPaths.count else { throw NativeVaultSyncError.invalidRequest }
        try selectedPaths.forEach { try nativeVaultSyncValidatePath($0) }
    }

    private struct NoteEnvelope: Decodable { let note: NativeVaultSyncNote }
    private struct ErrorEnvelope: Decodable {
        struct Failure: Decodable { let code: String; let recovery: String? }
        let error: Failure
    }
    private struct OperationDocument: Decodable { let action: NativeVaultSyncPreparedOperation.Kind; let operationId: String }
    private struct ReceiptHeader: Decodable { let operationId: String; let status: String; let httpStatus: Int }
    private struct ReceiptBody<Result: Decodable>: Decodable { let result: Result }
    private struct CheckpointEnvelope: Decodable { let operationId: String; let checkpointId: UUID }
    private enum OperationRequest {
        case batch([NativeVaultSyncBatchChange]), applyMigration(selectedCount: Int), undoMigration
        case setSourceOfTruth(NativeVaultSyncSettings.SourceOfTruth)
    }
    private struct BatchPayload: Codable {
        let action: NativeVaultSyncPreparedOperation.Kind
        let operationId: String
        let changes: [NativeVaultSyncBatchChange]
    }
    private struct UndoPayload: Codable {
        let action: NativeVaultSyncPreparedOperation.Kind
        let operationId: String
        let checkpointId: String
    }
    private struct SettingsPayload: Codable {
        let action: NativeVaultSyncPreparedOperation.Kind
        let operationId: String
        let expectedSourceOfTruth: NativeVaultSyncSettings.SourceOfTruth
        let sourceOfTruth: NativeVaultSyncSettings.SourceOfTruth
    }
    private struct MigrationPayload: Codable {
        let action: String
        let archive: NativeMemoryVaultPortability.Archive
        let workspaceMappings: [NativeVaultSyncWorkspaceMapping]
        let expectedRevisions: [NativeVaultSyncExpectedRevision]
        let importWorkspaceConfigs: Bool
        let importHistory: Bool
        let planId: String?
        let selectedPaths: [String]?
        let operationId: String?
    }
}

/// Sync mutations must fit both the portable Mac vault and server path rules.
private func nativeVaultSyncValidatePath(_ path: String) throws {
    try NativeMemoryVaultPortability.validatePath(path, folder: false)
    for part in path.split(separator: "/") {
        guard part.lowercased() != ".fusion", part.last != ".", part.last != " ",
              part.rangeOfCharacter(from: CharacterSet(charactersIn: #":<>|"*?"#)) == nil,
              part.range(of: #"(?i)^(?:con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])(?:\.|$)"#, options: .regularExpression) == nil
        else { throw NativeVaultSyncError.invalidRequest }
    }
}
