import Foundation
import FusionCore

/// Selection publication is last. A partially populated destination can never
/// be selected, and the original vault is never mutated during the move.
@MainActor
enum NativeHostedVaultMove {
    static func apply(_ capture: NativeVaultSyncCapturedArchive, into parent: URL,
                      source: NativeMemoryVault, current: NativeMemoryGalaxyBookmarks.Record,
                      bookmarks: NativeMemoryGalaxyBookmarks, session: NativeVaultSyncDriver.Session,
                      journalRoot: URL? = nil, canChangeVault: @MainActor () -> Bool) async throws -> URL {
        guard capture.identity == session.access.client.archiveCaptureIdentity,
              capture.identity.account == session.access.key else { throw NativeVaultSyncError.invalidRequest }
        let profile = current.profileID
        func check() throws {
            guard canChangeVault() else { throw NativeMemoryVault.Failure.conflict }
            try session.check()
            try bookmarks.requireCurrent(current, profile: profile)
        }
        try check()
        try await session.coordinator.requireSettledForLocalMove(check: session.check)
        try check()
        let scope = parent.startAccessingSecurityScopedResource()
        defer { if scope { parent.stopAccessingSecurityScopedResource() } }
        let publication = session.access.publication
        let prepared = try await source.buildHostedTransfer(capture, in: parent, publication: publication)
        try check()
        let staged = try NativeMemoryVault(url: prepared.paths.hosted)
        try await staged.populateHostedMove(capture, publication: publication)
        try check()
        try await Task.detached(priority: .utility) {
            try NativeHostedVaultMoveFiles.publish(prepared.paths, in: parent, publication: publication)
        }.value
        let next = try await bookmarks.prepareHostedSelection(prepared.paths.finalHosted, replacing: current)
        let backup = try await bookmarks.prepareHostedSelection(prepared.paths.finalBackup, replacing: current)
        let account = session.access.key
        let previousBinding = NativeVaultSyncJournal.Binding(issuer: account.issuer.rawValue,
            owner: account.ownerId, vaultID: current.id.uuidString.lowercased())
        let binding = NativeVaultSyncJournal.Binding(issuer: account.issuer.rawValue,
            owner: account.ownerId, vaultID: next.id.uuidString.lowercased())
        let store = try NativeVaultSyncJournalStore(binding: binding, rootURL: journalRoot)
        var journal = try NativeVaultSyncJournal(binding: binding)
        try journal.installInbound(revisions: capture.revisions, cursor: capture.cursor)
        _ = try await store.save(journal, expectedSHA256: nil)
        try await source.matchesHostedMoveBackup(prepared.fingerprint, at: prepared.paths.finalBackup)
        try check()
        let undo = NativeMemoryGalaxyBookmarks.HostedUndo(selected: next.id, previous: current, backup: backup,
            fingerprint: prepared.fingerprint, binding: previousBinding)
        try bookmarks.publishHostedMove(from: current, to: next, undo: undo)
        return prepared.paths.published
    }

    static func undo(_ record: NativeMemoryGalaxyBookmarks.HostedUndo, current: NativeMemoryGalaxyBookmarks.Record,
                     bookmarks: NativeMemoryGalaxyBookmarks, journalRoot: URL? = nil,
                     canChangeVault: @MainActor () -> Bool) async throws {
        let profile = current.profileID
        func check() throws {
            try Task.checkCancellation()
            guard canChangeVault(), bookmarks.hostedUndo(profile) == record else { throw NativeMemoryVault.Failure.conflict }
            try bookmarks.requireCurrent(current, profile: profile)
        }
        try check()
        let paths = try await bookmarks.resolveHostedUndoVaults(record, current: current)
        let backupScope = paths.backup.startAccessingSecurityScopedResource()
        defer { if backupScope { paths.backup.stopAccessingSecurityScopedResource() } }
        let previous = try NativeMemoryVault(url: paths.previous)
        try await previous.matchesHostedMoveBackup(record.fingerprint, at: paths.backup)
        try check()
        let store = try NativeVaultSyncJournalStore(binding: record.binding, rootURL: journalRoot)
        let saved = try await store.load()
        var journal = try saved?.journal ?? NativeVaultSyncJournal(binding: record.binding)
        guard !journal.hasUnsettledWork else { throw NativeVaultSyncJournal.Failure.reviewRequired }
        journal.pauseForLocalUndo()
        _ = try await store.save(journal, expectedSHA256: saved?.sha256)
        try check()
        try bookmarks.publishHostedUndo(record, current: current)
    }

    static func removePreviousBackup(_ record: NativeMemoryGalaxyBookmarks.HostedUndo,
                                     current: NativeMemoryGalaxyBookmarks.Record,
                                     bookmarks: NativeMemoryGalaxyBookmarks,
                                     recycle: @escaping @Sendable (URL) throws -> Void = {
                                         try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
                                     }) async throws {
        let paths = try await bookmarks.resolveHostedUndoVaults(record, current: current)
        let selected = try await bookmarks.restoreURL(current, profile: current.profileID)
        guard bookmarks.hostedUndo(current.profileID) == record else { throw NativeMemoryVault.Failure.conflict }
        let lease = NativeMemoryVault.Lease()
        let owner = NSObject()
        let observation = try bookmarks.observe(current, owner: owner) { lease.revoke() }
        defer {
            bookmarks.removeObserver(observation)
            withExtendedLifetime(owner) {}
        }
        let removal = Task.detached(priority: .utility) {
            let scope = paths.backup.startAccessingSecurityScopedResource()
            defer { if scope { paths.backup.stopAccessingSecurityScopedResource() } }
            try NativeHostedVaultMoveFiles.trashBackup(paths.backup, original: paths.previous,
                selected: selected, fingerprint: record.fingerprint, lease: lease, recycle: recycle)
        }
        try await withTaskCancellationHandler {
            try await removal.value
        } onCancel: {
            removal.cancel()
        }
        bookmarks.forgetRemovedHostedBackup(record)
    }

}
