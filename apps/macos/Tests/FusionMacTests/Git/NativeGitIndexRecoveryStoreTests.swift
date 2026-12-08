import CryptoKit
import Darwin
import Foundation
import FusionCore
import FusionNativeFileSupport
import XCTest
@testable import FusionMac

final class NativeGitIndexRecoveryStoreTests: XCTestCase {
    typealias J = NativeGitIndexJournal
    typealias R = NativeGitIndexJournalRecord
    typealias S = NativeGitIndexRecoveryStore
    enum Injected: Error { case stop }

    func testTerminalCommittedAndAbortedAttemptsAreFullyVerifiedAndRemovable() throws {
        let h = try Harness(); defer { h.remove() }

        let committed = try h.journal()
        try committed.allocate(original: nil, candidate: h.bytes) {}
        let lock = try h.lock()
        let prepared = try lock.prepare(candidate: h.bytes) {}
        let handle = try committed.prepare(lock: prepared, verifiedBlob: nil) {}
        let receipt = try lock.publish(originalAbsent: true)
        try lock.synchronizePublishedNamespace()
        try committed.recordCommitted(handle, publication: receipt, namespaceSynchronized: true) {}
        let committedName = h.name(committed)
        committed.closeAfterDrain(); _ = lock.closeAfterDrain()

        let aborted = try h.journal()
        try aborted.allocate(original: nil, candidate: h.bytes) {}
        try aborted.recordAbortedBeforePreparation {}
        let abortedName = h.name(aborted)
        aborted.closeAfterDrain()

        let before = try h.evidence(for: [committedName, abortedName])
        let store = h.store()
        let snapshot = try store.inspect {}
        defer { store.closeAfterDrain() }

        let completed = try XCTUnwrap(snapshot.entries.first { $0.name == Data(committedName.utf8) })
        XCTAssertEqual(completed.state, .completed)
        XCTAssertTrue(completed.canRemove)
        XCTAssertNotNil(completed.graph)
        XCTAssertEqual(Set(completed.files.keys), ["intent.bin", "prepared.bin", "committed.bin", "candidate.index"])

        let abortedEntry = try XCTUnwrap(snapshot.entries.first { $0.name == Data(abortedName.utf8) })
        XCTAssertEqual(abortedEntry.state, .aborted)
        XCTAssertTrue(abortedEntry.canRemove)
        XCTAssertNotNil(abortedEntry.graph)
        XCTAssertEqual(Set(abortedEntry.files.keys), ["intent.bin", "aborted.bin", "candidate.index"])
        XCTAssertEqual(snapshot.removableCount, 2)
        XCTAssertEqual(try h.evidence(for: [committedName, abortedName]), before)
    }

    func testAllocatedPreparedAndUnsynchronizedCommitRemainUnresolved() throws {
        do {
            let h = try Harness(); defer { h.remove() }
            let journal = try h.journal()
            try journal.allocate(original: nil, candidate: h.bytes) {}
            journal.closeAfterDrain()
            try h.assertUnresolved(journal, label: "allocated")
        }
        do {
            let h = try Harness(); defer { h.remove() }
            let journal = try h.journal()
            try journal.allocate(original: nil, candidate: h.bytes) {}
            let lock = try h.lock()
            let prepared = try lock.prepare(candidate: h.bytes) {}
            _ = try journal.prepare(lock: prepared, verifiedBlob: nil) {}
            journal.closeAfterDrain(); _ = lock.closeAfterDrain()
            try h.assertUnresolved(journal, label: "prepared")
        }
        do {
            let h = try Harness(); defer { h.remove() }
            let journal = try h.journal()
            try journal.allocate(original: nil, candidate: h.bytes) {}
            let lock = try h.lock()
            let prepared = try lock.prepare(candidate: h.bytes) {}
            let handle = try journal.prepare(lock: prepared, verifiedBlob: nil) {}
            let receipt = try lock.publish(originalAbsent: true)
            try journal.recordCommitted(handle, publication: receipt, namespaceSynchronized: false) {}
            journal.closeAfterDrain(); _ = lock.closeAfterDrain()
            try h.assertUnresolved(journal, label: "committed-unsynchronized")
        }
    }

    func testMissingOrCorruptTerminalPayloadIsUnresolvedAndNeverRemovable() throws {
        for corrupt in [false, true] {
            let h = try Harness(); defer { h.remove() }
            let journal = try h.journal()
            try journal.allocate(original: nil, candidate: h.bytes) {}
            try journal.recordAbortedBeforePreparation {}
            let name = h.name(journal), payload = h.attempt(journal).appendingPathComponent("candidate.index")
            journal.closeAfterDrain()
            if corrupt { try Data(repeating: 0xA5, count: h.bytes.count).write(to: payload) }
            else { try FileManager.default.removeItem(at: payload) }

            let store = h.store()
            let snapshot = try store.inspect {}
            store.closeAfterDrain()
            let entry = try XCTUnwrap(snapshot.entries.first { $0.name == Data(name.utf8) })
            XCTAssertEqual(entry.state, .unresolved)
            XCTAssertFalse(entry.canRemove)
        }
    }

    func testUnsafeAndUnrecognizedEntriesAreInventoriedWithoutChangingThem() throws {
        let h = try Harness(); defer { h.remove() }
        try h.ensureStorage()
        let foreignJournal = try h.journal()
        try foreignJournal.allocate(original: nil, candidate: h.bytes) {}
        try foreignJournal.recordAbortedBeforePreparation {}
        let foreign = h.storage.appendingPathComponent(UUID().uuidString.lowercased())
        try FileManager.default.moveItem(at: h.attempt(foreignJournal), to: foreign)
        foreignJournal.closeAfterDrain()

        let empty = h.createAttempt()
        let malformed = h.createAttempt()
        try Data("not a journal record".utf8).write(to: malformed.appendingPathComponent("intent.bin"))
        try h.privateFile(malformed.appendingPathComponent("intent.bin"))

        let symlinkName = UUID().uuidString.lowercased()
        let symlink = h.storage.appendingPathComponent(symlinkName)
        try FileManager.default.createSymbolicLink(atPath: symlink.path, withDestinationPath: empty.path)

        let hardlink = h.createAttempt()
        let source = h.base.appendingPathComponent("link-source")
        try Data("link evidence".utf8).write(to: source)
        try h.privateFile(source)
        XCTAssertEqual(link(source.path, hardlink.appendingPathComponent("intent.bin").path), 0)

        let fifo = h.createAttempt()
        XCTAssertEqual(mkfifo(fifo.appendingPathComponent("intent.bin").path, 0o600), 0)

        let names = [h.name(from: empty), h.name(from: malformed), h.name(from: foreign), symlinkName,
                     h.name(from: hardlink), h.name(from: fifo)]
        let before = try h.evidence(for: names)
        let store = h.store()
        let snapshot = try store.inspect {}
        defer { store.closeAfterDrain() }
        for name in names {
            let entry = try XCTUnwrap(snapshot.entries.first { $0.name == Data(name.utf8) }, name)
            XCTAssertEqual(entry.state, .unrecognized, name)
            XCTAssertFalse(entry.canRemove, name)
            XCTAssertNil(entry.graph, name)
            XCTAssertTrue(entry.files.isEmpty, name)
        }
        XCTAssertEqual(try h.evidence(for: names), before)
    }

    func testSharedWriterGateReportsBusyAndInspectionIsOneShot() throws {
        let h = try Harness(); defer { h.remove() }
        let journal = try h.journal()
        try journal.allocate(original: nil, candidate: h.bytes) {}
        let busy = h.store()
        XCTAssertThrowsError(try busy.inspect {}) { XCTAssertEqual($0 as? S.Failure, .busy) }
        busy.closeAfterDrain()
        journal.closeAfterDrain()

        let store = h.store()
        _ = try store.inspect {}
        XCTAssertThrowsError(try store.inspect {}) { XCTAssertEqual($0 as? S.Failure, .invalidState) }
        store.closeAfterDrain()
        XCTAssertThrowsError(try store.inspect {}) { XCTAssertEqual($0 as? S.Failure, .invalidState) }
    }

    func testCancellationAndLateFileOrRootMutationFailClosed() throws {
        let h = try Harness(); defer { h.remove() }
        try h.ensureStorage()
        let cancelled = h.store()
        XCTAssertThrowsError(try cancelled.inspect { throw Injected.stop }) { XCTAssertTrue($0 is Injected) }
        XCTAssertThrowsError(try cancelled.inspect {}) { XCTAssertEqual($0 as? S.Failure, .invalidState) }
        cancelled.closeAfterDrain()

        let fileJournal = try h.journal()
        try fileJournal.allocate(original: nil, candidate: h.bytes) {}
        let filePayload = h.attempt(fileJournal).appendingPathComponent("candidate.index")
        fileJournal.closeAfterDrain()
        let fileStore = h.store { boundary in
            if case .fileRead("candidate.index") = boundary {
                try Data(repeating: 0x7F, count: h.bytes.count).write(to: filePayload)
            }
        }
        XCTAssertThrowsError(try fileStore.inspect {}) { XCTAssertEqual($0 as? S.Failure, .changed) }
        fileStore.closeAfterDrain()

        let rootStore = h.store { boundary in
            if case .inspected = boundary { _ = h.createAttempt() }
        }
        XCTAssertThrowsError(try rootStore.inspect {}) { XCTAssertEqual($0 as? S.Failure, .changed) }
        rootStore.closeAfterDrain()
    }

    func testInventoryOwnsWriterLockUntilExplicitClose() throws {
        let h = try Harness(); defer { h.remove() }
        let store = h.store()
        XCTAssertTrue(try store.inspect {}.entries.isEmpty)
        let blocked = try h.journal()
        XCTAssertThrowsError(try blocked.allocate(original: nil, candidate: h.bytes) {}) {
            XCTAssertEqual($0 as? J.Failure, .busy)
        }
        blocked.closeAfterDrain()
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.attempt(blocked).path))
        store.closeAfterDrain()
        let admitted = try h.journal()
        try admitted.allocate(original: nil, candidate: h.bytes) {}
        admitted.closeAfterDrain()
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testOriginalBackupMustAlsoBePresentAndMatchBeforeRemovalEligibility() throws {
        for missing in [false, true] {
            let h = try Harness(); defer { h.remove() }
            let originalURL = h.git.appendingPathComponent("index")
            try h.bytes.write(to: originalURL)
            let fd = open(originalURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            XCTAssertGreaterThanOrEqual(fd, 0); defer { if fd >= 0 { _ = close(fd) } }
            let original = R.Original(identity: try ProjectDescriptorIdentity.read(fd).fileIdentity.bytes,
                payload: .init(byteCount: h.bytes.count, sha256: NativeGitIndexJournalCodec.digest(h.bytes)))
            let journal = try h.journal(original: original)
            try journal.allocate(original: h.bytes, candidate: h.bytes) {}
            try journal.recordAbortedBeforePreparation {}; journal.closeAfterDrain()
            if missing { try FileManager.default.removeItem(at: h.attempt(journal).appendingPathComponent("original.index")) }
            let store = h.store(), snapshot = try store.inspect {}; store.closeAfterDrain()
            let entry = try XCTUnwrap(snapshot.entries.first)
            XCTAssertEqual(entry.state, missing ? .unresolved : .aborted)
            XCTAssertEqual(entry.canRemove, !missing)
            XCTAssertEqual(try Data(contentsOf: originalURL), h.bytes)
        }
    }

    func testCloseAfterDrainReleasesDescriptors() throws {
        let h = try Harness(); defer { h.remove() }
        try h.ensureStorage()
        let store = h.store()
        _ = try store.inspect {}
        XCTAssertGreaterThan(h.budget.snapshot().reservations, 0)
        store.closeAfterDrain()
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testTerminalCleanupPreservesRepositoryAndWorkingFile() throws {
        for committed in [false, true] {
            let h = try Harness(); defer { h.remove() }
            let working = h.base.appendingPathComponent("file.txt")
            try Data("working file\n".utf8).write(to: working)
            let snapshot = try terminalSnapshot(h, committed: committed), entry = try XCTUnwrap(snapshot.entries.first)
            let index = h.git.appendingPathComponent("index"), before = try? Data(contentsOf: index)
            let worker = h.store()
            try worker.removeTerminal(entry, rootIdentity: snapshot.rootIdentity) {}; worker.closeAfterDrain()
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.storage.appendingPathComponent(String(decoding: entry.name, as: UTF8.self)).path))
            XCTAssertEqual(try? Data(contentsOf: index), before)
            XCTAssertEqual(try Data(contentsOf: working), Data("working file\n".utf8))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: h.storage.appendingPathComponent(".retention").path).isEmpty)
            let next = try h.journal(); try next.allocate(original: nil, candidate: h.bytes) {}; next.closeAfterDrain()
            XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testEveryPublishedCleanupBoundaryCanResumeFromFreshOwner() throws {
        for variant in 0..<3 {
            let committed = variant == 2, withOriginal = variant != 0
            let names = ["candidate.index"] + (withOriginal ? ["original.index", "prepared.bin"] : []) +
                ["intent.bin", committed ? "committed.bin" : "aborted.bin"]
            let boundaries: [S.Boundary] = [.manifestPublished, .manifestSynced, .cleanupPrefixSynced,
                .attemptRemoved, .rootSynced, .manifestRemoved, .retentionSynced] +
                names.flatMap { [.beforeRemoval($0), .fileRemoved($0), .removalSynced($0)] }
            for boundary in boundaries {
                let h = try Harness(); defer { h.remove() }
                let snapshot = try terminalSnapshot(h, committed: committed, prepared: withOriginal, original: withOriginal)
                let entry = try XCTUnwrap(snapshot.entries.first), id = try XCTUnwrap(entry.graph).intent.operationID
                let indexBefore = try? Data(contentsOf: h.git.appendingPathComponent("index"))
                let stopped = h.store { if $0 == boundary { throw Injected.stop } }
                XCTAssertThrowsError(try stopped.removeTerminal(entry, rootIdentity: snapshot.rootIdentity) {}, String(describing: boundary))
                stopped.closeAfterDrain()
                let manifest = h.storage.appendingPathComponent(".retention/" + id.uuidString.lowercased() + ".bin")
                if FileManager.default.fileExists(atPath: manifest.path) {
                    let bytes = try Data(contentsOf: manifest)
                    let scanner = h.store(), recovered = try scanner.inspect {}; scanner.closeAfterDrain()
                    XCTAssertTrue(recovered.entries.isEmpty, String(describing: boundary))
                    let resumable = try XCTUnwrap(recovered.cleanups.first)
                    XCTAssertEqual(resumable.operationID, id)
                    XCTAssertEqual(resumable.manifestFile.sha256, NativeGitIndexJournalCodec.digest(bytes))
                    let restart = h.store()
                    try restart.resumeRemoval(operationID: resumable.operationID, manifestSHA256: resumable.manifestFile.sha256) {}
                    restart.closeAfterDrain()
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: h.storage.appendingPathComponent(id.uuidString.lowercased()).path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: manifest.path))
                let finished = h.store(), empty = try finished.inspect {}; finished.closeAfterDrain()
                XCTAssertTrue(empty.entries.isEmpty)
                XCTAssertTrue(empty.cleanups.isEmpty)
                XCTAssertEqual(try? Data(contentsOf: h.git.appendingPathComponent("index")), indexBefore)
                XCTAssertEqual(h.budget.snapshot().reservations, 0)
            }
        }
    }

    func testUnpublishedCleanupFailuresPreserveEntireAttempt() throws {
        for boundary: S.Boundary in [.pendingCreated, .pendingWritten, .pendingSynced] {
            let h = try Harness(); defer { h.remove() }
            let snapshot = try terminalSnapshot(h), entry = try XCTUnwrap(snapshot.entries.first)
            let name = String(decoding: entry.name, as: UTF8.self), before = try h.evidence(for: [name])
            let worker = h.store { if $0 == boundary { throw Injected.stop } }
            XCTAssertThrowsError(try worker.removeTerminal(entry, rootIdentity: snapshot.rootIdentity) {})
            worker.closeAfterDrain()
            XCTAssertEqual(try h.evidence(for: [name]), before)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: h.storage.appendingPathComponent(".retention").path).allSatisfy { $0.hasSuffix(".pending") })
            let scanner = h.store(), recovered = try scanner.inspect {}; scanner.closeAfterDrain()
            XCTAssertTrue(recovered.cleanups.isEmpty)
            XCTAssertTrue(recovered.entries.contains { $0.name == entry.name && $0.canRemove })
            XCTAssertEqual(recovered.preparations.count, 1)
            XCTAssertEqual(try h.evidence(for: [name]), before)
        }
    }

    func testInvalidCleanupEvidenceNeverFallsBackToOrdinaryBackupRemoval() throws {
        for variant in 0..<5 {
            let h = try Harness(); defer { h.remove() }
            let snapshot = try terminalSnapshot(h), entry = try XCTUnwrap(snapshot.entries.first)
            let id = try XCTUnwrap(entry.graph?.intent.operationID), name = id.uuidString.lowercased()
            let attempt = h.storage.appendingPathComponent(name)
            let manifest = h.storage.appendingPathComponent(".retention/" + name + ".bin")
            let worker = h.store { if $0 == .manifestSynced { throw Injected.stop } }
            XCTAssertThrowsError(try worker.removeTerminal(entry, rootIdentity: snapshot.rootIdentity) {})
            worker.closeAfterDrain()
            switch variant {
            case 0: try Data("corrupt manifest".utf8).write(to: manifest)
            case 1: try FileManager.default.removeItem(at: attempt.appendingPathComponent("intent.bin"))
            case 2: try Data(repeating: 0x17, count: h.bytes.count).write(to: attempt.appendingPathComponent("candidate.index"))
            case 3:
                try Data("extra".utf8).write(to: attempt.appendingPathComponent("unexpected.txt"))
            default:
                let moved = h.base.appendingPathComponent("preserved-attempt")
                try FileManager.default.moveItem(at: attempt, to: moved)
                try FileManager.default.createSymbolicLink(atPath: attempt.path, withDestinationPath: moved.path)
            }
            let before = try h.evidence(for: [name]), manifestBefore = try Data(contentsOf: manifest)
            let scanner = h.store(), recovered = try scanner.inspect {}; scanner.closeAfterDrain()
            XCTAssertTrue(recovered.cleanups.isEmpty, "variant \(variant)")
            XCTAssertFalse(recovered.entries.contains(where: \.canRemove), "variant \(variant)")
            XCTAssertTrue(recovered.entries.contains { $0.name == Data((".retention/" + name + ".bin").utf8) })
            XCTAssertEqual(try h.evidence(for: [name]), before)
            XCTAssertEqual(try Data(contentsOf: manifest), manifestBefore)
            XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testClearingEveryUnpublishedPreparationLeavesBackupIntactAndUnblocksJournal() throws {
        for boundary: S.Boundary in [.pendingCreated, .pendingWritten, .pendingSynced] {
            let h = try Harness(); defer { h.remove() }
            let snapshot = try preparationSnapshot(h, boundary: boundary)
            let preparation = try XCTUnwrap(snapshot.preparations.first)
            let name = String(decoding: try XCTUnwrap(snapshot.entries.first).name, as: UTF8.self)
            let before = try h.evidence(for: [name])
            let worker = h.store()
            try worker.removePreparation(preparation, rootIdentity: snapshot.rootIdentity) {}
            worker.closeAfterDrain()
            XCTAssertEqual(try h.evidence(for: [name]), before)
            let scanner = h.store(), after = try scanner.inspect {}; scanner.closeAfterDrain()
            XCTAssertTrue(after.preparations.isEmpty)
            XCTAssertTrue(after.cleanups.isEmpty)
            XCTAssertEqual(after.entries.filter(\.canRemove).count, 1)
            let next = try h.journal()
            try next.allocate(original: nil, candidate: h.bytes) {}
            next.closeAfterDrain()
            XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testPreparationRemovalRefusesChangedFileAndReplacedMetadataDirectory() throws {
        for variant in 0..<3 {
            let h = try Harness(); defer { h.remove() }
            let snapshot = try preparationSnapshot(h), preparation = try XCTUnwrap(snapshot.preparations.first)
            let metadata = h.storage.appendingPathComponent(".retention")
            let file = metadata.appendingPathComponent(preparation.name)
            if variant == 0 { try Data("changed".utf8).write(to: file) }
            if variant == 1 {
                try FileManager.default.moveItem(at: metadata, to: h.base.appendingPathComponent("preserved-metadata"))
                try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                try Data("replacement".utf8).write(to: file); try h.privateFile(file)
            }
            let worker = h.store { boundary in
                if variant == 2, boundary == .beforeRemoval(".retention/" + preparation.name) {
                    try Data("changed".utf8).write(to: file)
                }
            }
            XCTAssertThrowsError(try worker.removePreparation(preparation, rootIdentity: snapshot.rootIdentity) {})
            worker.closeAfterDrain()
            XCTAssertEqual(try Data(contentsOf: file), Data((variant == 1 ? "replacement" : "changed").utf8))
            XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testUnsafePreparationFilesArePreservedAndNeverOfferedForRemoval() throws {
        for variant in 0..<5 {
            let h = try Harness(); defer { h.remove() }
            let snapshot = try preparationSnapshot(h), preparation = try XCTUnwrap(snapshot.preparations.first)
            let file = h.storage.appendingPathComponent(".retention/" + preparation.name)
            try FileManager.default.removeItem(at: file)
            let source = h.base.appendingPathComponent("preserve")
            try Data("preserve".utf8).write(to: source); try h.privateFile(source)
            switch variant {
            case 0: try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: source.path)
            case 1: XCTAssertEqual(link(source.path, file.path), 0)
            case 2: XCTAssertEqual(mkfifo(file.path, 0o600), 0)
            case 3: try Data(repeating: 0x7F, count: NativeGitIndexRetentionCodec.maximumBytes + 1).write(to: file); try h.privateFile(file)
            default: try Data("bad permissions".utf8).write(to: file); XCTAssertEqual(chmod(file.path, 0o644), 0)
            }
            let scanner = h.store(), current = try scanner.inspect {}; scanner.closeAfterDrain()
            XCTAssertTrue(current.preparations.isEmpty)
            XCTAssertTrue(current.entries.contains { $0.name == Data((".retention/" + preparation.name).utf8) && !$0.canRemove })
            var info = stat(); XCTAssertEqual(lstat(file.path, &info), 0)
            XCTAssertEqual(try Data(contentsOf: source), Data("preserve".utf8))
            XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testPreparationRemovalInterruptionNeverTouchesBackup() throws {
        for phase in 0..<3 {
            let h = try Harness(); defer { h.remove() }
            let snapshot = try preparationSnapshot(h), preparation = try XCTUnwrap(snapshot.preparations.first)
            let name = String(decoding: try XCTUnwrap(snapshot.entries.first).name, as: UTF8.self)
            let before = try h.evidence(for: [name]), label = ".retention/" + preparation.name
            let stop: S.Boundary = phase == 0 ? .beforeRemoval(label) : phase == 1 ? .fileRemoved(label) : .removalSynced(label)
            let worker = h.store { if $0 == stop { throw Injected.stop } }
            XCTAssertThrowsError(try worker.removePreparation(preparation, rootIdentity: snapshot.rootIdentity) {})
            worker.closeAfterDrain()
            XCTAssertEqual(try h.evidence(for: [name]), before)
            let scanner = h.store(), current = try scanner.inspect {}; scanner.closeAfterDrain()
            XCTAssertEqual(current.preparations.count, phase == 0 ? 1 : 0)
            if let remaining = current.preparations.first {
                let retry = h.store(); try retry.removePreparation(remaining, rootIdentity: current.rootIdentity) {}; retry.closeAfterDrain()
            }
            XCTAssertEqual(try h.evidence(for: [name]), before)
            XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    private func preparationSnapshot(_ h: Harness, boundary: S.Boundary = .pendingSynced) throws -> NativeGitIndexRecoverySnapshot {
        let snapshot = try terminalSnapshot(h), entry = try XCTUnwrap(snapshot.entries.first)
        let worker = h.store { if $0 == boundary { throw Injected.stop } }
        XCTAssertThrowsError(try worker.removeTerminal(entry, rootIdentity: snapshot.rootIdentity) {})
        worker.closeAfterDrain()
        let scanner = h.store(); defer { scanner.closeAfterDrain() }
        return try scanner.inspect {}
    }

    func testCleanupInventoryRejectsLatePayloadChange() throws {
        let h = try Harness(); defer { h.remove() }
        let snapshot = try terminalSnapshot(h), entry = try XCTUnwrap(snapshot.entries.first)
        let worker = h.store { if $0 == .manifestSynced { throw Injected.stop } }
        XCTAssertThrowsError(try worker.removeTerminal(entry, rootIdentity: snapshot.rootIdentity) {})
        worker.closeAfterDrain()
        let payload = h.storage.appendingPathComponent(String(decoding: entry.name, as: UTF8.self) + "/candidate.index")
        let scanner = h.store { boundary in
            if boundary == .inspected { try Data(repeating: 0x42, count: h.bytes.count).write(to: payload) }
        }
        XCTAssertThrowsError(try scanner.inspect {}) { XCTAssertEqual($0 as? S.Failure, .changed) }
        scanner.closeAfterDrain()
        XCTAssertEqual(try Data(contentsOf: payload), Data(repeating: 0x42, count: h.bytes.count))
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testChangedSelectionAndChangedSurvivingFileRefuseCleanup() throws {
        for afterPublication in [false, true] {
            let h = try Harness(); defer { h.remove() }
            let snapshot = try terminalSnapshot(h), entry = try XCTUnwrap(snapshot.entries.first)
            let payload = h.storage.appendingPathComponent(String(decoding: entry.name, as: UTF8.self) + "/candidate.index")
            if !afterPublication { try Data(repeating: 9, count: h.bytes.count).write(to: payload) }
            let worker = h.store { if afterPublication, $0 == .manifestSynced { try Data(repeating: 9, count: h.bytes.count).write(to: payload) } }
            XCTAssertThrowsError(try worker.removeTerminal(entry, rootIdentity: snapshot.rootIdentity) {})
            worker.closeAfterDrain()
            XCTAssertEqual(try Data(contentsOf: payload), Data(repeating: 9, count: h.bytes.count))
        }
    }

    func testAttempt65BecomesAdmissibleAfterVerifiedTerminalCleanup() throws {
        let h = try Harness(); defer { h.remove() }
        for _ in 0..<J.maximumAttempts {
            let journal = try h.journal()
            try journal.allocate(original: nil, candidate: h.bytes) {}
            try journal.recordAbortedBeforePreparation {}; journal.closeAfterDrain()
        }
        let blocked = try h.journal()
        XCTAssertThrowsError(try blocked.allocate(original: nil, candidate: h.bytes) {}) { XCTAssertEqual($0 as? J.Failure, .quota) }
        blocked.closeAfterDrain()
        let inventory = h.store(), snapshot = try inventory.inspect {}; inventory.closeAfterDrain()
        let entry = try XCTUnwrap(snapshot.entries.first)
        let cleanup = h.store(); try cleanup.removeTerminal(entry, rootIdentity: snapshot.rootIdentity) {}; cleanup.closeAfterDrain()
        let next = try h.journal()
        try next.allocate(original: nil, candidate: h.bytes) {}; next.closeAfterDrain()
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    private func terminalSnapshot(_ h: Harness, committed: Bool = false, prepared: Bool = false,
                                  original: Bool = false) throws -> NativeGitIndexRecoverySnapshot {
        var originalRecord: R.Original?
        if original {
            let url = h.git.appendingPathComponent("index"); try h.bytes.write(to: url)
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw Injected.stop }; defer { _ = close(fd) }
            originalRecord = .init(identity: try ProjectDescriptorIdentity.read(fd).fileIdentity.bytes,
                payload: .init(byteCount: h.bytes.count, sha256: NativeGitIndexJournalCodec.digest(h.bytes)))
        }
        let journal = try h.journal(original: originalRecord)
        try journal.allocate(original: original ? h.bytes : nil, candidate: h.bytes) {}
        if committed || prepared {
            let lock = try h.lock(), preparedValue = try lock.prepare(candidate: h.bytes) {}
            let handle = try journal.prepare(lock: preparedValue, verifiedBlob: nil) {}
            if committed {
                let receipt = try lock.publish(originalAbsent: !original); try lock.synchronizePublishedNamespace()
                try journal.recordCommitted(handle, publication: receipt, namespaceSynchronized: true) {}
                _ = lock.closeAfterDrain()
            } else {
                _ = lock.closeAfterDrain(); try journal.recordAborted(handle) {}
            }
        } else { try journal.recordAbortedBeforePreparation {} }
        journal.closeAfterDrain()
        let inventory = h.store(), snapshot = try inventory.inspect {}; inventory.closeAfterDrain()
        return snapshot
    }

    private struct Evidence: Equatable {
        let mode: mode_t
        let links: nlink_t
        let size: off_t
        let contents: Data?
        let destination: String?
    }

    private struct Harness {
        let base: URL, git: URL, storage: URL
        let rootFD: Int32, gitFD: Int32
        let budget = ProjectResourceBudget()
        let bytes: Data

        init() throws {
            base = URL(fileURLWithPath: "/private/tmp/fusion-index-recovery-" + UUID().uuidString)
            git = base.appendingPathComponent(".git")
            storage = base.appendingPathComponent("recovery")
            try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
            rootFD = open(base.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            gitFD = open(git.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard rootFD >= 0, gitFD >= 0 else { throw Injected.stop }
            var candidate = Data([68, 73, 82, 67, 0, 0, 0, 2, 0, 0, 0, 0])
            candidate.append(Data(Insecure.SHA1.hash(data: candidate)))
            bytes = candidate
        }

        func journal(original: R.Original? = nil) throws -> J {
            let intent = R.Intent(operationID: UUID(), generation: UUID(), profileID: UUID(), projectID: UUID(),
                rootIdentity: try ProjectDescriptorIdentity.read(rootFD).fileIdentity.bytes,
                gitIdentity: try ProjectDescriptorIdentity.read(gitFD).fileIdentity.bytes,
                action: .unstage, rawPath: Data("file.txt".utf8), capturedHead: nil, original: original,
                candidate: .init(byteCount: bytes.count, sha256: NativeGitIndexJournalCodec.digest(bytes)), plannedBlob: nil)
            return try J(intent: intent, rootURL: storage, budget: budget)
        }

        func lock() throws -> NativeGitIndexLock {
            try .acquire(parent: gitFD, expectedParent: .read(gitFD), budget: budget)
        }

        func store(checkpoint: @escaping (S.Boundary) throws -> Void = { _ in }) -> S {
            S(rootURL: storage, budget: budget, checkpoint: checkpoint)
        }

        func ensureStorage() throws {
            if !FileManager.default.fileExists(atPath: storage.path) {
                try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            }
            var info = stat()
            guard lstat(storage.path, &info) == 0 else { throw Injected.stop }
            XCTAssertEqual(info.st_mode & 0o7777, 0o700)
        }

        func createAttempt() -> URL {
            let directory = storage.appendingPathComponent(UUID().uuidString.lowercased())
            try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])
            return directory
        }

        func privateFile(_ url: URL) throws {
            guard chmod(url.path, 0o600) == 0 else { throw Injected.stop }
        }

        func name(_ journal: J) -> String { journal.intent.operationID.uuidString.lowercased() }
        func name(from url: URL) -> String { url.lastPathComponent }
        func attempt(_ journal: J) -> URL { storage.appendingPathComponent(name(journal)) }

        func assertUnresolved(_ journal: J, label: String) throws {
            let recoveryStore = store()
            let snapshot = try recoveryStore.inspect {}
            recoveryStore.closeAfterDrain()
            let entry = try XCTUnwrap(snapshot.entries.first { $0.name == Data(name(journal).utf8) }, label)
            XCTAssertEqual(entry.state, .unresolved, label)
            XCTAssertFalse(entry.canRemove, label)
            XCTAssertEqual(snapshot.removableCount, 0, label)
        }

        func evidence(for names: [String]) throws -> [String: [String: Evidence]] {
            var result: [String: [String: Evidence]] = [:]
            for name in names { result[name] = try evidence(at: storage.appendingPathComponent(name)) }
            return result
        }

        func evidence(at url: URL) throws -> [String: Evidence] {
            var values: [String: Evidence] = [:]
            var endpoint = stat(); guard lstat(url.path, &endpoint) == 0 else { throw Injected.stop }
            if endpoint.st_mode & S_IFMT == S_IFLNK {
                let info = endpoint
                values["."] = .init(mode: info.st_mode, links: info.st_nlink, size: info.st_size, contents: nil,
                                     destination: try FileManager.default.destinationOfSymbolicLink(atPath: url.path))
                return values
            }
            var dir = stat(); guard lstat(url.path, &dir) == 0 else { throw Injected.stop }
            values["."] = .init(mode: dir.st_mode, links: dir.st_nlink, size: dir.st_size, contents: nil, destination: nil)
            for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
                let child = url.appendingPathComponent(name)
                var info = stat(); guard lstat(child.path, &info) == 0 else { throw Injected.stop }
                let regular = info.st_mode & S_IFMT == S_IFREG
                values[name] = .init(mode: info.st_mode, links: info.st_nlink, size: info.st_size,
                                     contents: regular ? try Data(contentsOf: child) : nil, destination: nil)
            }
            return values
        }

        func remove() {
            _ = close(gitFD); _ = close(rootFD)
            try? FileManager.default.removeItem(at: base)
        }
    }
}
