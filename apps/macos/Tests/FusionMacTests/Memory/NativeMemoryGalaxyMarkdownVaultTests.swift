import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeMemoryGalaxyMarkdownVaultTests: XCTestCase {
    func testOrdinaryMarkdownVaultNeverReportsFalseEmpty() throws {
        let fixture = try MarkdownGalaxyFixture()
        defer { fixture.remove() }
        let before = try fixture.readOnlyWitness()
        let selection = try NativeMemoryGalaxySelection.open(fixture.root, profileID: LocalProfileID(), windowID: UUID())
        defer { selection.revoke() }
        let capture = try NativeMemoryGalaxySnapshotReader().capture(selection, operation: .init())
        XCTAssertEqual(Set(capture.input.inventory.map(\.path)), Set(fixture.notePaths))
        XCTAssertEqual(capture.input.inventory.count, 8, "An ordinary Markdown root must not become an empty vault")
        XCTAssertEqual(Set(capture.input.directories), Set(fixture.folderPaths))
        XCTAssertEqual(capture.input.documents.count, 7)
        XCTAssertEqual(capture.input.parse.omitted.fileTooLarge, 1)
        XCTAssertEqual(capture.input.directories.count, 6)
        XCTAssertEqual(capture.input.layout, .markdown)
        XCTAssertEqual(capture.input.skipped, .init(hiddenEntries: 3, nodeModules: 1, symlinks: 1,
            hardLinkedMarkdown: 2, nonMarkdownFiles: 3, unsupportedEntries: 0))
        XCTAssertEqual(capture.input.parse.omitted.documentLimit, 0)
        XCTAssertEqual(capture.input.parse.omitted.byteLimit, 0)
        XCTAssertEqual(capture.input.parse.omitted.invalidUTF8, 0)
        try NativeMemoryGalaxySnapshotReader().validate(capture, selection: selection, operation: .init())
        XCTAssertEqual(try fixture.readOnlyWitness(), before)
    }
}

struct MarkdownGalaxyFixture {
    let root: URL
    let notePaths = ["Home.md", "Notes/Note.md", "Notes/Space Name.md", "Notes/Embed.md", "Notes/Café.md", "Other/dup.md", "More/dup.md", "Oversize.md"]
    let folderPaths = ["Notes", "Other", "More", "Evidence", "Important Stuff", "Important Stuff/Colorado Move"]

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/fusion-markdown260-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        for folder in folderPaths + [".obsidian", "Notes/.git"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for path in notePaths {
            let body: Data
            switch path {
            case "Home.md": body = Data("[[Note]] [[Note|alias]] [[Note#Heading]] [[Notes/Note]] ![[Embed]] [space](Notes/Space%20Name.md) [[Café]] [[dup]]".utf8)
            case "Notes/Note.md": body = Data("[Home](../Home.md)".utf8)
            case "Oversize.md": body = Data(repeating: 65, count: 2_097_153)
            default: body = Data("# Synthetic note\n".utf8)
            }
            try body.write(to: root.appendingPathComponent(path))
        }
        for path in [".DS_Store", ".obsidian/private.md", "Notes/.git/private.md", "Evidence/proof.json", "image.png", "graph.canvas"] {
            try Data("excluded".utf8).write(to: root.appendingPathComponent(path))
        }
        guard symlink("/nonexistent-outside-vault", root.appendingPathComponent("Shortcut").path) == 0,
              symlink("/nonexistent-outside-vault", root.appendingPathComponent("Important Stuff/Colorado Move/node_modules").path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        try Data("hard link excluded".utf8).write(to: root.appendingPathComponent("Linked.md"))
        guard link(root.appendingPathComponent("Linked.md").path, root.appendingPathComponent("Linked copy.md").path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    struct Witness: Equatable {
        let bytes: Data
        let size: UInt64
        let modified: Date
    }

    func readOnlyWitness() throws -> [String: Witness] {
        let paths = notePaths + [".DS_Store", ".obsidian/private.md", "Notes/.git/private.md", "Evidence/proof.json",
                                "image.png", "graph.canvas", "Linked.md", "Linked copy.md"]
        return try Dictionary(uniqueKeysWithValues: paths.map { path in
            let url = root.appendingPathComponent(path)
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return (path, Witness(bytes: try Data(contentsOf: url),
                                  size: try XCTUnwrap(attributes[.size] as? NSNumber).uint64Value,
                                  modified: try XCTUnwrap(attributes[.modificationDate] as? Date)))
        })
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
