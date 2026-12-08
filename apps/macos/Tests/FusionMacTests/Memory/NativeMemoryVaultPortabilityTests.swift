import Foundation
import XCTest
@testable import FusionMac

final class NativeMemoryVaultPortabilityTests: XCTestCase {
    private typealias Portable = NativeMemoryVaultPortability

    private func webFixture() throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/memory-vault-web-v1.json"))
    }

    func testWebArchiveDecodesMapsAndEncodes() throws {
        let archive = try Portable.decode(webFixture())
        XCTAssertEqual(Portable.archiveWorkspaceKeys(archive), ["source"])
        XCTAssertEqual(archive.history?.first?.revisions.count, 1)
        let mapped = try Portable.map(archive, mappings: [.init(sourceWorkspaceKey: "source", targetWorkspaceKey: "target")])
        XCTAssertEqual(mapped.documents.first?.path, "workspaces/target/Folder/Note.md")
        XCTAssertEqual(mapped.workspaceConfigs.first?.config.selectedPaths, ["workspaces/target/Folder/Note.md"])
        XCTAssertEqual(mapped.history?.first?.revisions.first?.path, "workspaces/target/Folder/Note.md")
        XCTAssertEqual(try Portable.decode(Portable.encode(mapped)).stats.bytes, archive.stats.bytes)
    }

    func testArchiveRejectsIntegrityDuplicatesAndUnsafeMapping() throws {
        let archive = try Portable.decode(webFixture())
        let original = archive.documents[0]
        let wrongHash = Portable.Archive(kind: archive.kind, version: archive.version, exportedAt: archive.exportedAt,
            directories: archive.directories,
            documents: [.init(path: original.path, size: original.size, updatedAt: original.updatedAt,
                              hash: String(repeating: "0", count: 64), content: original.content)],
            workspaceConfigs: archive.workspaceConfigs, history: archive.history, stats: archive.stats)
        XCTAssertThrowsError(try Portable.encode(wrongHash))
        let colliding = Portable.Archive(kind: archive.kind, version: archive.version, exportedAt: archive.exportedAt,
            directories: archive.directories + ["workspaces/source/folder"], documents: archive.documents,
            workspaceConfigs: archive.workspaceConfigs, history: archive.history,
            stats: .init(directories: 2, documents: 1, revisions: 1, bytes: archive.stats.bytes))
        XCTAssertThrowsError(try Portable.encode(colliding))
        XCTAssertThrowsError(try Portable.map(archive, mappings: [.init(sourceWorkspaceKey: "source", targetWorkspaceKey: "../escape")]))
        XCTAssertThrowsError(try Portable.map(archive, mappings: []))
    }

    func testFolderPlanKeepsLayoutAndListsSkippedInputsWithoutChangingSource() throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-portability-" + UUID().uuidString)
        let source = root.appendingPathComponent("source")
        let nested = source.appendingPathComponent("Nested")
        let outside = root.appendingPathComponent("outside.md")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let note = nested.appendingPathComponent("Note.md")
        try Data("inside".utf8).write(to: note)
        try Data("outside".utf8).write(to: outside)
        try Data("hidden".utf8).write(to: source.appendingPathComponent(".private.md"))
        try Data("other".utf8).write(to: source.appendingPathComponent("other.txt"))
        try Data("{\"value\":1}".utf8).write(to: source.appendingPathComponent("other.json"))
        try Data("value: 1".utf8).write(to: source.appendingPathComponent("other.yaml"))
        try Data("value: 2".utf8).write(to: source.appendingPathComponent("other.yml"))
        try Data("unsupported".utf8).write(to: source.appendingPathComponent("other.csv"))
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("link.md"), withDestinationURL: outside)

        let plan = try Portable.planFolderImport(sourceURLs: [source], destination: "shared")
        XCTAssertEqual(Set(plan.entries.map(\.targetPath)), ["shared/Nested/Note.md", "shared/other.txt",
            "shared/other.json", "shared/other.yaml", "shared/other.yml"])
        XCTAssertEqual(plan.entries.first(where: { $0.targetPath == "shared/Nested/Note.md" })?.content, "inside")
        XCTAssertEqual(plan.directories, ["shared/Nested"])
        XCTAssertEqual(Set(plan.skipped.map(\.relativePath)), [".private.md", "link.md", "other.csv"])
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "inside")
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "outside")
    }
}
