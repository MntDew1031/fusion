import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeReviewedFileTransactionTests: XCTestCase {
    private enum Injected: Error { case failure }

    func testPartialSelectionCreatesOneCheckpointAndUndoRestoresWholeSet() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("one", "old one"); try fixture.write("two", "old two"); try fixture.write("three", "old three")
        let session = try fixture.session()
        let id = try await session.apply(changes: [try fixture.modify("one", "old one", "new one"),
                                                   try fixture.modify("three", "old three", "new three")])
        XCTAssertEqual(try fixture.read("one"), "new one")
        XCTAssertEqual(try fixture.read("two"), "old two")
        XCTAssertEqual(try fixture.read("three"), "new three")
        let records = try await fixture.store.list(project: session.key)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].paths, try [fixture.path("one"), fixture.path("three")])
        _ = try await session.undo(checkpointID: id)
        XCTAssertEqual(try fixture.read("one"), "old one")
        XCTAssertEqual(try fixture.read("two"), "old two")
        XCTAssertEqual(try fixture.read("three"), "old three")
        XCTAssertEqual(try fixture.recoveryNames(), [])
    }

    func testStaleFileRefusesEverythingAndNamesIt() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("one", "old"); try fixture.write("two", "external")
        let session = try fixture.session()
        do {
            _ = try await session.apply(changes: [try fixture.modify("one", "old", "new"),
                                                   try fixture.modify("two", "old", "new")])
            XCTFail("A stale file must refuse the entire selection")
        } catch NativeReviewedFileTransactionSession.Failure.stale(let paths) {
            XCTAssertEqual(paths, try [fixture.path("two")])
        }
        XCTAssertEqual(try fixture.read("one"), "old")
        XCTAssertEqual(try fixture.read("two"), "external")
        let records = try await fixture.store.list(project: session.key)
        XCTAssertTrue(records.isEmpty)
        XCTAssertEqual(try fixture.recoveryNames(), [])
    }

    func testMidApplyFailureRollsBackModifyCreateAndDeleteWithModes() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("one", "old"); try fixture.write("deleted", "retained"); try fixture.write("last", "old")
        XCTAssertEqual(chmod(fixture.root.appendingPathComponent("one").path, 0o751), 0)
        let session = try fixture.session { boundary in
            if case .beforePublish(3) = boundary { throw Injected.failure }
        }
        do {
            _ = try await session.apply(changes: [try fixture.modify("one", "old", "new"),
                .init(path: fixture.path("created"), operation: .create, expected: nil, replacement: Data("new".utf8)),
                .init(path: fixture.path("deleted"), operation: .delete, expected: Data("retained".utf8), replacement: nil),
                try fixture.modify("last", "old", "new")])
            XCTFail("Injected failure must surface")
        } catch Injected.failure { }
        XCTAssertEqual(try fixture.read("one"), "old")
        XCTAssertEqual(try fixture.read("deleted"), "retained")
        XCTAssertEqual(try fixture.read("last"), "old")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("created").path))
        var metadata = stat()
        XCTAssertEqual(lstat(fixture.root.appendingPathComponent("one").path, &metadata), 0)
        XCTAssertEqual(metadata.st_mode & 0o777, 0o751)
        let records = try await fixture.store.list(project: session.key)
        XCTAssertTrue(records.isEmpty)
        XCTAssertEqual(try fixture.recoveryNames(), [])
    }

    func testCrashLeftJournalRollsBackOnNewSessionBeforeNextApply() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("one", "old one"); try fixture.write("two", "old two")
        let first = try fixture.session()
        let before = try await [first.capture(path: fixture.path("one")), first.capture(path: fixture.path("two"))]
        let after = before.map { NativeProjectCheckpointFile(path: $0.path, data: Data("new".utf8), mode: $0.mode,
                                                              groupID: $0.groupID, provenance: $0.provenance) }
        let saved = try await fixture.store.create(project: first.key, files: before, plannedAfter: after, reviewedBundle: true)
        let descriptor = open(fixture.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        do {
            defer { close(descriptor) }
            let transaction = try NativeProjectCheckpointFiles.ReviewedBundle(id: saved.id, root: descriptor,
                expectedRoot: first.key.rootIdentity, before: before, after: after, check: {})
            try transaction.stage()
            try await fixture.store.markReviewedBundlePublicationStarted(id: saved.id, project: first.key,
                                                                         stagedAfter: transaction.after)
            try transaction.publish(0) { $0() }
        }
        XCTAssertEqual(try fixture.read("one"), "new")
        XCTAssertEqual(try fixture.read("two"), "old two")
        let relaunchedStore = NativeProjectCheckpointStore(rootURL: fixture.ledger)
        let relaunched = try fixture.session(store: relaunchedStore)
        let recovered = try await relaunched.recoverPending()
        XCTAssertEqual(recovered, [saved.id])
        XCTAssertEqual(try fixture.read("one"), "old one")
        XCTAssertEqual(try fixture.read("two"), "old two")
        XCTAssertEqual(try fixture.recoveryNames(), [])
        let records = try await relaunchedStore.list(project: relaunched.key)
        XCTAssertTrue(records.isEmpty)
    }

    func testCrashDuringStagingRemovesJournalOwnedPartialStage() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("one", "old")
        let first = try fixture.session()
        let before = try await first.capture(path: fixture.path("one"))
        let after = NativeProjectCheckpointFile(path: before.path, data: Data("complete new bytes".utf8),
                                               mode: before.mode, groupID: before.groupID, provenance: before.provenance)
        let saved = try await fixture.store.create(project: first.key, files: [before], plannedAfter: [after], reviewedBundle: true)
        let stage = fixture.root.appendingPathComponent(".fusion-checkpoint-recovery-bundle-\(saved.id.uuidString.lowercased())-0")
        try Data("complete".utf8).write(to: stage)
        XCTAssertEqual(chmod(stage.path, 0o600), 0)
        let relaunched = try fixture.session(store: NativeProjectCheckpointStore(rootURL: fixture.ledger))
        let recovered = try await relaunched.recoverPending()
        XCTAssertEqual(recovered, [saved.id])
        XCTAssertEqual(try fixture.read("one"), "old")
        XCTAssertEqual(try fixture.recoveryNames(), [])
    }

    func testConfinementRejectsDotDotGitAndSymlinkTargets() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("file", "unchanged")
        let outside = fixture.home.appendingPathComponent("outside")
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent("link"), withDestinationURL: outside)
        let outsideDirectory = fixture.home.appendingPathComponent("outside-directory")
        try FileManager.default.createDirectory(at: outsideDirectory, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent("dirlink"), withDestinationURL: outsideDirectory)
        try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent(".git"), withIntermediateDirectories: false)
        XCTAssertThrowsError(try fixture.path("../outside"))
        XCTAssertThrowsError(try fixture.path("/outside"))
        let session = try fixture.session()
        for name in ["link", "dirlink/created", ".git/config", ".GIT/config"] {
            do {
                _ = try await session.apply(changes: [try fixture.modify("file", "unchanged", "new"),
                    .init(path: fixture.path(name), operation: .create, expected: nil, replacement: Data("bad".utf8))])
                XCTFail("Unsafe target \(name) must be refused")
            } catch { }
        }
        XCTAssertEqual(try fixture.read("file"), "unchanged")
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "outside")
        let records = try await fixture.store.list(project: session.key)
        XCTAssertTrue(records.isEmpty)
    }

    func testCreateDeleteMustBeTypedAndUndoPreservesThem() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("delete", "original")
        let session = try fixture.session()
        do {
            _ = try await session.apply(changes: [.init(path: fixture.path("create"), operation: .modify,
                                                       expected: nil, replacement: Data("new".utf8))])
            XCTFail("Creation cannot masquerade as modification")
        } catch NativeReviewedFileTransactionSession.Failure.invalidChanges { }
        let id = try await session.apply(changes: [
            .init(path: fixture.path("create"), operation: .create, expected: nil, replacement: Data("new".utf8)),
            .init(path: fixture.path("delete"), operation: .delete, expected: Data("original".utf8), replacement: nil)])
        XCTAssertEqual(try fixture.read("create"), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("delete").path))
        _ = try await session.undo(checkpointID: id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("create").path))
        XCTAssertEqual(try fixture.read("delete"), "original")
    }

    func testUndoRefusesLaterEditWithoutChangingOtherFiles() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("one", "old"); try fixture.write("two", "old")
        let session = try fixture.session()
        let id = try await session.apply(changes: [try fixture.modify("one", "old", "new"), try fixture.modify("two", "old", "new")])
        try fixture.write("two", "external")
        do { _ = try await session.undo(checkpointID: id); XCTFail("Undo must check every postimage") }
        catch NativeReviewedFileTransactionSession.Failure.stale(let paths) { XCTAssertEqual(paths, try [fixture.path("two")]) }
        XCTAssertEqual(try fixture.read("one"), "new")
        XCTAssertEqual(try fixture.read("two"), "external")
    }

    func testExternalInterferenceStillRollsBackOtherTargetsAndRetainsJournal() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("one", "old"); try fixture.write("two", "old")
        let concurrentTarget = fixture.root.appendingPathComponent("two")
        let session = try fixture.session { boundary in
            if case .beforePublish(1) = boundary { try Data("external".utf8).write(to: concurrentTarget) }
        }
        do {
            _ = try await session.apply(changes: [try fixture.modify("one", "old", "new"), try fixture.modify("two", "old", "new")])
            XCTFail("Concurrent foreign bytes require preserved recovery evidence")
        } catch NativeReviewedFileTransactionSession.Failure.recoveryRequired { }
        XCTAssertEqual(try fixture.read("one"), "old")
        XCTAssertEqual(try fixture.read("two"), "external")
        let pending = try await fixture.store.reviewedBundles(project: session.key)
        XCTAssertEqual(pending.count, 1)
        XCTAssertFalse(pending[0].isVerified)
    }

    func testRenameWindowForeignEditIsRestoredForModifyAndDelete() async throws {
        for deleting in [false, true] {
            let fixture = try Fixture(); defer { fixture.remove() }
            try fixture.write("one", "old one"); try fixture.write("two", "old two")
            let session = try fixture.session()
            let before = try await [session.capture(path: fixture.path("one")), session.capture(path: fixture.path("two"))]
            let after = before.enumerated().map { index, file in
                NativeProjectCheckpointFile(path: file.path, data: deleting && index == 1 ? nil : Data("new".utf8),
                    mode: deleting && index == 1 ? nil : file.mode,
                    groupID: deleting && index == 1 ? nil : file.groupID,
                    provenance: deleting && index == 1 ? nil : file.provenance)
            }
            let saved = try await fixture.store.create(project: session.key, files: before, plannedAfter: after, reviewedBundle: true)
            let descriptor = open(fixture.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            XCTAssertGreaterThanOrEqual(descriptor, 0)
            defer { close(descriptor) }
            let bundle = try NativeProjectCheckpointFiles.ReviewedBundle(id: saved.id, root: descriptor,
                expectedRoot: session.key.rootIdentity, before: before, after: after, check: {})
            try bundle.stage()
            try await fixture.store.markReviewedBundlePublicationStarted(id: saved.id, project: session.key,
                                                                         stagedAfter: bundle.after)
            try bundle.publish(0) { $0() }
            XCTAssertThrowsError(try bundle.publish(1) { rename in
                try fixture.write("two", "foreign edit at rename")
                return rename()
            })
            XCTAssertEqual(try fixture.read("two"), "foreign edit at rename")
            XCTAssertThrowsError(try bundle.rollback())
            XCTAssertEqual(try fixture.read("one"), "old one")
            XCTAssertEqual(try fixture.read("two"), "foreign edit at rename")
            let retained = try await fixture.store.load(id: saved.id, project: session.key)
            XCTAssertFalse(retained.isVerified)
            XCTAssertEqual(retained.files.map(\.before), before)
        }
    }

    func testFinalVerificationRejectsForeignEditToEarlierPublication() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("one", "old"); try fixture.write("two", "old")
        let earlierTarget = fixture.root.appendingPathComponent("one")
        let session = try fixture.session { boundary in
            if case .published(1) = boundary { try Data("external after publication".utf8).write(to: earlierTarget) }
        }
        do {
            _ = try await session.apply(changes: [try fixture.modify("one", "old", "new"), try fixture.modify("two", "old", "new")])
            XCTFail("All postimages must still match before verification")
        } catch NativeReviewedFileTransactionSession.Failure.recoveryRequired { }
        XCTAssertEqual(try fixture.read("one"), "external after publication")
        XCTAssertEqual(try fixture.read("two"), "old")
        let pending = try await fixture.store.reviewedBundles(project: session.key)
        XCTAssertEqual(pending.count, 1)
        XCTAssertFalse(pending[0].isVerified)
    }

    func testCleanupFailureIsReportedAndKeepsVerifiedJournalAndDisplacedBytes() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("one", "old")
        let root = fixture.root
        let session = try fixture.session { boundary in
            if case .verified = boundary {
                let stage = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                    .first { $0.lastPathComponent.hasPrefix(".fusion-checkpoint-recovery-bundle-") })
                try Data("foreign displaced bytes".utf8).write(to: stage)
            }
        }
        do {
            _ = try await session.apply(changes: [try fixture.modify("one", "old", "new")])
            XCTFail("Cleanup failure must not be returned as success")
        } catch NativeReviewedFileTransactionSession.Failure.recoveryRequired(let id) {
            let saved = try await fixture.store.load(id: id, project: session.key)
            XCTAssertTrue(saved.isVerified)
            XCTAssertTrue(saved.bundleStagesPending)
            XCTAssertEqual(saved.files[0].before.data, Data("old".utf8))
        }
        XCTAssertEqual(try fixture.read("one"), "new")
        let stageName = try XCTUnwrap(fixture.recoveryNames().first)
        XCTAssertEqual(try fixture.read(stageName), "foreign displaced bytes")
    }

    func testPendingBundleJournalsSurvivePruneManualAndBulkRemoval() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("one", "old")
        let session = try fixture.session()
        let image = try await session.capture(path: fixture.path("one"))
        let pending = try await fixture.store.create(project: session.key, files: [image], plannedAfter: [image],
                                                      createdAt: Date(timeIntervalSince1970: 1), reviewedBundle: true)
        let newer = try await fixture.store.create(project: session.key, files: [image], plannedAfter: [image],
                                                    createdAt: Date(timeIntervalSince1970: 2))
        _ = try await fixture.store.markVerified(id: newer.id, project: session.key, expectedAfter: [image])
        try await fixture.store.prune(project: session.key, keepingAtMost: 1)
        do { try await fixture.store.remove(id: pending.id, project: session.key); XCTFail("Pending journal cannot be removed") }
        catch NativeProjectCheckpointStore.Failure.pendingRecovery { }
        do { try await fixture.store.removeAll(project: session.key); XCTFail("Bulk removal must preflight recovery journals") }
        catch NativeProjectCheckpointStore.Failure.pendingRecovery { }
        let list = try await fixture.store.list(project: session.key)
        XCTAssertEqual(Set(list.map(\.id)), [pending.id, newer.id])
        XCTAssertTrue(try XCTUnwrap(list.first { $0.id == pending.id }).isReviewedBundle)
        try await fixture.store.markReviewedBundlePublicationStarted(id: pending.id, project: session.key, stagedAfter: [image])
        _ = try await fixture.store.markVerified(id: pending.id, project: session.key, expectedAfter: [image])
        do { try await fixture.store.remove(id: pending.id, project: session.key); XCTFail("Cleanup ownership must be retained") }
        catch NativeProjectCheckpointStore.Failure.pendingRecovery { }
        try await fixture.store.prune(project: session.key, keepingAtMost: 1)
        let stillRetained = try await fixture.store.load(id: pending.id, project: session.key)
        XCTAssertTrue(stillRetained.bundleStagesPending)
        try await fixture.store.markReviewedBundleClean(id: pending.id, project: session.key)
        try await fixture.store.remove(id: pending.id, project: session.key)
    }

    func testRollbackRenameWindowPreservesForeignPrefixAndJournalForModifyAndCreate() async throws {
        for creating in [false, true] {
            let fixture = try Fixture(); defer { fixture.remove() }
            try fixture.write("one", "old one")
            if !creating { try fixture.write("two", "old two") }
            let session = try fixture.session()
            let before = try await [session.capture(path: fixture.path("one")), session.capture(path: fixture.path("two"))]
            let after = before.map { file in
                NativeProjectCheckpointFile(path: file.path, data: Data("abcdef".utf8), mode: file.mode ?? 0o644,
                                            groupID: file.groupID ?? UInt32(getegid()), provenance: file.provenance)
            }
            let saved = try await fixture.store.create(project: session.key, files: before, plannedAfter: after, reviewedBundle: true)
            let descriptor = open(fixture.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            XCTAssertGreaterThanOrEqual(descriptor, 0)
            defer { close(descriptor) }
            let bundle = try NativeProjectCheckpointFiles.ReviewedBundle(id: saved.id, root: descriptor,
                expectedRoot: session.key.rootIdentity, before: before, after: after, check: {})
            try bundle.stage()
            try await fixture.store.markReviewedBundlePublicationStarted(id: saved.id, project: session.key,
                                                                         stagedAfter: bundle.after)
            try bundle.publish(0) { $0() }
            try bundle.publish(1) { $0() }
            XCTAssertThrowsError(try bundle.rollback { index, rename in
                if index == 1 { try fixture.write("two", "abc") }
                return rename()
            })
            XCTAssertEqual(try fixture.read("one"), "old one")
            XCTAssertEqual(try fixture.read("two"), "abc")
            let relaunched = try fixture.session(store: NativeProjectCheckpointStore(rootURL: fixture.ledger))
            do { _ = try await relaunched.recoverPending(); XCTFail("Foreign prefix must retain recovery evidence") }
            catch NativeReviewedFileTransactionSession.Failure.recoveryRequired { }
            XCTAssertEqual(try fixture.read("two"), "abc")
            let retained = try await fixture.store.load(id: saved.id, project: session.key)
            XCTAssertTrue(retained.bundlePublicationStarted)
            XCTAssertFalse(retained.isVerified)
        }
    }

    func testRelaunchNeverTreatsDisplacedPrefixAsIncompleteStaging() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("one", "old")
        let first = try fixture.session()
        let before = try await first.capture(path: fixture.path("one"))
        let after = NativeProjectCheckpointFile(path: before.path, data: Data("abcdef".utf8), mode: before.mode,
                                               groupID: before.groupID, provenance: before.provenance)
        let saved = try await fixture.store.create(project: first.key, files: [before], plannedAfter: [after], reviewedBundle: true)
        try await fixture.store.markReviewedBundlePublicationStarted(id: saved.id, project: first.key, stagedAfter: [after])
        let stage = fixture.root.appendingPathComponent(".fusion-checkpoint-recovery-bundle-\(saved.id.uuidString.lowercased())-0")
        try Data("abc".utf8).write(to: stage)
        XCTAssertEqual(chmod(stage.path, 0o600), 0)
        let relaunched = try fixture.session(store: NativeProjectCheckpointStore(rootURL: fixture.ledger))
        do { _ = try await relaunched.recoverPending(); XCTFail("A publication journal cannot claim arbitrary prefixes") }
        catch NativeReviewedFileTransactionSession.Failure.recoveryRequired { }
        XCTAssertEqual(try String(contentsOf: stage, encoding: .utf8), "abc")
        XCTAssertEqual(try fixture.read("one"), "old")
        let retained = try await fixture.store.load(id: saved.id, project: first.key)
        XCTAssertTrue(retained.bundlePublicationStarted)
    }

    func testPrivateJournalLeaseExcludesAnotherStoreInstance() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let lease = try await fixture.store.acquireReviewedBundleLease()
        let second = NativeProjectCheckpointStore(rootURL: fixture.ledger)
        do { _ = try await second.acquireReviewedBundleLease(); XCTFail("A second writer must not enter") }
        catch NativeProjectCheckpointStore.Failure.unavailable { }
        lease.release()
        let next = try await second.acquireReviewedBundleLease()
        next.release()
    }

    func testReviewedRetentionKeepsNewestFiftyAndPurgedUndoExplainsWhy() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("file", "0")
        let session = try fixture.session()
        var ids: [UUID] = []
        for index in 0..<60 {
            ids.append(try await session.apply(changes: [try fixture.modify("file", "\(index)", "\(index + 1)")]))
        }
        let records = try await fixture.store.list(project: session.key)
        XCTAssertEqual(records.count, 50)
        XCTAssertEqual(Set(records.map(\.id)), Set(ids.suffix(50)))
        do { _ = try await session.undo(checkpointID: ids[0]); XCTFail("Purged Undo must be unavailable") }
        catch { XCTAssertEqual(error.localizedDescription, "No longer undoable") }
        XCTAssertEqual(try fixture.read("file"), "60")
        _ = try await session.undo(checkpointID: ids[59])
        XCTAssertEqual(try fixture.read("file"), "59")
    }

    func testReviewedRetentionPreservesPendingUncertainAndUnrelatedRecords() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        try fixture.write("file", "old")
        let session = try fixture.session()
        let image = try await session.capture(path: fixture.path("file"))
        var protected: [UUID] = []
        for index in 0..<3 {
            let saved = try await fixture.store.create(project: session.key, files: [image], plannedAfter: [image],
                createdAt: Date(timeIntervalSince1970: Double(index)), reviewedBundle: true)
            if index > 0 {
                try await fixture.store.markReviewedBundlePublicationStarted(id: saved.id, project: session.key, stagedAfter: [image])
            }
            if index == 2 { _ = try await fixture.store.markVerified(id: saved.id, project: session.key, expectedAfter: [image]) }
            protected.append(saved.id)
        }
        let unrelated = try await fixture.store.create(project: session.key, files: [image], plannedAfter: [image])
        protected.append(unrelated.id)
        let otherProject = NativeProjectCheckpointStore.ProjectKey(profileID: LocalProfileID(), rootIdentity: session.key.rootIdentity)
        let other = try await fixture.store.create(project: otherProject, files: [image], plannedAfter: [image],
            createdAt: Date(timeIntervalSince1970: 0), reviewedBundle: true)
        try await fixture.store.markReviewedBundlePublicationStarted(id: other.id, project: otherProject, stagedAfter: [image])
        _ = try await fixture.store.markVerified(id: other.id, project: otherProject, expectedAfter: [image])
        try await fixture.store.markReviewedBundleClean(id: other.id, project: otherProject)
        var settled: [UUID] = []
        for index in 0..<60 {
            let saved = try await fixture.store.create(project: session.key, files: [image], plannedAfter: [image],
                createdAt: Date(timeIntervalSince1970: Double(index + 10)), reviewedBundle: true)
            try await fixture.store.markReviewedBundlePublicationStarted(id: saved.id, project: session.key, stagedAfter: [image])
            _ = try await fixture.store.markVerified(id: saved.id, project: session.key, expectedAfter: [image])
            try await fixture.store.markReviewedBundleClean(id: saved.id, project: session.key)
            settled.append(saved.id)
        }
        let records = try await fixture.store.list(project: session.key)
        XCTAssertEqual(Set(records.map(\.id)), Set(protected + settled.suffix(50)))
        let recovery = try await fixture.store.reviewedBundles(project: session.key)
        XCTAssertEqual(Set(recovery.map(\.id)), Set(protected.prefix(3)))
        let otherRecords = try await fixture.store.list(project: otherProject)
        XCTAssertEqual(otherRecords.map(\.id), [other.id])
    }

    func testPublishUsesHeldParentAndDetectsRelocationAtRename() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let directory = fixture.root.appendingPathComponent("dir")
        let moved = fixture.home.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try fixture.write("dir/file", "old")
        let session = try fixture.session()
        let before = try await session.capture(path: fixture.path("dir/file"))
        let after = NativeProjectCheckpointFile(path: before.path, data: Data("new".utf8), mode: before.mode,
                                               groupID: before.groupID, provenance: before.provenance)
        let saved = try await fixture.store.create(project: session.key, files: [before], plannedAfter: [after], reviewedBundle: true)
        let descriptor = open(fixture.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(descriptor, 0); defer { close(descriptor) }
        let bundle = try NativeProjectCheckpointFiles.ReviewedBundle(id: saved.id, root: descriptor,
            expectedRoot: session.key.rootIdentity, before: [before], after: [after], check: {})
        try bundle.stage()
        try await fixture.store.markReviewedBundlePublicationStarted(id: saved.id, project: session.key, stagedAfter: bundle.after)
        XCTAssertThrowsError(try bundle.publish(0) { rename in
            try FileManager.default.moveItem(at: directory, to: moved)
            return rename()
        })
        XCTAssertEqual(try String(contentsOf: moved.appendingPathComponent("file"), encoding: .utf8), "new")
        let savedAgain = try await fixture.store.load(id: saved.id, project: session.key)
        XCTAssertFalse(savedAgain.isVerified)
        XCTAssertThrowsError(try bundle.rollback())
        XCTAssertEqual(try String(contentsOf: moved.appendingPathComponent("file"), encoding: .utf8), "new")
    }

    func testRelocationAfterPublishPreservesJournalAndFreezesFurtherWrites() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let directory = fixture.root.appendingPathComponent("dir")
        let moved = fixture.home.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try fixture.write("dir/file", "old"); try fixture.write("other", "old")
        let session = try fixture.session { boundary in
            if case .published(0) = boundary { try FileManager.default.moveItem(at: directory, to: moved) }
        }
        do {
            _ = try await session.apply(changes: [try fixture.modify("dir/file", "old", "new"),
                                                   try fixture.modify("other", "old", "new")])
            XCTFail("Relocation must be uncertain")
        } catch NativeReviewedFileTransactionSession.Failure.recoveryRequired { }
        XCTAssertEqual(try fixture.read("other"), "old")
        XCTAssertEqual(try String(contentsOf: moved.appendingPathComponent("file"), encoding: .utf8), "new")
        let pending = try await fixture.store.reviewedBundles(project: session.key)
        XCTAssertEqual(pending.count, 1)
        XCTAssertFalse(try XCTUnwrap(pending.first).isVerified)
        for attempt in [session, try fixture.session()] {
            do {
                _ = try await attempt.apply(changes: [try fixture.modify("other", "old", "later")])
                XCTFail("An uncertain apply must freeze further writes, including after reopening")
            } catch NativeReviewedFileTransactionSession.Failure.recoveryRequired { }
        }
        XCTAssertEqual(try fixture.read("other"), "old")
    }

    func testParentMovedBeforePublicationRefusesWithoutWriting() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let directory = fixture.root.appendingPathComponent("dir")
        let moved = fixture.home.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try fixture.write("dir/file", "old")
        let session = try fixture.session { boundary in
            if case .beforePublish(0) = boundary { try FileManager.default.moveItem(at: directory, to: moved) }
        }
        do {
            _ = try await session.apply(changes: [try fixture.modify("dir/file", "old", "new")])
            XCTFail("A detached parent must refuse publication")
        } catch NativeReviewedFileTransactionSession.Failure.recoveryRequired { }
        XCTAssertEqual(try String(contentsOf: moved.appendingPathComponent("file"), encoding: .utf8), "old")
    }

    func testRollbackUsesHeldParentAndStopsWhenItRelocates() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let directory = fixture.root.appendingPathComponent("dir")
        let moved = fixture.home.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try fixture.write("dir/file", "old")
        let session = try fixture.session()
        let before = try await session.capture(path: fixture.path("dir/file"))
        let after = NativeProjectCheckpointFile(path: before.path, data: Data("new".utf8), mode: before.mode,
                                               groupID: before.groupID, provenance: before.provenance)
        let descriptor = open(fixture.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(descriptor, 0); defer { close(descriptor) }
        let bundle = try NativeProjectCheckpointFiles.ReviewedBundle(id: UUID(), root: descriptor,
            expectedRoot: session.key.rootIdentity, before: [before], after: [after], check: {})
        try bundle.stage()
        try bundle.publish(0) { $0() }
        XCTAssertThrowsError(try bundle.rollback { _, rename in
            try FileManager.default.moveItem(at: directory, to: moved)
            return rename()
        })
        XCTAssertEqual(try String(contentsOf: moved.appendingPathComponent("file"), encoding: .utf8), "old")
    }

    func testCreatePublicationNeverClobbersFileAppearingAtRename() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let session = try fixture.session()
        let before = try await session.capture(path: fixture.path("new"))
        let after = NativeProjectCheckpointFile(path: before.path, data: Data("ours".utf8), mode: 0o644,
                                               groupID: UInt32(getegid()))
        let descriptor = open(fixture.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(descriptor, 0); defer { close(descriptor) }
        let bundle = try NativeProjectCheckpointFiles.ReviewedBundle(id: UUID(), root: descriptor,
            expectedRoot: session.key.rootIdentity, before: [before], after: [after], check: {})
        try bundle.stage()
        XCTAssertThrowsError(try bundle.publish(0) { rename in
            try fixture.write("new", "foreign")
            return rename()
        })
        XCTAssertEqual(try fixture.read("new"), "foreign")
    }

    private final class Fixture {
        let disposable: DisposableTestRoot
        let home: URL
        let root: URL
        let ledger: URL
        let store: NativeProjectCheckpointStore
        let selection: ProjectSelectionContext

        init() throws {
            disposable = try DisposableTestRoot()
            home = disposable.url
            root = home.appendingPathComponent("project", isDirectory: true)
            ledger = home.appendingPathComponent("ledger", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var metadata = stat()
            guard lstat(root.path, &metadata) == 0 else { throw Injected.failure }
            selection = .init(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(), grantID: ProjectGrantID(),
                              grantRevision: 1, rootIdentity: try ProjectDescriptorIdentity(metadata: metadata).fileIdentity,
                              displayName: "bundle fixture", persistence: .sessionOnly)
            store = NativeProjectCheckpointStore(rootURL: ledger)
        }
        func session(store supplied: NativeProjectCheckpointStore? = nil,
                     boundary: @escaping @Sendable (NativeReviewedFileTransactionSession.Boundary) throws -> Void = { _ in }) throws
            -> NativeReviewedFileTransactionSession {
            try .init(url: root, selection: selection, store: supplied ?? store, boundary: boundary)
        }
        func path(_ string: String) throws -> ProjectRelativePath { try .checkpointPath(string) }
        func modify(_ name: String, _ old: String, _ new: String) throws -> NativeReviewedFileTransactionSession.Change {
            .init(path: try path(name), operation: .modify, expected: Data(old.utf8), replacement: Data(new.utf8))
        }
        func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: root.appendingPathComponent(name)) }
        func read(_ name: String) throws -> String { try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8) }
        func recoveryNames() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".fusion-") }
        }
        func remove() { try? disposable.remove() }
    }
}
