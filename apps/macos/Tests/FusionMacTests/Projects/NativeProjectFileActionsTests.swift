import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeProjectFileActionsTests: XCTestCase {
    func testPickerPrivacyMarkerIsExcludedOnlyForTheExplicitImportSource() throws {
        func names(_ values: String...) -> [UInt8] { values.flatMap { Array($0.utf8) + [0] } }
        let marker = "com.apple.macl", provenance = "com.apple.provenance"
        XCTAssertFalse(try NativeAgentFileMetadata.provenancePresent(in: names(marker), stripPickerMarker: true))
        XCTAssertTrue(try NativeAgentFileMetadata.provenancePresent(in: names(marker, provenance), stripPickerMarker: true))
        XCTAssertTrue(try NativeAgentFileMetadata.provenancePresent(in: names(provenance), stripPickerMarker: false))
        XCTAssertThrowsError(try NativeAgentFileMetadata.provenancePresent(in: names(marker), stripPickerMarker: false))
        for attributes in [names(marker, "com.apple.FinderInfo"), names(marker, "com.apple.macl.shadow"), names(marker, marker)] {
            XCTAssertThrowsError(try NativeAgentFileMetadata.provenancePresent(in: attributes, stripPickerMarker: true))
        }
    }

    func testCreateFileAndFolderTakeRecoverableCheckpoints() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        for (name, directory) in [("new.bin", false), ("new-folder", true)] {
            let path = try ProjectRelativePath.checkpointPath(name)
            let plan = try await fixture.session.plan(.create(path: path, directory: directory))
            XCTAssertFalse(plan.needsConfirmation)
            try await fixture.session.apply(plan, confirmed: false)
            let saved = try await fixture.session.list()
            let entry = try XCTUnwrap(saved.first { $0.paths == [path] })
            XCTAssertTrue(entry.isVerified)
            let preview = try await fixture.session.preview(id: entry.id)
            XCTAssertEqual(preview.first?.current.isDirectory, directory)
            XCTAssertFalse(preview.contains(where: \.conflict))
            try await fixture.session.restore(preview)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(name).path))
        }
    }

    func testConfirmedFolderRenameAndRollbackKeepBinaryBytesAndEmptyFolders() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let folder = fixture.root.appendingPathComponent("before")
        let empty = folder.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let contents = Data([255, 0, 1, 231])
        try contents.write(to: folder.appendingPathComponent("binary"))
        let before = try ProjectRelativePath.checkpointPath("before")
        let after = try ProjectRelativePath.checkpointPath("after")
        let plan = try await fixture.session.plan(.rename(path: before, identity: Fixture.identity(folder), destination: after))
        XCTAssertTrue(plan.needsConfirmation)
        do { try await fixture.session.apply(plan, confirmed: false); XCTFail("Rename requires confirmation") }
        catch NativeProjectCheckpointSession.FileActionFailure.confirmationRequired {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        try await fixture.session.apply(plan, confirmed: true)
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("after/binary")), contents)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        let checkpoints = try await fixture.session.list()
        let saved = try XCTUnwrap(checkpoints.first)
        let preview = try await fixture.session.preview(id: saved.id)
        XCTAssertFalse(preview.contains(where: \.conflict))
        try await fixture.session.restore(preview)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("binary")), contents)
        XCTAssertTrue(FileManager.default.fileExists(atPath: empty.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("after").path))
    }

    func testConfirmedTrashMovesOriginalToTrashAndCheckpointRestoresBytes() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let path = try ProjectRelativePath.checkpointPath("discard.bin")
        let url = fixture.root.appendingPathComponent("discard.bin")
        let bytes = Data([4, 12, 20, 0])
        try bytes.write(to: url)
        let original = try Fixture.identity(url)
        let plan = try await fixture.session.plan(.trash(path: path, identity: original))
        do { try await fixture.session.apply(plan, confirmed: false); XCTFail("Trash requires confirmation") }
        catch NativeProjectCheckpointSession.FileActionFailure.confirmationRequired {}
        try await fixture.session.apply(plan, confirmed: true)
        let trashItem = fixture.trash.appendingPathComponent("discard.bin")
        XCTAssertEqual(try Fixture.identity(trashItem), original)
        XCTAssertEqual(try Data(contentsOf: trashItem), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let checkpoints = try await fixture.session.list()
        let saved = try XCTUnwrap(checkpoints.first)
        try await fixture.session.restore(try await fixture.session.preview(id: saved.id))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(try Data(contentsOf: trashItem), bytes)
    }

    func testTrashRefusalReturnsOriginalAndNeverDisplacesAConcurrentReplacement() async throws {
        for replace in [false, true] {
            let fixture = try Fixture(recycle: { staged in
                if replace {
                    let root = staged.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                    try? Data([5]).write(to: root.appendingPathComponent("project/refused.bin"), options: .withoutOverwriting)
                }
                return false
            })
            defer { fixture.remove() }
            let original = fixture.root.appendingPathComponent("refused.bin")
            try Data([2]).write(to: original)
            let identity = try Fixture.identity(original)
            let plan = try await fixture.session.plan(.trash(path: .checkpointPath("refused.bin"), identity: identity))
            do {
                try await fixture.session.apply(plan, confirmed: true)
                XCTFail("Refused Finder move must fail visibly")
            } catch NativeProjectCheckpointSession.FileActionFailure.trashUnavailable {
                XCTAssertFalse(replace)
                XCTAssertEqual(try Fixture.identity(original), identity)
                XCTAssertEqual(try Data(contentsOf: original), Data([2]))
            } catch NativeProjectCheckpointSession.FileActionFailure.trashRecoveryPreserved(let recovery) {
                XCTAssertTrue(replace)
                XCTAssertEqual(try Data(contentsOf: original), Data([5]))
                let retained = URL(fileURLWithPath: recovery)
                XCTAssertEqual(try Fixture.identity(retained), identity)
                XCTAssertEqual(try Data(contentsOf: retained), Data([2]))
            }
        }
    }

    func testImportPreviewsFullTreeAndExportMirrorsItWithoutReplacing() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let source = fixture.outside.appendingPathComponent("incoming")
        let empty = source.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let bytes = Data([24, 255, 0, 68])
        try bytes.write(to: source.appendingPathComponent("binary"))
        let path = try ProjectRelativePath.checkpointPath("incoming")
        let plan = try await fixture.session.plan(.importCopy(source: source, destination: path))
        XCTAssertTrue(plan.needsConfirmation)
        XCTAssertTrue(plan.summary.contains("3 items"))
        XCTAssertTrue(plan.summary.contains("4 bytes"))
        do { try await fixture.session.apply(plan, confirmed: false); XCTFail("Import requires review") }
        catch NativeProjectCheckpointSession.FileActionFailure.confirmationRequired {}
        try await fixture.session.apply(plan, confirmed: true)
        let copied = fixture.root.appendingPathComponent("incoming")
        XCTAssertEqual(try Data(contentsOf: copied.appendingPathComponent("binary")), bytes)
        XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("binary")), bytes)
        let destination = fixture.outside.appendingPathComponent("exports")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let export = try await fixture.session.plan(.exportCopy(path: path, identity: Fixture.identity(copied), directory: destination))
        XCTAssertFalse(export.changesProject)
        try await fixture.session.apply(export, confirmed: false)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("incoming/binary")), bytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("incoming/empty").path))
        do { try await fixture.session.apply(export, confirmed: false); XCTFail("Export must not replace a file") }
        catch NativeProjectCheckpointSession.FileActionFailure.destinationExists {}
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("incoming/binary")), bytes)
    }

    func testLargeImportAndVanishedSourceNeverPublishPartialCopies() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let source = fixture.outside.appendingPathComponent("incoming")
        let path = try ProjectRelativePath.checkpointPath("incoming")
        try Data(repeating: 19, count: NativeProjectCheckpointFiles.maximumFileBytes + 1).write(to: source)
        do { _ = try await fixture.session.plan(.importCopy(source: source, destination: path)); XCTFail("No truncation") }
        catch NativeProjectCheckpointFiles.Failure.tooLarge {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path), [])
        try Data([3, 4]).write(to: source)
        let plan = try await fixture.session.plan(.importCopy(source: source, destination: path))
        try FileManager.default.removeItem(at: source)
        do { try await fixture.session.apply(plan, confirmed: true); XCTFail("Vanished source") }
        catch NativeProjectCheckpointSession.FileActionFailure.sourceChanged {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path), [])
    }

    func testAPFSDataAliasCannotActAsAnExternalCopyDestinationOrSource() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let source = fixture.root.appendingPathComponent("local.bin")
        let destination = fixture.root.appendingPathComponent("nested")
        try Data([12]).write(to: source)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        func alias(_ url: URL) -> URL { URL(fileURLWithPath: "/System/Volumes/Data" + url.path) }
        XCTAssertEqual(try Fixture.identity(alias(destination)), try Fixture.identity(destination))
        let path = try ProjectRelativePath.checkpointPath("local.bin")
        do {
            _ = try await fixture.session.plan(.exportCopy(path: path, identity: Fixture.identity(source), directory: alias(destination)))
            XCTFail("An alias of a project descendant is not an external destination")
        } catch NativeProjectCheckpointSession.FileActionFailure.outsideProjectRequired {}
        do {
            _ = try await fixture.session.plan(.importCopy(source: alias(source), destination: .checkpointPath("new.bin")))
            XCTFail("An alias of a project file is not an external source")
        } catch NativeProjectCheckpointSession.FileActionFailure.outsideProjectRequired {}
    }

    func testOutsideLinksAndSwappedParentAreRefused() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        for relative in ["/absolute", "../outside", "parent/../outside"] {
            XCTAssertThrowsError(try ProjectRelativePath.checkpointPath(relative))
        }
        let parent = fixture.root.appendingPathComponent("parent")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        let path = try ProjectRelativePath.checkpointPath("parent/untouched")
        let plan = try await fixture.session.plan(.create(path: path, directory: false))
        let moved = fixture.outside.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: parent, to: moved)
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: moved)
        do { try await fixture.session.apply(plan, confirmed: false); XCTFail("The parent was replaced") }
        catch {}
        do { _ = try await fixture.session.plan(.create(path: path, directory: false)); XCTFail("Do not follow links") }
        catch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: moved.path), [])
    }

    func testOccupiedDestinationAndLateWriteFailuresPreserveTree() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let fd = open(fixture.root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        let path = try ProjectRelativePath.checkpointPath("incoming.bin")
        let target = NativeProjectCheckpointFile(path: path, data: Data([9, 20]), mode: 0o600, groupID: getegid())
        let before = NativeProjectCheckpointFile(path: path, data: nil, mode: nil)
        let identity = try Fixture.identity(fixture.root)
        for error in [NativeProjectCheckpointFiles.Failure.diskFull, .permissionDenied] {
            XCTAssertThrowsError(try NativeProjectCheckpointFiles.restore(root: fd, expectedRoot: identity,
                target: target, expectedCurrent: before, retainNewProvenance: true,
                admitPublication: { _ in throw error })) {
                    XCTAssertEqual($0 as? NativeProjectCheckpointFiles.Failure, error)
                }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path), [])
        }
        try Data([42]).write(to: fixture.root.appendingPathComponent("incoming.bin"))
        XCTAssertThrowsError(try NativeProjectCheckpointFiles.restore(root: fd, expectedRoot: identity,
            target: target, expectedCurrent: before))
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("incoming.bin")), Data([42]))
    }

    func testStagedDirectoryIsReportedAndRetainedOnLateDiskFailure() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let bytes = Data([21, 99])
        try bytes.write(to: fixture.outside.appendingPathComponent("synthetic"))
        let from = open(fixture.outside.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        let to = open(fixture.root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        XCTAssertGreaterThanOrEqual(from, 0)
        XCTAssertGreaterThanOrEqual(to, 0)
        defer { close(from); close(to) }
        let snapshot = try NativeProjectCheckpointTree.capture(directory: from, check: {})
        let path = try ProjectRelativePath.checkpointPath("incoming")
        let target = NativeProjectCheckpointFile(path: path, data: snapshot, mode: 0o700, groupID: getegid(), isDirectory: true)
        let before = NativeProjectCheckpointFile(path: path, data: nil, mode: nil)
        do {
            _ = try NativeProjectCheckpointFiles.restore(root: to, expectedRoot: Fixture.identity(fixture.root),
                target: target, expectedCurrent: before, retainNewProvenance: true,
                admitPublication: { _ in throw NativeProjectCheckpointFiles.Failure.diskFull })
            XCTFail("A failed publication must retain the staged directory")
        } catch NativeProjectCheckpointFiles.Failure.stagingPreserved(let recovered, let reason) {
            XCTAssertTrue(reason.contains("space"))
            XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent(recovered.checkpointDisplayPath)
                .appendingPathComponent("synthetic")), bytes)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("incoming").path))
    }

    private struct Fixture {
        let scratch: URL
        let root: URL
        let outside: URL
        let trash: URL
        let session: NativeProjectCheckpointSession

        init(recycle: (@MainActor @Sendable (URL) async -> Bool)? = nil) throws {
            scratch = URL(fileURLWithPath: "/private/tmp/fusion-file-actions-" + UUID().uuidString)
            root = scratch.appendingPathComponent("project")
            outside = scratch.appendingPathComponent("outside")
            trash = scratch.appendingPathComponent("trash")
            for folder in [root, outside, trash] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
                grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: try Self.identity(root),
                displayName: "fixture", persistence: .sessionOnly)
            session = try NativeProjectCheckpointSession(url: root, selection: selection,
                store: NativeProjectCheckpointStore(rootURL: scratch.appendingPathComponent("ledger")),
                recycle: recycle ?? { [trash] file in
                    do {
                        try FileManager.default.moveItem(at: file, to: trash.appendingPathComponent(file.lastPathComponent))
                        return true
                    } catch {
                        return false
                    }
                })
        }

        static func identity(_ url: URL) throws -> ProjectFileIdentity {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw POSIXError(.ENOENT) }
            return try ProjectDescriptorIdentity(metadata: info).fileIdentity
        }

        func remove() { try? FileManager.default.removeItem(at: scratch) }
    }
}
