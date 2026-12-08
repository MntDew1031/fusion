import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeMemoryVaultImportJournalTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let witness: URL
        init() throws {
            root = URL(fileURLWithPath: "/private/tmp/fusion-vault320-journal-" + UUID().uuidString)
            witness = root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + "-witness")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        }
        func store() throws -> NativeMemoryVault { try NativeMemoryVault(url: root, importWitnessDirectory: witness) }
        func remove() { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: witness) }
        func snapshot() throws -> [String: Data] {
            var result: [String: Data] = [:]
            for case let path as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey])! {
                result[String(path.path.dropFirst(root.path.count + 1))] =
                    try path.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true ? Data() : Data(contentsOf: path)
            }
            return result
        }
    }
    private func archive() async throws -> NativeMemoryVaultPortability.Archive {
        let source = try Fixture(); defer { source.remove() }
        let store = try source.store()
        try await store.makeFolder("shared/New")
        let note = try await store.save("shared/New/Incoming.md", text: "first", expectedHash: nil)
        _ = try await store.save(note.path, text: "second", expectedHash: note.hash)
        _ = try await store.save("handoffs/Other.md", text: "other", expectedHash: nil)
        return try NativeMemoryVaultPortability.decode(await store.exportArchive(includeHistory: true))
    }
    func testEveryPublicationCrashRecoversExactBaselineIncludingHistoryAndDirectories() async throws {
        let portable = try await archive()
        // Two ordinary notes, three scope roots, a new folder, history base and a history capsule.
        for stop in 1...8 {
            let fixture = try Fixture(); defer { fixture.remove() }
            let store = try fixture.store(), baseline = try fixture.snapshot()
            let preview = try await store.previewArchive(portable, mappings: [], includeHistory: true)
            do {
                try await store.applyImport(preview, importHook: { phase in
                    if phase == .published(stop) { throw NativeMemoryVaultImportTransaction.SimulatedCrash.stopped }
                })
                XCTFail("Publication stop \(stop) did not run")
            } catch NativeMemoryVaultImportTransaction.SimulatedCrash.stopped {}
            let fresh = try fixture.store()
            _ = try await fresh.recoverInterruptedImports()
            XCTAssertEqual(try fixture.snapshot(), baseline, "Stop \(stop)")
        }
    }
    func testCrashWhileWritingJournalRecoversWithoutPublishingAnything() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store(), baseline = try fixture.snapshot()
        let preview = try await store.previewArchive(archive(), mappings: [], includeHistory: true)
        do {
            try await store.applyImport(preview, importHook: {
                if $0 == .journalWrite { throw NativeMemoryVaultImportTransaction.SimulatedCrash.stopped }
            })
            XCTFail("Expected partial-journal stop")
        } catch NativeMemoryVaultImportTransaction.SimulatedCrash.stopped {}
        _ = try await fixture.store().recoverInterruptedImports()
        XCTAssertEqual(try fixture.snapshot(), baseline)
    }
    func testFailedRollbackCompletesOnNextOpen() async throws {
        enum Forced: Error { case failure }
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store(), baseline = try fixture.snapshot()
        let preview = try await store.previewArchive(archive(), mappings: [], includeHistory: false)
        do {
            try await store.applyImport(preview, beforePublish: { if $0 == 4 { throw Forced.failure } }, importHook: {
                if case .rollback = $0 { throw Forced.failure }
            })
            XCTFail("Expected rollback failure")
        } catch NativeMemoryVault.Failure.uncertain {}
        _ = try await fixture.store().recoverInterruptedImports()
        XCTAssertEqual(try fixture.snapshot(), baseline)
    }
    func testOutsideEditIsPreservedAndReportedWhileOtherFilesRollBack() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let preview = try await store.previewArchive(archive(), mappings: [], includeHistory: false)
        do {
            try await store.applyImport(preview, importHook: {
                if $0 == .published(5) { throw NativeMemoryVaultImportTransaction.SimulatedCrash.stopped }
            })
            XCTFail("Expected stop")
        } catch NativeMemoryVaultImportTransaction.SimulatedCrash.stopped {}
        let path = fixture.root.appendingPathComponent("shared/New/Incoming.md")
        try Data("outside edit".utf8).write(to: path)
        let notices = try await fixture.store().recoverInterruptedImports()
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "outside edit")
        XCTAssertTrue(notices.contains { $0.contains("shared/New/Incoming.md") && $0.contains("changed") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("handoffs/Other.md").path))
    }
    func testPlantedOrTamperedJournalHasNoDeleteAuthority() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        _ = try await store.save("shared/Original.md", text: "keep", expectedHash: nil)
        try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent(".fusion-native-vault"), withIntermediateDirectories: true)
        let planted = fixture.root.appendingPathComponent(".fusion-native-vault/import-journal-planted.json")
        try Data("{\"path\":\"shared/Original.md\"}".utf8).write(to: planted)
        let notices = try await fixture.store().recoverInterruptedImports()
        XCTAssertTrue(notices.contains { $0.contains("no trusted import witness") })
        XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("shared/Original.md"), encoding: .utf8), "keep")

        try FileManager.default.removeItem(at: planted)
        let preview = try await store.previewArchive(archive(), mappings: [], includeHistory: false)
        do {
            try await store.applyImport(preview, importHook: {
                if $0 == .published(1) { throw NativeMemoryVaultImportTransaction.SimulatedCrash.stopped }
            })
        } catch NativeMemoryVaultImportTransaction.SimulatedCrash.stopped {}
        let home = fixture.root.appendingPathComponent(".fusion-native-vault")
        let journal = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("import-journal-") })
        var bytes = try Data(contentsOf: journal); bytes.append(Data("tampered".utf8)); try bytes.write(to: journal)
        let tampered = try await fixture.store().recoverInterruptedImports()
        XCTAssertTrue(tampered.contains { $0.contains("journal was changed") })
        XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("shared/Original.md"), encoding: .utf8), "keep")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("handoffs/Other.md").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
    }

    func testPreparationAndJournalPublicationStopsLeaveExactBaseline() async throws {
        let portable = try await archive()
        let phases: [NativeMemoryVaultImportTransaction.Phase] = [.prepared, .homePublished, .stagePublished,
            .staged(1), .staged(5), .staged(10), .journalPublished]
        for phase in phases {
            let fixture = try Fixture(); defer { fixture.remove() }
            let store = try fixture.store(), baseline = try fixture.snapshot()
            let preview = try await store.previewArchive(portable, mappings: [], includeHistory: true)
            do {
                try await store.applyImport(preview, importHook: {
                    if $0 == phase { throw NativeMemoryVaultImportTransaction.SimulatedCrash.stopped }
                })
                XCTFail("Expected preparation stop \(phase)")
            } catch NativeMemoryVaultImportTransaction.SimulatedCrash.stopped {}
            _ = try await fixture.store().recoverInterruptedImports()
            XCTAssertEqual(try fixture.snapshot(), baseline, "Preparation stop \(phase)")
        }
    }

    func testCommittedAndCleanupCheckpointKeepWholeImport() async throws {
        let portable = try await archive()
        for phase in [NativeMemoryVaultImportTransaction.Phase.committed, .cleanupComplete, .stageRemoved] {
            let fixture = try Fixture(); defer { fixture.remove() }
            let store = try fixture.store()
            let preview = try await store.previewArchive(portable, mappings: [], includeHistory: true)
            do {
                try await store.applyImport(preview, importHook: {
                    if $0 == phase { throw NativeMemoryVaultImportTransaction.SimulatedCrash.stopped }
                })
                XCTFail("Expected committed stop")
            } catch NativeMemoryVaultImportTransaction.SimulatedCrash.stopped {}
            let fresh = try fixture.store()
            _ = try await fresh.recoverInterruptedImports()
            let note = try await fresh.read("shared/New/Incoming.md")
            XCTAssertEqual(note.text, "second")
            let versions = try await fresh.history(note.path)
            XCTAssertEqual(versions.count, 1)
            XCTAssertFalse(try fixture.snapshot().keys.contains { $0.contains("import-stage-") || $0.contains("import-journal-") })
        }
    }

    func testHiddenHomeSymlinkCannotCreateAnythingInExternalDirectory() async throws {
        let fixture = try Fixture(), outside = try Fixture()
        defer { fixture.remove(); outside.remove() }
        try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent(".fusion-native-vault"),
            withDestinationURL: outside.root)
        let store = try fixture.store()
        do {
            let preview = try await store.previewArchive(archive(), mappings: [], includeHistory: true)
            try await store.applyImport(preview)
            XCTFail("Followed hidden home symlink")
        } catch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.root.path), [])
    }

    func testEditBetweenRollbackCheckAndMoveIsRestoredAndReported() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let preview = try await store.previewArchive(archive(), mappings: [], includeHistory: false)
        do {
            try await store.applyImport(preview, importHook: {
                if $0 == .published(5) { throw NativeMemoryVaultImportTransaction.SimulatedCrash.stopped }
            })
        } catch NativeMemoryVaultImportTransaction.SimulatedCrash.stopped {}
        let changed = fixture.root.appendingPathComponent("shared/New/Incoming.md")
        let notices = try await fixture.store().recoverInterruptedImports(importHook: {
            if $0 == .beforeRollbackMove("shared/New/Incoming.md") {
                try Data("Concurrent outside edit".utf8).write(to: changed)
            }
        })
        XCTAssertEqual(try String(contentsOf: changed, encoding: .utf8), "Concurrent outside edit")
        XCTAssertTrue(notices.contains { $0.contains("changed while rollback moved it") })
    }

    func testCrashAfterCapturingChangedFileRestoresItOnFreshOpen() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let preview = try await store.previewArchive(archive(), mappings: [], includeHistory: false)
        do {
            try await store.applyImport(preview, importHook: {
                if $0 == .published(5) { throw NativeMemoryVaultImportTransaction.SimulatedCrash.stopped }
            })
        } catch NativeMemoryVaultImportTransaction.SimulatedCrash.stopped {}
        let changed = fixture.root.appendingPathComponent("shared/New/Incoming.md")
        do {
            _ = try await fixture.store().recoverInterruptedImports(importHook: {
                if $0 == .beforeRollbackMove("shared/New/Incoming.md") {
                    try Data("Concurrent replacement survives restart".utf8).write(to: changed)
                }
                if $0 == .rollbackMoved("shared/New/Incoming.md") {
                    throw NativeMemoryVaultImportTransaction.SimulatedCrash.stopped
                }
            })
            XCTFail("Expected stop after rollback capture")
        } catch NativeMemoryVaultImportTransaction.SimulatedCrash.stopped {}
        let notices = try await fixture.store().recoverInterruptedImports()
        XCTAssertEqual(try String(contentsOf: changed, encoding: .utf8), "Concurrent replacement survives restart")
        XCTAssertTrue(notices.contains { $0.contains("previous rollback captured changed content") })
    }

    func testRetainedInodePreservesLateWriteThroughExistingDescriptor() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let preview = try await store.previewArchive(archive(), mappings: [], includeHistory: false)
        do {
            try await store.applyImport(preview, importHook: {
                if $0 == .journalPublished { throw NativeMemoryVaultImportTransaction.SimulatedCrash.stopped }
            })
        } catch NativeMemoryVaultImportTransaction.SimulatedCrash.stopped {}
        let home = fixture.root.appendingPathComponent(".fusion-native-vault")
        let paths = try FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)
        let stage = try XCTUnwrap(paths.first { $0.lastPathComponent.hasPrefix("import-stage-") })
        let journal = try XCTUnwrap(paths.first { $0.lastPathComponent.hasPrefix("import-journal-") })
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        let items = try XCTUnwrap(object["items"] as? [[String: Any]])
        let item = try XCTUnwrap(items.first { $0["path"] as? String == "shared/New/Incoming.md" })
        let changed = stage.appendingPathComponent(try XCTUnwrap(item["slot"] as? String))
        let fd = Darwin.open(changed.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }
        let lateBytes = Data("Late outside save through an already-open descriptor".utf8)
        let notices = try await fixture.store().recoverInterruptedImports(importHook: {
            if $0 == .retentionDetached {
                guard ftruncate(fd, 0) == 0 else { throw NativeMemoryVault.Failure.unavailable }
                let count = lateBytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
                guard count == lateBytes.count, fsync(fd) == 0 else { throw NativeMemoryVault.Failure.unavailable }
            }
        })
        let retained = fixture.witness.appendingPathComponent(stage.lastPathComponent.replacingOccurrences(of: "import-stage-", with: "retained-"))
        XCTAssertEqual(try Data(contentsOf: retained.appendingPathComponent(changed.lastPathComponent)), lateBytes)
        XCTAssertTrue(notices.contains { $0.contains(retained.path) && $0.contains("not deleted automatically") })
        XCTAssertEqual(try fixture.snapshot(), [:])
    }

    func testRetentionCrashCheckpointsResumeWithoutPartialImport() async throws {
        let portable = try await archive()
        for phase in [NativeMemoryVaultImportTransaction.Phase.beforeRetentionDetach, .retentionDetached, .retentionRecorded] {
            let fixture = try Fixture(); defer { fixture.remove() }
            let store = try fixture.store()
            let preview = try await store.previewArchive(portable, mappings: [], includeHistory: false)
            do {
                try await store.applyImport(preview, importHook: {
                    if $0 == .published(5) { throw NativeMemoryVaultImportTransaction.SimulatedCrash.stopped }
                })
            } catch NativeMemoryVaultImportTransaction.SimulatedCrash.stopped {}
            do {
                _ = try await fixture.store().recoverInterruptedImports(importHook: {
                    if $0 == phase { throw NativeMemoryVaultImportTransaction.SimulatedCrash.stopped }
                })
                XCTFail("Expected retention stop \(phase)")
            } catch NativeMemoryVaultImportTransaction.SimulatedCrash.stopped {}
            let notices = try await fixture.store().recoverInterruptedImports()
            XCTAssertEqual(try fixture.snapshot(), [:], "Retention stop \(phase)")
            XCTAssertTrue(notices.contains { $0.contains("not deleted automatically") })
        }
    }

    func testDifferentRetentionVolumeFailsBeforePublication() throws {
        XCTAssertThrowsError(try NativeMemoryVaultImportTransaction.requireSameRetentionVolume(root: 1, retention: 2))
        XCTAssertNoThrow(try NativeMemoryVaultImportTransaction.requireSameRetentionVolume(root: 1, retention: 1))
    }

    func testLargeRetentionReceiptResumesAcrossReadChunkBoundary() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        typealias Format = NativeMemoryVaultPortability
        let documents = (0..<220).map { index in
            let path = "shared/" + String(repeating: "x", count: 170) + "-\(index).md"
            return Format.Document(path: path, size: 1, updatedAt: 0,
                hash: "2d711642b726b04401627ca9fbac32f5c8530fb1903cc4db02258717921a4881", content: "x")
        }
        let archive = Format.Archive(kind: "fusion.memory-vault", version: 1, exportedAt: "2026-01-01T00:00:00Z",
            directories: [], documents: documents, workspaceConfigs: [], history: nil,
            stats: .init(directories: 0, documents: documents.count, revisions: 0, bytes: documents.count))
        let preview = try await store.previewArchive(archive, mappings: [], includeHistory: false)
        do {
            try await store.applyImport(preview, importHook: {
                if $0 == .journalPublished { throw NativeMemoryVaultImportTransaction.SimulatedCrash.stopped }
            })
        } catch NativeMemoryVaultImportTransaction.SimulatedCrash.stopped {}
        do {
            _ = try await fixture.store().recoverInterruptedImports(importHook: {
                if $0 == .retentionRecorded { throw NativeMemoryVaultImportTransaction.SimulatedCrash.stopped }
            })
            XCTFail("Expected retained receipt checkpoint")
        } catch NativeMemoryVaultImportTransaction.SimulatedCrash.stopped {}
        let receipt = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: fixture.witness, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasSuffix(".manifest.json") })
        XCTAssertGreaterThan(try Data(contentsOf: receipt).count, ProjectFileContentWorker.chunkBytes)
        let notices = try await fixture.store().recoverInterruptedImports()
        XCTAssertEqual(try fixture.snapshot(), [:])
        XCTAssertTrue(notices.contains { $0.contains("not deleted automatically") })
    }

    func testAtomicOutsideReplacementIsPreservedWithoutInventedRestoreAuthority() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let store = try fixture.store()
        let preview = try await store.previewArchive(archive(), mappings: [], includeHistory: false)
        do {
            try await store.applyImport(preview, importHook: {
                if $0 == .published(5) { throw NativeMemoryVaultImportTransaction.SimulatedCrash.stopped }
            })
        } catch NativeMemoryVaultImportTransaction.SimulatedCrash.stopped {}
        let original = fixture.root.appendingPathComponent("shared/New/Incoming.md")
        let replacement = Data("Atomic outside replacement preserved".utf8)
        let notices = try await fixture.store().recoverInterruptedImports(importHook: {
            if $0 == .beforeRollbackMove("shared/New/Incoming.md") { try replacement.write(to: original, options: .atomic) }
        })
        let preserved = try XCTUnwrap(try fixture.snapshot().first { $0.value == replacement })
        XCTAssertTrue(preserved.key.contains("import-stage-") && preserved.key.contains("recovered-"))
        XCTAssertTrue(notices.contains { $0.contains("shared/New/Incoming.md") && $0.contains(preserved.key) })
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        let reopened = try await fixture.store().recoverInterruptedImports()
        XCTAssertEqual(try fixture.snapshot()[preserved.key], replacement)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertTrue(reopened.contains { $0.contains(preserved.key) })
    }

    func testPrepareInstalledRecoveryFixtureWhenExplicitlyRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_VAULT320_INSTALL_RECOVERY_ROOT"] else {
            throw XCTSkip("Installed recovery fixture is opt-in and creates its own disposable vault.")
        }
        let root = URL(fileURLWithPath: path).standardizedFileURL
        guard root.deletingLastPathComponent().path == "/private/tmp",
              root.lastPathComponent.hasPrefix("fusion-vault320-installed-"),
              !FileManager.default.fileExists(atPath: root.path) else {
            XCTFail("Installed fixture must be a new /private/tmp/fusion-vault320-installed-* directory"); return
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let store = try NativeMemoryVault(url: root)
        let portable = try await archive()
        let preview = try await store.previewArchive(portable, mappings: [], includeHistory: false)
        do {
            try await store.applyImport(preview, importHook: {
                if $0 == .published(5) { throw NativeMemoryVaultImportTransaction.SimulatedCrash.stopped }
            })
            XCTFail("Expected crash fixture")
        } catch NativeMemoryVaultImportTransaction.SimulatedCrash.stopped {}
        try Data("Outside edit retained for installed QA.".utf8)
            .write(to: root.appendingPathComponent("shared/New/Incoming.md"))
        print("Installed recovery fixture created at \(root.path)")
    }
}
