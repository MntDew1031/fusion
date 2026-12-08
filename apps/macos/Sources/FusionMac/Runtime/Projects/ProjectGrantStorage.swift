import Foundation
import FusionCore

protocol ProjectGrantStoring: Sendable {
    func load() async throws -> ProjectGrantDocument?
    func replace(_ record: ProjectGrantRecord, expecting prior: ProjectGrantRecord?) async throws -> Bool
    func remove(_ prior: ProjectGrantRecord) async throws -> Bool
}

enum ProjectGrantStorageError: String, Error, Sendable {
    case unavailable, unsafeMetadata, lockTimeout, invalidReplacement, commitUncertain
}

/// Project-only storage. An absent load/remove never creates a directory or profile.
/// All synchronous filesystem work runs on this non-main actor's executor.
actor ProjectGrantStorage: ProjectGrantStoring {
    private let files: ProjectGrantStorageFiles

    init(rootURL: URL? = nil, budget: ProjectResourceBudget,
         commitCheckpoint: @escaping @Sendable (ProjectGrantStorageCheckpoint) throws -> Void = { _ in }) {
        files = ProjectGrantStorageFiles(rootURL: rootURL, budget: budget, commitCheckpoint: commitCheckpoint)
    }

    func load() throws -> ProjectGrantDocument? {
        try files.transaction(create: false) { document in (document, nil) }
    }

    func replace(_ record: ProjectGrantRecord, expecting prior: ProjectGrantRecord?) throws -> Bool {
        if let prior {
            guard prior.id == record.id, prior.ownerID == record.ownerID,
                  record.revision == (try ProjectGrantDocument.nextRevision(after: prior.revision)),
                  prior.createdAt == record.createdAt else { throw ProjectGrantStorageError.invalidReplacement }
        } else if record.revision != 1 { throw ProjectGrantStorageError.invalidReplacement }
        return try files.transaction(create: prior == nil) { document in
            if let document, document.profileID != record.ownerID { throw ProjectError.profileConflict }
            let current = document?.grants.first { $0.id == record.id }
            guard current == prior else { return (false, nil) }
            var grants = document?.grants ?? []
            if let index = grants.firstIndex(where: { $0.id == record.id }) { grants[index] = record }
            else { grants.append(record) }
            let updated = try ProjectGrantDocument(profileID: record.ownerID,
                revision: document.map { try ProjectGrantDocument.nextRevision(after: $0.revision) } ?? 1, grants: grants)
            return (true, updated)
        }
    }

    func remove(_ prior: ProjectGrantRecord) throws -> Bool {
        try files.transaction(create: false) { document in
            guard let document else { return (false, nil) }
            guard document.profileID == prior.ownerID else { throw ProjectError.profileConflict }
            guard document.grants.contains(prior) else { return (false, nil) }
            return (true, try ProjectGrantDocument(profileID: prior.ownerID,
                revision: ProjectGrantDocument.nextRevision(after: document.revision), grants: document.grants.filter { $0.id != prior.id }))
        }
    }
}

/// Test injection only: checkpoints have no paths, bookmark bytes or metadata values.
enum ProjectGrantStorageCheckpoint: Sendable { case coordinationMissing, temporarySynced, renamed, directorySynced }
