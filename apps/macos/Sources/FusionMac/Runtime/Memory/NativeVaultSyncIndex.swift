import Foundation

/// A complete hosted inventory and its matching cursor. Local agreements remain
/// separate so replacing the inventory cannot lose a pending local edit.
struct NativeVaultSyncIndex: Sendable {
    enum Failure: Error, Equatable { case fullResyncRequired }

    private(set) var journal: NativeVaultSyncJournal
    private(set) var rebuiltFromStart = false
    private(set) var savedCapture: NativeVaultSyncJournalStore.Snapshot?

    struct Resume: Sendable {
        let store: NativeVaultSyncJournalStore
        let saved: NativeVaultSyncJournalStore.Snapshot?
        let check: NativeVaultSyncCoordinator.Check
    }

    init(binding: NativeVaultSyncJournal.Binding) throws {
        journal = try NativeVaultSyncJournal(binding: binding)
        try journal.installReviewedBaseline(revisions: [:], cursor: nil, sequence: 0)
    }

    init(saved: NativeVaultSyncJournal) throws {
        guard !saved.hasUnsettledWork else { throw NativeVaultSyncJournal.Failure.reviewRequired }
        journal = saved
    }

    func refreshed(using client: NativeVaultSyncClient, resume: Resume? = nil) async throws -> Self {
        if journal.requiresResync || journal.snapshotProgress != nil {
            return try await readingSnapshot(using: client, resume: resume)
        }
        do {
            return try await readingPages(using: client, resume: resume)
        } catch let error as NativeVaultSyncError where error == .cursorInvalid || error == .feedGap {
            return try await readingSnapshot(using: client, resume: resume)
        } catch NativeVaultSyncJournal.Failure.feedGap {
            return try await readingSnapshot(using: client, resume: resume)
        }
    }

    private func readingSnapshot(using client: NativeVaultSyncClient, resume: Resume?) async throws -> Self {
        var next = self
        next.savedCapture = resume?.saved
        do {
            try await next.stageCapture(using: client, resume: resume)
        } catch NativeVaultSyncError.snapshotInvalid {
            try next.journal.stageSnapshot(nil)
            try await next.persistCapture(resume)
            do {
                try await next.stageCapture(using: client, resume: resume)
            } catch NativeVaultSyncError.snapshotInvalid {
                try next.journal.stageSnapshot(nil)
                try await next.persistCapture(resume)
                throw NativeVaultSyncError.snapshotInvalid
            }
        }
        guard let progress = next.journal.snapshotProgress, let cursor = progress.cursor else {
            throw Failure.fullResyncRequired
        }
        next.rebuiltFromStart = true
        try next.journal.installSnapshot(revisions: progress.revisions, cursor: cursor)
        return next
    }

    private mutating func persistCapture(_ resume: Resume?) async throws {
        guard let resume, savedCapture?.journal != journal else { return }
        try await resume.check()
        savedCapture = try await resume.store.save(journal, expectedSHA256: savedCapture?.sha256)
        try await resume.check()
    }

    private static func pathKey(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased(with: Locale(identifier: "en_US"))
    }

    private mutating func stageCapture(using client: NativeVaultSyncClient, resume: Resume?) async throws {
        var progress = journal.snapshotProgress
        var paths = Set(progress?.revisions.keys.map(Self.pathKey) ?? [])
        var tokens = Set(progress?.tokens ?? [])
        while progress?.cursor == nil {
            try await resume?.check()
            let page = try await client.snapshot(pageToken: progress?.tokens.last, limit: 100)
            var updated = progress ?? .init(id: page.snapshotId, capturedAt: page.capturedAt, expiresAt: page.expiresAt)
            guard page.snapshotId == updated.id, page.capturedAt == updated.capturedAt,
                  page.expiresAt == updated.expiresAt else { throw Failure.fullResyncRequired }
            for note in page.notes {
                guard paths.insert(Self.pathKey(note.path)).inserted else { throw Failure.fullResyncRequired }
                updated.revisions[note.path] = note.revision
                updated.totalBytes += note.size
            }
            if !page.hasMore, let cursor = page.cursor {
                for path in paths {
                    let parts = path.split(separator: "/")
                    guard !(1..<parts.count).contains(where: { paths.contains(parts.prefix($0).joined(separator: "/")) }) else {
                        throw Failure.fullResyncRequired
                    }
                }
                updated.cursor = cursor
            } else if let token = page.nextPageToken, !page.notes.isEmpty, tokens.insert(token).inserted {
                updated.tokens.append(token)
            } else {
                throw Failure.fullResyncRequired
            }
            try journal.stageSnapshot(updated)
            try await persistCapture(resume)
            progress = updated
        }
    }

    private func readingPages(using client: NativeVaultSyncClient, resume: Resume?) async throws -> Self {
        var next = self
        for _ in 0..<100 {
            let cursor = next.journal.cursor
            let page = try await client.feed(cursor: cursor, limit: 100, afterSequence: next.journal.validatedSequence)
            guard !page.hasMore || page.cursor != cursor else { throw NativeVaultSyncError.feedGap }
            let changes = try page.changes.map { change in
                guard let kind = NativeVaultSyncJournal.FeedChange.Kind(rawValue: change.kind.rawValue) else {
                    throw Failure.fullResyncRequired
                }
                return NativeVaultSyncJournal.FeedChange(kind: kind, path: change.path, revision: change.revision,
                    previousRevision: change.previousRevision, fromPath: change.fromPath, sequence: change.sequence)
            }
            var revisions = next.journal.bases
            for change in changes {
                let source = change.fromPath ?? change.path
                guard revisions[source] == change.previousRevision,
                      change.fromPath == nil || revisions[change.path] == nil else {
                    throw NativeVaultSyncError.feedGap
                }
                if change.fromPath != nil { revisions.removeValue(forKey: source) }
                revisions[change.path] = change.revision
            }
            try next.journal.acknowledgePage(changes: changes, cursor: page.cursor, hasMore: page.hasMore)
            if !page.hasMore { return next }
        }
        return try await readingSnapshot(using: client, resume: resume)
    }
}
