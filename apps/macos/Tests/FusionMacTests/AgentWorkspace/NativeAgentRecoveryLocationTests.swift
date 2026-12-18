import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeAgentRecoveryLocationTests: XCTestCase {
    private var fixture: URL!
    private var project: URL!
    private var support: URL!

    override func setUpWithError() throws {
        fixture = URL(fileURLWithPath: "/private/tmp/FusionAgentRecoveryLocation-" + UUID().uuidString.lowercased())
        project = fixture.appendingPathComponent("project", isDirectory: true)
        support = fixture.appendingPathComponent("support", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        try FileManager.default.trashItem(at: fixture, resultingItemURL: nil)
    }
    private func host(checkpoint: @escaping @Sendable (NativeAgentMutationBoundary) throws -> Void = { _ in }) throws -> NativeAgentWorkspaceHost {
        try .init(rootURL: project, allowsEditing: true, recoveryLocation: .custom(support),
            protectedPaths: .init(protectedRoots: [support], recoveryRoots: [support]), mutationCheckpoint: checkpoint)
    }
    private func write(_ host: NativeAgentWorkspaceHost, path: String = "source.txt", text: String = "after", old: String? = nil) async throws -> NativeWorkspaceToolResult {
        let review = try await host.prepareMutation(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: old == nil ? "createFile" : "replaceFile", arguments: .init(path: path, text: text,
                expectedHash: old.map { SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined() })))
        return await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
    }
    private func receipt(_ result: NativeWorkspaceToolResult) throws -> [String: Any] {
        XCTAssertTrue(result.success, result.output)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
    }
    private func journal(_ result: NativeWorkspaceToolResult) throws -> URL {
        let fields = try receipt(result)
        XCTAssertNil(fields["recoveryDirectory"])
        XCTAssertFalse(result.output.contains(support.path))
        let logical = try XCTUnwrap(fields["recoveryPath"] as? String)
        let store = try recoveryStore()
        let result = store.appendingPathComponent(logical)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.path))
        return result

    }
    private func recoveryStore() throws -> URL {
        let root = try AgentWorkspaceRoot(url: project, recoveryLocation: .custom(support))
        let grant = UUID().uuidString.lowercased()
        let session = try root.beginRecovery(authorization: .init(grantID: grant), grantID: grant)
        return session.root.url
    }

    private func assertNoProjectRecovery(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: project.path).contains {
            $0.hasPrefix(".fusion-agent-recovery-")
        }, file: file, line: line)
    }

    func testCreateAndReplaceRetainJournalOutsideProjectAcrossHostLifetimes() async throws {
        let first = try await write(host())
        let firstJournal = try journal(first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstJournal.appendingPathComponent("verified.json").path))
        let second = try await write(host(), text: "latest", old: "after")
        let secondJournal = try journal(second)
        XCTAssertEqual(try String(contentsOf: secondJournal.appendingPathComponent("original"), encoding: .utf8), "after")
        XCTAssertEqual(try String(contentsOf: secondJournal.appendingPathComponent("proposed"), encoding: .utf8), "after")
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("source.txt"), encoding: .utf8), "latest")
        XCTAssertEqual(firstJournal.deletingLastPathComponent(), secondJournal.deletingLastPathComponent())
        try assertNoProjectRecovery()
    }

    func testDirectoryAndMoveUseSupportJournalsAndPreserveMovedInode() async throws {
        let writer = try host()
        let created = try await write(writer)
        _ = try journal(created)
        var before = stat(), after = stat()
        XCTAssertEqual(lstat(project.appendingPathComponent("source.txt").path, &before), 0)
        for (tool, path, destination) in [("createDirectory", "folder", Optional<String>.none), ("movePath", "source.txt", "folder/moved.txt")] {
            let review = try await writer.prepareMutation(.init(callID: UUID().uuidString.lowercased(), grantID: writer.grantID,
                toolName: tool, arguments: .init(path: path, destination: destination)))
            let result = await writer.commitMutation(reviewID: review.id, authorization: try .init(grantID: writer.grantID))
            _ = try journal(result)
        }
        XCTAssertEqual(lstat(project.appendingPathComponent("folder/moved.txt").path, &after), 0)
        XCTAssertEqual(before.st_ino, after.st_ino)
        try assertNoProjectRecovery()
    }

    func testInterruptedWriteRetainsProposalOutsideProjectAndReopenDoesNotDeleteIt() async throws {
        let interrupted = try host { if case .beforeCommit = $0 { throw CancellationError() } }
        let result = try await write(interrupted)
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("source.txt").path))
        let stores = try FileManager.default.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)
        let store = try XCTUnwrap(stores.first)
        let pending = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: store, includingPropertiesForKeys: nil).first {
            $0.lastPathComponent.hasPrefix(".fusion-agent-recovery-") && $0.lastPathComponent != ".fusion-agent-recovery-lock"
        })
        XCTAssertEqual(try String(contentsOf: pending.appendingPathComponent("proposed"), encoding: .utf8), "after")
        _ = try journal(try await write(host(), path: "other.txt"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.appendingPathComponent("intent.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.appendingPathComponent("verified.json").path))
        try assertNoProjectRecovery()
    }

    func testSupportWriterLockSerializesReopenedRoots() throws {
        let first = try AgentWorkspaceRoot(url: project, recoveryLocation: .custom(support))
        let second = try AgentWorkspaceRoot(url: project, recoveryLocation: .custom(support))
        let grant = UUID().uuidString.lowercased()
        var held: NativeAgentRecoverySession? = try first.beginRecovery(authorization: .init(grantID: grant), grantID: grant)
        XCTAssertThrowsError(try second.beginRecovery(authorization: .init(grantID: grant), grantID: grant))
        try held?.revalidate()
        held = nil
        let reopened = try second.beginRecovery(authorization: .init(grantID: grant), grantID: grant)
        try reopened.revalidate()
        try assertNoProjectRecovery()
    }

    func testNextOpenTrashesLegacyGitInitAndPreservesMutationArchive() async throws {
        let legacy = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true,
            recoveryLocation: .project, protectedPaths: .init(protectedRoots: []))
        let written = try await write(legacy)
        XCTAssertTrue(written.success, written.output)
        let stage = try legacyGitStage()
        let lockURL = project.appendingPathComponent(".fusion-agent-recovery-lock")
        let originalLock = try AgentWorkspaceDescriptor(open(lockURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC))
        let root = try AgentWorkspaceRoot(url: project, recoveryLocation: .custom(support))
        let fence = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
        var trashed: [URL] = []
        try root.cleanLegacyRecovery(authorization: fence, grantID: fence.grantID) { item in
            var result: NSURL?
            try FileManager.default.trashItem(at: item, resultingItemURL: &result)
            trashed.append(try XCTUnwrap(result as URL?))
        }
        try assertNoProjectRecovery()
        XCTAssertEqual(trashed.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
        let gitStage = try XCTUnwrap(trashed.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent(".git/HEAD").path) })
        XCTAssertEqual(try String(contentsOf: gitStage.appendingPathComponent(".git/HEAD"), encoding: .utf8), "fixture head")
        let batch = try recoveryStore().appendingPathComponent(AgentWorkspaceRoot.legacyRecoveryBatchName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: batch.appendingPathComponent("migration.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: batch.appendingPathComponent(AgentWorkspaceRoot.recoveryArchiveName).path))
        let movedLock = try AgentWorkspaceDescriptor(open(batch.appendingPathComponent(lockURL.lastPathComponent).path,
                                                           O_RDONLY | O_NOFOLLOW | O_CLOEXEC))
        XCTAssertTrue(try movedLock.metadata().sameIdentity(as: originalLock.metadata()))
        _ = try journal(try await write(host(), path: "after-open.txt"))
    }

    func testNextOpenRetainsPendingJournalAndRetriesUnavailableTrash() async throws {
        let legacy = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true,
            recoveryLocation: .project, protectedPaths: .init(protectedRoots: [])) {
                if case .beforeCommit = $0 { throw CancellationError() }
            }
        let pending = try await write(legacy)
        XCTAssertFalse(pending.success)
        let legacyNames = try FileManager.default.contentsOfDirectory(atPath: project.path)
        let pendingName = try XCTUnwrap(legacyNames.first { AgentWorkspaceRoot.legacyJournalName($0) })
        _ = try legacyGitStage()
        let root = try AgentWorkspaceRoot(url: project, recoveryLocation: .custom(support))
        let fence = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
        var quarantined: URL?
        XCTAssertThrowsError(try root.cleanLegacyRecovery(authorization: fence, grantID: fence.grantID) { item in
            quarantined = item
            throw CocoaError(.fileWriteNoPermission)
        })
        try assertNoProjectRecovery()
        let quarantine = try XCTUnwrap(quarantined)
        XCTAssertTrue(FileManager.default.fileExists(atPath: quarantine.appendingPathComponent(".git/HEAD").path))
        let store = try recoveryStore()
        let journal = store.appendingPathComponent(AgentWorkspaceRoot.legacyRecoveryBatchName)
            .appendingPathComponent(pendingName)
        XCTAssertEqual(try String(contentsOf: journal.appendingPathComponent("proposed"), encoding: .utf8), "after")

        let original = fixture.appendingPathComponent("original-stage")
        try FileManager.default.moveItem(at: quarantine, to: original)
        try FileManager.default.createDirectory(at: quarantine, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try root.cleanLegacyRecovery(authorization: fence, grantID: fence.grantID) { _ in
            XCTFail("A replaced quarantine path must not be moved to Trash")
        })
        try FileManager.default.moveItem(at: quarantine, to: fixture.appendingPathComponent("replaced-stage"))
        try FileManager.default.moveItem(at: original, to: quarantine)

        var retryCount = 0
        try root.cleanLegacyRecovery(authorization: fence, grantID: fence.grantID) { item in
            retryCount += 1
            XCTAssertEqual(item, quarantine)
            try FileManager.default.trashItem(at: item, resultingItemURL: nil)
        }
        XCTAssertEqual(retryCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: quarantine.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
    }

    func testNextOpenDefersHeldWritersAndRejectsForgedGitStageLinks() throws {
        let stage = try legacyGitStage()
        let root = try AgentWorkspaceRoot(url: project, recoveryLocation: .custom(support))
        let fence = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
        do {
            let writer = try AgentWorkspaceRoot(url: project)
            let lock = try writer.acquireRecoveryLock(authorization: fence, grantID: fence.grantID)
            XCTAssertThrowsError(try root.cleanLegacyRecovery(authorization: fence, grantID: fence.grantID) { _ in
                XCTFail("A held legacy lock must prevent cleanup")
            })
            XCTAssertTrue(FileManager.default.fileExists(atPath: stage.path))
            withExtendedLifetime(lock) {}
        }
        let link = stage.deletingLastPathComponent().appendingPathComponent("git-init-" + UUID().uuidString.lowercased())
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture)
        XCTAssertThrowsError(try root.cleanLegacyRecovery(authorization: fence, grantID: fence.grantID) { _ in
            XCTFail("A forged stage must prevent Trash")
        })
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), fixture.path)
    }

    func testCrossVolumeGitStageUsesExternalStoreAndTrashesOldStageOnOpen() throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_AGENT_RECOVERY_VOLUME"] else {
            throw XCTSkip("Requires the dedicated synthetic APFS volume fixture")
        }
        let mount = URL(fileURLWithPath: path, isDirectory: true)
        project = mount.appendingPathComponent("project-" + UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        _ = try legacyGitStage()
        let root = try AgentWorkspaceRoot(url: project, recoveryLocation: .custom(support))
        let fence = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
        var trashed: [URL] = []
        try root.cleanLegacyRecovery(authorization: fence, grantID: fence.grantID) { item in
            var result: NSURL?
            try FileManager.default.trashItem(at: item, resultingItemURL: &result)
            trashed.append(try XCTUnwrap(result as URL?))
        }
        try assertNoProjectRecovery()
        XCTAssertTrue(trashed.contains { FileManager.default.fileExists(atPath: $0.appendingPathComponent(".git/HEAD").path) })
        let stage = try NativeAgentGitInitStaging(root: root, authorization: fence, grantID: fence.grantID)
        let stageInfo = try stage.directory.metadata()
        XCTAssertEqual(stageInfo.device, root.identity.device)
        XCTAssertFalse(stage.path.hasPrefix(project.path + "/"))
        try stage.validate()
        try assertNoProjectRecovery()
    }

    private func legacyGitStage() throws -> URL {
        let root = try AgentWorkspaceRoot(url: project)
        _ = try root.recoveryArchive(create: true)
        let stage = project.appendingPathComponent(AgentWorkspaceRoot.recoveryArchiveName)
            .appendingPathComponent("git-init-" + UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let git = stage.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: false)
        try Data("fixture head".utf8).write(to: git.appendingPathComponent("HEAD"))
        return stage
    }

    func testBindingPreservesPermittedProvenanceAndRejectsUnrelatedXattrs() throws {
        let root = try AgentWorkspaceRoot(url: project, recoveryLocation: .custom(support))
        let grant = UUID().uuidString.lowercased()
        var session: NativeAgentRecoverySession? = try root.beginRecovery(authorization: .init(grantID: grant), grantID: grant)
        let store = try XCTUnwrap(session?.root)
        let binding = try AgentWorkspaceDescriptor(openat(store.descriptor.value, "project.json", O_RDWR | O_NOFOLLOW | O_CLOEXEC))
        let permitted = try store.requirePlainMetadata(binding)
        let originalBytes = try store.readMutationBytes(binding)
        session = nil
        session = try root.beginRecovery(authorization: .init(grantID: grant), grantID: grant)
        XCTAssertEqual(try store.requirePlainMetadata(binding), permitted)
        XCTAssertEqual(try store.readMutationBytes(binding), originalBytes)
        try session?.revalidate()
        session = nil
        let unsupported = Data("synthetic unsupported attribute".utf8)
        let added = unsupported.withUnsafeBytes {
            fsetxattr(binding.value, "com.fusion.synthetic-rejected", $0.baseAddress, $0.count, 0, 0)
        }
        XCTAssertEqual(added, 0)
        XCTAssertThrowsError(try root.beginRecovery(authorization: .init(grantID: grant), grantID: grant)) { error in
            guard case NativeAgentMutationFailure.metadata = error else { return XCTFail("Expected strict metadata rejection") }
        }
        XCTAssertEqual(try store.readMutationBytes(binding), originalBytes)
        try assertNoProjectRecovery()
    }

    func testRenamedProjectRetainsTheSameWriterLockAndRecoveryBinding() throws {
        let original = try AgentWorkspaceRoot(url: project, recoveryLocation: .custom(support))
        let grant = UUID().uuidString.lowercased()
        var held: NativeAgentRecoverySession? = try original.beginRecovery(authorization: .init(grantID: grant), grantID: grant)
        let originalStore = try XCTUnwrap(held?.root.url)
        let renamed = fixture.appendingPathComponent("renamed-project")
        try FileManager.default.moveItem(at: project, to: renamed)
        project = renamed
        let reopened = try AgentWorkspaceRoot(url: project, recoveryLocation: .custom(support))
        XCTAssertThrowsError(try reopened.beginRecovery(authorization: .init(grantID: grant), grantID: grant))
        withExtendedLifetime(held) {}
        held = nil
        let next = try reopened.beginRecovery(authorization: .init(grantID: grant), grantID: grant)
        XCTAssertEqual(next.root.url, originalStore)
        try next.revalidate()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.path).count, 1)
        try assertNoProjectRecovery()
    }

    func testLegacyPendingCapacityAndHeldLegacyLockStillFenceWrites() async throws {
        let old = try AgentWorkspaceRoot(url: project)
        let grant = UUID().uuidString.lowercased()
        var legacyLock: AgentWorkspaceDescriptor? = try old.acquireRecoveryLock(authorization: .init(grantID: grant), grantID: grant)
        let lockBlocked = try await write(host())
        XCTAssertFalse(lockBlocked.success)
        withExtendedLifetime(legacyLock) {}
        legacyLock = nil
        let names = (0..<32).map { _ in ".fusion-agent-recovery-" + UUID().uuidString.lowercased() }
        for name in names {
            let dir = project.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try Data("retained evidence".utf8).write(to: dir.appendingPathComponent("original"))
        }
        let blocked = try await write(host())
        XCTAssertFalse(blocked.success)
        XCTAssertTrue(blocked.output.contains("32 retained"), blocked.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("source.txt").path))
        let stores = try FileManager.default.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)
        let store = try XCTUnwrap(stores.first)
        let batch = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: store, includingPropertiesForKeys: nil).first {
            $0.lastPathComponent == AgentWorkspaceRoot.legacyRecoveryBatchName
        })
        for name in names {
            XCTAssertEqual(try String(contentsOf: batch.appendingPathComponent(name + "/original"), encoding: .utf8), "retained evidence")
        }
        try assertNoProjectRecovery()

    }

    func testLinkedOrForgedGitPointerIsNeverFollowedOrWritten() async throws {
        let outside = fixture.appendingPathComponent("ungranted-admin")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let sentinel = outside.appendingPathComponent("exclude")
        let bytes = Data("keep this exact synthetic admin data\n".utf8)
        try bytes.write(to: sentinel)
        try Data(("gitdir: " + outside.path + "\n").utf8).write(to: project.appendingPathComponent(".git"))
        _ = try journal(try await write(host()))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), ["exclude"])
        XCTAssertEqual(try Data(contentsOf: sentinel), bytes)
        try assertNoProjectRecovery()
    }

    func testUnsafeSupportSymlinkFailsClosedWithoutProjectFallback() async throws {
        let outside = fixture.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: support, withDestinationURL: outside)
        let result = try await write(host())
        XCTAssertFalse(result.success)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: project.path), [])
    }

    func testSupportRootReplacementBeforePublicationPreservesDestination() async throws {
        let supportURL = support!, saved = fixture.appendingPathComponent("saved-support")
        let writer = try host { boundary in
            if case .beforeCommit = boundary {
                try FileManager.default.moveItem(at: supportURL, to: saved)
                try FileManager.default.createDirectory(at: supportURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
        }
        let result = try await write(writer)
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("source.txt").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.path), [])
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: saved.path).isEmpty)
        try assertNoProjectRecovery()
    }

    func testPrivateStoreModeAndACLRejectBeforePublication() async throws {
        let store = try recoveryStore()
        XCTAssertEqual(chmod(store.path, 0o755), 0)
        let widened = try await write(host())
        XCTAssertFalse(widened.success)
        try assertNoProjectRecovery()
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("source.txt").path))
        XCTAssertEqual(chmod(store.path, 0o700), 0)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/chmod")
        process.arguments = ["+a", "everyone allow read,write,execute", store.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let inheritedACL = try await write(host())
        XCTAssertFalse(inheritedACL.success)
        try assertNoProjectRecovery()
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("source.txt").path))
    }

    func testStorePermissionChangeAtCheckpointBlocksPublication() async throws {
        let store = try recoveryStore()
        let writer = try host { boundary in
            if case .beforeCommit = boundary { guard chmod(store.path, 0o755) == 0 else { throw NativeAgentMutationFailure.unavailable } }
        }
        let result = try await write(writer)
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("source.txt").path))
        try assertNoProjectRecovery()
    }

    func testPartialMigrationResumesAfterArtifactAndAfterLockRename() throws {
        for stopAtLock in [false, true] {
            project = fixture.appendingPathComponent("resume-project-" + UUID().uuidString.lowercased())
            support = fixture.appendingPathComponent("resume-support-" + UUID().uuidString.lowercased())
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
            let legacy = try AgentWorkspaceRoot(url: project)
            let grant = UUID().uuidString.lowercased()
            var oldLock: AgentWorkspaceDescriptor? = try legacy.acquireRecoveryLock(authorization: .init(grantID: grant), grantID: grant)
            withExtendedLifetime(oldLock) {}
            oldLock = nil
            let names = (0..<2).map { _ in ".fusion-agent-recovery-" + UUID().uuidString.lowercased() }
            for name in names {
                let dir = project.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                try Data("retained partial migration evidence".utf8).write(to: dir.appendingPathComponent("original"))
            }
            let current = try AgentWorkspaceRoot(url: project, recoveryLocation: .custom(support))
            XCTAssertThrowsError(try current.beginRecovery(authorization: .init(grantID: grant), grantID: grant) { name in
                if name.hasPrefix(".fusion-agent-recovery-"), !stopAtLock || name == ".fusion-agent-recovery-lock" { throw CancellationError() }
            })
            let resumed = try current.beginRecovery(authorization: .init(grantID: grant), grantID: grant)
            try resumed.revalidate()
            let batch = resumed.root.url.appendingPathComponent(AgentWorkspaceRoot.legacyRecoveryBatchName)
            for name in names {
                XCTAssertEqual(try String(contentsOf: batch.appendingPathComponent(name + "/original"), encoding: .utf8), "retained partial migration evidence")
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: batch.path).filter { $0.hasPrefix("completed-") }.count, 1)
            try assertNoProjectRecovery()
        }
    }

    func testMigrationSnapshotsLegacyNamespaceAfterAcquiringLock() throws {
        let legacy = try AgentWorkspaceRoot(url: project)
        let grant = UUID().uuidString.lowercased()
        var oldLock: AgentWorkspaceDescriptor? = try legacy.acquireRecoveryLock(authorization: .init(grantID: grant), grantID: grant)
        withExtendedLifetime(oldLock) {}
        oldLock = nil
        let lateName = ".fusion-agent-recovery-" + UUID().uuidString.lowercased()
        let current = try AgentWorkspaceRoot(url: project, recoveryLocation: .custom(support))
        let session = try current.beginRecovery(authorization: .init(grantID: grant), grantID: grant) { boundary in
            if boundary == "@beforeLegacyLock" {
                let late = self.project.appendingPathComponent(lateName)
                try FileManager.default.createDirectory(at: late, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                try Data("settled before lock admission".utf8).write(to: late.appendingPathComponent("original"))
            }
        }
        let retained = session.root.url.appendingPathComponent(AgentWorkspaceRoot.legacyRecoveryBatchName)
            .appendingPathComponent(lateName + "/original")
        XCTAssertEqual(try String(contentsOf: retained, encoding: .utf8), "settled before lock admission")
        try assertNoProjectRecovery()
    }

    private func seedLegacyAndMigrate() async throws {
        let legacy = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true,
            recoveryLocation: .project, protectedPaths: .init(protectedRoots: []))
        let legacyArchive = project.appendingPathComponent(".fusion-agent-recovery-archive")
        try FileManager.default.createDirectory(at: legacyArchive, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o755])
        XCTAssertEqual(chmod(legacyArchive.path, 0o755), 0)
        let first = try await write(legacy, path: "legacy.txt", text: "legacy original")
        XCTAssertTrue(first.success, first.output)
        let lockPath = project.appendingPathComponent(".fusion-agent-recovery-lock")
        var before = stat()
        XCTAssertEqual(lstat(lockPath.path, &before), 0)
        let retained = try FileManager.default.contentsOfDirectory(atPath: legacyArchive.path)
        let result = try await write(host(), path: "new.txt")
        _ = try journal(result)
        let store = try recoveryStore()
        let batch = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: store, includingPropertiesForKeys: nil).first {
            $0.lastPathComponent == AgentWorkspaceRoot.legacyRecoveryBatchName
        })
        var after = stat()
        XCTAssertEqual(lstat(batch.appendingPathComponent(".fusion-agent-recovery-lock").path, &after), 0)
        XCTAssertEqual(before.st_dev, after.st_dev)
        XCTAssertEqual(before.st_ino, after.st_ino)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: batch.appendingPathComponent(".fusion-agent-recovery-archive").path), retained)
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("legacy.txt"), encoding: .utf8), "legacy original")
        try assertNoProjectRecovery()
    }

    func testLegacyArchiveAndLockMigrateWithoutReplacingLockInode() async throws {
        try await seedLegacyAndMigrate()
    }

    func testLegacyLockReappearanceBeforePublicationFailsClosed() async throws {
        let legacy = try AgentWorkspaceRoot(url: project)
        let grant = UUID().uuidString.lowercased()
        var old: AgentWorkspaceDescriptor? = try legacy.acquireRecoveryLock(authorization: .init(grantID: grant), grantID: grant)
        withExtendedLifetime(old) {}
        old = nil
        let root = project!
        let writer = try host { boundary in
            if case .beforeCommit = boundary {
                let fd = open(root.appendingPathComponent(".fusion-agent-recovery-lock").path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
                guard fd >= 0 else { throw NativeAgentMutationFailure.unavailable }
                close(fd)
            }
        }
        let result = try await write(writer)
        XCTAssertFalse(result.success)
        let reopened = try await write(host(), path: "reopened.txt")
        XCTAssertFalse(reopened.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("reopened.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("source.txt").path))
    }

    func testSuspiciousLegacyLinkRemainsUntouchedAndBlocksMigration() async throws {
        let legacy = try AgentWorkspaceRoot(url: project)
        let grant = UUID().uuidString.lowercased()
        var old: AgentWorkspaceDescriptor? = try legacy.acquireRecoveryLock(authorization: .init(grantID: grant), grantID: grant)
        withExtendedLifetime(old) {}
        old = nil
        let outside = fixture.appendingPathComponent("sentinel")
        try Data("unchanged".utf8).write(to: outside)
        let name = ".fusion-agent-recovery-" + UUID().uuidString.lowercased()
        let dir = project.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("original"), withDestinationURL: outside)
        let result = try await write(host())
        XCTAssertFalse(result.success)
        XCTAssertEqual(try Data(contentsOf: outside), Data("unchanged".utf8))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: dir.appendingPathComponent("original").path), outside.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("source.txt").path))
    }

    func testOtherAPFSVolumeUsesDurablePrivateStoreAndMigratesLegacy() async throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_AGENT_RECOVERY_VOLUME"] else {
            throw XCTSkip("Requires the dedicated synthetic APFS volume fixture")
        }
        let mount = URL(fileURLWithPath: path, isDirectory: true)
        project = mount.appendingPathComponent("project-" + UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        var external = stat(), local = stat()
        XCTAssertEqual(lstat(project.path, &external), 0)
        XCTAssertEqual(lstat(fixture.path, &local), 0)
        XCTAssertNotEqual(external.st_dev, local.st_dev)
        try await seedLegacyAndMigrate()
        _ = try journal(try await write(host(), path: "new.txt", text: "replacement", old: "after"))
        let writer = try host()
        var original = stat(), moved = stat()
        XCTAssertEqual(lstat(project.appendingPathComponent("new.txt").path, &original), 0)
        for (tool, path, destination) in [("createDirectory", "folder", Optional<String>.none), ("movePath", "new.txt", "folder/moved.txt")] {
            let review = try await writer.prepareMutation(.init(callID: UUID().uuidString.lowercased(), grantID: writer.grantID,
                toolName: tool, arguments: .init(path: path, destination: destination)))
            _ = try journal(await writer.commitMutation(reviewID: review.id, authorization: try .init(grantID: writer.grantID)))
        }
        XCTAssertEqual(lstat(project.appendingPathComponent("folder/moved.txt").path, &moved), 0)
        XCTAssertEqual(original.st_ino, moved.st_ino)
        let interrupted = try host { if case .beforeCommit = $0 { throw CancellationError() } }
        let cancelled = try await write(interrupted, path: "cancelled.txt")
        XCTAssertFalse(cancelled.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("cancelled.txt").path))
        let store = try recoveryStore()
        var stored = stat()
        XCTAssertEqual(lstat(store.path, &stored), 0)
        XCTAssertEqual(stored.st_dev, external.st_dev)
        XCTAssertEqual(stored.st_mode & 0o7777, 0o700)
        XCTAssertEqual(stored.st_uid, geteuid())
        XCTAssertFalse(store.path.hasPrefix(project.path + "/"))
        XCTAssertTrue(store.deletingLastPathComponent().lastPathComponent.hasPrefix(".fusion-agent-recovery-store-"))
        let root = try AgentWorkspaceRoot(url: project, recoveryLocation: .custom(support))
        let grant = UUID().uuidString.lowercased()
        var held: NativeAgentRecoverySession? = try root.beginRecovery(authorization: .init(grantID: grant), grantID: grant)
        XCTAssertThrowsError(try root.beginRecovery(authorization: .init(grantID: grant), grantID: grant))
        withExtendedLifetime(held) {}
        held = nil
        let fresh = try root.beginRecovery(authorization: .init(grantID: grant), grantID: grant)
        try fresh.revalidate()
        try assertNoProjectRecovery()
    }

    func testLegacy0755ArchiveProductionUpgradeEditsCreatesDirectoryAndReopens() async throws {
        try await seedLegacyAndMigrate()
        let store = try recoveryStore()
        let archive = store.appendingPathComponent(AgentWorkspaceRoot.legacyRecoveryBatchName)
            .appendingPathComponent(AgentWorkspaceRoot.recoveryArchiveName)
        let retained = try FileManager.default.contentsOfDirectory(atPath: archive.path)
        var info = stat()
        XCTAssertEqual(lstat(archive.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o7777, 0o755)
        _ = try journal(try await write(host(), path: "legacy.txt", text: "upgraded edit", old: "legacy original"))
        let writer = try host()
        let review = try await writer.prepareMutation(.init(callID: UUID().uuidString.lowercased(), grantID: writer.grantID,
            toolName: "createDirectory", arguments: .init(path: "upgraded-directory")))
        _ = try journal(await writer.commitMutation(reviewID: review.id, authorization: .init(grantID: writer.grantID)))
        XCTAssertEqual(try recoveryStore(), store)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: archive.path), retained)
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("legacy.txt"), encoding: .utf8), "upgraded edit")
        for privateURL in [support!, store] {
            XCTAssertEqual(lstat(privateURL.path, &info), 0)
            XCTAssertEqual(info.st_mode & 0o7777, 0o700)
        }
        XCTAssertEqual(lstat(store.appendingPathComponent("project.json").path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o7777, 0o600)
        try assertNoProjectRecovery()
    }

    /// Emulate the persisted 483 representation with a provably different
    /// historical device number. Actual descriptor st_dev is never overridden.
    private func make483Store(_ store: URL, recordedDevice: dev_t? = nil) throws -> (url: URL, oldDevice: dev_t, liveDevice: dev_t) {
        var info = stat()
        XCTAssertEqual(lstat(project.path, &info), 0)
        let oldDevice = recordedDevice ?? (info.st_dev == 123456 ? dev_t(123457) : dev_t(123456))
        if recordedDevice == nil { XCTAssertNotEqual(oldDevice, info.st_dev) }
        let bindingURL = store.appendingPathComponent("project.json")
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: bindingURL)) as? [String: String])
        fields["version"] = "1"; fields["volumeUUID"] = nil; fields["device"] = String(oldDevice)
        try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]).write(to: bindingURL)
        XCTAssertEqual(chmod(bindingURL.path, 0o600), 0)
        let batch = store.appendingPathComponent(AgentWorkspaceRoot.legacyRecoveryBatchName)
        let manifestURL = batch.appendingPathComponent("migration.json")
        if FileManager.default.fileExists(atPath: manifestURL.path) {
            var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
            func oldEntry(_ value: [String: Any]) -> [String: Any] {
                var value = value; value["device"] = Int(oldDevice)
                value["generation"] = nil; value["birthSeconds"] = nil; value["birthNanos"] = nil
                return value
            }
            manifest["version"] = 1; manifest["volumeID"] = nil
            manifest["lock"] = oldEntry(try XCTUnwrap(manifest["lock"] as? [String: Any]))
            let artifacts = try XCTUnwrap(manifest["artifacts"] as? [String: [[String: Any]]])
            manifest["artifacts"] = artifacts.mapValues { $0.map(oldEntry) }
            let bytes = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
            try bytes.write(to: manifestURL)
            XCTAssertEqual(chmod(manifestURL.path, 0o600), 0)
            for marker in try FileManager.default.contentsOfDirectory(at: batch, includingPropertiesForKeys: nil)
                where marker.lastPathComponent.hasPrefix("completed-") {
                let replacement = "completed-" + NativeAgentRecoveryBinding.hash(String(decoding: bytes, as: UTF8.self))
                try FileManager.default.moveItem(at: marker, to: batch.appendingPathComponent(replacement))
            }
        }
        let tuple = ["device", "inode", "generation", "birthSeconds", "birthNanos"].map { fields[$0]! }.joined(separator: ":")
        let old = store.deletingLastPathComponent().appendingPathComponent(NativeAgentRecoveryBinding.hash(tuple))
        try FileManager.default.moveItem(at: store, to: old)
        return (old, oldDevice, info.st_dev)
    }

    private func storeWithoutOpening() throws -> URL {
        try XCTUnwrap(FileManager.default.contentsOfDirectory(at: support, includingPropertiesForKeys: nil).first {
            $0.lastPathComponent.count == 64
        })
    }

    func test483PendingWriteRebindsChangedDeviceExactlyOnceWithOriginalLock() async throws {
        let interrupted = try host { if case .beforeCommit = $0 { throw CancellationError() } }
        let result = try await write(interrupted)
        XCTAssertFalse(result.success)
        let stable = try storeWithoutOpening()
        let pending = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: stable, includingPropertiesForKeys: nil).first {
            $0.lastPathComponent.hasPrefix(".fusion-agent-recovery-") && $0.lastPathComponent != ".fusion-agent-recovery-lock"
        }).lastPathComponent
        let before = try Data(contentsOf: stable.appendingPathComponent(pending + "/proposed"))
        var lockBefore = stat(), lockAfter = stat()
        XCTAssertEqual(lstat(stable.appendingPathComponent(".fusion-agent-recovery-lock").path, &lockBefore), 0)
        let old = try make483Store(stable)
        XCTAssertNotEqual(old.oldDevice, old.liveDevice)
        let reopened = try recoveryStore()
        XCTAssertEqual(reopened, stable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.url.path))
        XCTAssertEqual(lstat(stable.appendingPathComponent(".fusion-agent-recovery-lock").path, &lockAfter), 0)
        XCTAssertEqual(lockBefore.st_ino, lockAfter.st_ino)
        XCTAssertEqual(try Data(contentsOf: stable.appendingPathComponent(pending + "/proposed")), before)
        XCTAssertEqual(try recoveryStore(), stable)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.path).count, 1)
        _ = try journal(try await write(host(), path: "next.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("source.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stable.appendingPathComponent(pending + "/intent.json").path))
    }

    func test483MigrationChangedDeviceResumesCompletedAndBothLockMoveSides() throws {
        for stop in ["completed", "artifact", "lock"] {
            project = fixture.appendingPathComponent("project-" + stop)
            support = fixture.appendingPathComponent("support-" + stop)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
            let oldRoot = try AgentWorkspaceRoot(url: project)
            let grant = UUID().uuidString.lowercased()
            do { let oldLock = try oldRoot.acquireRecoveryLock(authorization: .init(grantID: grant), grantID: grant); withExtendedLifetime(oldLock) {} }
            let name = ".fusion-agent-recovery-" + UUID().uuidString.lowercased()
            let pending = project.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
            XCTAssertEqual(chmod(pending.path, 0o755), 0)
            try Data("retained old record".utf8).write(to: pending.appendingPathComponent("original"))
            let root = try AgentWorkspaceRoot(url: project, recoveryLocation: .custom(support))
            if stop == "completed" {
                let session = try root.beginRecovery(authorization: .init(grantID: grant), grantID: grant)
                try session.revalidate()
            } else {
                XCTAssertThrowsError(try root.beginRecovery(authorization: .init(grantID: grant), grantID: grant) { boundary in
                    if boundary == (stop == "lock" ? ".fusion-agent-recovery-lock" : name) { throw CancellationError() }
                })
            }
            let stable = try storeWithoutOpening()
            let old = try make483Store(stable)
            XCTAssertNotEqual(old.oldDevice, old.liveDevice)
            XCTAssertEqual(try recoveryStore(), stable)
            XCTAssertEqual(try recoveryStore(), stable)
            let batch = stable.appendingPathComponent(AgentWorkspaceRoot.legacyRecoveryBatchName)
            XCTAssertEqual(try String(contentsOf: batch.appendingPathComponent(name + "/original"), encoding: .utf8), "retained old record")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: batch.path).filter { $0.hasPrefix("completed-") }.count, 1)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.path).count, 1)
            try assertNoProjectRecovery()
        }
    }

    func test483AdoptionInterruptionOnEitherSidePreservesOneLockAndResumes() throws {
        for boundary in ["@beforeRecoveryAdoption", "@afterRecoveryAdoption"] {
            project = fixture.appendingPathComponent("project-" + UUID().uuidString.lowercased())
            support = fixture.appendingPathComponent("support-" + UUID().uuidString.lowercased())
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
            let stable = try recoveryStore()
            let old = try make483Store(stable)
            let root = try AgentWorkspaceRoot(url: project, recoveryLocation: .custom(support))
            let grant = UUID().uuidString.lowercased()
            XCTAssertThrowsError(try root.beginRecovery(authorization: .init(grantID: grant), grantID: grant) {
                if $0 == boundary { throw CancellationError() }
            })
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.path).count, 1)
            XCTAssertEqual(try recoveryStore(), stable)
            XCTAssertFalse(FileManager.default.fileExists(atPath: old.url.path))
        }
    }

    func test483HeldLockAndDuplicateBindingsPreventAdoption() throws {
        let stable = try recoveryStore()
        let old = try make483Store(stable)
        let root = try AgentWorkspaceRoot(url: old.url)
        let grant = UUID().uuidString.lowercased()
        var lock: AgentWorkspaceDescriptor? = try root.acquireRecoveryLock(authorization: .init(grantID: grant), grantID: grant)
        XCTAssertThrowsError(try recoveryStore())
        XCTAssertFalse(FileManager.default.fileExists(atPath: stable.path))
        withExtendedLifetime(lock) {}; lock = nil
        try FileManager.default.copyItem(at: old.url, to: stable)
        XCTAssertThrowsError(try recoveryStore())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.path).count, 2)
    }

    func testWrongVolumePinAndUnsafeLegacyDirectoryModesFailClosed() throws {
        let stable = try recoveryStore()
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: stable.appendingPathComponent("project.json"))) as? [String: String])
        let old = try make483Store(stable)
        let pin = old.url.appendingPathComponent("volume.json")
        fields["volumeUUID"] = UUID().uuidString.lowercased()
        try JSONSerialization.data(withJSONObject: fields).write(to: pin)
        XCTAssertEqual(chmod(pin.path, 0o600), 0)
        XCTAssertThrowsError(try recoveryStore())
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stable.path))
        for mode: mode_t in [0o777, 0o775, 0o1700] {
            project = fixture.appendingPathComponent("unsafe-" + String(mode))
            support = fixture.appendingPathComponent("unsafe-support-" + String(mode))
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
            let root = try AgentWorkspaceRoot(url: project)
            let grant = UUID().uuidString.lowercased()
            do { let lock = try root.acquireRecoveryLock(authorization: .init(grantID: grant), grantID: grant); withExtendedLifetime(lock) {} }
            let archive = project.appendingPathComponent(AgentWorkspaceRoot.recoveryArchiveName)
            try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: false)
            XCTAssertEqual(chmod(archive.path, mode), 0)
            XCTAssertThrowsError(try recoveryStore())
            XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
        }
    }

    func testLegacyMigrationLimitsExplainPreservationAndLeaveSourceRecordsIntact() async throws {
        for limit in ["entries", "bytes", "top-level"] {
            project = fixture.appendingPathComponent("limit-" + limit)
            support = fixture.appendingPathComponent("limit-support-" + limit)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
            let root = try AgentWorkspaceRoot(url: project)
            let grant = UUID().uuidString.lowercased()
            do { let lock = try root.acquireRecoveryLock(authorization: .init(grantID: grant), grantID: grant); withExtendedLifetime(lock) {} }
            let archive = limit == "top-level" ? project! : project.appendingPathComponent(AgentWorkspaceRoot.recoveryArchiveName)
            if limit != "top-level" {
                try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
            }
            let count = limit == "bytes" ? 65 : 4096
            for _ in 0..<count {
                let directory = archive.appendingPathComponent(".fusion-agent-recovery-" + UUID().uuidString.lowercased())
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                if limit == "bytes" { try Data(repeating: 65, count: 262144).write(to: directory.appendingPathComponent("original")) }
            }
            let result = try await write(host())
            XCTAssertFalse(result.success)
            XCTAssertTrue(result.output.contains("4,096 entries or 16 MiB"), result.output)
            XCTAssertTrue(result.output.contains("back up the project including hidden files"), result.output)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: archive.path).count, count + (limit == "top-level" ? 1 : 0))
            XCTAssertTrue(FileManager.default.fileExists(atPath: project.appendingPathComponent(".fusion-agent-recovery-lock").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("source.txt").path))
        }
    }

    func testUnrelatedInterruptedFirstCreationDoesNotBlockOtherProjects() throws {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for digit in ["0", "1"] {
            let unrelated = support.appendingPathComponent(String(repeating: digit, count: 64))
            try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            if digit == "1" {
                let file = open(unrelated.appendingPathComponent(".fusion-agent-recovery-lock").path,
                    O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW, 0o600)
                XCTAssertGreaterThanOrEqual(file, 0)
                if file >= 0 { close(file) }
            }
        }
        let store = try recoveryStore()
        XCTAssertEqual(try recoveryStore(), store)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.path).count, 3)
    }

    func testUUIDManifestReopensWithChangedRecordedDeviceAndRejectsWrongVolume() async throws {
        try await seedLegacyAndMigrate()
        let stable = try recoveryStore()
        let binding = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: stable.appendingPathComponent("project.json"))) as? [String: String])
        XCTAssertEqual(binding["version"], "2")
        XCTAssertNil(binding["device"])
        XCTAssertNotNil(binding["volumeUUID"])
        let batch = stable.appendingPathComponent(AgentWorkspaceRoot.legacyRecoveryBatchName)
        let manifestURL = batch.appendingPathComponent("migration.json")
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        var info = stat()
        XCTAssertEqual(lstat(project.path, &info), 0)
        let previousDevice = info.st_dev == 123456 ? 123457 : 123456
        XCTAssertNotEqual(previousDevice, Int(info.st_dev))
        var lock = try XCTUnwrap(manifest["lock"] as? [String: Any]); lock["device"] = previousDevice
        manifest["lock"] = lock
        let artifacts = try XCTUnwrap(manifest["artifacts"] as? [String: [[String: Any]]])
        manifest["artifacts"] = artifacts.mapValues { $0.map { entry in
            var entry = entry; entry["device"] = previousDevice; return entry
        } }
        let bytes = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        try bytes.write(to: manifestURL)
        for marker in try FileManager.default.contentsOfDirectory(at: batch, includingPropertiesForKeys: nil)
            where marker.lastPathComponent.hasPrefix("completed-") {
            try FileManager.default.moveItem(at: marker, to: batch.appendingPathComponent("completed-" + NativeAgentRecoveryBinding.hash(String(decoding: bytes, as: UTF8.self))))
        }
        XCTAssertEqual(try recoveryStore(), stable)
        XCTAssertEqual(try recoveryStore(), stable)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.path).count, 1)
        manifest["volumeID"] = UUID().uuidString.lowercased()
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]).write(to: manifestURL)
        XCTAssertThrowsError(try recoveryStore())
        XCTAssertTrue(FileManager.default.fileExists(atPath: manifestURL.path))
    }

    func testObservedOldAliasRecreationBeforePublicationFailsClosed() async throws {
        let stable = try recoveryStore()
        let old = try make483Store(stable)
        XCTAssertEqual(try recoveryStore(), stable)
        let writer = try host { boundary in
            if case .beforeCommit = boundary {
                try FileManager.default.createDirectory(at: old.url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
        }
        let result = try await write(writer)
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("source.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stable.path))
    }

    private struct RemountProof: Codable {
        let device: dev_t
        let volumeID: UUID
        let lockInode: ino_t
        let oldStoreName: String
        let files: [String: Data]
    }

    /// Run seed, stop the process, remount the dedicated image with a different
    /// device number, then run reopen. Both phases use only this synthetic image.
    func testActualAPFSRemountPreservesPendingAndMigratedHistory() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["FUSION_AGENT_RECOVERY_VOLUME"],
              let phase = environment["FUSION_AGENT_RECOVERY_REMOUNT_PHASE"], ["seed", "reopen"].contains(phase) else {
            throw XCTSkip("Requires a dedicated synthetic APFS image and explicit seed/reopen phase")
        }
        let mount = URL(fileURLWithPath: path, isDirectory: true)
        let area = mount.appendingPathComponent("fusion-484-remount-fixture", isDirectory: true)
        project = area.appendingPathComponent("project", isDirectory: true)
        let proofURL = area.appendingPathComponent("proof.json")
        if phase == "seed" {
            XCTAssertFalse(FileManager.default.fileExists(atPath: area.path))
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            try await seedLegacyAndMigrate()
            let interrupted = try host { if case .beforeCommit = $0 { throw CancellationError() } }
            let pending = try await write(interrupted, path: "pending.txt", text: "durable pending proposal")
            XCTAssertFalse(pending.success)
            let stable = try recoveryStore()
            support = stable.deletingLastPathComponent()
            var info = stat(), lock = stat()
            XCTAssertEqual(lstat(project.path, &info), 0)
            let old = try make483Store(stable, recordedDevice: info.st_dev)
            XCTAssertEqual(lstat(old.url.appendingPathComponent(".fusion-agent-recovery-lock").path, &lock), 0)
            let root = try AgentWorkspaceRoot(url: project)
            let volumeID = try NativeLocalWorkerVolumeIdentity.read(from: root.descriptor.value)
            var files: [String: Data] = [:]
            let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: old.url, includingPropertiesForKeys: [.isRegularFileKey]))
            for case let file as URL in enumerator {
                if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    files[String(file.path.dropFirst(old.url.path.count + 1))] = try Data(contentsOf: file)
                }
            }
            XCTAssertTrue(files.keys.contains { $0.hasSuffix("/proposed") })
            XCTAssertTrue(files.keys.contains { $0.hasSuffix("/migration.json") })
            try JSONEncoder().encode(RemountProof(device: info.st_dev, volumeID: volumeID,
                lockInode: lock.st_ino, oldStoreName: old.url.lastPathComponent, files: files)).write(to: proofURL)
        } else {
            let proof = try JSONDecoder().decode(RemountProof.self, from: Data(contentsOf: proofURL))
            let root = try AgentWorkspaceRoot(url: project)
            var info = stat(), lock = stat()
            XCTAssertEqual(lstat(project.path, &info), 0)
            XCTAssertNotEqual(info.st_dev, proof.device, "The test requires a real changed device number")
            XCTAssertEqual(try NativeLocalWorkerVolumeIdentity.read(from: root.descriptor.value), proof.volumeID)
            let adopted = try recoveryStore()
            support = adopted.deletingLastPathComponent()
            XCTAssertNotEqual(adopted.lastPathComponent, proof.oldStoreName)
            XCTAssertFalse(FileManager.default.fileExists(atPath: support.appendingPathComponent(proof.oldStoreName).path))
            XCTAssertEqual(lstat(adopted.appendingPathComponent(".fusion-agent-recovery-lock").path, &lock), 0)
            XCTAssertEqual(lock.st_ino, proof.lockInode)
            for (relative, bytes) in proof.files {
                XCTAssertEqual(try Data(contentsOf: adopted.appendingPathComponent(relative)), bytes, relative)
            }
            XCTAssertEqual(try recoveryStore(), adopted)
            XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("pending.txt").path))
            _ = try journal(try await write(host(), path: "new.txt", text: "after physical remount", old: "after"))
            try assertNoProjectRecovery()
        }
    }

    func testInterruptedAtomicProjectBindingCanResumeAndDoesNotBlockAnotherProject() throws {
        for point in ["empty", "partial", "beforePublish", "afterPublish"] {
            project = fixture.appendingPathComponent("binding-project-" + point)
            support = fixture.appendingPathComponent("binding-support-" + point)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
            let originalProject = project!
            let root = try AgentWorkspaceRoot(url: project, recoveryLocation: .custom(support))
            let grant = UUID().uuidString.lowercased()
            let stop = ["empty": "@ProjectBindingCreated", "partial": "@ProjectBindingCreated",
                        "beforePublish": "@beforeProjectBindingPublish", "afterPublish": "@afterProjectBindingPublish"][point]!
            XCTAssertThrowsError(try root.beginRecovery(authorization: .init(grantID: grant), grantID: grant) { boundary in
                guard boundary == stop else { return }
                if point == "partial" {
                    let store = try self.storeWithoutOpening()
                    let stage = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: store, includingPropertiesForKeys: nil).first {
                        $0.lastPathComponent.hasPrefix(".fusion-recovery-binding-project.json-")
                    })
                    try Data("{partial".utf8).write(to: stage)
                }
                throw CancellationError()
            })
            let originalStore = try storeWithoutOpening()
            XCTAssertEqual(FileManager.default.fileExists(atPath: originalStore.appendingPathComponent("project.json").path), point == "afterPublish")
            project = fixture.appendingPathComponent("unrelated-project-" + point)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
            XCTAssertNotEqual(try recoveryStore(), originalStore)
            project = originalProject
            XCTAssertEqual(try recoveryStore(), originalStore)
            XCTAssertEqual(try recoveryStore(), originalStore)
        }
    }

    func testInterruptedAtomicVolumePinResumesAfterAdoptionWithoutChangingOriginalBinding() throws {
        for point in ["empty", "partial", "beforePublish", "afterPublish"] {
            project = fixture.appendingPathComponent("pin-project-" + point)
            support = fixture.appendingPathComponent("pin-support-" + point)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
            let stable = try recoveryStore()
            let old = try make483Store(stable)
            let originalBinding = try Data(contentsOf: old.url.appendingPathComponent("project.json"))
            let root = try AgentWorkspaceRoot(url: project, recoveryLocation: .custom(support))
            let grant = UUID().uuidString.lowercased()
            let stop = ["empty": "@VolumePinCreated", "partial": "@VolumePinCreated",
                        "beforePublish": "@beforeVolumePinPublish", "afterPublish": "@afterVolumePinPublish"][point]!
            XCTAssertThrowsError(try root.beginRecovery(authorization: .init(grantID: grant), grantID: grant) { boundary in
                guard boundary == stop else { return }
                if point == "partial" {
                    let stage = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: stable, includingPropertiesForKeys: nil).first {
                        $0.lastPathComponent.hasPrefix(".fusion-recovery-binding-volume.json-")
                    })
                    try Data("{partial".utf8).write(to: stage)
                }
                throw CancellationError()
            })
            XCTAssertFalse(FileManager.default.fileExists(atPath: old.url.path))
            XCTAssertEqual(FileManager.default.fileExists(atPath: stable.appendingPathComponent("volume.json").path), point == "afterPublish")
            XCTAssertEqual(try recoveryStore(), stable)
            XCTAssertEqual(try recoveryStore(), stable)
            XCTAssertEqual(try Data(contentsOf: stable.appendingPathComponent("project.json")), originalBinding)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.path).count, 1)
        }
    }

    func testLegacyMigrationDoesNotHoldAnotherProjectsNamespaceLock() throws {
        let root = try AgentWorkspaceRoot(url: project)
        let grant = UUID().uuidString.lowercased()
        do { let lock = try root.acquireRecoveryLock(authorization: .init(grantID: grant), grantID: grant); withExtendedLifetime(lock) {} }
        let otherURL = fixture.appendingPathComponent("independent-project")
        try FileManager.default.createDirectory(at: otherURL, withIntermediateDirectories: false)
        let other = try AgentWorkspaceRoot(url: otherURL, recoveryLocation: .custom(support))
        let current = try AgentWorkspaceRoot(url: project, recoveryLocation: .custom(support))
        var otherSession: NativeAgentRecoverySession?
        let session = try current.beginRecovery(authorization: .init(grantID: grant), grantID: grant) { boundary in
            if boundary == "@beforeLegacyLock" {
                otherSession = try other.beginRecovery(authorization: .init(grantID: grant), grantID: grant)
            }
        }
        XCTAssertNotNil(otherSession)
        try otherSession?.revalidate()
        try session.revalidate()
    }

    private func git(_ arguments: [String], at directory: URL) throws -> String {
        let executable = "/Applications/Xcode.app/Contents/Developer/usr/bin/git"
        guard FileManager.default.isExecutableFile(atPath: executable) else { throw XCTSkip("Requires installed Xcode Git") }
        let home = fixture.appendingPathComponent("git-home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["--no-optional-locks", "-C", directory.path] + arguments
        process.environment = ["HOME": home.path, "XDG_CONFIG_HOME": home.path, "PATH": "/usr/bin:/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
            "GIT_AUTHOR_NAME": "Synthetic Fixture", "GIT_AUTHOR_EMAIL": "fixture@example.invalid",
            "GIT_COMMITTER_NAME": "Synthetic Fixture", "GIT_COMMITTER_EMAIL": "fixture@example.invalid"]
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw NSError(domain: "SyntheticGit", code: Int(process.terminationStatus)) }
        return String(decoding: bytes, as: UTF8.self)
    }

    func testExternalGitStatusHasNoRecoveryForOrdinaryAndLinkedWorktrees() async throws {
        _ = try git(["init", "--quiet"], at: project)
        _ = try journal(try await write(host()))
        XCTAssertEqual(try git(["status", "--porcelain=v1", "--untracked-files=all"], at: project), "?? source.txt\n")
        _ = try git(["add", "source.txt"], at: project)
        _ = try git(["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "commit", "--quiet", "-m", "Synthetic fixture"], at: project)
        let primary = project!, linked = fixture.appendingPathComponent("linked")
        _ = try git(["worktree", "add", "--quiet", "--detach", linked.path], at: primary)
        let exclude = primary.appendingPathComponent(".git/info/exclude")
        let before = try Data(contentsOf: exclude)
        project = linked
        _ = try journal(try await write(host(), path: "linked-new.txt"))
        XCTAssertEqual(try git(["status", "--porcelain=v1", "--untracked-files=all"], at: linked), "?? linked-new.txt\n")
        XCTAssertEqual(try Data(contentsOf: exclude), before)
        try assertNoProjectRecovery()
    }

    func testRecoveryOnlyProtectionDeniesSupportForFullTools() async throws {
        let result = try await write(host())
        let retained = try journal(result).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("project.json")
        let reader = try host()
        let denied = await reader.execute(.init(callID: UUID().uuidString.lowercased(), grantID: reader.grantID,
            toolName: "readFile", arguments: .init(path: retained.path)), allowOutsidePaths: true)
        XCTAssertFalse(denied.success)
    }
}
