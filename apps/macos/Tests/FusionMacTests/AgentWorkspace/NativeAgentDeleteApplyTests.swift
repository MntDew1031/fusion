import Darwin
import Foundation
import XCTest
@testable import FusionMac

/// Local recycler fixtures use disposable directories. The opt-in system recycler
/// case moves only the file and folder it created for that test.
final class NativeAgentDeleteApplyTests: XCTestCase {
    private var root: URL!
    private var project: URL { root.appendingPathComponent("project", isDirectory: true) }
    private var recovery: URL { root.appendingPathComponent("recovery", isDirectory: true) }
    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/private/tmp/FusionAgentDeleteApply-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    private func request(_ host: NativeAgentWorkspaceHost, _ path: String) -> NativeWorkspaceToolCall {
        .init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
              toolName: "trashPath", arguments: .init(path: path))
    }
    private func text(_ path: URL) throws -> String { try String(contentsOf: path, encoding: .utf8) }

    func testApprovedFolderMovesOnlyExactReviewedTreeAndRetainsCompleteRecoverySnapshot() async throws {
        let folder = project.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("empty"), withIntermediateDirectories: false)
        let first = Data("full first contents\n".utf8), binary = Data([0, 255, 1])
        try first.write(to: folder.appendingPathComponent("first.txt"))
        try binary.write(to: folder.appendingPathComponent("binary"))
        let recycler = DeleteLocalRecycler(destination: root.appendingPathComponent("synthetic-trash"))
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, recoveryLocation: .custom(recovery),
            deleteRecycler: { await recycler.recycle($0) })
        let review = try await host.prepareMutation(request(host, "folder"))
        let inventory = try XCTUnwrap(review.deleteReview)
        XCTAssertEqual(inventory.fileCount, 2); XCTAssertEqual(inventory.directoryCount, 2)
        XCTAssertEqual(inventory.byteCount, first.count + binary.count)
        XCTAssertEqual(inventory.entries.first { $0.path == "folder/binary" }?.contentEncoding, .base64)
        XCTAssertEqual(inventory.entries.first { $0.path == "folder/binary" }?.content, binary.base64EncodedString())
        XCTAssertEqual(inventory.scopeDigest.count, 64)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recovery.path), "Review must not prepare any recovery stage")
        let result = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertTrue(result.success, result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        let calls = await recycler.calls
        XCTAssertEqual(calls.count, 1)
        let staged = try XCTUnwrap(calls.first)
        XCTAssertTrue(staged.path.hasPrefix(recovery.path + "/"))
        let trashed = root.appendingPathComponent("synthetic-trash")
        XCTAssertEqual(try Data(contentsOf: trashed.appendingPathComponent("first.txt")), first)
        XCTAssertEqual(try Data(contentsOf: trashed.appendingPathComponent("binary")), binary)
        XCTAssertTrue(FileManager.default.fileExists(atPath: trashed.appendingPathComponent("empty").path))
        let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        XCTAssertEqual(receipt["operation"] as? String, "trashPath")
        XCTAssertEqual(receipt["status"] as? String, "verified")
        XCTAssertEqual(receipt["fileCount"] as? Int, 2)
        XCTAssertEqual(receipt["directoryCount"] as? Int, 2)
        XCTAssertEqual(receipt["byteCount"] as? Int, first.count + binary.count)
        XCTAssertNil(receipt["scopeDigest"])
        let logicalJournal = try XCTUnwrap(receipt["recoveryPath"] as? String)
        XCTAssertTrue(logicalJournal.hasPrefix(AgentWorkspaceRoot.recoveryArchiveName + "/"))
        let journal = staged.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(logicalJournal)
        let backup = try JSONDecoder().decode([NativeAgentDeleteRecord].self,
            from: Data(contentsOf: journal.appendingPathComponent("original-tree.json")))
        XCTAssertEqual(backup.map(\.path), inventory.entries.map(\.path))
        XCTAssertEqual(backup.first { $0.path == "folder/first.txt" }?.bytes, first)
        XCTAssertEqual(backup.first { $0.path == "folder/binary" }?.bytes, binary)
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.appendingPathComponent("verified.json").path))
        let replay = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertFalse(replay.success)
        let afterReplay = await recycler.calls
        XCTAssertEqual(afterReplay.count, 1)
    }

    func testEditedBytesDuringRecycleNeverReceiveVerifiedReceipt() async throws {
        let folder = project.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let original = Data("before".utf8)
        let changed = Data("during".utf8)
        try original.write(to: folder.appendingPathComponent("note.txt"))
        let destination = root.appendingPathComponent("synthetic-trash", isDirectory: true)
        let recycler = DeleteLocalRecycler(destination: destination, replacementBytes: changed)
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, recoveryLocation: .custom(recovery),
            deleteRecycler: { await recycler.recycle($0) })
        let review = try await host.prepareMutation(request(host, "folder"))
        let result = await host.commitMutationWithSettlement(reviewID: review.id,
            authorization: try .init(grantID: host.grantID))
        XCTAssertFalse(result.toolResult.success, result.toolResult.output)
        XCTAssertTrue(result.toolResult.output.contains("may have moved"), result.toolResult.output)
        XCTAssertTrue(result.toolResult.output.contains("Do not retry automatically"), result.toolResult.output)
        XCTAssertFalse(result.needsFreshDeleteReview)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("note.txt")), changed)

        let calls = await recycler.calls
        XCTAssertEqual(calls.count, 1)
        let staging = try XCTUnwrap(calls.first).deletingLastPathComponent()
        let archive = staging.deletingLastPathComponent().appendingPathComponent(AgentWorkspaceRoot.recoveryArchiveName)
        let archived = archive.appendingPathComponent(staging.lastPathComponent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archived.path), "Unverified deletion must stay active")
        let journal = FileManager.default.fileExists(atPath: staging.path) ? staging : archived
        let backup = try JSONDecoder().decode([NativeAgentDeleteRecord].self,
            from: Data(contentsOf: journal.appendingPathComponent("original-tree.json")))
        XCTAssertEqual(backup.first { $0.path == "folder/note.txt" }?.bytes, original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.appendingPathComponent("verified.json").path))
    }

    func testApprovedFolderCanBeVerifiedWhenItsTrashParentCannotBeOpened() async throws {
        let folder = project.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let bytes = Data("reviewed folder member\n".utf8)
        try bytes.write(to: folder.appendingPathComponent("member.txt"))
        let trash = root.appendingPathComponent("search-only-trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
        XCTAssertEqual(chmod(trash.path, 0o300), 0)
        defer { _ = chmod(trash.path, 0o700) }
        let read = open(trash.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if read >= 0 { Darwin.close(read) }
        XCTAssertEqual(read, -1, "The fixture must permit pathname lookup but deny opening the parent for listing.")
        let destination = trash.appendingPathComponent("recycled", isDirectory: true)
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, recoveryLocation: .custom(recovery),
            deleteRecycler: { item in
                renamex_np(item.path, destination.path, UInt32(RENAME_EXCL)) == 0 ? destination : nil
            })
        let review = try await host.prepareMutation(request(host, "folder"))
        let result = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("member.txt")), bytes)
        XCTAssertTrue(result.success, result.output)
    }

    func testRealRecyclerVerifiesOwnedFileAndFolderWithoutOpeningTrashParent() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_TEST_REAL_TRASH"] == "1" else {
            throw XCTSkip("The supervised recycler check uses only made-up files and the real macOS Trash.")
        }
        for name in ["fixture.txt", "fixture-folder"] {
            let original = project.appendingPathComponent(name)
            let isDirectory = name == "fixture-folder"
            if isDirectory { try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false) }
            let bytes = Data("Made-up Fusion recycler evidence for \(name).\n".utf8)
            let file = isDirectory ? original.appendingPathComponent("member.txt") : original
            try bytes.write(to: file)
            let recycler = RealDeleteRecycler()
            let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, recoveryLocation: .custom(recovery),
                deleteRecycler: { await recycler.recycle($0) })
            let review = try await host.prepareMutation(request(host, name))
            let result = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
            guard let destination = await recycler.destination else {
                XCTFail("macOS did not return the moved \(name) fixture")
                continue
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
            let movedFile = isDirectory ? destination.appendingPathComponent("member.txt") : destination
            XCTAssertEqual(try Data(contentsOf: movedFile), bytes)
            guard result.success else {
                XCTFail("\(name): \(result.output)")
                continue
            }
            let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            XCTAssertEqual(receipt["status"] as? String, "verified")
            XCTAssertEqual(receipt["directoryCount"] as? Int, isDirectory ? 1 : 0)
            XCTAssertEqual(receipt["fileCount"] as? Int, 1)
        }
    }

    func testUnavailableTrashPreservesExactStagedItemAndDoesNotClaimVerified() async throws {
        try Data("keep all bytes".utf8).write(to: project.appendingPathComponent("file"))
        let recycler = DeleteLocalRecycler(destination: nil)
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, recoveryLocation: .custom(recovery),
            deleteRecycler: { await recycler.recycle($0) })
        let review = try await host.prepareMutation(request(host, "file"))
        let result = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertFalse(result.success)
        XCTAssertTrue(result.output.contains("private recovery"))
        XCTAssertTrue(result.output.contains("Do not retry automatically"))
        let calls = await recycler.calls
        let staged = try XCTUnwrap(calls.first)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(try text(staged), "keep all bytes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.deletingLastPathComponent().appendingPathComponent("verified.json").path))
    }

    func testAfterMoveTreeChangeNeverReachesRecyclerAndPreservesLateWork() async throws {
        let folder = project.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("original".utf8).write(to: folder.appendingPathComponent("item"))
        // A retained descriptor is not needed for this local fixture: locate only our own journal after its move.
        let ownRecovery = recovery
        let recycler = DeleteLocalRecycler(destination: nil)
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, recoveryLocation: .custom(recovery),
            mutationCheckpoint: { boundary in
                if case .afterCommit = boundary {
                    let items = try XCTUnwrap(FileManager.default.enumerator(at: ownRecovery, includingPropertiesForKeys: nil))
                    let staged = try XCTUnwrap(items.allObjects.compactMap { $0 as? URL }.first { $0.lastPathComponent == "deleted" })
                    try Data("late work".utf8).write(to: staged.appendingPathComponent("new"))
                }
            }, deleteRecycler: { await recycler.recycle($0) })
        let review = try await host.prepareMutation(request(host, "folder"))
        let result = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertFalse(result.success)
        let calls = await recycler.calls
        XCTAssertTrue(calls.isEmpty)
        let items = try XCTUnwrap(FileManager.default.enumerator(at: recovery, includingPropertiesForKeys: nil))
        let staged = try XCTUnwrap(items.allObjects.compactMap { $0 as? URL }.first { $0.lastPathComponent == "deleted" })
        XCTAssertEqual(try text(staged.appendingPathComponent("item")), "original")
        XCTAssertEqual(try text(staged.appendingPathComponent("new")), "late work")
    }

    func testReplacedRecoveryLockBeforeMoveNeverReachesRecyclerOrRemovesSource() async throws {
        try Data("source remains".utf8).write(to: project.appendingPathComponent("file"))
        let ownRecovery = recovery, retainedLock = root.appendingPathComponent("retained-lock")
        let recycler = DeleteLocalRecycler(destination: nil)
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, recoveryLocation: .custom(recovery),
            mutationCheckpoint: { boundary in
                if case .recoveryReady = boundary {
                    let items = try XCTUnwrap(FileManager.default.enumerator(at: ownRecovery, includingPropertiesForKeys: nil))
                    let lock = try XCTUnwrap(items.allObjects.compactMap { $0 as? URL }.first {
                        $0.lastPathComponent == ".fusion-agent-recovery-lock"
                    })
                    try FileManager.default.moveItem(at: lock, to: retainedLock)
                    try Data().write(to: lock)
                }
            }, deleteRecycler: { await recycler.recycle($0) })
        let review = try await host.prepareMutation(request(host, "file"))
        let result = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertFalse(result.success)
        XCTAssertEqual(try text(project.appendingPathComponent("file")), "source remains")
        let calls = await recycler.calls
        XCTAssertTrue(calls.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: retainedLock.path))
    }

    func testInventoryLimitRefusesWholeFolderWithoutRecoveryOrRecycler() async throws {
        let folder = project.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for index in 0..<128 { try Data().write(to: folder.appendingPathComponent("item-\(index)")) }
        let recycler = DeleteLocalRecycler(destination: nil)
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, recoveryLocation: .custom(recovery),
            deleteRecycler: { await recycler.recycle($0) })
        do { _ = try await host.prepareMutation(request(host, "folder")); XCTFail("Truncated inventory admitted") }
        catch { XCTAssertTrue(error.localizedDescription.contains("complete inventory"), error.localizedDescription) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 128)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recovery.path))
        let calls = await recycler.calls
        XCTAssertTrue(calls.isEmpty)
    }
}

private actor DeleteLocalRecycler {
    let destination: URL?
    let replacementBytes: Data?
    private(set) var calls: [URL] = []
    init(destination: URL?, replacementBytes: Data? = nil) {
        self.destination = destination
        self.replacementBytes = replacementBytes
    }

    func recycle(_ item: URL) -> URL? {
        calls.append(item)
        guard let destination else { return nil }
        do {
            if let replacementBytes {
                let openFile = try FileHandle(forWritingTo: item.appendingPathComponent("note.txt"))
                defer { try? openFile.close() }
                try openFile.write(contentsOf: replacementBytes)
                try openFile.synchronize()
            }
            try FileManager.default.moveItem(at: item, to: destination)
            return destination
        } catch { return nil }
    }
}

private actor RealDeleteRecycler {
    private(set) var destination: URL?

    func recycle(_ item: URL) async -> URL? {
        let moved = await NativeAgentDeleteTrash.recycle(item)
        destination = moved
        return moved
    }
}
