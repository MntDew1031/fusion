import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeProjectCheckpointSessionTests: XCTestCase {
    func testVerifiedRollbackRestoresChangesAndCreatesUndo() async throws {
        let sandbox = URL(fileURLWithPath: "/private/tmp/FusionCheckpoint-" + UUID().uuidString)
        let root = sandbox.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let tracked = root.appendingPathComponent("script")
        let created = root.appendingPathComponent("created.bin")
        let old = Data([255, 1, 10]), updated = Data([1, 2, 3]), new = Data([12, 0, 22])
        try old.write(to: tracked)
        XCTAssertEqual(chmod(tracked.path, 0o751), 0)

        var metadata = stat()
        XCTAssertEqual(lstat(root.path, &metadata), 0)
        let identity = try ProjectDescriptorIdentity(metadata: metadata).fileIdentity
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: identity, displayName: "fixture", persistence: .sessionOnly)
        let store = NativeProjectCheckpointStore(rootURL: sandbox.appendingPathComponent("ledger"))
        let session = try NativeProjectCheckpointSession(url: root, selection: selection, store: store)
        let first = try ProjectRelativePath.checkpointPath("script")
        let second = try ProjectRelativePath.checkpointPath("created.bin")
        let key = session.key
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        func capture() throws -> [NativeProjectCheckpointFile] {
            try [first, second].map {
                try NativeProjectCheckpointFiles.capture(root: fd, expectedRoot: identity, path: $0)
            }
        }
        let saved = try await store.create(project: key, files: capture(), plannedAfter: [
            .init(path: first, data: updated, mode: 0o644), .init(path: second, data: new, mode: 0o600)
        ])
        try updated.write(to: tracked)
        try new.write(to: created)
        XCTAssertEqual(chmod(tracked.path, 0o644), 0)
        XCTAssertEqual(chmod(created.path, 0o600), 0)
        _ = try await store.markVerified(id: saved.id, project: key, expectedAfter: capture())

        let preview = try await session.preview(id: saved.id)
        XCTAssertEqual(preview.filter(\.conflict).count, 0)
        try await session.restore(preview)
        XCTAssertEqual(try Data(contentsOf: tracked), old)
        XCTAssertEqual(lstat(tracked.path, &metadata), 0)
        XCTAssertEqual(metadata.st_mode & 0o777, 0o751)
        XCTAssertFalse(FileManager.default.fileExists(atPath: created.path))
        let items = try await session.list()
        let undo = try XCTUnwrap(items.first { $0.id != saved.id })
        let undoPreview = try await session.preview(id: undo.id)
        XCTAssertFalse(undoPreview.contains(where: \.conflict))
        try await session.restore(undoPreview)
        XCTAssertEqual(try Data(contentsOf: tracked), updated)
        XCTAssertEqual(try Data(contentsOf: created), new)

        try Data("later edit".utf8).write(to: tracked)
        let conflicts = try await session.preview(id: saved.id)
        XCTAssertEqual(conflicts.filter(\.conflict).map(\.id), [first])
        let stillEarlierPreview = preview.filter { $0.id == first }
        do {
            try await session.restore(stillEarlierPreview)
            XCTFail("A stale confirmation must not overwrite a later edit")
        } catch NativeProjectCheckpointFiles.Failure.changed { }
        XCTAssertEqual(try Data(contentsOf: tracked), Data("later edit".utf8))
    }
}
