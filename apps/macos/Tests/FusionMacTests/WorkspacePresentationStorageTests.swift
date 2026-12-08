import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class WorkspacePresentationStorageTests: XCTestCase {
    @MainActor
    func testCorruptLayoutKeepsBytesRestoresDraftsAndAcceptsFurtherSaves() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation")
        let storage = WorkspacePresentationFileStorage(rootURL: root)
        let layout = WorkspaceLayout(preset: .allThree), sceneID = UUID(), owner = LocalProfileID()
        let pane = try XCTUnwrap(layout.panes.first { $0.kind == .chat }?.id)
        let code = try XCTUnwrap(layout.panes.first { $0.kind == .code }?.id)
        let draft = try WorkspaceComposerDraft(ownerID: owner, paneID: pane, threadID: nil,
            revision: UUID(), text: "  e\u{301}\n")
        let editor = try WorkspaceRetainedEditorDraft(id: UUID(), paneID: code, name: "Untitled",
            bytes: Data("unsaved editor\n".utf8), format: .utf8)
        let scene = try WorkspaceScenePresentation(sceneID: sceneID, revision: 1, layout: layout,
            chatSelections: [.init(paneID: pane, threadID: UUID())], composerDrafts: [draft],
            retainedEditorDrafts: [editor], projectSelection: .sessionOnly)
        let initial = try WorkspacePresentationDocument(profileID: owner, revision: 1, preferredSceneID: sceneID, scenes: [scene])
        _ = try await storage.replace(initial, expecting: nil)
        let file = root.appendingPathComponent("workspace-presentation.json")
        let corrupt = Data("{interrupted write".utf8)
        try corrupt.write(to: file)
        let legacyFile = root.appendingPathComponent("editor-recovery-retained.json")
        let legacy = Data("old editor recovery file".utf8)
        try legacy.write(to: legacyFile)
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await coordinator.load()
        XCTAssertFalse(coordinator.isReadOnly)
        let session = coordinator.claim(sceneID: UUID())
        let recovered = try XCTUnwrap(session.initialPresentation)
        XCTAssertEqual(recovered.sceneID, sceneID)
        XCTAssertEqual(recovered.layout.panes.map(\.kind), [.chat, .code])
        XCTAssertEqual(recovered.layout.focusedPaneID, pane)
        XCTAssertEqual(recovered.chatSelections, [.init(paneID: pane, threadID: nil)])
        XCTAssertEqual(recovered.composerDrafts, [draft])
        XCTAssertEqual(recovered.retainedEditorDrafts, [editor])
        XCTAssertNil(recovered.projectSelection)
        var backups = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("workspace-presentation-damaged-") }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(backups.first)), corrupt)
        session.update(layout: recovered.layout, chatSelections: recovered.chatSelections, composerDrafts: [], retainedEditorDrafts: [])
        let saved = await session.flush()
        XCTAssertTrue(saved)
        try Data("a second distinct corruption".utf8).write(to: file)
        let next = try await storage.loadForStartup(ownerID: owner)
        XCTAssertTrue(next.recovered)
        XCTAssertEqual(next.document?.scenes, [], "Cleared drafts must stay cleared")
        backups = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("workspace-presentation-damaged-") }
        XCTAssertEqual(backups.count, 2)
        XCTAssertTrue(try backups.map { try Data(contentsOf: $0) }.contains(corrupt))
        XCTAssertEqual(try Data(contentsOf: legacyFile), legacy)
    }

    @MainActor
    func testFirstOpenOfOlderSchemaSeedsRecoveryWithoutAnEdit() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation")
        let storage = WorkspacePresentationFileStorage(rootURL: root)
        let owner = LocalProfileID(), sceneID = UUID(), layout = WorkspaceLayout()
        let pane = try XCTUnwrap(layout.panes.first?.id)
        let draft = try WorkspaceComposerDraft(ownerID: owner, paneID: pane, threadID: nil, revision: UUID(), text: "from 369")
        let scene = try WorkspaceScenePresentation(sceneID: sceneID, revision: 1, layout: layout,
            chatSelections: [.init(paneID: pane, threadID: nil)], composerDrafts: [draft])
        let doc = try WorkspacePresentationDocument(profileID: owner, revision: 1, preferredSceneID: sceneID, scenes: [scene])
        _ = try await storage.replace(document(owner: owner), expecting: nil)
        let file = root.appendingPathComponent("workspace-presentation.json")
        var older = try XCTUnwrap(JSONSerialization.jsonObject(with: doc.encoded()) as? [String: Any])
        older["schemaVersion"] = 4
        let oldBytes = try JSONSerialization.data(withJSONObject: older)
        try oldBytes.write(to: file)
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await coordinator.load()
        let saved = await coordinator.flush()
        XCTAssertTrue(saved)
        XCTAssertEqual(try Data(contentsOf: file), oldBytes)
        try Data([0xff]).write(to: file)
        let restored = try await storage.loadForStartup(ownerID: owner)
        XCTAssertEqual(restored.document?.scenes.first?.composerDrafts, [draft])

        // A first upgrade may encounter valid draft records next to a broken legacy layout.
        let oldRoot = fixture.root.appendingPathComponent("older")
        let firstUpgrade = WorkspacePresentationFileStorage(rootURL: oldRoot)
        _ = try await firstUpgrade.replace(document(owner: owner), expecting: nil)
        var oldScenes = try XCTUnwrap(older["scenes"] as? [[String: Any]])
        oldScenes[0]["layout"] = "damaged"
        older["scenes"] = oldScenes
        try JSONSerialization.data(withJSONObject: older).write(to: oldRoot.appendingPathComponent("workspace-presentation.json"))
        let salvaged = try await firstUpgrade.loadForStartup(ownerID: owner)
        XCTAssertTrue(salvaged.recovered)
        XCTAssertEqual(salvaged.document?.scenes.first?.composerDrafts, [draft])
    }

    func testRestartFinishesInterruptedDraftCopyAndPreservesAnUnreadableCopy() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation")
        let storage = WorkspacePresentationFileStorage(rootURL: root)
        let owner = LocalProfileID(), sceneID = UUID(), layout = WorkspaceLayout()
        let pane = try XCTUnwrap(layout.panes.first?.id)
        let draft = try WorkspaceComposerDraft(ownerID: owner, paneID: pane, threadID: nil, revision: UUID(), text: "interrupted")
        let scene = try WorkspaceScenePresentation(sceneID: sceneID, revision: 1, layout: layout,
            chatSelections: [.init(paneID: pane, threadID: nil)], composerDrafts: [draft])
        let doc = try WorkspacePresentationDocument(profileID: owner, revision: 1, preferredSceneID: sceneID, scenes: [scene])
        let failing = WorkspacePresentationFileStorage(rootURL: root) { point in
            if case .renamed = point { throw Injected.failure }
        }
        do { _ = try await failing.replace(doc, expecting: nil); XCTFail("Interrupted save was acknowledged") }
        catch { XCTAssertEqual(error as? WorkspacePresentationStorageError, .commitUncertain) }
        let repaired = try await storage.loadForStartup(ownerID: owner)
        XCTAssertEqual(repaired.document, doc)
        let copy = root.appendingPathComponent("workspace-drafts.json")
        XCTAssertEqual(try WorkspacePresentationDocument.decode(Data(contentsOf: copy)).scenes.first?.composerDrafts, [draft])
        let badCopy = Data("unreadable copy".utf8)
        try badCopy.write(to: copy)
        let degraded = try await storage.loadForStartup(ownerID: owner)
        XCTAssertTrue(degraded.recoveryUnavailable)
        XCTAssertEqual(degraded.document, doc)
        XCTAssertEqual(try Data(contentsOf: copy), badCopy)
    }

    func testFailedBackupFutureSchemaAndForeignOwnerKeepOriginal() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation")
        let storage = WorkspacePresentationFileStorage(rootURL: root)
        let original = try document()
        _ = try await storage.replace(original, expecting: nil)
        let file = root.appendingPathComponent("workspace-presentation.json")
        let failing = WorkspacePresentationFileStorage(rootURL: root) { point in
            if case .temporarySynced = point { throw Injected.failure }
        }
        let bad = Data("broken".utf8)
        try bad.write(to: file)
        do { _ = try await failing.loadForStartup(ownerID: original.profileID); XCTFail("Unverified backup allowed reset") }
        catch { }
        XCTAssertEqual(try Data(contentsOf: file), bad)
        var foreign = try XCTUnwrap(JSONSerialization.jsonObject(with: original.encoded()) as? [String: Any])
        foreign["scenes"] = "broken"
        for schema in [WorkspacePresentationDocument.currentSchemaVersion, 999] {
            foreign["schemaVersion"] = schema
            let bytes = try JSONSerialization.data(withJSONObject: foreign)
            try bytes.write(to: file)
            do { _ = try await storage.loadForStartup(ownerID: LocalProfileID()); XCTFail("Reset protected metadata") }
            catch { }
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 2)
    }

    func testMalformedSceneDoesNotHideAnotherScenesFutureLayout() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation")
        let storage = WorkspacePresentationFileStorage(rootURL: root)
        let original = try document()
        _ = try await storage.replace(original, expecting: nil)
        let file = root.appendingPathComponent("workspace-presentation.json")
        var result = try XCTUnwrap(JSONSerialization.jsonObject(with: original.encoded()) as? [String: Any])
        result["scenes"] = ["invalid scene", ["layout": ["schemaVersion": 999]]]
        let future = try JSONSerialization.data(withJSONObject: result)
        try future.write(to: file)
        do {
            _ = try await storage.loadForStartup(ownerID: original.profileID)
            XCTFail("A newer sibling layout must prevent active replacement")
        } catch {
            XCTAssertEqual(error as? WorkspacePresentationError, .unsupportedSchema)
        }
        XCTAssertEqual(try Data(contentsOf: file), future)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 2)
    }

    func testDraftCASRejectsCanonicallyEquivalentButByteDifferentPrior() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let storage = WorkspacePresentationFileStorage(rootURL: fixture.root.appendingPathComponent("presentation"))
        let owner = LocalProfileID(), sceneID = UUID(), revision = UUID(), layout = WorkspaceLayout()
        let pane = try XCTUnwrap(layout.panes.first(where: { $0.kind == .chat })?.id)
        func value(_ text: String, _ generation: UInt64) throws -> WorkspacePresentationDocument {
            try .init(profileID: owner, revision: generation, preferredSceneID: sceneID, scenes: [
                .init(sceneID: sceneID, revision: generation, layout: layout,
                    chatSelections: [.init(paneID: pane, threadID: nil)], composerDrafts: [
                        .init(ownerID: owner, paneID: pane, threadID: nil, revision: revision, text: text)
                    ])
            ])
        }
        let original = try value("e\u{301}", 1)
        let inserted = try await storage.replace(original, expecting: nil)
        XCTAssertTrue(inserted)
        let wrongPrior = try value("é", 1)
        let replaced = try await storage.replace(value("replacement", 2), expecting: wrongPrior)
        XCTAssertFalse(replaced)
        let after = try await storage.load()
        XCTAssertEqual(after, original)
        XCTAssertEqual(Array(try XCTUnwrap(after?.scenes.first?.composerDrafts.first?.text).utf8), Array("e\u{301}".utf8))
    }

    private enum Injected: Error { case failure }

    private func document(owner: LocalProfileID = LocalProfileID(), revision: UInt64 = 1) throws -> WorkspacePresentationDocument {
        try WorkspacePresentationDocument(profileID: owner, revision: revision, preferredSceneID: nil, scenes: [])
    }

    func testAbsentLoadDoesNotCreateDirectoryOrCoordination() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation"), budget = ProjectResourceBudget()
        let storage = WorkspacePresentationFileStorage(rootURL: root, budget: budget)
        let absent = try await storage.load()
        XCTAssertNil(absent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let empty = try await storage.load()
        XCTAssertNil(empty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testRoundtripRetainsLayoutAndSelectionsAndPrivatePermissions() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation"), budget = ProjectResourceBudget()
        let storage = WorkspacePresentationFileStorage(rootURL: root, budget: budget)
        let layout = WorkspaceLayout(preset: .twoChats), sceneID = UUID()
        let scene = try WorkspaceScenePresentation(sceneID: sceneID, revision: 1, layout: layout,
            chatSelections: layout.panes.enumerated().map { index, pane in
                WorkspaceChatSelection(paneID: pane.id, threadID: index == 0 ? UUID() : nil)
            })
        let original = try WorkspacePresentationDocument(profileID: LocalProfileID(), revision: 1,
            preferredSceneID: sceneID, scenes: [scene])
        let inserted = try await storage.replace(original, expecting: nil)
        XCTAssertTrue(inserted)
        let loaded = try await storage.load()
        XCTAssertEqual(loaded, original)
        for (name, mode) in [("", 0o700), ("workspace-presentation.json", 0o600), (".workspace-presentation.lock", 0o600)] {
            let path = name.isEmpty ? root.path : root.appendingPathComponent(name).path
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, mode)
        }
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testExactPriorCASRejectsStaleAndDifferentProfileWithoutOverwrite() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation")
        let one = WorkspacePresentationFileStorage(rootURL: root), two = WorkspacePresentationFileStorage(rootURL: root)
        let first = try document(), next = try document(owner: first.profileID, revision: 2)
        let inserted = try await one.replace(first, expecting: nil)
        let replaced = try await two.replace(next, expecting: first)
        let stale = try await one.replace(next, expecting: first)
        XCTAssertTrue(inserted); XCTAssertTrue(replaced); XCTAssertFalse(stale)
        let absentExpectation = try await one.replace(first, expecting: nil)
        XCTAssertFalse(absentExpectation)
        do { _ = try await one.replace(document(), expecting: nil); XCTFail("Reassigned profile") }
        catch { XCTAssertEqual(error as? WorkspacePresentationStorageError, .ownerConflict) }
        let loaded = try await one.load()
        XCTAssertEqual(loaded, next)
    }

    func testIndependentActorsHaveOnlyOneConditionalWinner() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation"), first = try document()
        let one = WorkspacePresentationFileStorage(rootURL: root), two = WorkspacePresentationFileStorage(rootURL: root)
        _ = try await one.replace(first, expecting: nil)
        let next = try document(owner: first.profileID, revision: 2)
        async let a = one.replace(next, expecting: first)
        async let b = two.replace(next, expecting: first)
        let (aResult, bResult) = try await (a, b)
        XCTAssertEqual([aResult, bResult].filter { $0 }.count, 1)
        let loaded = try await one.load()
        XCTAssertEqual(loaded, next)
    }

    func testInvalidFirstAndSkippedRevisionsCannotCreateOrChangeStorage() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation"), first = try document()
        let storage = WorkspacePresentationFileStorage(rootURL: root)
        do { _ = try await storage.replace(document(owner: first.profileID, revision: 2), expecting: nil); XCTFail("First revision was not one") }
        catch { XCTAssertEqual(error as? WorkspacePresentationStorageError, .invalidRevision) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        _ = try await storage.replace(first, expecting: nil)
        for revision in [UInt64(1), 3] {
            do { _ = try await storage.replace(document(owner: first.profileID, revision: revision), expecting: first); XCTFail("Invalid revision accepted") }
            catch { XCTAssertEqual(error as? WorkspacePresentationStorageError, .invalidRevision) }
        }
        let loaded = try await storage.load()
        XCTAssertEqual(loaded, first)
    }

    func testMalformedFutureDuplicateAndOversizedDocumentsArePreserved() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation"), first = try document()
        let storage = WorkspacePresentationFileStorage(rootURL: root)
        _ = try await storage.replace(first, expecting: nil)
        let file = root.appendingPathComponent("workspace-presentation.json")
        let valid = String(decoding: try first.encoded(), as: UTF8.self)
        let schema = "\"schemaVersion\":\(WorkspacePresentationDocument.currentSchemaVersion)"
        let inputs = [Data("broken".utf8),
            Data(valid.replacingOccurrences(of: schema, with: "\"schemaVersion\":99").utf8),
            Data(valid.replacingOccurrences(of: schema, with: "\(schema),\(schema)").utf8),
            Data(repeating: 32, count: WorkspacePresentationDocument.maximumBytes + 1)]
        for bytes in inputs {
            try bytes.write(to: file)
            do { _ = try await storage.load(); XCTFail("Invalid metadata loaded") } catch { }
            do { _ = try await storage.replace(document(owner: first.profileID, revision: 2), expecting: first); XCTFail("Invalid metadata overwritten") } catch { }
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }

    func testDocumentWithoutCoordinationIsNotRepaired() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation"), first = try document()
        let storage = WorkspacePresentationFileStorage(rootURL: root)
        _ = try await storage.replace(first, expecting: nil)
        let lock = root.appendingPathComponent(".workspace-presentation.lock")
        try FileManager.default.removeItem(at: lock)
        do { _ = try await storage.replace(document(owner: first.profileID, revision: 2), expecting: first); XCTFail("Missing lock repaired") }
        catch { XCTAssertEqual(error as? WorkspacePresentationStorageError, .unsafeStorage) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: lock.path))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("workspace-presentation.json")), try first.encoded())
    }

    func testSymlinkLeafAndDocumentAreNeverFollowed() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation"), target = fixture.root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: target)
        let storage = WorkspacePresentationFileStorage(rootURL: root), first = try document()
        do { _ = try await storage.replace(first, expecting: nil); XCTFail("Followed leaf symlink") } catch { }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])
        try FileManager.default.removeItem(at: root)
        _ = try await storage.replace(first, expecting: nil)
        let file = root.appendingPathComponent("workspace-presentation.json"), outside = target.appendingPathComponent("external")
        let bytes = Data("untouched".utf8)
        try bytes.write(to: outside)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        do { _ = try await storage.replace(document(owner: first.profileID, revision: 2), expecting: first); XCTFail("Followed document symlink") } catch { }
        XCTAssertEqual(try Data(contentsOf: outside), bytes)
    }

    func testUnsafeModeAndHardlinkAreRejected() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation"), first = try document()
        let storage = WorkspacePresentationFileStorage(rootURL: root)
        _ = try await storage.replace(first, expecting: nil)
        let file = root.appendingPathComponent("workspace-presentation.json")
        XCTAssertEqual(chmod(file.path, mode_t(0o644)), 0)
        do { _ = try await storage.load(); XCTFail("Unsafe mode admitted") }
        catch { XCTAssertEqual(error as? WorkspacePresentationStorageError, .unsafeStorage) }
        XCTAssertEqual(chmod(file.path, mode_t(0o600)), 0)
        let alias = fixture.root.appendingPathComponent("alias")
        XCTAssertEqual(link(file.path, alias.path), 0)
        do { _ = try await storage.load(); XCTFail("Hardlink admitted") }
        catch { XCTAssertEqual(error as? WorkspacePresentationStorageError, .unsafeStorage) }
    }

    func testFailureBeforeRenamePreservesOldDocumentAndRemovesTemporary() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation"), first = try document(), budget = ProjectResourceBudget()
        let storage = WorkspacePresentationFileStorage(rootURL: root, budget: budget)
        _ = try await storage.replace(first, expecting: nil)
        let failing = WorkspacePresentationFileStorage(rootURL: root, budget: budget) { point in
            if case .temporarySynced = point { throw Injected.failure }
        }
        do { _ = try await failing.replace(document(owner: first.profileID, revision: 2), expecting: first); XCTFail("Ignored injected failure") } catch { }
        let loaded = try await storage.load()
        XCTAssertEqual(loaded, first)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)),
            Set(["workspace-presentation.json", ".workspace-presentation.lock"]))
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testFailureAfterRenameReportsUncertainAndReloadFindsReplacement() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation"), first = try document()
        let storage = WorkspacePresentationFileStorage(rootURL: root)
        _ = try await storage.replace(first, expecting: nil)
        let next = try document(owner: first.profileID, revision: 2)
        let failing = WorkspacePresentationFileStorage(rootURL: root) { point in
            if case .renamed = point { throw Injected.failure }
        }
        do { _ = try await failing.replace(next, expecting: first); XCTFail("Claimed certain commit") }
        catch { XCTAssertEqual(error as? WorkspacePresentationStorageError, .commitUncertain) }
        let loaded = try await storage.load()
        XCTAssertEqual(loaded, next)
        let staleRetry = try await storage.replace(next, expecting: first)
        XCTAssertFalse(staleRetry)
    }

    func testReplacedLeafDuringWriteIsRejectedBeforeRename() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation"), retired = fixture.root.appendingPathComponent("retired")
        let first = try document(), storage = WorkspacePresentationFileStorage(rootURL: root)
        _ = try await storage.replace(first, expecting: nil)
        let failing = WorkspacePresentationFileStorage(rootURL: root) { point in
            if case .temporarySynced = point {
                try FileManager.default.moveItem(at: root, to: retired)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
        }
        do { _ = try await failing.replace(document(owner: first.profileID, revision: 2), expecting: first); XCTFail("Committed to displaced owner") }
        catch { XCTAssertEqual(error as? WorkspacePresentationStorageError, .unsafeStorage) }
        XCTAssertEqual(try Data(contentsOf: retired.appendingPathComponent("workspace-presentation.json")), try first.encoded())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testContendedLockTimesOutWithoutWriting() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation"), first = try document(), budget = ProjectResourceBudget()
        let storage = WorkspacePresentationFileStorage(rootURL: root, budget: budget)
        _ = try await storage.replace(first, expecting: nil)
        let fd = open(root.appendingPathComponent(".workspace-presentation.lock").path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else { return }
        defer { _ = flock(fd, LOCK_UN); Darwin.close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        do { _ = try await storage.replace(document(owner: first.profileID, revision: 2), expecting: first); XCTFail("Bypassed coordination lock") }
        catch { XCTAssertEqual(error as? WorkspacePresentationStorageError, .lockTimedOut) }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("workspace-presentation.json")), try first.encoded())
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
    }

    func testReplacedCoordinationFileDuringWriteIsRejected() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation"), first = try document()
        let storage = WorkspacePresentationFileStorage(rootURL: root)
        _ = try await storage.replace(first, expecting: nil)
        let lock = root.appendingPathComponent(".workspace-presentation.lock")
        let failing = WorkspacePresentationFileStorage(rootURL: root) { point in
            if case .temporarySynced = point {
                try FileManager.default.removeItem(at: lock)
                let fd = open(lock.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
                guard fd >= 0 else { throw Injected.failure }
                Darwin.close(fd)
            }
        }
        do { _ = try await failing.replace(document(owner: first.profileID, revision: 2), expecting: first); XCTFail("Used replaced lock") }
        catch { XCTAssertEqual(error as? WorkspacePresentationStorageError, .unsafeStorage) }
        let loaded = try await storage.load()
        XCTAssertEqual(loaded, first)
    }
}
