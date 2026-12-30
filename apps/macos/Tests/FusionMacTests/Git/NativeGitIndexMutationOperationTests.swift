import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

// Baseline adapter passes the selection to the old whole-file route so RED is
// an executed byte mismatch, not a missing-symbol compilation failure.
#if FUSION_HUNK_BASELINE
private struct NativeGitHunkSelection {
    let preview: NativeGitReadOperation.PreviewReceipt
    let ordinal: Int
    init(preview: NativeGitReadOperation.PreviewReceipt, ordinal: Int) throws {
        self.preview = preview; self.ordinal = ordinal
    }
}
#endif

@MainActor
final class NativeGitIndexMutationOperationTests: XCTestCase {
    typealias Operation = NativeGitIndexMutationOperation

    func testStageFileWhileAnIndependentProcessUpdatesGitWatcherCookies() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        let gitDirectory = h.git.repo.appendingPathComponent(".git")
        XCTAssertEqual(chmod(gitDirectory.path, 0o700), 0)
        let cookies = gitDirectory.appendingPathComponent("fsmonitor--daemon/cookies", isDirectory: true)
        try FileManager.default.createDirectory(at: cookies, withIntermediateDirectories: true)
        let transient = cookies.appendingPathComponent("temporary-cookie")
        let witness = cookies.appendingPathComponent("watcher-finished")
        let stagedBytes = Data("tracked after Stage File\n".utf8)
        try stagedBytes.write(to: h.git.repo.appendingPathComponent("sample.txt"))
        let home = h.git.home.path
        let operation = try await h.operation(path: "sample.txt", action: .stage, hooks: .init(checkpoint: { phase in
            guard phase == .preparing else { return }
            let watcher = Process()
            watcher.executableURL = URL(fileURLWithPath: "/bin/sh")
            watcher.environment = ["PATH": "/usr/bin:/bin", "HOME": home, "CFFIXED_USER_HOME": home]
            watcher.arguments = ["-c", #"printf cookie > "$1" && /bin/rm "$1" && printf finished > "$2""#,
                                 "fixture-watcher", transient.path, witness.path]
            watcher.standardInput = FileHandle.nullDevice
            do {
                try watcher.run()
                watcher.waitUntilExit()
                XCTAssertEqual(watcher.terminationStatus, 0)
            } catch { XCTFail("The fixture watcher did not launch: \(error)") }
        }))
        assertCommitted(await operation.result())
        XCTAssertEqual(try Data(contentsOf: witness), Data("finished".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: transient.path))
        let staged = try await h.command(["show", ":sample.txt"])
        XCTAssertEqual(staged, stagedBytes)
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testStageFileOnSecondVolumeWithRecoveryOnProjectVolume() async throws {
        let h = try Harness(rootURL: secondVolumeFixtureRoot())
        try await h.initialize(); defer { h.remove() }
        XCTAssertEqual(chmod(h.git.repo.appendingPathComponent(".git").path, 0o700), 0)
        let bytes = Data("same-volume recovery\n".utf8)
        try bytes.write(to: h.git.repo.appendingPathComponent("outside.txt"))
        let operation = try await h.operation(path: "outside.txt", action: .stage)
        assertCommitted(await operation.result())
        let staged = try await h.command(["show", ":outside.txt"])
        XCTAssertEqual(staged, bytes)
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testStageFilePublishesWithVerifiedOriginalOnASeparateVolume() async throws {
        let journalRoot = try expectedExternalGitJournal()
        let h = try Harness(rootURL: secondVolumeFixtureRoot(), journalRootURL: disposablePath("git-recovery"))
        try await h.initialize(); defer { h.remove() }
        let oldFile = h.git.repo.appendingPathComponent("gone.txt")
        try Data("original\n".utf8).write(to: oldFile)
        _ = try await h.command(["add", "--", "gone.txt"])
        _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                                 "commit", "-m", "Original fixture"])
        try FileManager.default.removeItem(at: oldFile)
        try Data("new file\n".utf8).write(to: h.git.repo.appendingPathComponent("new.txt"))
        let index = h.git.repo.appendingPathComponent(".git/index")
        for name in ["new.txt", "gone.txt"] {
            let before = try Data(contentsOf: index)
            let operation = try await h.operation(path: name, action: .stage)
            let outcome = await operation.result()
            assertCommitted(outcome)
            XCTAssertFalse(outcome.needsInspection)
            let attempt = journalRoot.appendingPathComponent(operation.operationID.uuidString.lowercased())
            XCTAssertEqual(try Data(contentsOf: attempt.appendingPathComponent("original.index")), before)
            let candidate = try Data(contentsOf: attempt.appendingPathComponent("candidate.index"))
            XCTAssertEqual(try Data(contentsOf: index), candidate)
            XCTAssertTrue(FileManager.default.fileExists(atPath: attempt.appendingPathComponent("committed.bin").path))
        }
        let status = String(decoding: try await h.command(["status", "--short"]), as: UTF8.self)
        XCTAssertTrue(status.contains("A  new.txt"), status)
        XCTAssertTrue(status.contains("D  gone.txt"), status)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: h.journal.path).isEmpty)
        let project = try XCTUnwrap(h.store?.selection)
        let reader = NativeGitRecoveryOperation(rootURL: h.journal, request: .inspect, budget: h.budget,
            repository: .init(url: h.git.repo, identity: project.rootIdentity))
        guard case .inventory(let inventory) = await reader.result() else {
            return XCTFail("Recovery could not reopen the same external Git journal")
        }
        let locate = NativeGitRecoveryOperation(rootURL: h.journal, request: .locateFolder(inventory), budget: h.budget,
            repository: .init(url: h.git.repo, identity: project.rootIdentity))
        let folder = await locate.result()
        guard case .folder(let location) = folder else { return XCTFail("Expected the inspected external folder") }
        XCTAssertEqual(location.path, journalRoot.path)
        var metadata = stat()
        XCTAssertEqual(lstat(journalRoot.path, &metadata), 0)
        XCTAssertEqual(inventory.rootIdentity.device, metadata.st_dev)
        XCTAssertGreaterThanOrEqual(inventory.entries.filter { $0.state == .completed }.count, 2)
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testCrossVolumeStageRefusesAReplacedProjectOrRecoveryRootAtPublication() async throws {
        for detachRecovery in [false, true] {
            let journalRoot = try expectedExternalGitJournal()
            let h = try Harness(rootURL: secondVolumeFixtureRoot(), journalRootURL: disposablePath("git-recovery"))
            try await h.initialize(); defer { h.remove() }
            let sample = h.git.repo.appendingPathComponent("sample.txt")
            try Data("staged before\n".utf8).write(to: sample)
            _ = try await h.command(["add", "--", "sample.txt"])
            try Data("saved work\n".utf8).write(to: sample)
            let original = try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index"))
            let target = detachRecovery ? journalRoot : h.git.repo
            let detached = target.deletingLastPathComponent().appendingPathComponent("detached-" + UUID().uuidString)
            let operation = try await h.operation(path: "sample.txt", action: .stage, hooks: .init(checkpoint: { phase in
                guard phase == .publishing else { return }
                do {
                    try FileManager.default.moveItem(at: target, to: detached)
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false,
                                                            attributes: [.posixPermissions: 0o700])
                } catch { XCTFail("Could not detach the fixture directory: \(error)") }
            }))
            let result = await operation.result()
            XCTAssertTrue(FileManager.default.fileExists(atPath: detached.path), "The cut must reach publication.")
            XCTAssertEqual(result.index, .notCommitted)
            XCTAssertNotNil(result.failure)
            let realProject = detachRecovery ? h.git.repo : detached
            let realJournal = detachRecovery ? detached : journalRoot
            let attempt = realJournal.appendingPathComponent(operation.operationID.uuidString.lowercased())
            XCTAssertEqual(try Data(contentsOf: realProject.appendingPathComponent(".git/index")), original)
            XCTAssertEqual(try Data(contentsOf: attempt.appendingPathComponent("original.index")), original)
            XCTAssertFalse(FileManager.default.fileExists(atPath: attempt.appendingPathComponent("committed.bin").path))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
            if detachRecovery {
                try FileManager.default.removeItem(at: target)
                try FileManager.default.moveItem(at: detached, to: target)
            }
            await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testFullPrivateRecoveryVolumeCannotPublishAnExternalIndex() async throws {
        let h = try Harness(rootURL: secondVolumeFixtureRoot(), journalRootURL: disposablePath("git-recovery"))
        try await h.initialize(); defer { h.remove() }
        let file = h.git.repo.appendingPathComponent("sample.txt")
        try Data("old stage\n".utf8).write(to: file)
        _ = try await h.command(["add", "--", "sample.txt"])
        let index = h.git.repo.appendingPathComponent(".git/index")
        let original = try Data(contentsOf: index)
        let live = Data("new saved bytes\n".utf8)
        try live.write(to: file)
        let identity = try XCTUnwrap(h.store?.selection).rootIdentity
        let gitDirectory = h.git.repo.appendingPathComponent(".git")
        var git = stat(), old = stat()
        XCTAssertEqual(lstat(gitDirectory.path, &git), 0)
        XCTAssertEqual(lstat(index.path, &old), 0)
        let payload = NativeGitIndexJournalRecord.Payload(
            byteCount: original.count, sha256: Data(SHA256.hash(data: original)))
        let intent = NativeGitIndexJournalRecord.Intent(operationID: UUID(), generation: UUID(),
            profileID: UUID(), projectID: UUID(), rootIdentity: identity.bytes,
            gitIdentity: try ProjectDescriptorIdentity(metadata: git).fileIdentity.bytes,
            action: .unstage, rawPath: Data("sample.txt".utf8), capturedHead: nil,
            original: .init(identity: try ProjectDescriptorIdentity(metadata: old).fileIdentity.bytes, payload: payload),
            candidate: payload, plannedBlob: nil)
        let journalRoot = try NativeGitIndexRecoveryLocation.resolve(preferredRoot: h.journal,
            repository: .init(url: h.git.repo, identity: identity), budget: h.budget)
        XCTAssertEqual(journalRoot.path, try expectedExternalGitJournal().path)
        let journal = try NativeGitIndexJournal(intent: intent, rootURL: journalRoot, budget: h.budget) { boundary in
            if boundary == .fileWritten("candidate.index") { throw POSIXError(.ENOSPC) }
        }
        XCTAssertThrowsError(try journal.allocate(original: original, candidate: original) {}) {
            XCTAssertEqual(($0 as? POSIXError)?.code, .ENOSPC)
        }
        XCTAssertTrue(journal.createdAttempt)
        let attempt = journalRoot.appendingPathComponent(intent.operationID.uuidString.lowercased())
        XCTAssertEqual(try Data(contentsOf: attempt.appendingPathComponent("original.index")), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: attempt.appendingPathComponent("prepared.bin").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: gitDirectory.appendingPathComponent("index.lock").path))
        XCTAssertEqual(try Data(contentsOf: index), original)
        XCTAssertEqual(try Data(contentsOf: file), live)
        journal.closeAfterDrain()
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testStageLeavesIndexAndFileIntactOnAFullDisposableVolume() async throws {
        _ = try expectedExternalGitJournal()
        let h = try Harness(rootURL: secondVolumeFixtureRoot(), journalRootURL: disposablePath("git-recovery"))
        try await h.initialize(); defer { h.remove() }
        let index = h.git.repo.appendingPathComponent(".git/index")
        let sample = h.git.repo.appendingPathComponent("sample.txt")
        try Data("old index data\n".utf8).write(to: sample)
        // A tiny index can fit in the space APFS can still allocate after a
        // user file reaches ENOSPC. Make the preimage wider than that margin.
        let tracked = h.git.repo.appendingPathComponent("tracked", isDirectory: true)
            .appendingPathComponent(String(repeating: "a", count: 176), isDirectory: true)
            .appendingPathComponent(String(repeating: "b", count: 176), isDirectory: true)
            .appendingPathComponent(String(repeating: "c", count: 176), isDirectory: true)
        try FileManager.default.createDirectory(at: tracked, withIntermediateDirectories: true)
        let seed = h.git.root.appendingPathComponent("index-fixture-seed")
        try Data("Made-up tracked entries\n".utf8).write(to: seed)
        let prefix = String(repeating: "f", count: 192)
        for ordinal in 0..<11_000 {
            try FileManager.default.linkItem(at: seed, to: tracked.appendingPathComponent(prefix + "-\(ordinal)"))
        }
        _ = try await h.command(["add", "--", "sample.txt", "tracked"])
        _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                                 "commit", "--quiet", "-m", "Populate the volume fixture"])
        let original = try Data(contentsOf: index)
        XCTAssertGreaterThan(original.count, 8 * 1_048_576)
        let saved = Data("new saved file data\n".utf8)
        try saved.write(to: sample)
        let filler = h.git.root.appendingPathComponent("owned-fill-" + UUID().uuidString)
        let operation = try await h.operation(path: "sample.txt", action: .stage,
                                              deadline: .now.advanced(by: .seconds(45)), hooks: .init(checkpoint: { phase in
            guard phase == .allocatingJournal else { return }
            do { try Self.fillTestImage(filler, requiredBytes: original.count) }
            catch { XCTFail("The capped test-volume fill did not reach ENOSPC: \(error)") }
        }))
        let result = await operation.result()
        XCTAssertTrue(FileManager.default.fileExists(atPath: filler.path), "Must reach the controlled full disk boundary.")
        try FileManager.default.removeItem(at: filler)
        XCTAssertEqual(result.index, .notCommitted)
        XCTAssertNotNil(result.failure)
        XCTAssertEqual(try Data(contentsOf: index), original)
        XCTAssertEqual(try Data(contentsOf: sample), saved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.repo.appendingPathComponent(".git/index.lock").path))
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    nonisolated private static func fillTestImage(_ filler: URL, requiredBytes: Int) throws {
        let upperLimit = 220 * 1_048_576
        let parent = open(filler.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { Darwin.close(parent) }
        var volume = statfs()
        guard fstatfs(parent, &volume) == 0,
              UInt64(volume.f_blocks) * UInt64(volume.f_bsize) < UInt64(upperLimit) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let fd = openat(parent, filler.lastPathComponent, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }
        let zeros = Data(repeating: 0, count: 1_048_576)
        var chunk = zeros.count
        var written = 0
        while written < upperLimit {
            let count = zeros.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, min(chunk, upperLimit - written)) }
            if count > 0 { written += count; continue }
            if count == -1 && errno == ENOSPC {
                if chunk > 4096 { chunk = 4096; continue }
                let flush = fsync(fd)
                guard flush == 0 || errno == ENOSPC else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                guard fstatfs(parent, &volume) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                let available = UInt64(volume.f_bavail) * UInt64(volume.f_bsize)
                XCTAssertLessThan(available, UInt64(requiredBytes))
                print("Reached ENOSPC with \(available) available bytes and a \(requiredBytes)-byte Git index.")
                return
            }
            if count == -1 && errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        throw CocoaError(.fileWriteUnknown)
    }

    private struct CutFixture: Codable {
        let repository: URL
        let journal: URL
        let operationID: UUID
        let originalIndex: Data
        let phase: String
    }

    private struct CutDiscardFixture: Codable {
        let repository: URL
        let profileID: UUID
        let originalIndex: Data
    }

    private func cutFixtureDirectory() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["FUSION_TEST_GIT_CUT_DIRECTORY"] else {
            throw XCTSkip("The forced-exit fixture is run and reopened by the isolated Git test driver.")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        var metadata = stat()
        guard directory.path.hasPrefix("/private/tmp/fusion-git-stage-"),
              directory.lastPathComponent.hasPrefix("cut-"),
              lstat(directory.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
              metadata.st_uid == geteuid(), metadata.st_mode & 0o777 == 0o700 else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return directory
    }

    func testAbruptExitDuringExternalStage() async throws {
        let directory = try cutFixtureDirectory()
        let phase = directory.lastPathComponent
        guard phase == "cut-before" || phase == "cut-after" else { throw CocoaError(.fileReadInvalidFileName) }
        let h = try Harness(rootURL: secondVolumeFixtureRoot(), journalRootURL: directory.appendingPathComponent("recovery"))
        try await h.initialize(); defer { h.remove() }
        let sample = h.git.repo.appendingPathComponent("sample.txt")
        try Data("old\n".utf8).write(to: sample)
        _ = try await h.command(["add", "--", "sample.txt"])
        let original = try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index"))
        try Data("new\n".utf8).write(to: sample)
        let marker = directory.appendingPathComponent("witness.json")
        let actual = try expectedExternalGitJournal()
        let repository = h.git.repo
        let box = OperationBox()
        let operation = try await h.operation(path: "sample.txt", action: .stage, hooks: .init(checkpoint: { current in
            guard current == (phase == "cut-before" ? .publishing : .finalizing) else { return }
            do {
                let started = try XCTUnwrap(box.value)
                let witness = try JSONEncoder().encode(CutFixture(repository: repository, journal: actual,
                    operationID: started.operationID, originalIndex: original, phase: phase))
                try witness.write(to: marker, options: .withoutOverwriting)
                // End the owned XCTest process without running Swift cleanup.
                Darwin._exit(86)
            } catch { XCTFail("Could not write the cut fixture: \(error)") }
        }))
        box.value = operation
        let result = await operation.result()
        XCTFail("The process did not reach the requested publication boundary: \(String(describing: result.failure))")
        await h.close()
    }

    func testReopenExternalStageAfterAbruptExit() throws {
        let directory = try cutFixtureDirectory()
        let witness = try JSONDecoder().decode(CutFixture.self,
            from: Data(contentsOf: directory.appendingPathComponent("witness.json")))
        let externalFixture = try XCTUnwrap(ProcessInfo.processInfo.environment["FUSION_TEST_GIT_SECOND_VOLUME"])
        XCTAssertTrue(witness.repository.path.hasPrefix(externalFixture + "/repo-fixture-"))
        XCTAssertEqual(witness.journal.path, try expectedExternalGitJournal().path)
        let budget = ProjectResourceBudget()
        let recovery = NativeGitIndexRecoveryStore(rootURL: witness.journal, budget: budget)
        defer { recovery.closeAfterDrain() }
        let snapshot = try recovery.inspect {}
        let name = Data(witness.operationID.uuidString.lowercased().utf8)
        let entry = try XCTUnwrap(snapshot.entries.first { $0.name == name })
        XCTAssertEqual(entry.state, .unresolved)
        XCTAssertEqual(entry.graph?.state, .preparedUnknown)
        XCTAssertFalse(entry.canRemove)
        let attempt = witness.journal.appendingPathComponent(String(decoding: entry.name, as: UTF8.self))
        XCTAssertEqual(try Data(contentsOf: attempt.appendingPathComponent("original.index")), witness.originalIndex)
        let candidate = try Data(contentsOf: attempt.appendingPathComponent("candidate.index"))
        XCTAssertNotEqual(candidate, witness.originalIndex)
        let actual = try Data(contentsOf: witness.repository.appendingPathComponent(".git/index"))
        XCTAssertEqual(actual, witness.phase == "cut-before" ? witness.originalIndex : candidate)
        XCTAssertEqual(try Data(contentsOf: witness.repository.appendingPathComponent("sample.txt")), Data("new\n".utf8))
    }

    func testAbruptExitAfterExternalDiscardKeepsItsCheckpoint() async throws {
        let directory = try cutFixtureDirectory()
        guard directory.lastPathComponent == "cut-discard" else { throw CocoaError(.fileReadInvalidFileName) }
        let h = try Harness(rootURL: secondVolumeFixtureRoot())
        try await h.initialize(); defer { h.remove() }
        let store = try XCTUnwrap(h.store), selection = try XCTUnwrap(store.selection)
        store.reviewedFileCheckpoints = NativeProjectCheckpointStore(rootURL: directory.appendingPathComponent("checkpoints"))
        let file = h.git.repo.appendingPathComponent("sample.txt")
        try Data("staged before Discard\n".utf8).write(to: file)
        _ = try await h.command(["add", "--", "sample.txt"])
        try Data("working bytes before Discard\n".utf8).write(to: file)
        let index = try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index"))
        let witness = CutDiscardFixture(repository: h.git.repo, profileID: selection.profileID.rawValue, originalIndex: index)
        try JSONEncoder().encode(witness).write(to: directory.appendingPathComponent("discard-witness.json"), options: .withoutOverwriting)
        let preview = try await h.preview(path: "sample.txt", staged: false)
        let operation = try await h.operation(path: "sample.txt", action: .discard, discardPreview: preview,
            hooks: .init(checkpoint: { if $0 == .finalizing { Darwin._exit(86) } }))
        let result = await operation.result()
        XCTFail("The Discard process missed the cut after replacement: \(String(describing: result.failure))")
        await h.close()
    }

    func testReopenExternalDiscardCheckpointAfterAbruptExit() async throws {
        let directory = try cutFixtureDirectory()
        let witness = try JSONDecoder().decode(CutDiscardFixture.self,
            from: Data(contentsOf: directory.appendingPathComponent("discard-witness.json")))
        let externalFixture = try XCTUnwrap(ProcessInfo.processInfo.environment["FUSION_TEST_GIT_SECOND_VOLUME"])
        XCTAssertTrue(witness.repository.path.hasPrefix(externalFixture + "/repo-fixture-"))
        var project = stat()
        XCTAssertEqual(lstat(witness.repository.path, &project), 0)
        let key = NativeProjectCheckpointStore.ProjectKey(profileID: LocalProfileID(witness.profileID),
            rootIdentity: try ProjectDescriptorIdentity(metadata: project).fileIdentity)
        let checkpoints = NativeProjectCheckpointStore(rootURL: directory.appendingPathComponent("checkpoints"))
        let saved = try await checkpoints.list(project: key)
        XCTAssertEqual(saved.count, 1)
        let pending = try await checkpoints.load(id: XCTUnwrap(saved.first?.id), project: key)
        XCTAssertFalse(pending.isVerified)
        XCTAssertEqual(pending.files.first?.before.data, Data("working bytes before Discard\n".utf8))
        XCTAssertEqual(try Data(contentsOf: witness.repository.appendingPathComponent("sample.txt")), Data("staged before Discard\n".utf8))
        XCTAssertEqual(try Data(contentsOf: witness.repository.appendingPathComponent(".git/index")), witness.originalIndex)
    }

    func testCommitOnSeparateVolumeKeepsThePreviousCommitAndSavedFiles() async throws {
        let h = try Harness(rootURL: secondVolumeFixtureRoot(), journalRootURL: disposablePath("git-recovery"))
        try await h.initialize(); defer { h.remove() }
        _ = try await h.command(["config", "user.name", "Fixture"])
        _ = try await h.command(["config", "user.email", "fixture@example.invalid"])
        let file = h.git.repo.appendingPathComponent("sample.txt")
        try Data("previous\n".utf8).write(to: file)
        _ = try await h.command(["add", "--", "sample.txt"])
        _ = try await h.command(["commit", "-m", "Original fixture"])
        let previousHead = try await h.command(["rev-parse", "HEAD"])
        try Data("staged now\n".utf8).write(to: file)
        _ = try await h.command(["add", "--", "sample.txt"])
        try Data("separate saved draft\n".utf8).write(to: file)
        let index = h.git.repo.appendingPathComponent(".git/index")
        let before = try Data(contentsOf: index)
        let session = try XCTUnwrap(h.store?.makeGitSession(paneID: h.pane, gitJournalRoot: h.journal,
            commitIdentityHomeForTesting: h.git.home))
        session.refresh(); await session.waitForRead()
        XCTAssertTrue(session.mutate(selection: session.commitMutationSelection(message: "Commit staged only")))
        await session.waitForMutation(); await session.waitForRead()
        let outcome = try XCTUnwrap(session.mutationOutcome)
        let commit = try XCTUnwrap(outcome.commitHash, outcome.diagnostic ?? String(describing: outcome.failure))
        XCTAssertFalse(outcome.needsInspection)
        let parent = try await h.command(["rev-parse", "HEAD^"])
        let clean = try await h.command(["show", "HEAD:sample.txt"])
        let reflog = try await h.command(["reflog", "--format=%H", "-1"])
        XCTAssertEqual(parent, previousHead)
        XCTAssertEqual(clean, Data("staged now\n".utf8))
        XCTAssertEqual(reflog, Data((commit + "\n").utf8))
        XCTAssertEqual(try Data(contentsOf: index), before)
        XCTAssertEqual(try Data(contentsOf: file), Data("separate saved draft\n".utf8))
        session.retire(); _ = await session.drain()
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testDiscardOnSeparateVolumeSavesAnExactPrivateWorkingCopy() async throws {
        try await exerciseSeparateVolumeDiscard(recoveryBlocked: false)
    }

    func testDiscardCannotOverwriteWhenPrivateRecoveryIsUnavailable() async throws {
        try await exerciseSeparateVolumeDiscard(recoveryBlocked: true)
    }

    func testRefusedDiscardDoesNotLeaveAPendingCheckpoint() async throws {
        for foreignLock in [true, false] {
            let h = try Harness(); try await h.initialize(); defer { h.remove() }
            let store = try XCTUnwrap(h.store), selection = try XCTUnwrap(store.selection)
            let checkpoints = try XCTUnwrap(store.reviewedFileCheckpoints)
            let project = NativeProjectCheckpointStore.ProjectKey(profileID: selection.profileID, rootIdentity: selection.rootIdentity)
            let file = h.git.repo.appendingPathComponent("sample.txt")
            let index = h.git.repo.appendingPathComponent(".git/index")
            let foreign = h.git.repo.appendingPathComponent(".git/index.lock")
            let working = Data("saved working copy\n".utf8), newer = Data("newer working copy\n".utf8)
            let lock = Data("foreign lock".utf8)
            try Data("staged\n".utf8).write(to: file)
            _ = try await h.command(["add", "--", "sample.txt"])
            try working.write(to: file)
            let before = try Data(contentsOf: index)
            let preview = try await h.preview(path: "sample.txt", staged: false)
            let operation = try await h.operation(path: "sample.txt", action: .discard, discardPreview: preview,
                hooks: .init(checkpoint: { phase in
                    do {
                        if foreignLock, phase == .acquiringLock { try lock.write(to: foreign, options: .withoutOverwriting) }
                        if !foreignLock, phase == .publishing { try newer.write(to: file) }
                    } catch { XCTFail("Could not prepare the Discard refusal: \(error)") }
                }))
            let result = await operation.result()
            XCTAssertFalse(result.discarded)
            XCTAssertEqual(result.failure, foreignLock ? .indexLocked : .repositoryChanged)
            XCTAssertEqual(try Data(contentsOf: file), foreignLock ? working : newer)
            XCTAssertEqual(try Data(contentsOf: index), before)
            if foreignLock { XCTAssertEqual(try Data(contentsOf: foreign), lock) }
            let remaining = try await checkpoints.list(project: project)
            XCTAssertTrue(remaining.isEmpty, "A refusal before the file replacement must retire its own checkpoint.")
            await h.close()
        }
    }

    private func exerciseSeparateVolumeDiscard(recoveryBlocked: Bool) async throws {
        let checkpointRoot = try disposablePath("git-discard-recovery")
        let h = try Harness(rootURL: secondVolumeFixtureRoot(), journalRootURL: disposablePath("git-recovery"))
        try await h.initialize(); defer { h.remove() }
        if recoveryBlocked { try Data("unavailable recovery fixture\n".utf8).write(to: checkpointRoot) }
        let store = try XCTUnwrap(h.store)
        let checkpoints = NativeProjectCheckpointStore(rootURL: checkpointRoot)
        store.reviewedFileCheckpoints = checkpoints
        let project = try XCTUnwrap(store.selection)
        let key = NativeProjectCheckpointStore.ProjectKey(profileID: project.profileID, rootIdentity: project.rootIdentity)
        let file = h.git.repo.appendingPathComponent("sample.txt")
        let staged = Data("staged\n".utf8)
        let working = Data("saved working copy\n".utf8)
        try staged.write(to: file)
        _ = try await h.command(["add", "--", "sample.txt"])
        try working.write(to: file)
        let index = h.git.repo.appendingPathComponent(".git/index")
        let oldIndex = try Data(contentsOf: index)
        let session = try XCTUnwrap(store.makeGitSession(paneID: h.pane, gitJournalRoot: h.journal))
        let row = NativeGitChangesPresentation.Row.ID(group: .unstaged, path: Data("sample.txt".utf8))
        session.refresh(); await session.waitForRead()
        XCTAssertTrue(session.selectPreview(rowID: row))
        await session.waitForRead()
        XCTAssertTrue(session.mutate(selection: try XCTUnwrap(session.discardMutationSelection(rowID: row))))
        await session.waitForMutation(); await session.waitForRead()
        let outcome = try XCTUnwrap(session.mutationOutcome)
        XCTAssertEqual(outcome.discarded, !recoveryBlocked)
        XCTAssertEqual(try Data(contentsOf: index), oldIndex)
        XCTAssertEqual(try Data(contentsOf: file), recoveryBlocked ? working : staged)
        if !recoveryBlocked {
            let reopened = NativeProjectCheckpointStore(rootURL: checkpointRoot)
            let summaries = try await reopened.list(project: key)
            let checkpoint = try await reopened.load(id: XCTUnwrap(summaries.first?.id), project: key)
            let saved = try XCTUnwrap(checkpoint.files.first)
            XCTAssertEqual(saved.before.data, working)
            XCTAssertEqual(saved.expectedAfter?.data, staged)
        }
        session.retire(); _ = await session.drain()
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testStageFileWithOrdinary0755GitDirectoryPermissions() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        XCTAssertEqual(chmod(h.git.repo.appendingPathComponent(".git").path, 0o755), 0)
        let bytes = Data("ordinary permissions\n".utf8)
        try bytes.write(to: h.git.repo.appendingPathComponent("ordinary.txt"))
        let operation = try await h.operation(path: "ordinary.txt", action: .stage)
        assertCommitted(await operation.result())
        let staged = try await h.command(["show", ":ordinary.txt"])
        XCTAssertEqual(staged, bytes)
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testStageFileRetryUsesFreshStatusAfterAConfirmedIndexLockRefusal() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        let file = h.git.repo.appendingPathComponent("retry.txt")
        let bytes = Data("saved text\n".utf8)
        try bytes.write(to: file)
        let session = try XCTUnwrap(h.store?.makeGitSession(paneID: h.pane, gitJournalRoot: h.journal))
        session.refresh(); await session.waitForRead()
        let row = NativeGitChangesPresentation.Row.ID(group: .untracked, path: Data("retry.txt".utf8))
        let first = try XCTUnwrap(session.mutationSelection(rowID: row))
        let lock = h.git.repo.appendingPathComponent(".git/index.lock")
        let foreign = Data("another Git process\n".utf8)
        try foreign.write(to: lock)
        XCTAssertTrue(session.mutate(selection: first))
        await session.waitForMutation(); await session.waitForRead()
        XCTAssertEqual(session.mutationOutcome?.failure, .indexLocked)
        XCTAssertEqual(session.mutationOutcome?.index, .notCommitted)
        XCTAssertEqual(try Data(contentsOf: lock), foreign)
        let retry = try XCTUnwrap(session.retryStageSelection())
        XCTAssertEqual(retry.rowID, first.rowID)
        XCTAssertNotEqual(retry.statusOperationID, first.statusOperationID)

        try FileManager.default.removeItem(at: lock)
        XCTAssertTrue(session.mutate(selection: retry))
        await session.waitForMutation(); await session.waitForRead()
        assertCommitted(try XCTUnwrap(session.mutationOutcome))
        XCTAssertNil(session.retryStageSelection())
        let staged = try await h.command(["show", ":retry.txt"])
        XCTAssertEqual(staged, bytes)
        session.retire(); _ = await session.drain()
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    private func expectedExternalGitJournal() throws -> URL {
        let fixture = try secondVolumeFixtureRoot().deletingLastPathComponent()
        guard let mount = ProcessInfo.processInfo.environment["FUSION_TEST_GIT_FIXTURE_MOUNT"],
              mount.hasSuffix("/repository-volume"), fixture.deletingLastPathComponent().path == mount else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let fd = open(fixture.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { Darwin.close(fd) }
        var volume = statfs()
        guard fstatfs(fd, &volume) == 0,
              withUnsafeBytes(of: volume.f_mntonname, { Data($0.prefix { $0 != 0 }) }) == Data(mount.utf8) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return URL(fileURLWithPath: mount, isDirectory: true)
            .appendingPathComponent(".fusion-agent-recovery-store-\(geteuid())", isDirectory: true)
            .appendingPathComponent("git-index", isDirectory: true)
    }

    private func secondVolumeFixtureRoot() throws -> URL {
        guard let raw = ProcessInfo.processInfo.environment["FUSION_TEST_GIT_SECOND_VOLUME"] else {
            throw XCTSkip("Set FUSION_TEST_GIT_SECOND_VOLUME to a disposable directory on a second APFS volume.")
        }
        let root = URL(fileURLWithPath: raw, isDirectory: true)
        var candidate = stat(), temporary = stat()
        guard root.lastPathComponent.hasPrefix("fusion-git-volume-proof-"),
              lstat(root.path, &candidate) == 0, candidate.st_mode & S_IFMT == S_IFDIR,
              candidate.st_mode & 0o777 == 0o700, candidate.st_uid == geteuid(),
              stat("/private/tmp", &temporary) == 0, temporary.st_dev != candidate.st_dev else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { Darwin.close(descriptor) }
        guard try ProjectContentPOSIXFileSystem().isLocalAPFS(descriptor) else {
            throw CocoaError(.featureUnsupported)
        }
        return root.appendingPathComponent("repo-fixture-" + UUID().uuidString, isDirectory: true)
    }

    func testStageAllStagesSavedChangesWithoutCommittingAndKeepsEarlierStages() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        let repo = h.git.repo
        for name in ["gone.txt", "partial.txt", "reverted.txt", "retained.txt"] {
            try Data("baseline\n".utf8).write(to: repo.appendingPathComponent(name))
        }
        _ = try await h.command(["add", "--", "gone.txt", "partial.txt", "reverted.txt", "retained.txt"])
        _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                                 "commit", "-m", "Original fixture"])
        let head = try await h.command(["rev-parse", "HEAD"])
        for name in ["partial.txt", "reverted.txt", "retained.txt"] {
            try Data("earlier stage\n".utf8).write(to: repo.appendingPathComponent(name))
        }
        _ = try await h.command(["add", "--", "partial.txt", "reverted.txt", "retained.txt"])
        try FileManager.default.removeItem(at: repo.appendingPathComponent("gone.txt"))
        try Data("new file\n".utf8).write(to: repo.appendingPathComponent("new.txt"))
        try Data("saved now\n".utf8).write(to: repo.appendingPathComponent("partial.txt"))
        try Data("baseline\n".utf8).write(to: repo.appendingPathComponent("reverted.txt"))

        let session = try XCTUnwrap(h.store?.makeGitSession(paneID: h.pane, gitJournalRoot: h.journal))
        XCTAssertNil(session.lastStatusRefreshAt)
        session.refresh(); await session.waitForRead()
        let before = try XCTUnwrap(session.lastStatusRefreshAt)
        XCTAssertTrue(session.canStageAll())
        XCTAssertTrue(session.stageAll())
        for _ in 0..<40 {
            await session.waitForMutation()
            await session.waitForRead()
            if session.mutationOutcome?.stageAllCompletedCount != nil || session.mutationOutcome?.commitAllStop != nil { break }
            await Task.yield()
        }
        let outcome = try XCTUnwrap(session.mutationOutcome)
        XCTAssertEqual(outcome.stageAllCompletedCount, 4, String(describing: outcome.commitAllStop))
        XCTAssertNil(outcome.commitHash)
        XCTAssertFalse(session.canStageAll())
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(session.lastStatusRefreshAt), before)
        let finalHead = try await h.command(["rev-parse", "HEAD"])
        XCTAssertEqual(finalHead, head)
        let readback = [
            "new.txt": "new file\n", "partial.txt": "saved now\n",
            "reverted.txt": "baseline\n", "retained.txt": "earlier stage\n",
        ]
        for (name, expected) in readback {
            let staged = try await h.command(["show", ":\(name)"])
            XCTAssertEqual(staged, Data(expected.utf8), name)
        }
        let diff = String(decoding: try await h.command(["diff", "--cached", "--name-status"]), as: UTF8.self)
        XCTAssertTrue(diff.contains("D\tgone.txt"), diff)
        XCTAssertFalse(diff.contains("reverted.txt"), diff)
        session.retire(); _ = await session.drain()
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testCommitAllStagesTwoExactPathsThenCommitsTheCompleteSet() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        _ = try await h.command(["config", "user.name", "Fixture"])
        _ = try await h.command(["config", "user.email", "fixture@example.invalid"])
        try Data("first\n".utf8).write(to: h.git.repo.appendingPathComponent("first.txt"))
        try Data("second\n".utf8).write(to: h.git.repo.appendingPathComponent("second.txt"))
        let session = try XCTUnwrap(h.store?.makeGitSession(paneID: h.pane, gitJournalRoot: h.journal,
            commitIdentityHomeForTesting: h.git.home))
        session.refresh(); await session.waitForRead()
        XCTAssertTrue(session.canCommitAll(message: "Both files"))
        XCTAssertTrue(session.commitAll(message: "Both files"))
        for _ in 0..<40 {
            await session.waitForMutation()
            await session.waitForRead()
            if session.mutationOutcome?.commitHash != nil { break }
            await Task.yield()
        }
        XCTAssertNotNil(session.mutationOutcome?.commitHash)
        let first = try await h.command(["show", "HEAD:first.txt"])
        let second = try await h.command(["show", "HEAD:second.txt"])
        XCTAssertEqual(first, Data("first\n".utf8))
        XCTAssertEqual(second, Data("second\n".utf8))
        session.retire(); let drained = await session.drain(); XCTAssertTrue(drained)
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testBatchStageRefusesAnIndexThatChangedAfterItsReceipt() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        try Data("chosen\n".utf8).write(to: h.git.repo.appendingPathComponent("chosen.txt"))
        try Data("other\n".utf8).write(to: h.git.repo.appendingPathComponent("other.txt"))
        _ = try await h.command(["add", "--", "other.txt"])
        let operation = try await h.operation(path: "chosen.txt", action: .stage,
            expectedIndex: .absent)
        let result = await operation.result()
        XCTAssertEqual(result.failure, .repositoryChanged)
        XCTAssertEqual(result.index, .notCommitted)
        let staged = try await h.command(["show", ":other.txt"])
        XCTAssertEqual(staged, Data("other\n".utf8))
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testResolvingOneConflictRequiresSavedMarkerFreeFileAndStagesOnlyThatPath() async throws {
        let root = try disposablePath("FusionConflictFixture")
        let h = try Harness(rootURL: root); try await h.initialize(); defer { h.remove() }
        for name in ["selected.txt", "other.txt"] { try Data("base\n".utf8).write(to: h.git.repo.appendingPathComponent(name)) }
        _ = try await h.command(["add", "--", "selected.txt", "other.txt"])
        _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "-m", "base"])
        _ = try await h.command(["checkout", "-qb", "side"])
        for name in ["selected.txt", "other.txt"] { try Data("side\n".utf8).write(to: h.git.repo.appendingPathComponent(name)) }
        _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "-am", "side"])
        _ = try await h.command(["checkout", "-q", "main"])
        for name in ["selected.txt", "other.txt"] { try Data("main\n".utf8).write(to: h.git.repo.appendingPathComponent(name)) }
        _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "-am", "main"])
        _ = try? await h.command(["merge", "side"])
        let before = try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index"))
        let unresolved = try XCTUnwrap(h.store?.makeGitSession(paneID: h.pane, gitJournalRoot: h.journal))
        unresolved.refresh(); await unresolved.waitForRead()
        let row = NativeGitChangesPresentation.Row.ID(group: .conflicts, path: Data("selected.txt".utf8))
        XCTAssertTrue(unresolved.selectPreview(rowID: row))
        await unresolved.waitForRead()
        XCTAssertNil(unresolved.mutationSelection(rowID: row))
        unresolved.retire(); _ = await unresolved.drain()
        XCTAssertEqual(try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index")), before)
        try Data("resolved\n".utf8).write(to: h.git.repo.appendingPathComponent("selected.txt"))
        let preview = try await h.preview(path: "selected.txt", staged: false)
        let selected = try await h.operation(path: "selected.txt", action: .resolve, resolutionPreview: preview)
        assertCommitted(await selected.result())
        let staged = try await h.command(["show", ":selected.txt"])
        XCTAssertEqual(staged, Data("resolved\n".utf8))
        let status = try GitStatusParser.parse(try await h.command(["status", "--porcelain=v2", "-z", "--branch"]))
        XCTAssertEqual(status.entries.first { $0.path.bytes == Data("other.txt".utf8) }?.kind, .unmerged)
        XCTAssertNotEqual(status.entries.first { $0.path.bytes == Data("selected.txt".utf8) }?.kind, .unmerged)
        XCTAssertNotNil(try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index")).range(of: Data("REUC".utf8)))
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testSelectedHunkStagesOnlyOneOfTwoAndReversesOnlySelectedStagedHunk() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        let original = (1...30).map { "line \($0)\n" }.joined()
        let changed = original.replacingOccurrences(of: "line 2\n", with: "first change\n")
            .replacingOccurrences(of: "line 28\n", with: "last change\n")
        let path = "-selected\tline\n.txt"
        let file = h.git.repo.appendingPathComponent(path)
        try Data(original.utf8).write(to: file)
        _ = try await h.command(["add", "--", path])
        _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "-m", "baseline"])
        try Data(changed.utf8).write(to: file)
        let preview = try await h.preview(path: path, staged: false)
        let selected = try NativeGitHunkSelection(preview: preview, ordinal: 1)
        let stage = try await h.operation(path: path, action: .stage, hunk: selected)
        assertCommitted(await stage.result())
        let staged = try await h.command(["show", ":" + path])
        XCTAssertEqual(staged, Data(original.replacingOccurrences(of: "line 28\n", with: "last change\n").utf8))
        _ = try await h.command(["add", "--", path])
        let stagedPreview = try await h.preview(path: path, staged: true)
        let reverse = try await h.operation(path: path, action: .unstage,
            hunk: NativeGitHunkSelection(preview: stagedPreview, ordinal: 0))
        assertCommitted(await reverse.result())
        let remaining = try await h.command(["show", ":" + path])
        XCTAssertEqual(remaining, staged)
        XCTAssertEqual(try Data(contentsOf: file), Data(changed.utf8))
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testHunkRejectsSameStatusChangedWorkingBytesBeforeMutation() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        let file = h.git.repo.appendingPathComponent("selected.txt")
        try Data("old\n".utf8).write(to: file)
        _ = try await h.command(["add", "--", "selected.txt"])
        _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "-m", "baseline"])
        try Data("preview\n".utf8).write(to: file)
        let preview = try await h.preview(path: "selected.txt", staged: false)
        let selected = try NativeGitHunkSelection(preview: preview, ordinal: 0)
        let before = try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index"))
        try Data("changed after preview\n".utf8).write(to: file)
        let stage = try await h.operation(path: "selected.txt", action: .stage, hunk: selected)
        let result = await stage.result()
        XCTAssertEqual(result.index, .notCommitted)
        XCTAssertEqual(result.failure, .repositoryChanged)
        XCTAssertEqual(try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index")), before)
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

#if !FUSION_HUNK_BASELINE
    func testHunkRejectsChangeDuringFinalValidationAndUnrelatedIndexChange() async throws {
        for changeIndex in [false, true] {
            let h = try Harness(); try await h.initialize(); defer { h.remove() }
            let file = h.git.repo.appendingPathComponent("selected.txt")
            try Data("old\n".utf8).write(to: file)
            _ = try await h.command(["add", "--", "selected.txt"])
            _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "-m", "baseline"])
            try Data("preview\n".utf8).write(to: file)
            let preview = try await h.preview(path: "selected.txt", staged: false)
            let selected = try NativeGitHunkSelection(preview: preview, ordinal: 0)
            if changeIndex {
                try Data("other\n".utf8).write(to: h.git.repo.appendingPathComponent("other.txt"))
                _ = try await h.command(["add", "--", "other.txt"])
            }
            let before = try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index"))
            let stage = try await h.operation(path: "selected.txt", action: .stage, hunk: selected,
                hooks: .init(checkpoint: { phase in
                    if !changeIndex && phase == .finalValidation {
                        try? Data("changed at final boundary\n".utf8).write(to: file)
                    }
                }))
            let result = await stage.result()
            XCTAssertEqual(result.index, .notCommitted)
            XCTAssertEqual(result.failure, .repositoryChanged)
            XCTAssertEqual(try Data(contentsOf: h.git.repo.appendingPathComponent(".git/index")), before)
            await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }
#endif

    func testRecoveryReviewRemainsInspectableButCannotStageAndRefreshInvalidatesSelection() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        let path = try await makeAgentRecovery(in: h.git.repo)
        let before = try Data(contentsOf: h.git.repo.appendingPathComponent(path))
        try Data("user-owned\n".utf8).write(to: h.git.repo.appendingPathComponent(".fusion-agent-recovery-not-a-journal"))
        let session = try XCTUnwrap(h.store?.makeGitSession(paneID: h.pane, gitJournalRoot: h.journal))
        session.refresh(); await session.waitForRead()
        let recoveryPath = Data(path.utf8)
        XCTAssertFalse(try XCTUnwrap(session.receipt).status.entries.contains { $0.path.bytes == recoveryPath },
                       "Fusion recovery directories are ignored by default")
        // Git Changes must still protect recognized metadata if an explicit project rule surfaces it.
        let directory = try XCTUnwrap(path.split(separator: "/").first)
        try Data("!/\(directory)/\n".utf8).write(to: h.git.repo.appendingPathComponent(".gitignore"),
                                                  options: .withoutOverwriting)
        session.refresh(); await session.waitForRead()
        XCTAssertTrue(try XCTUnwrap(session.receipt).recognizedRecoveryPaths.contains(recoveryPath))
        let metadataRow = NativeGitChangesPresentation.Row.ID(group: .recoveryMetadata, path: recoveryPath)
        XCTAssertNil(session.mutationSelection(rowID: metadataRow))
        XCTAssertTrue(session.selectPreview(rowID: metadataRow))
        await session.waitForRead()
        XCTAssertEqual(session.previewPhase, .ready)
        let userRow = NativeGitChangesPresentation.Row.ID(group: .untracked,
            path: Data(".fusion-agent-recovery-not-a-journal".utf8))
        let oldSelection = try XCTUnwrap(session.mutationSelection(rowID: userRow))
        session.refresh(); await session.waitForRead()
        XCTAssertNil(session.previewSelection)
        XCTAssertFalse(session.mutate(selection: oldSelection))
        let operation = try await h.operation(path: path, action: .stage)
        let refused = await operation.result()
        XCTAssertEqual(refused.index, .notCommitted)
        XCTAssertEqual(refused.failure, .recoveryMetadataProtected)
        XCTAssertNil(refused.blob)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.repo.appendingPathComponent(".git/index").path))
        let ordinary = try await h.operation(path: ".fusion-agent-recovery-not-a-journal", action: .stage)
        assertCommitted(await ordinary.result())
        XCTAssertEqual(try Data(contentsOf: h.git.repo.appendingPathComponent(path)), before)
        session.retire(); let drained = await session.drain(); XCTAssertTrue(drained)
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testAlreadyTrackedRecoveryFileRemainsExplicitlyActionable() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        let path = try await makeAgentRecovery(in: h.git.repo)
        // Seed a pre-existing tracked entry despite the automatic ignore rule.
        _ = try await h.command(["add", "-f", "--", path])
        let session = try XCTUnwrap(h.store?.makeGitSession(paneID: h.pane, gitJournalRoot: h.journal))
        session.refresh(); await session.waitForRead()
        XCTAssertFalse(try XCTUnwrap(session.receipt).recognizedRecoveryPaths.contains(Data(path.utf8)))
        let row = NativeGitChangesPresentation.Row.ID(group: .staged, path: Data(path.utf8))
        XCTAssertNotNil(session.mutationSelection(rowID: row))
        let before = try Data(contentsOf: h.git.repo.appendingPathComponent(path))
        let operation = try await h.operation(path: path, action: .unstage)
        assertCommitted(await operation.result())
        XCTAssertEqual(try Data(contentsOf: h.git.repo.appendingPathComponent(path)), before)
        session.retire(); let drained = await session.drain(); XCTAssertTrue(drained)
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    private func makeAgentRecovery(in root: URL) async throws -> String {
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "createFile", arguments: .init(path: "agent-created.txt", text: "new\n"))
        let review = try await host.prepareMutation(call)
        let result = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertTrue(result.success, result.output)
        await host.revoke()
        let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        return try XCTUnwrap(receipt["recoveryPath"] as? String) + "/intent.json"
    }

    func testProductionWindowSessionStagesAndUnstagesAndInvalidatesAnotherPane() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        let store = try XCTUnwrap(h.store), otherPane = UUID()
        await store.syncPanes([h.pane, otherPane])
        let file = h.git.repo.appendingPathComponent("session.txt"), saved = Data("saved from session\n".utf8)
        try saved.write(to: file)
        let session = try XCTUnwrap(store.makeGitSession(paneID: h.pane, gitJournalRoot: h.journal))
        let observer = try XCTUnwrap(store.makeGitSession(paneID: otherPane, gitJournalRoot: h.journal))
        session.refresh(); await session.waitForRead()
        observer.refresh(); await observer.waitForRead()
        _ = try XCTUnwrap(session.receipt, "Source session status: \(session.phase), failure: \(String(describing: session.failure))")
        let oldObserver = try XCTUnwrap(observer.receipt).operationID
        let untracked = NativeGitChangesPresentation.Row.ID(group: .untracked, path: Data("session.txt".utf8))
        XCTAssertTrue(session.canMutate(selection: session.mutationSelection(rowID: untracked)))
        XCTAssertTrue(session.mutate(selection: session.mutationSelection(rowID: untracked)))
        XCTAssertFalse(session.mutate(selection: session.mutationSelection(rowID: untracked)))
        await session.waitForMutation(); await session.waitForRead(); await observer.waitForRead()
        assertCommitted(try XCTUnwrap(session.mutationOutcome))
        let staged = try await h.command(["show", ":session.txt"])
        XCTAssertEqual(staged, saved)
        XCTAssertNil(observer.receipt)
        XCTAssertTrue(observer.isSettled, "Peer invalidation must not bypass window read admission")
        observer.refresh(); await observer.waitForRead()
        XCTAssertNotEqual(observer.receipt?.operationID, oldObserver)
        XCTAssertFalse(observer.canMutate(selection: observer.mutationSelection(rowID: untracked)))
        let stagedRow = NativeGitChangesPresentation.Row.ID(group: .staged, path: Data("session.txt".utf8))
        XCTAssertTrue(session.canMutate(selection: session.mutationSelection(rowID: stagedRow)))
        XCTAssertTrue(session.mutate(selection: session.mutationSelection(rowID: stagedRow)))
        await session.waitForMutation(); await session.waitForRead(); await observer.waitForRead()
        assertCommitted(try XCTUnwrap(session.mutationOutcome))
        let entries = try await h.command(["ls-files", "-z"])
        XCTAssertTrue(entries.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), saved)
        XCTAssertTrue(session.isSettled); XCTAssertTrue(observer.isSettled)
        session.retire(); observer.retire()
        let firstDrained = await session.drain(), secondDrained = await observer.drain()
        XCTAssertTrue(firstDrained); XCTAssertTrue(secondDrained)
        await h.close()
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testProductionServiceStagesSavedBinaryExecutableAndUnstagesUnbornWithoutChangingWorktree() async throws {
        let h = try Harness(); try await h.initialize()
        defer { h.remove() }
        let name = "-binary,tab\tline\n.bin", bytes = Data([0, 1, 255, 10])
        let file = h.git.repo.appendingPathComponent(name)
        try bytes.write(to: file); XCTAssertEqual(chmod(file.path, 0o755), 0)
        let stage = try await h.operation(path: name, action: .stage)
        let result = await stage.result()
        assertCommitted(result)
        XCTAssertFalse(result.needsInspection)
        let entries = try await h.command(["ls-files", "--stage", "-z"])
        XCTAssertTrue(entries.starts(with: Data("100755 ".utf8)))
        let actualOutput1 = try await h.command(["show", ":" + name])
        XCTAssertEqual(actualOutput1, bytes)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        let unstage = try await h.operation(path: name, action: .unstage)
        let removed = await unstage.result(); assertCommitted(removed)
        let actualOutput2 = try await h.command(["ls-files", "-z"])
        XCTAssertTrue(actualOutput2.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertTrue(stage.isSettled); XCTAssertTrue(unstage.isSettled)
        XCTAssertTrue(h.registry.reservations.isEmpty)
        await h.close()
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testExistingHeadPartialStagingPreservesOtherEntryAndUnstageRestoresCapturedHead() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        try Data("head\n".utf8).write(to: h.git.repo.appendingPathComponent("selected.txt"))
        try Data("other\n".utf8).write(to: h.git.repo.appendingPathComponent("other.txt"))
        _ = try await h.command(["add", "--", "selected.txt", "other.txt"])
        _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "-m", "baseline"])
        let before = try await h.command(["ls-files", "--stage", "--", "other.txt"])
        let saved = Data("saved second\n".utf8)
        try saved.write(to: h.git.repo.appendingPathComponent("selected.txt"))
        let stage = try await h.operation(path: "selected.txt", action: .stage)
        assertCommitted(await stage.result())
        let actualOutput3 = try await h.command(["show", ":selected.txt"])
        XCTAssertEqual(actualOutput3, saved)
        let actualOutput4 = try await h.command(["ls-files", "--stage", "--", "other.txt"])
        XCTAssertEqual(actualOutput4, before)
        let unstage = try await h.operation(path: "selected.txt", action: .unstage)
        assertCommitted(await unstage.result())
        let actualOutput5 = try await h.command(["show", ":selected.txt"])
        XCTAssertEqual(actualOutput5, Data("head\n".utf8))
        XCTAssertEqual(try Data(contentsOf: h.git.repo.appendingPathComponent("selected.txt")), saved)
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testEmptyFileModeOnlyReuseDeletionAndRestoration() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        let file = h.git.repo.appendingPathComponent("empty.txt")
        try Data().write(to: file)
        let initial = try await h.operation(path: "empty.txt", action: .stage)
        assertCommitted(await initial.result())
        let emptyBlob = try await h.command(["show", ":empty.txt"]); XCTAssertTrue(emptyBlob.isEmpty)
        _ = try await h.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "-m", "empty baseline"])
        XCTAssertEqual(chmod(file.path, 0o755), 0)
        let mode = try await h.operation(path: "empty.txt", action: .stage)
        let changed = await mode.result(); assertCommitted(changed)
        XCTAssertEqual(changed.blob?.disposition, .reusedExisting)
        let staged = try await h.command(["ls-files", "--stage", "--", "empty.txt"])
        XCTAssertTrue(staged.starts(with: Data("100755 ".utf8)))
        try FileManager.default.removeItem(at: file)
        let deletion = try await h.operation(path: "empty.txt", action: .stage)
        assertCommitted(await deletion.result())
        let absent = try await h.command(["ls-files", "-z"]); XCTAssertTrue(absent.isEmpty)
        let restore = try await h.operation(path: "empty.txt", action: .unstage)
        assertCommitted(await restore.result())
        let restored = try await h.command(["show", ":empty.txt"]); XCTAssertTrue(restored.isEmpty)
        let restoredEntry = try await h.command(["ls-files", "--stage", "--", "empty.txt"])
        XCTAssertTrue(restoredEntry.starts(with: Data("100644 ".utf8)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "Unstage never recreates the working file")
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testCancellationBeforeStartBeforePublicationAndAfterPublicationPreservesTruthfulDisposition() async throws {
        for phase: Operation.Phase in [.notStarted, .preparingLock, .publishing, .finalizing] {
            let h = try Harness(); try await h.initialize(); defer { h.remove() }
            try Data("saved\n".utf8).write(to: h.git.repo.appendingPathComponent("saved.txt"))
            let box = OperationBox()
            let operation = try await h.operation(path: "saved.txt", action: .stage, hooks: .init(checkpoint: {
                if $0 == phase { box.cancel() }
            }))
            box.value = operation
            if phase == .notStarted { operation.cancel() }
            async let first = operation.result()
            async let second = operation.result()
            let values = await [first, second]
            XCTAssertEqual(values[0].index, values[1].index)
            if phase == .finalizing {
                assertCommitted(values[0]); XCTAssertNil(values[0].failure)
                let actualOutput6 = try await h.command(["show", ":saved.txt"])
                XCTAssertEqual(actualOutput6, Data("saved\n".utf8))
            } else {
                XCTAssertEqual(values[0].index, .notCommitted); XCTAssertEqual(values[0].failure, .cancelled)
                XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.repo.appendingPathComponent(".git/index").path))
            }
            XCTAssertTrue(operation.isSettled)
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.repo.appendingPathComponent(".git/index.lock").path))
            if phase == .preparingLock || phase == .publishing { XCTAssertNotNil(values[0].blob) }
            box.value = nil
            await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testForeignIndexLockRemainsAndNoIndexIsPublished() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        try Data("saved\n".utf8).write(to: h.git.repo.appendingPathComponent("saved.txt"))
        let foreign = h.git.repo.appendingPathComponent(".git/index.lock")
        let operation = try await h.operation(path: "saved.txt", action: .stage)
        try Data("foreign lock".utf8).write(to: foreign)
        let result = await operation.result()
        XCTAssertEqual(result.index, .notCommitted); XCTAssertEqual(result.failure, .indexLocked)
        XCTAssertEqual(try Data(contentsOf: foreign), Data("foreign lock".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.repo.appendingPathComponent(".git/index").path))
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testSavedFileOrExternalIndexChangeBeforePublicationIsPreserved() async throws {
        for replaceIndex in [false, true] {
            let h = try Harness(); try await h.initialize(); defer { h.remove() }
            let file = h.git.repo.appendingPathComponent("saved.txt"), index = h.git.repo.appendingPathComponent(".git/index")
            try Data("first\n".utf8).write(to: file)
            _ = try await h.command(["add", "--", "saved.txt"])
            let externalIndex = try Data(contentsOf: index)
            try Data("second\n".utf8).write(to: file)
            let originalIndex = try Data(contentsOf: index)
            let operation = try await h.operation(path: "saved.txt", action: .stage, hooks: .init(checkpoint: {
                if $0 == .finalValidation {
                    if replaceIndex { try! externalIndex.write(to: index, options: .atomic) }
                    else { try! Data("third\n".utf8).write(to: file) }
                }
            }))
            let result = await operation.result()
            XCTAssertEqual(result.index, .notCommitted); XCTAssertEqual(result.failure, .repositoryChanged)
            XCTAssertEqual(try Data(contentsOf: index), originalIndex)
            XCTAssertEqual(try Data(contentsOf: file), Data((replaceIndex ? "second\n" : "third\n").utf8))
            await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testAttributesRefuseBeforeJournalOrRepositoryWrites() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        try Data("raw\n".utf8).write(to: h.git.repo.appendingPathComponent("saved.txt"))
        try Data("*.txt text\n".utf8).write(to: h.git.repo.appendingPathComponent(".gitattributes"))
        let operation = try await h.operation(path: "saved.txt", action: .stage)
        let result = await operation.result()
        XCTAssertEqual(result.index, .notCommitted); XCTAssertEqual(result.failure, .unsupportedRepository)
        XCTAssertNil(result.blob)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.journal.path))
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testRemovedOrReplacedBlobAfterInstallationRefusesIndexPublication() async throws {
        for replace in [false, true] {
            let h = try Harness(); try await h.initialize(); defer { h.remove() }
            let bytes = Data("saved blob\n".utf8)
            try bytes.write(to: h.git.repo.appendingPathComponent("saved.txt"))
            let oid = Data(Insecure.SHA1.hash(data: Data("blob \(bytes.count)\0".utf8) + bytes))
            let hex = oid.map { String(format: "%02x", $0) }.joined()
            let object = h.git.repo.appendingPathComponent(".git/objects/" + hex.prefix(2) + "/" + hex.dropFirst(2))
            let operation = try await h.operation(path: "saved.txt", action: .stage, hooks: .init(checkpoint: {
                if $0 == .preparingLock {
                    if replace { try! Data("foreign corrupt object".utf8).write(to: object, options: .atomic) }
                    else { try! FileManager.default.removeItem(at: object) }
                }
            }))
            let result = await operation.result()
            XCTAssertEqual(result.index, .notCommitted); XCTAssertNotNil(result.failure)
            XCTAssertNotNil(result.blob, "Observed additive receipt survives later failure")
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.repo.appendingPathComponent(".git/index").path))
            if replace { XCTAssertEqual(try Data(contentsOf: object), Data("foreign corrupt object".utf8)) }
            await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
        }
    }

    func testRevokedActionStopsNativeWorkBeforeBlobInstallationWithoutCancelCallback() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        try Data("saved\n".utf8).write(to: h.git.repo.appendingPathComponent("saved.txt"))
        let leaf = LeafBox()
        let operation = try await h.operation(path: "saved.txt", action: .stage, hooks: .init(checkpoint: {
            if $0 == .installingBlob { leaf.invalidate() }
        }))
        leaf.value = h.lastActionLiveness
        let result = await operation.result()
        XCTAssertEqual(result.index, .notCommitted); XCTAssertEqual(result.failure, .accessRevoked)
        XCTAssertNil(result.blob)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.git.repo.appendingPathComponent(".git/index").path))
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    func testHeldEOFKeepsServiceAndRegistryOwnedUntilActualDrain() async throws {
        let h = try Harness(); try await h.initialize(); defer { h.remove() }
        try Data("saved\n".utf8).write(to: h.git.repo.appendingPathComponent("saved.txt"))
        let writer = HeldWriter(); defer { writer.close() }
        let operation = try await h.operation(path: "saved.txt", action: .stage,
            deadline: .now.advanced(by: .seconds(2)), hooks: .init(process: .init(observeWriterBeforeSpawn: {
                if $0 == .stdout { writer.adopt(dup($1)) }
            })))
        let first = await operation.result()
        XCTAssertEqual(first.index, .notCommitted); XCTAssertFalse(first.isSettled)
        XCTAssertEqual(h.registry.reservations.count, 1)
        let held = await operation.drain(); XCTAssertFalse(held)
        writer.close()
        let end = ContinuousClock.now.advanced(by: .seconds(3))
        while !operation.isSettled && ContinuousClock.now < end {
            _ = await operation.drain()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(operation.isSettled); XCTAssertTrue(h.registry.reservations.isEmpty)
        let same = await operation.result()
        XCTAssertEqual(same.index, first.index); XCTAssertEqual(same.isSettled, first.isSettled, "Shared original result is immutable")
        XCTAssertEqual(operation.latestOutcome?.isSettled, true)
        XCTAssertEqual(operation.latestOutcome?.index, first.index)
        await h.close(); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

#if !FUSION_HUNK_BASELINE
    func testDiscardNamesExactlyOneFileAndRefusesAStalePreviewBeforeRestoringIndexBytes() async throws {
        let harness = try Harness()
        defer { harness.remove() }
        try await harness.initialize()
        let leaf = harness.git.repo.appendingPathComponent("reviewed-discard.txt")
        try Data("committed\n".utf8).write(to: leaf)
        _ = try await harness.command(["add", "--", "reviewed-discard.txt"])
        _ = try await harness.command(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                                       "commit", "-m", "Initial fixture"])
        let head = try await harness.command(["rev-parse", "HEAD"])
        try Data("staged\n".utf8).write(to: leaf)
        _ = try await harness.command(["add", "--", "reviewed-discard.txt"])
        let index = try Data(contentsOf: harness.git.repo.appendingPathComponent(".git/index"))
        try Data("unstaged\n".utf8).write(to: leaf)
        let session = try XCTUnwrap(harness.store?.makeGitSession(paneID: harness.pane, gitJournalRoot: harness.journal))
        session.refresh()
        await session.waitForRead()
        let row = NativeGitChangesPresentation.Row.ID(group: .unstaged, path: Data("reviewed-discard.txt".utf8))
        XCTAssertNil(session.discardMutationSelection(rowID: row), "No action before selecting and reading the file")
        XCTAssertTrue(session.selectPreview(rowID: row))
        await session.waitForRead()
        let action = try XCTUnwrap(session.discardMutationSelection(rowID: row))
        let confirmation = NativeGitDiscardConfirmation(selection: action, displayPath: "reviewed-discard.txt")
        XCTAssertTrue(confirmation.message.contains("“reviewed-discard.txt”"))
        XCTAssertTrue(confirmation.message.contains("Staged and committed work will stay unchanged"))
        XCTAssertEqual(try Data(contentsOf: leaf), Data("unstaged\n".utf8))

        try Data("newer unstaged\n".utf8).write(to: leaf)
        XCTAssertTrue(session.mutate(selection: confirmation.selection))
        await session.waitForMutation()
        XCTAssertEqual(session.mutationOutcome?.failure, .repositoryChanged)
        XCTAssertEqual(try Data(contentsOf: leaf), Data("newer unstaged\n".utf8))
        await session.waitForRead()
        XCTAssertTrue(session.selectPreview(rowID: row))
        await session.waitForRead()
        XCTAssertTrue(session.mutate(selection: try XCTUnwrap(session.discardMutationSelection(rowID: row))))
        await session.waitForMutation()
        XCTAssertEqual(session.mutationOutcome?.discarded, true)
        XCTAssertEqual(try Data(contentsOf: leaf), Data("staged\n".utf8))
        XCTAssertEqual(try Data(contentsOf: harness.git.repo.appendingPathComponent(".git/index")), index)
        let finalHead = try await harness.command(["rev-parse", "HEAD"])
        XCTAssertEqual(finalHead, head)
        session.retire()
        _ = await session.drain()
        await harness.close()
    }
#endif

    private final class LeafBox: @unchecked Sendable {
        private let lock = NSLock(); private var held: ProjectRepositoryIndexLiveness?
        var value: ProjectRepositoryIndexLiveness? { get { lock.withLock { held } } set { lock.withLock { held = newValue } } }
        func invalidate() { value?.invalidateAndWait() }
    }
    private final class HeldWriter: @unchecked Sendable {
        private let lock = NSLock(); private var fd: Int32 = -1
        func adopt(_ value: Int32) { lock.withLock { precondition(fd == -1); fd = value } }
        func close() { lock.withLock { if fd >= 0 { Darwin.close(fd); fd = -1 } } }
    }

    private func assertCommitted(_ value: Operation.Outcome, file: StaticString = #filePath, line: UInt = #line) {
        guard case .committed = value.index else { return XCTFail("Expected committed, got \(value.index), \(String(describing: value.failure))", file: file, line: line) }
        XCTAssertNil(value.failure, file: file, line: line); XCTAssertTrue(value.isSettled, file: file, line: line)
    }
    private final class OperationBox: @unchecked Sendable {
        private let lock = NSLock(); private var held: Operation?
        var value: Operation? { get { lock.withLock { held } } set { lock.withLock { held = newValue } } }
        func cancel() { value?.cancel() }
    }
    private final class Bookmarks: SecurityScopedBookmarking, @unchecked Sendable {
        func start(_ url: URL) -> Bool { true }
        func stop(_ url: URL) {}
        func createReadWrite(_ url: URL) throws -> Data { try createReadOnly(url) }
        func createReadOnly(_ url: URL) -> Data { Data([1]) }
        func resolve(_ data: Data) throws -> ProjectBookmarkResolution { throw ProjectError.rootContinuityUnproven }
    }
    private struct Scoping: ProjectRepositoryIndexSecurityScoping {
        func start(_ url: URL, permit: ProjectRepositoryIndexAccessPermit) -> Bool { true }
        func stop(_ url: URL) {}
    }
    @MainActor private final class Harness {
        let git: GitSandboxFixture
        let budget = ProjectResourceBudget(), registry = NativeGitRepositoryWriterRegistry()
        let service: ProjectAccessService
        let journal: URL
        var store: ProjectWindowStore?
        let pane = UUID()
        var tool: NativeGitToolLocator.Tool?
        var operations: [Operation] = []
        var lastActionLiveness: ProjectRepositoryIndexLiveness?
        init(rootURL: URL? = nil, journalRootURL: URL? = nil) throws {
            git = try GitSandboxFixture(rootURL: rootURL)
            journal = journalRootURL ?? git.repo.deletingLastPathComponent().appendingPathComponent("journal-" + UUID().uuidString)
            service = ProjectAccessService(storage: ProjectGrantStorage(rootURL: git.repo.deletingLastPathComponent().appendingPathComponent("metadata-" + UUID().uuidString), budget: budget),
                bookmarks: Bookmarks(), budget: budget, indexSecurityScoping: Scoping(), profileID: LocalProfileID())
        }
        func initialize() async throws {
            tool = try await git.locate()
            _ = try await command(["init", "--initial-branch=main"])
            let store = ProjectWindowStore(access: service, reader: LocalDirectoryReader(budget: budget), budget: budget)
            self.store = store
            store.reviewedFileCheckpoints = NativeProjectCheckpointStore(
                rootURL: git.root.appendingPathComponent("fixture-checkpoints", isDirectory: true))
            await store.syncPanes([pane])
            let request = try XCTUnwrap(store.chooseFolder())
            store.pickerCompleted(.success([git.repo]), request: request)
            store.rememberAccess = false; store.confirmConsent()
            await store.waitForOpening()
            XCTAssertNotNil(store.selection)
        }
        func command(_ arguments: [String]) async throws -> Data {
            let capture = try await git.run(try XCTUnwrap(tool).executable, ["-C", git.repo.path] + arguments)
            guard git.isComplete(capture) else { throw CocoaError(.fileReadUnknown) }
            return capture.stdout
        }
        func preview(path: String, staged: Bool) async throws -> NativeGitReadOperation.PreviewReceipt {
            let session = try XCTUnwrap(store?.makeGitSession(paneID: pane, gitJournalRoot: journal))
            session.refresh(); await session.waitForRead()
            let entry = try XCTUnwrap(session.receipt?.status.entries.first { $0.path.bytes == Data(path.utf8) })
            XCTAssertTrue(session.selectPreview(rowID: .init(group: entry.kind == .unmerged ? .conflicts : staged ? .staged : .unstaged,
                                                              path: Data(path.utf8))))
            await session.waitForRead()
            let receipt = try XCTUnwrap(session.preview)
            session.retire(); _ = await session.drain()
            return receipt
        }
        func operation(path: String, action: NativeGitIndexMutationIntent.Action,
                       hunk: NativeGitHunkSelection? = nil,
                       resolutionPreview: NativeGitReadOperation.PreviewReceipt? = nil,
                       discardPreview: NativeGitReadOperation.PreviewReceipt? = nil,
                       expectedIndex: NativeGitExpectedIndex? = nil,
                       deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(15)),
                       hooks: Operation.TestHooks = .init()) async throws -> Operation {
            let status = try GitStatusParser.parse(try await command(["status", "--porcelain=v2", "-z", "--branch", "--ahead-behind", "--untracked-files=all", "--no-renames"]))
            let entry = try XCTUnwrap(status.entries.first { $0.path.bytes == Data(path.utf8) })
            let store = try XCTUnwrap(store), selection = try XCTUnwrap(store.selection)
            let scope: NativeGitPreviewScope = action == .unstage ? .staged : entry.kind == .untracked ? .untracked : .workingTree
            let anchor = hunk?.preview.anchor ?? resolutionPreview?.anchor ?? discardPreview?.anchor ?? NativeGitPreviewSelection(statusOperationID: UUID(), statusGeneration: UUID(), sessionID: UUID(), paneID: pane,
                project: selection, entry: entry, head: status.head, branch: status.branch, scope: scope)
            let intent = try NativeGitIndexMutationIntent(action: action, rawPath: entry.path.bytes,
                statusOperationID: anchor.statusOperationID, statusGeneration: anchor.statusGeneration, sessionID: anchor.sessionID,
                discardPreview: discardPreview, resolutionPreview: resolutionPreview, expectedIndex: expectedIndex)
            let actionScope = try XCTUnwrap(ProjectRepositoryIndexActionScope.request(in: store, paneID: pane, intent: intent) { true })
            let authorization = try actionScope.authorizeOperation()
            lastActionLiveness = authorization.actionLiveness
#if FUSION_HUNK_BASELINE
            let operation = Operation(authorization: authorization, actionScope: actionScope, anchor: anchor,
                service: service, journalRoot: journal, registry: registry, deadline: deadline, budget: budget, hooksForTesting: hooks)
#else
            let operation = Operation(authorization: authorization, actionScope: actionScope, anchor: anchor,
                service: service, journalRoot: journal, discardCheckpoints: store.reviewedFileCheckpoints,
                registry: registry, deadline: deadline, budget: budget, hooksForTesting: hooks, hunk: hunk)
#endif
            operations.append(operation); return operation
        }
        func close() async { await store?.close() }
        func remove() { if operations.allSatisfy(\.isSettled) { git.removeIfSettled() } }
    }
}
