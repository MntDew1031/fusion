import Foundation

/// Reconciliation state only. The owner must durably persist a candidate before
/// sending its dispatch or publishing its cursor; encoding is not a durable write.
struct NativeVaultSyncJournal: Equatable, Sendable {
    static let maximumNotes = 10_000
    static let maximumBytes = 40_000_000

    struct Binding: Codable, Equatable, Sendable {
        let issuer: String
        let owner: String
        let vaultID: String
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.issuer.utf8.elementsEqual(rhs.issuer.utf8)
                && lhs.owner.utf8.elementsEqual(rhs.owner.utf8)
                && lhs.vaultID.utf8.elementsEqual(rhs.vaultID.utf8)
        }
    }
    struct Mutation: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case write, delete, rename }
        var id = UUID()
        let kind: Kind
        let path: String
        let expectedRevision: String?
        var content: String? = nil
        var toPath: String? = nil
        var paths: [String] { [path] + (toPath.map { [$0] } ?? []) }
        var resultingRevision: String? {
            switch kind {
            case .write: content.map(NativeMemoryVaultPortability.digest)
            case .rename: expectedRevision
            case .delete: nil
            }
        }
    }
    struct Dispatch: Codable, Equatable, Sendable {
        let id: UUID
        let mutations: [Mutation]
    }
    struct Result: Equatable, Sendable {
        enum Outcome: Equatable, Sendable { case applied(revision: String?), conflict }
        let index: Int
        let outcome: Outcome
    }
    struct FeedChange: Sendable {
        enum Kind: String, Sendable { case create, update, rename, delete }
        let kind: Kind
        let path: String
        let revision: String?
        let previousRevision: String?
        let fromPath: String?
        let sequence: Int
    }
    enum Failure: Error, Equatable {
        case invalidState, wrongBinding, reviewRequired, resyncRequired, overlappingMutation, invalidResponse, feedGap
    }
    struct Tracked: Codable, Equatable, Sendable {
        let request: NativeVaultSyncPreparedOperation
        let mutations: [Mutation]
    }
    struct MigrationReceipt: Codable, Equatable, Sendable {
        let operationID: String
        let checkpointID: UUID
        let paths: [String]?
    }
    /// Only revisions are retained across pages. The authenticated note bodies
    /// are released after each response and fetched individually when applying.
    struct SnapshotProgress: Codable, Equatable, Sendable {
        let id: UUID
        let capturedAt: Int
        let expiresAt: Int
        var revisions: [String: String] = [:]
        var tokens: [String] = []
        var cursor: String?
        var totalBytes = 0
    }
    private struct State: Codable, Equatable, Sendable {
        var version = 1
        let binding: Binding
        var bases: [String: String] = [:]
        var cursor: String?
        var sequence = 0
        var sequenceKnown: Bool?
        var requiresResync = true
        var hasMore = false
        var queued: [Mutation] = []
        var pending: Dispatch?
        var reviewRequired: Set<UUID> = []
        var tracked: Tracked?
        var agreed: [String: String]?
        var migration: MigrationReceipt?
        var migrationPaused: Bool?
        var snapshotProgress: SnapshotProgress?
    }
    private var state: State
    var binding: Binding { state.binding }
    var bases: [String: String] { state.bases }
    var cursor: String? { state.cursor }
    var sequence: Int { state.sequence }
    var validatedSequence: Int? { state.sequenceKnown == false ? nil : sequence }
    var tracked: Tracked? { state.tracked }
    var agreed: [String: String] { state.agreed ?? [:] }
    var migration: MigrationReceipt? { state.migration }
    var snapshotProgress: SnapshotProgress? { state.snapshotProgress }
    var migrationPaused: Bool { state.migrationPaused == true }
    mutating func resumeAfterMigration() { state.migrationPaused = nil }
    var requiresResync: Bool { state.requiresResync }
    var hasMore: Bool { state.hasMore }
    var queued: [Mutation] { state.queued }
    var pending: Dispatch? { state.pending }
    var reviewRequired: Set<UUID> { state.reviewRequired }
    var hasUnsettledWork: Bool { pending != nil || !queued.isEmpty || tracked != nil || !reviewRequired.isEmpty }

    init(binding: Binding) throws {
        state = State(binding: binding)
        try validate()
    }
    func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        guard data.count <= Self.maximumBytes else { throw Failure.invalidState }
        return data
    }
    static func decode(_ data: Data, expectedBinding: Binding) throws -> Self {
        guard data.count <= maximumBytes else { throw Failure.invalidState }
        var journal = try Self(binding: expectedBinding)
        journal.state = try JSONDecoder().decode(State.self, from: data)
        guard journal.binding == expectedBinding else { throw Failure.wrongBinding }
        try journal.validate()
        return journal
    }

    mutating func installSnapshot(revisions: [String: String], cursor: String) throws {
        guard pending == nil else { throw Failure.reviewRequired }
        var candidate = self
        candidate.state.bases = revisions
        candidate.state.cursor = cursor
        candidate.state.sequence = 0
        candidate.state.sequenceKnown = false
        candidate.state.requiresResync = false
        candidate.state.hasMore = false
        candidate.state.snapshotProgress = nil
        try candidate.validate()
        self = candidate
    }

    mutating func stageSnapshot(_ progress: SnapshotProgress?) throws {
        guard !hasUnsettledWork else { throw Failure.reviewRequired }
        if let progress { try Self.validate(progress) }
        state.snapshotProgress = progress
    }

    mutating func installInbound(revisions: [String: String], cursor: String) throws {
        guard !hasUnsettledWork else { throw Failure.reviewRequired }
        var candidate = self
        try candidate.installSnapshot(revisions: revisions, cursor: cursor)
        candidate.state.agreed = revisions.filter { NativeVaultSyncCoordinator.shouldSync($0.key) }
        self = candidate
    }

    mutating func pauseForLocalUndo() { state.migrationPaused = true }

    mutating func agree(path: String, revision: String?) throws {
        try NativeMemoryVaultPortability.validatePath(path, folder: false)
        guard revision.map(Self.validRevision) ?? true else { throw Failure.invalidState }
        if state.agreed == nil { state.agreed = [:] }
        state.agreed?[path] = revision
    }

    mutating func track(_ request: NativeVaultSyncPreparedOperation, mutations: [Mutation] = []) throws {
        guard !hasUnsettledWork, snapshotProgress == nil else { throw Failure.reviewRequired }
        var candidate = self
        candidate.state.tracked = Tracked(request: request, mutations: mutations)
        try candidate.validate()
        self = candidate
    }

    mutating func completeTracked(_ request: NativeVaultSyncPreparedOperation,
                                  applied: [Result] = [], checkpoint: UUID? = nil,
                                  undone: Bool = false) throws {
        guard let tracked, tracked.request == request, applied.count == tracked.mutations.count else {
            throw Failure.invalidResponse
        }
        var candidate = self
        for (index, result) in applied.enumerated() {
            let mutation = tracked.mutations[index]
            guard index == result.index else { throw Failure.invalidResponse }
            if case .applied(let revision) = result.outcome {
                guard revision == mutation.resultingRevision else { throw Failure.invalidResponse }
                if let to = mutation.toPath {
                    try candidate.agree(path: mutation.path, revision: nil)
                    try candidate.agree(path: to, revision: revision)
                } else {
                    try candidate.agree(path: mutation.path, revision: revision)
                }
            }
        }
        if let checkpoint {
            struct ApplySelection: Decodable { let selectedPaths: [String] }
            let selection = try JSONDecoder().decode(ApplySelection.self, from: request.body).selectedPaths
            candidate.state.migration = MigrationReceipt(operationID: request.id, checkpointID: checkpoint, paths: selection)
            candidate.state.migrationPaused = true
        }
        if undone {
            if let paths = candidate.state.migration?.paths {
                for path in paths { try candidate.agree(path: path, revision: nil) }
            } else {
                candidate.state.agreed = nil
            }
            candidate.state.migration = nil
            candidate.state.migrationPaused = true
        }
        candidate.state.tracked = nil
        try candidate.validate()
        self = candidate
    }

    /// A feed restart is not a snapshot. Supply only a separately reviewed,
    /// complete baseline; unresolved local work must be reviewed first.
    mutating func installReviewedBaseline(revisions: [String: String], cursor: String?, sequence: Int) throws {
        guard queued.isEmpty, pending == nil, reviewRequired.isEmpty else { throw Failure.reviewRequired }
        var candidate = self
        candidate.state.bases = revisions
        candidate.state.cursor = cursor
        candidate.state.sequence = sequence
        candidate.state.sequenceKnown = true
        candidate.state.requiresResync = false
        candidate.state.hasMore = false
        try candidate.validate()
        self = candidate
    }
    mutating func enqueue(_ mutation: Mutation) throws {
        guard !requiresResync else { throw Failure.resyncRequired }
        try Self.validate(mutation)
        guard mutation.expectedRevision == bases[mutation.path],
              mutation.toPath.map({ bases[$0] == nil }) ?? true else { throw Failure.invalidState }
        guard !queued.contains(where: { Self.overlap($0.paths, mutation.paths) }) else { throw Failure.overlappingMutation }
        var candidate = self
        candidate.state.queued.append(mutation)
        try candidate.validate()
        self = candidate
    }
    /// Persist this state before sending the returned batch. A crash at any
    /// later point leaves a pending dispatch which cannot be automatically retried.
    mutating func beginDispatch() throws -> Dispatch {
        guard !requiresResync, !hasMore else { throw Failure.resyncRequired }
        guard pending == nil, reviewRequired.isEmpty else { throw Failure.reviewRequired }
        guard !queued.isEmpty else { throw Failure.invalidState }
        let dispatch = Dispatch(id: UUID(), mutations: queued)
        state.pending = dispatch
        return dispatch
    }
    mutating func finishDispatch(id: UUID, results: [Result]) throws {
        guard let pending, pending.id == id, results.count == pending.mutations.count else { throw Failure.invalidResponse }
        // Validate the whole response before accepting any part of a mixed batch.
        for (index, result) in results.enumerated() {
            guard result.index == index else { throw Failure.invalidResponse }
            if case .applied(let revision) = result.outcome,
               revision != pending.mutations[index].resultingRevision { throw Failure.invalidResponse }
        }
        var candidate = self
        for (mutation, result) in zip(pending.mutations, results) {
            switch result.outcome {
            case .conflict:
                candidate.state.reviewRequired.insert(mutation.id)
            case .applied(let revision):
                if let destination = mutation.toPath {
                    candidate.state.bases.removeValue(forKey: mutation.path)
                    candidate.state.bases[destination] = revision
                } else {
                    candidate.state.bases[mutation.path] = revision
                }
                candidate.state.queued.removeAll { $0.id == mutation.id }
                candidate.state.reviewRequired.remove(mutation.id)
            }
        }
        candidate.state.pending = nil
        try candidate.validate()
        self = candidate
    }
    /// Explicit user review is required: content hashes and a feed without
    /// request IDs cannot prove which writer caused an ambiguous outcome.
    mutating func retainUncertainDispatchForManualReview(id: UUID) throws {
        guard let pending, pending.id == id else { throw Failure.invalidState }
        state.reviewRequired.formUnion(pending.mutations.map(\.id))
        state.requiresResync = true
        state.pending = nil
    }
    /// The caller must preserve or resolve the edit before removing its record.
    mutating func discardReviewedMutation(id: UUID) throws {
        guard pending == nil, reviewRequired.contains(id) else { throw Failure.reviewRequired }
        state.queued.removeAll { $0.id == id }
        state.reviewRequired.remove(id)
    }
    mutating func invalidateFeed() {
        // Keep the old cursor and revisions as evidence, never as a new baseline.
        state.requiresResync = true
        state.reviewRequired.formUnion(queued.map(\.id))
    }

    /// Call on a candidate only after preserving edits and durably applying
    /// this page locally. Persist the candidate to acknowledge its cursor.
    mutating func acknowledgePage(changes: [FeedChange], cursor: String, hasMore: Bool) throws {
        guard !requiresResync else { throw Failure.resyncRequired }
        guard pending == nil else { throw Failure.reviewRequired }
        guard changes.count <= 100, !cursor.isEmpty, cursor.utf8.count <= 512,
              !hasMore || !changes.isEmpty else { throw Failure.invalidResponse }
        var candidate = self
        for change in changes {
            try Self.validate(change)
            if let sequence = candidate.validatedSequence {
                guard sequence < 9_007_199_254_740_991, change.sequence == sequence + 1 else { throw Failure.feedGap }
            }
            let paths = [change.path] + (change.fromPath.map { [$0] } ?? [])
            candidate.state.reviewRequired.formUnion(queued.filter { Self.overlap($0.paths, paths) }.map(\.id))
            if let source = change.fromPath { candidate.state.bases.removeValue(forKey: source) }
            candidate.state.bases[change.path] = change.revision
            candidate.state.sequence = change.sequence
            candidate.state.sequenceKnown = true
        }
        candidate.state.cursor = cursor
        candidate.state.hasMore = hasMore
        try candidate.validate()
        self = candidate
    }

    private static func validRevision(_ revision: String) -> Bool {
        revision.utf8.count == 64 && revision.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private static func overlap(_ lhs: [String], _ rhs: [String]) -> Bool {
        func key(_ path: String) -> String { path.precomposedStringWithCanonicalMapping.lowercased(with: Locale(identifier: "en_US")) }
        return lhs.contains { a in rhs.contains { b in
            let a = key(a), b = key(b)
            return a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
        } }
    }
    private static func validate(_ mutation: Mutation) throws {
        try NativeMemoryVaultPortability.validatePath(mutation.path, folder: false)
        guard mutation.expectedRevision.map(validRevision) ?? true else { throw Failure.invalidState }
        switch mutation.kind {
        case .write:
            guard let content = mutation.content, content.utf8.count <= 100_000, mutation.toPath == nil else { throw Failure.invalidState }
        case .delete:
            guard mutation.expectedRevision != nil, mutation.content == nil, mutation.toPath == nil else { throw Failure.invalidState }
        case .rename:
            guard mutation.expectedRevision != nil, mutation.content == nil, let destination = mutation.toPath else { throw Failure.invalidState }
            try NativeMemoryVaultPortability.validatePath(destination, folder: false)
            guard !overlap([mutation.path], [destination]) else { throw Failure.overlappingMutation }
        }
    }
    private static func validate(_ change: FeedChange) throws {
        try NativeMemoryVaultPortability.validatePath(change.path, folder: false)
        guard change.sequence > 0,
              change.revision.map(validRevision) ?? (change.kind == .delete),
              change.previousRevision.map(validRevision) ?? (change.kind == .create),
              (change.revision == nil) == (change.kind == .delete),
              (change.previousRevision == nil) == (change.kind == .create),
              (change.fromPath != nil) == (change.kind == .rename) else { throw Failure.invalidResponse }
        if let source = change.fromPath {
            try NativeMemoryVaultPortability.validatePath(source, folder: false)
            guard !overlap([source], [change.path]), change.revision == change.previousRevision else { throw Failure.invalidResponse }
        }
    }
    private static func validate(_ progress: SnapshotProgress) throws {
        guard progress.capturedAt >= 0, progress.expiresAt > progress.capturedAt,
              (0...256_000_000).contains(progress.totalBytes),
              progress.revisions.count <= maximumNotes,
              progress.tokens.count <= progress.revisions.count,
              Set(progress.tokens).count == progress.tokens.count,
              progress.tokens.allSatisfy({ (1...100).contains($0.utf8.count) }),
              progress.cursor.map({ (1...512).contains($0.utf8.count) }) ?? !progress.tokens.isEmpty
        else { throw Failure.invalidState }
        try validateRevisions(progress.revisions)
    }

    private static func validateRevisions(_ revisions: [String: String]) throws {
        for (path, revision) in revisions {
            try NativeMemoryVaultPortability.validatePath(path, folder: false)
            guard validRevision(revision) else { throw Failure.invalidState }
        }
    }

    private func validate() throws {
        guard state.version == 1, !binding.issuer.isEmpty, binding.issuer.utf8.count <= 2_048,
              !binding.owner.isEmpty, binding.owner.utf8.count <= 512,
              !binding.vaultID.isEmpty, binding.vaultID.utf8.count <= 512,
              sequence >= 0, sequence <= 9_007_199_254_740_991, sequence == 0 || cursor != nil,
              cursor.map({ !$0.isEmpty && $0.utf8.count <= 512 }) ?? true,
              queued.count <= 100, bases.count <= Self.maximumNotes,
              Set(queued.map(\.id)).count == queued.count,
              reviewRequired.isSubset(of: Set(queued.map(\.id))) else { throw Failure.invalidState }
        guard agreed.count <= Self.maximumNotes else { throw Failure.invalidState }
        try Self.validateRevisions(bases)
        try Self.validateRevisions(agreed)
        if let snapshotProgress { try Self.validate(snapshotProgress) }
        for (index, mutation) in queued.enumerated() {
            try Self.validate(mutation)
            guard !queued.prefix(index).contains(where: { Self.overlap($0.paths, mutation.paths) }) else { throw Failure.overlappingMutation }
        }
        if let migration {
            guard NativeVaultSyncPreparedOperation.validID(migration.operationID),
                  (migration.paths?.count ?? 0) <= 500 else { throw Failure.invalidState }
            try migration.paths?.forEach { try NativeMemoryVaultPortability.validatePath($0, folder: false) }
        }
        if let tracked {
            guard snapshotProgress == nil, pending == nil, queued.isEmpty, tracked.mutations.count <= 100,
                  NativeVaultSyncPreparedOperation.validID(tracked.request.id),
                  tracked.request.issuer.utf8.elementsEqual(binding.issuer.utf8),
                  tracked.request.owner.utf8.elementsEqual(binding.owner.utf8),
                  (1...12_500_000).contains(tracked.request.body.count),
                  Set(tracked.mutations.map(\.path)).count == tracked.mutations.count else { throw Failure.invalidState }
            try tracked.mutations.forEach(Self.validate)
        }
        if let pending {
            guard !pending.mutations.isEmpty, pending.mutations.count <= 100,
                  Set(pending.mutations.map(\.id)).count == pending.mutations.count,
                  pending.mutations.allSatisfy({ queued.contains($0) }) else { throw Failure.invalidState }
        }
    }
}
