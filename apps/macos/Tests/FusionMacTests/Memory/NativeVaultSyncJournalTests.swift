import Foundation
import XCTest
@testable import FusionMac

final class NativeVaultSyncJournalTests: XCTestCase {
    private typealias Journal = NativeVaultSyncJournal
    private let binding = Journal.Binding(issuer: "https://fusion.example", owner: "owner", vaultID: "vault-1")
    private let revision = String(repeating: "a", count: 64)

    private func ready(bases: [String: String] = [:]) throws -> Journal {
        var journal = try Journal(binding: binding)
        try journal.installReviewedBaseline(revisions: bases, cursor: "baseline", sequence: 0)
        return journal
    }
    private func write(_ path: String = "shared/note.md", expectedRevision: String? = nil, content: String = "local") -> Journal.Mutation {
        .init(kind: .write, path: path, expectedRevision: expectedRevision, content: content)
    }

    func testInitialFeedIsNotAssumedToBeSnapshot() throws {
        var journal = try Journal(binding: binding)
        XCTAssertThrowsError(try journal.enqueue(write()))
        XCTAssertThrowsError(try journal.acknowledgePage(changes: [], cursor: "empty", hasMore: false))
        XCTAssertTrue(journal.requiresResync)
    }

    func testInboundInstallsExactLargeBaselineAndUndoPausePreservesIt() throws {
        var journal = try ready(bases: ["shared/old.md": revision])
        try journal.agree(path: "shared/old.md", revision: revision)
        let revisions = Dictionary(uniqueKeysWithValues: (0..<10_000).map { ("shared/\($0).md", revision) })
        var hosted = revisions
        hosted.removeValue(forKey: "shared/9999.md")
        hosted["shared/Hosted conflicts/retained.md"] = revision
        try journal.installInbound(revisions: hosted, cursor: "archive-cursor")
        XCTAssertEqual(journal.bases, hosted)
        XCTAssertEqual(journal.agreed, hosted.filter { NativeVaultSyncCoordinator.shouldSync($0.key) })
        XCTAssertEqual(journal.cursor, "archive-cursor")
        XCTAssertNil(journal.validatedSequence)
        XCTAssertNil(journal.agreed["shared/old.md"])
        journal.pauseForLocalUndo()
        let restored = try Journal.decode(journal.encoded(), expectedBinding: binding)
        XCTAssertTrue(restored.migrationPaused)
        XCTAssertEqual(restored.agreed, journal.agreed)
        XCTAssertEqual(restored.cursor, journal.cursor)
    }

    func testExactIdentityAndPendingDispatchSurviveRestart() throws {
        var journal = try ready()
        try journal.enqueue(write())
        let pending = try journal.beginDispatch()
        var restored = try Journal.decode(journal.encoded(), expectedBinding: binding)
        XCTAssertEqual(restored.pending, pending)
        XCTAssertEqual(restored.queued, journal.queued)
        XCTAssertThrowsError(try restored.beginDispatch())
        for wrong in [
            Journal.Binding(issuer: "https://other.example", owner: binding.owner, vaultID: binding.vaultID),
            Journal.Binding(issuer: binding.issuer, owner: "other", vaultID: binding.vaultID),
            Journal.Binding(issuer: binding.issuer, owner: binding.owner, vaultID: "vault-2")
        ] {
            XCTAssertThrowsError(try Journal.decode(journal.encoded(), expectedBinding: wrong))
        }
        let composed = Journal.Binding(issuer: binding.issuer, owner: "caf\u{e9}", vaultID: binding.vaultID)
        let decomposed = Journal.Binding(issuer: binding.issuer, owner: "cafe\u{301}", vaultID: binding.vaultID)
        XCTAssertNotEqual(composed, decomposed)
        XCTAssertThrowsError(try Journal.decode(Journal(binding: composed).encoded(), expectedBinding: decomposed))
    }

    func testMalformedBatchLeavesWholeDispatchUncertain() throws {
        var journal = try ready()
        try journal.enqueue(write())
        try journal.enqueue(write("shared/second.md"))
        let dispatch = try journal.beginDispatch()
        let before = journal
        let hash = NativeMemoryVaultPortability.digest("local")
        XCTAssertThrowsError(try journal.finishDispatch(id: dispatch.id, results: [
            .init(index: 0, outcome: .applied(revision: hash)),
            .init(index: 0, outcome: .applied(revision: hash))
        ]))
        XCTAssertEqual(journal, before)
        XCTAssertThrowsError(try journal.finishDispatch(id: dispatch.id, results: [
            .init(index: 0, outcome: .applied(revision: hash)),
            .init(index: 1, outcome: .applied(revision: revision))
        ]))
        XCTAssertEqual(journal, before)
        XCTAssertThrowsError(try journal.finishDispatch(id: UUID(), results: []))
    }

    func testMixedResultRemovesAppliedAndRetainsConflictedContent() throws {
        var journal = try ready()
        let local = write(), conflicting = write("shared/conflict.md", content: "keep me")
        try journal.enqueue(local)
        try journal.enqueue(conflicting)
        let dispatch = try journal.beginDispatch()
        let hash = NativeMemoryVaultPortability.digest("local")
        try journal.finishDispatch(id: dispatch.id, results: [
            .init(index: 0, outcome: .applied(revision: hash)), .init(index: 1, outcome: .conflict)
        ])
        XCTAssertNil(journal.pending)
        XCTAssertEqual(journal.queued, [conflicting])
        XCTAssertEqual(journal.reviewRequired, [conflicting.id])
        XCTAssertEqual(journal.bases[local.path], hash)
        XCTAssertThrowsError(try journal.beginDispatch())
        let restored = try Journal.decode(journal.encoded(), expectedBinding: binding)
        XCTAssertEqual(restored, journal)
    }

    func testUncertainOutcomeRequiresReviewAndNewBaseline() throws {
        var journal = try ready()
        let mutation = write()
        try journal.enqueue(mutation)
        let pending = try journal.beginDispatch()
        XCTAssertThrowsError(try journal.discardReviewedMutation(id: mutation.id))
        try journal.retainUncertainDispatchForManualReview(id: pending.id)
        XCTAssertEqual(journal.queued, [mutation])
        XCTAssertTrue(journal.requiresResync)
        XCTAssertThrowsError(try journal.beginDispatch())
        try journal.discardReviewedMutation(id: mutation.id)
        XCTAssertThrowsError(try journal.beginDispatch())
        try journal.installReviewedBaseline(revisions: [:], cursor: "reviewed", sequence: 0)
        try journal.enqueue(write())
        XCTAssertNoThrow(try journal.beginDispatch())
    }

    func testQueueProtectsBaseRevisionAndCaseAliasedPaths() throws {
        var journal = try ready(bases: ["shared/note.md": revision])
        XCTAssertThrowsError(try journal.enqueue(write()))
        try journal.enqueue(write(expectedRevision: revision))
        XCTAssertThrowsError(try journal.enqueue(write("shared/NOTE.md")))
        XCTAssertThrowsError(try journal.enqueue(write("shared/note.md/child.md")))
        XCTAssertThrowsError(try journal.enqueue(.init(kind: .rename, path: "shared/note.md", expectedRevision: revision, toPath: "shared/NOTE.md")))
    }

    func testFeedGapDoesNotPartiallyAdvanceOrClearEvidence() throws {
        var journal = try ready()
        let before = journal
        XCTAssertThrowsError(try journal.acknowledgePage(changes: [
            .init(kind: .create, path: "shared/first.md", revision: revision, previousRevision: nil, fromPath: nil, sequence: 1),
            .init(kind: .create, path: "shared/third.md", revision: revision, previousRevision: nil, fromPath: nil, sequence: 3)
        ], cursor: "next", hasMore: false))
        XCTAssertEqual(journal, before)
        journal.invalidateFeed()
        XCTAssertEqual(journal.cursor, "baseline")
        XCTAssertTrue(journal.requiresResync)
        XCTAssertThrowsError(try journal.acknowledgePage(changes: [], cursor: "restart", hasMore: false))
    }

    func testFeedPreservesLocalEditAndBlocksDispatchUntilReview() throws {
        var journal = try ready()
        let mutation = write()
        try journal.enqueue(mutation)
        try journal.acknowledgePage(changes: [
            .init(kind: .create, path: mutation.path, revision: revision, previousRevision: nil, fromPath: nil, sequence: 1)
        ], cursor: "next", hasMore: false)
        XCTAssertEqual(journal.queued, [mutation])
        XCTAssertEqual(journal.reviewRequired, [mutation.id])
        XCTAssertEqual(journal.bases[mutation.path], revision)
        XCTAssertEqual(journal.sequence, 1)
        XCTAssertThrowsError(try journal.beginDispatch())
    }

    func testRenameDeleteAndPagination() throws {
        var journal = try ready(bases: ["shared/source.md": revision])
        try journal.acknowledgePage(changes: [
            .init(kind: .rename, path: "shared/dest.md", revision: revision, previousRevision: revision,
                  fromPath: "shared/source.md", sequence: 1)
        ], cursor: "rename", hasMore: true)
        XCTAssertNil(journal.bases["shared/source.md"])
        XCTAssertEqual(journal.bases["shared/dest.md"], revision)
        try journal.enqueue(write("shared/queued.md"))
        XCTAssertThrowsError(try journal.beginDispatch())
        try journal.acknowledgePage(changes: [
            .init(kind: .delete, path: "shared/dest.md", revision: nil, previousRevision: revision,
                  fromPath: nil, sequence: 2)
        ], cursor: "delete", hasMore: false)
        XCTAssertNil(journal.bases["shared/dest.md"])
        XCTAssertNoThrow(try journal.beginDispatch())
    }

    func testDecodeRejectsTamperedVersionAndPendingRecords() throws {
        var journal = try ready()
        try journal.enqueue(write())
        _ = try journal.beginDispatch()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: journal.encoded()) as? [String: Any])
        object["version"] = 2
        XCTAssertThrowsError(try Journal.decode(JSONSerialization.data(withJSONObject: object), expectedBinding: binding))
        object["version"] = 1
        object["queued"] = []
        XCTAssertThrowsError(try Journal.decode(JSONSerialization.data(withJSONObject: object), expectedBinding: binding))
    }
}
