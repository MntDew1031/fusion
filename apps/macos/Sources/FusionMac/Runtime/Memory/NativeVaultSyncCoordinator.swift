import Foundation
import FusionCore

/// Each cycle is bound to one owner, issuer and local vault. The caller fences
/// selection changes and serializes interactive migration against this actor.
actor NativeVaultSyncCoordinator {
    struct Conflict: Identifiable, Equatable, Sendable {
        var id: String { path }
        let path: String
        let local: String?
        let hosted: String?
    }

    struct Status: Sendable {
        let settings: NativeVaultSyncSettings?
        let conflicts: [Conflict]
        let queued: Int
        let offline: Bool
        let restoredSnapshot: Bool
        let migration: NativeVaultSyncJournal.MigrationReceipt?
        let recoveredOperation: Bool
        let migrationPaused: Bool
        let modifiedLocal: Bool
        let movedToRecovery: Int
    }

    struct Plan: Sendable {
        var equal = [String]()
        var pull = [String]()
        var push = [String]()
        var conflicts = [Conflict]()
    }

    typealias Check = @MainActor @Sendable () throws -> Void
    private let store: NativeVaultSyncJournalStore
    private let binding: NativeVaultSyncJournal.Binding
    private var operating = false

    init(binding: NativeVaultSyncJournal.Binding, store: NativeVaultSyncJournalStore? = nil) throws {
        self.binding = binding
        self.store = try store ?? NativeVaultSyncJournalStore(binding: binding)
    }

    static let conflictFolder = "shared/Hosted conflicts"
    static func shouldSync(_ path: String) -> Bool {
        let value = path.precomposedStringWithCanonicalMapping.lowercased()
        let folder = conflictFolder.lowercased()
        return value != folder && !value.hasPrefix(folder + "/")
    }

    static func plan(local: [String: String], hosted: [String: String], agreed: [String: String],
                     source: NativeVaultSyncSettings.SourceOfTruth) -> Plan {
        var plan = Plan()
        for path in Set(local.keys).union(hosted.keys).union(agreed.keys).sorted() where shouldSync(path) {
            let left = local[path], right = hosted[path], ancestor = agreed[path]
            if left == right { plan.equal.append(path) }
            else if left == ancestor { plan.pull.append(path) }
            else if right == ancestor, source == .mac { plan.push.append(path) }
            else { plan.conflicts.append(Conflict(path: path, local: left, hosted: right)) }
        }
        return plan
    }

    func synchronize(client: NativeVaultSyncClient, vault: NativeMemoryVault,
                     publication: NativeMemoryVault.ImportPublication, check: @escaping Check) async throws -> Status {
        guard !operating else { throw NativeVaultSyncJournalStore.Failure.busy }
        operating = true
        defer { operating = false }

        var saved = try await store.load()
        var journal = try saved?.journal ?? NativeVaultSyncJournal(binding: binding)
        var inventoryLoaded = false
        var queued = 0
        var settings: NativeVaultSyncSettings?
        var conflicts: [Conflict] = []
        var restoredSnapshot = false
        var recovered = false
        var modified = false
        var movedToRecovery = 0
        do {
            try await check()
            if let tracked = journal.tracked {
                _ = try await resolve(tracked.request, client: client, starting: &journal, saved: &saved,
                                      resumed: true, check: check)
                recovered = true
            }
            settings = try await client.settings()
            try await check()
            if journal.migrationPaused {
                return Status(settings: settings, conflicts: [], queued: 0, offline: false, restoredSnapshot: false,
                              migration: journal.migration, recoveredOperation: recovered, migrationPaused: true,
                              modifiedLocal: false, movedToRecovery: 0)
            }
            guard let settings else { throw NativeVaultSyncError.invalidResponse }
            let refreshed = try await NativeVaultSyncIndex(saved: journal).refreshed(using: client,
                resume: .init(store: store, saved: saved, check: check))
            try await check()
            if refreshed.rebuiltFromStart { saved = refreshed.savedCapture }
            journal = refreshed.journal
            restoredSnapshot = refreshed.rebuiltFromStart
            // Keep the verified cursor before reading note bodies. If a note
            // changes after capture, the next cycle can follow the feed from
            // this cursor instead of retrying the same frozen snapshot.
            try await persist(journal, saved: &saved, check: check)
            let local = try await localInventory(vault, journal: journal)
            inventoryLoaded = true
            let changes = Self.plan(local: local, hosted: journal.bases, agreed: journal.agreed,
                                    source: settings.sourceOfTruth)
            conflicts = changes.conflicts
            queued = changes.push.count
            for path in changes.equal where journal.agreed[path] != local[path] {
                try journal.agree(path: path, revision: local[path])
            }
            for path in changes.pull {
                try await check()
                let target = journal.bases[path]
                let text: String?
                if let target {
                    let note: NativeVaultSyncNote
                    do { note = try await client.note(path: path) }
                    catch NativeVaultSyncError.noteMissing { throw NativeVaultSyncError.feedGap }
                    guard note.revision == target else { throw NativeVaultSyncError.feedGap }
                    text = note.content
                } else { text = nil }
                try await check()
                do {
                    try await vault.publishHostedNote(path, text: text, replacing: local[path], publication: publication)
                    try journal.agree(path: path, revision: target)
                    modified = true
                    if target == nil, local[path] != nil { movedToRecovery += 1 }
                } catch NativeMemoryVault.Failure.conflict {
                    let current = try await vault.syncDocument(path)
                    conflicts.append(Conflict(path: path, local: current?.hash, hosted: target))
                }
            }
            // Delete first so a full vault can replace a note without exceeding
            // the inventory limit in the middle of a cycle.
            let push = changes.push.filter { local[$0] == nil } + changes.push.filter { local[$0] != nil }
            var offset = 0
            while offset < push.count {
                // Re-read authority before every new dispatch. The server still
                // enforces note-specific CAS on every item.
                guard try await client.settings() == settings else { throw NativeVaultSyncError.feedGap }
                try await check()
                let mutations = try await pushBatch(push, offset: &offset, local: local, hosted: journal.bases, vault: vault)
                guard !mutations.isEmpty else { continue }
                let request = try mutations.map { mutation -> NativeVaultSyncBatchChange in
                    if let content = mutation.content {
                        return .write(path: mutation.path, expectedRevision: mutation.expectedRevision, content: content)
                    }
                    guard let revision = mutation.expectedRevision else { throw NativeVaultSyncError.invalidRequest }
                    return .delete(path: mutation.path, expectedRevision: revision)
                }
                let operation = try client.prepareBatch(request)
                try journal.track(operation, mutations: mutations)
                try await persist(journal, saved: &saved, check: check)
                let outcome = try await resolve(operation, client: client, starting: &journal, saved: &saved,
                                                resumed: false, check: check)
                guard case .batch(let batch) = outcome else { throw NativeVaultSyncError.invalidResponse }
                for row in batch.results {
                    if row.status == .applied { queued -= 1 }
                    else if let result = row.conflict {
                        let mutation = mutations[row.index]
                        conflicts.append(Conflict(path: mutation.path, local: mutation.resultingRevision,
                                                  hosted: result.currentRevision))
                        queued -= 1
                    }
                }
            }
            try await persist(journal, saved: &saved, check: check)
            try await check()
            return Status(settings: settings, conflicts: conflicts, queued: queued, offline: false,
                          restoredSnapshot: restoredSnapshot, migration: journal.migration, recoveredOperation: recovered,
                          migrationPaused: journal.migrationPaused, modifiedLocal: modified, movedToRecovery: movedToRecovery)
        } catch {
            switch error {
            case NativeVaultSyncError.unavailable, NativeIdentityError.transportUnavailable: break
            default: throw error
            }
            if !inventoryLoaded, !journal.migrationPaused {
                try await check()
                let local = try await localInventory(vault, journal: journal)
                queued = Self.plan(local: local, hosted: journal.agreed, agreed: journal.agreed, source: .mac).push.count
            }
            return Status(settings: settings, conflicts: conflicts, queued: max(queued, journal.tracked?.mutations.count ?? 0),
                          offline: true, restoredSnapshot: false, migration: journal.migration, recoveredOperation: recovered,
                          migrationPaused: journal.migrationPaused, modifiedLocal: modified, movedToRecovery: movedToRecovery)
        }
    }

    private func pushBatch(_ paths: [String], offset: inout Int, local: [String: String], hosted: [String: String],
                           vault: NativeMemoryVault) async throws -> [NativeVaultSyncJournal.Mutation] {
        // Even worst-case JSON escaping keeps this under the request and journal
        // byte limits. Never retain the contents of the whole vault.
        let byteLimit = 1_500_000
        var bytes = 0
        var mutations = [NativeVaultSyncJournal.Mutation]()
        while offset < paths.count, mutations.count < 100 {
            try Task.checkCancellation()
            let path = paths[offset]
            let current = try await vault.syncDocument(path)
            guard current?.hash == local[path] else {
                offset += 1
                continue
            }
            let base = hosted[path]
            if let current {
                let size = current.text.utf8.count
                guard size <= byteLimit - bytes else { break }
                bytes += size
                mutations.append(.init(kind: .write, path: path, expectedRevision: base, content: current.text))
            } else if let base {
                mutations.append(.init(kind: .delete, path: path, expectedRevision: base))
            }
            offset += 1
        }
        return mutations
    }

    func requireSettledForLocalMove(check: Check) async throws {
        guard !operating else { throw NativeVaultSyncJournalStore.Failure.busy }
        operating = true
        defer { operating = false }
        try await check()
        guard try await store.load()?.journal.hasUnsettledWork != true else {
            throw NativeVaultSyncJournal.Failure.reviewRequired
        }
        try await check()
    }

    func performMigration(_ request: NativeVaultSyncPreparedOperation, client: NativeVaultSyncClient,
                          check: Check) async throws -> NativeVaultSyncOperationOutcome {
        guard !operating else { throw NativeVaultSyncJournalStore.Failure.busy }
        operating = true
        defer { operating = false }
        var saved = try await store.load()
        var journal = try saved?.journal ?? NativeVaultSyncJournal(binding: binding)
        try journal.track(request)
        try await persist(journal, saved: &saved, check: check)
        return try await resolve(request, client: client, starting: &journal, saved: &saved, resumed: false, check: check)
    }

    func resumeAfterMigration(check: Check) async throws {
        guard !operating else { throw NativeVaultSyncJournalStore.Failure.busy }
        operating = true
        defer { operating = false }
        var saved = try await store.load()
        guard var journal = saved?.journal, journal.migrationPaused else { return }
        journal.resumeAfterMigration()
        try await persist(journal, saved: &saved, check: check)
    }

    func undoRequest(expecting expected: NativeVaultSyncJournal.MigrationReceipt, client: NativeVaultSyncClient, check: Check) async throws -> NativeVaultSyncPreparedOperation {
        guard !operating else { throw NativeVaultSyncJournalStore.Failure.busy }
        guard let saved = try await store.load(), saved.journal.tracked == nil,
              let receipt = saved.journal.migration, receipt == expected else { throw NativeVaultSyncError.checkpointMissing }
        try await check()
        let checkpoint = try await client.checkpoint(operationID: receipt.operationID)
        guard checkpoint == receipt.checkpointID else { throw NativeVaultSyncError.invalidResponse }
        try await check()
        return try client.prepareMigrationUndo(checkpointId: checkpoint)
    }

    private func resolve(_ request: NativeVaultSyncPreparedOperation, client: NativeVaultSyncClient,
                         starting journal: inout NativeVaultSyncJournal, saved: inout NativeVaultSyncJournalStore.Snapshot?,
                         resumed: Bool, check: Check) async throws -> NativeVaultSyncOperationOutcome {
        try await check()
        let receipt = resumed ? try await client.receipt(for: request) : nil
        try await check()
        let outcome: NativeVaultSyncOperationOutcome
        if let receipt { outcome = receipt }
        else { outcome = try await client.dispatch(request) }
        switch outcome {
        case .batch(let batch):
            let results = batch.results.map { row in
                NativeVaultSyncJournal.Result(index: row.index,
                    outcome: row.status == .applied ? .applied(revision: row.revision) : .conflict)
            }
            try journal.completeTracked(request, applied: results)
        case .migrationApplied(let result):
            try journal.completeTracked(request, checkpoint: result.checkpointId)
            // The next cycle must prove the new hosted state by reading it.
            journal.invalidateFeed()
        case .migrationUndone:
            try journal.completeTracked(request, undone: true)
            journal.invalidateFeed()
        case .checkpointMissing, .migrationConflict:
            try journal.completeTracked(request)
            journal.invalidateFeed()
        case .sourceOfTruth, .authorityConflict:
            try journal.completeTracked(request)
        }
        try await persist(journal, saved: &saved, check: check)
        return outcome
    }

    private func persist(_ value: NativeVaultSyncJournal, saved: inout NativeVaultSyncJournalStore.Snapshot?,
                         check: Check) async throws {
        try await check()
        guard saved?.journal != value else { return }
        saved = try await store.save(value, expectedSHA256: saved?.sha256)
        try await check()
    }

    private func localInventory(_ vault: NativeMemoryVault,
                                journal: NativeVaultSyncJournal) async throws -> [String: String] {
        let expected = Set(journal.bases.keys).union(journal.agreed.keys).filter(Self.shouldSync)
        return try await vault.syncInventory(expected: expected)
    }
}
