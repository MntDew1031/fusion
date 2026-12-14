import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeMemoryGalaxyReaderTests: XCTestCase {
    func testSharedWritablePickerPreservesOrdinaryAndMixedMarkdownBrowsing() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        for path in ["Root.md", "Notes/Plain.md", "shared/Managed.md", "workspaces/Space Key/Legacy.md"] {
            try fixture.note(path, Data("synthetic".utf8))
        }
        try fixture.note("shared/Managed.txt", Data("not part of a mixed Markdown snapshot".utf8))
        try fixture.note("Notes/Other.txt", Data("excluded".utf8))
        try fixture.note(".hidden/Excluded.md", Data("excluded".utf8))
        let selection = try fixture.selection()
        defer { selection.revoke() }
        let reader = NativeMemoryGalaxySnapshotReader()
        let capture = try reader.capture(selection, operation: .init())
        XCTAssertEqual(capture.input.layout, .markdown)
        XCTAssertEqual(Set(capture.input.inventory.map(\.path)),
            Set(["Root.md", "Notes/Plain.md", "shared/Managed.md", "workspaces/Space Key/Legacy.md"]))
        XCTAssertEqual(capture.input.skipped.nonMarkdownFiles, 2)
        XCTAssertEqual(capture.input.skipped.hiddenEntries, 1)
        try reader.validate(capture, selection: selection, operation: .init())
        XCTAssertEqual(try selection.validatedNoteURL(relativePath: "Notes/Plain.md").path,
            fixture.root.appendingPathComponent("Notes/Plain.md").path)
        XCTAssertThrowsError(try selection.validatedNoteURL(relativePath: "Notes/Other.txt"))
        XCTAssertThrowsError(try selection.validatedNoteURL(relativePath: "../Outside.md"))
        XCTAssertTrue(NativeMemoryGalaxySelection.supportsVaultNote("shared/Managed.md"))
        XCTAssertFalse(NativeMemoryGalaxySelection.supportsVaultNote("Notes/Plain.md"))
        XCTAssertFalse(NativeMemoryGalaxySelection.supportsVaultNote("workspaces/Space Key/Legacy.md"))
    }

    func testGalaxyPickerShowsOnlyMarkdownInFusionFolders() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        for ext in ["md", "txt", "json", "yaml", "yml"] {
            try fixture.note("shared/Note.\(ext)", Data("synthetic".utf8))
        }
        let selection = try fixture.selection()
        defer { selection.revoke() }
        let reader = NativeMemoryGalaxySnapshotReader()
        let capture = try reader.capture(selection, operation: .init())
        XCTAssertEqual(capture.input.layout, .fusion)
        XCTAssertEqual(capture.input.inventory.map(\.path), ["shared/Note.md"])
        XCTAssertEqual(capture.input.skipped.nonMarkdownFiles, 4)
        try reader.validate(capture, selection: selection, operation: .init())
        XCTAssertThrowsError(try selection.validatedNoteURL(relativePath: "shared/Note.txt"))
        XCTAssertTrue(NativeMemoryGalaxySelection.supportsVaultNote("shared/Note.txt"))
    }

    func testAllWebVaultFileTypesEnterGalaxySnapshot() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        for ext in ["md", "txt", "json", "yaml", "yml"] {
            try fixture.note("shared/Note.\(ext)", Data("body \(ext)".utf8))
        }
        try fixture.note("shared/Other.csv", Data("excluded".utf8))
        let capture = try NativeMemoryGalaxySnapshotReader().capture(fixture.selection(vaultTypes: true), operation: .init())
        XCTAssertEqual(Set(capture.input.inventory.map(\.path)), Set(["md", "txt", "json", "yaml", "yml"].map { "shared/Note.\($0)" }))
        XCTAssertEqual(capture.input.documents.count, 5)
        XCTAssertEqual(capture.input.skipped.nonMarkdownFiles, 1)
    }

    func testCompleteInventoryBeyondBothWebCapsParsesEveryBody() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        for index in 0..<501 { try fixture.note("shared/n\(String(format: "%04d", index)).md", Data("note".utf8)) }
        for index in 0..<501 { try fixture.folder("handoffs/f\(index)") }
        let selection = try fixture.selection(); defer { selection.revoke() }
        let capture = try NativeMemoryGalaxySnapshotReader().capture(selection, operation: .init())
        XCTAssertEqual(capture.input.inventory.count, 501)
        XCTAssertEqual(capture.input.documents.count, 501)
        XCTAssertEqual(capture.input.parse.omitted.documentLimit, 0)
        XCTAssertEqual(capture.input.layout, .fusion)
        XCTAssertEqual(capture.input.directories.count, 503)
        XCTAssertFalse(capture.input.directories.contains("workspaces"))
        try NativeMemoryGalaxySnapshotReader().validate(capture, selection: selection, operation: .init())
    }

    func testNoSyntheticRootsAndNoMetadataTraversal() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        try fixture.note(".fusion/history/secret.md", Data("excluded".utf8))
        let capture = try NativeMemoryGalaxySnapshotReader().capture(fixture.selection(), operation: .init())
        XCTAssertTrue(capture.input.inventory.isEmpty)
        XCTAssertTrue(capture.input.directories.isEmpty)
    }

    func testInvalidUTF8AndOversizeStayInInventoryWithOmissions() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        try fixture.note("shared/a.md", Data([0xff]))
        try fixture.note("shared/b.md", Data(repeating: 65, count: NativeMemoryGalaxyLimits.maximumNoteBytes + 1))
        let capture = try NativeMemoryGalaxySnapshotReader().capture(fixture.selection(), operation: .init())
        XCTAssertEqual(capture.input.inventory.count, 2)
        XCTAssertEqual(capture.input.parse.readUTF8Bytes, 1)
        XCTAssertEqual(capture.input.parse.omitted.invalidUTF8, 1)
        XCTAssertEqual(capture.input.parse.omitted.fileTooLarge, 1)
        XCTAssertTrue(capture.input.documents.isEmpty)
    }

    func testAggregateOverflowRefusesBeforeAnyBodyRead() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        try fixture.note("shared/a.md", Data("1234".utf8))
        try fixture.note("shared/b.md", Data("12345".utf8))
        let operation = NativeMemoryGalaxyOperation(maximumReadBytes: 8)
        XCTAssertThrowsError(try NativeMemoryGalaxySnapshotReader().capture(fixture.selection(), operation: operation)) {
            XCTAssertEqual($0 as? NativeMemoryGalaxyError, .tooLarge)
        }
        XCTAssertEqual(operation.rawReadBytes, 0)
        let exact = NativeMemoryGalaxyOperation(maximumReadBytes: 9)
        let capture = try NativeMemoryGalaxySnapshotReader().capture(fixture.selection(), operation: exact)
        XCTAssertEqual(capture.input.documents.count, 2)
        XCTAssertEqual(capture.input.parse.readUTF8Bytes, 9)
        XCTAssertEqual(capture.input.parse.omitted.byteLimit, 0)
    }

    func testNativeCeilingsAndOperationReadCap() throws {
        XCTAssertEqual(NativeMemoryGalaxyLimits.maximumNotes, 10_000)
        XCTAssertEqual(NativeMemoryGalaxyLimits.maximumNodes, 32_768)
        XCTAssertEqual(NativeMemoryGalaxyLimits.maximumEntries, 250_000)
        XCTAssertEqual(NativeMemoryGalaxyLimits.maximumDepth, 64)
        XCTAssertEqual(NativeMemoryGalaxyLimits.maximumEdges, 131_072)
        XCTAssertEqual(NativeMemoryGalaxyLimits.maximumNoteBytes, 2_097_152)
        XCTAssertEqual(NativeMemoryGalaxyLimits.maximumReadBytes, 67_108_864)
        XCTAssertEqual(NativeMemoryGalaxyLimits.maximumInputBytes, 134_217_728)
        XCTAssertEqual(NativeMemoryGalaxyLimits.maximumOutputBytes, 67_108_864)
        XCTAssertEqual(NativeMemoryGalaxyLimits.maximumPathBytes, 4_096)
        XCTAssertEqual(NativeMemoryGalaxyLimits.deadlineSeconds, 120)
        let operation = NativeMemoryGalaxyOperation()
        XCTAssertEqual(try operation.reserveRead(maximum: Int.max), NativeMemoryGalaxyLimits.maximumReadBytes)
        XCTAssertThrowsError(try operation.reserveRead(maximum: 1)) {
            XCTAssertEqual($0 as? NativeMemoryGalaxyError, .tooLarge)
        }
    }

    func testChangedWitnessAndRevocationNeverPublish() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        try fixture.note("shared/a.md", Data("first".utf8))
        let selection = try fixture.selection()
        let reader = NativeMemoryGalaxySnapshotReader()
        let capture = try reader.capture(selection, operation: .init())
        try fixture.note("shared/a.md", Data("different".utf8))
        XCTAssertThrowsError(try reader.validate(capture, selection: selection, operation: .init()))
        selection.revoke()
        XCTAssertThrowsError(try reader.capture(selection, operation: .init()))
    }

    func testFreshnessIgnoresUnadmittedPathsAndChecksAdmittedFolders() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        try fixture.note("shared/Note.md", Data("note".utf8))
        let selection = try fixture.selection()
        defer { selection.revoke() }
        let reader = NativeMemoryGalaxySnapshotReader()
        let capture = try reader.capture(selection, operation: .init())
        try fixture.note("shared/Attachment.txt", Data("other".utf8))
        try fixture.note(".hidden/Private.md", Data("hidden fixture".utf8))
        try reader.validate(capture, selection: selection, operation: .init())
        try fixture.folder("shared/Visible")
        XCTAssertThrowsError(try reader.validate(capture, selection: selection, operation: .init())) {
            XCTAssertEqual($0 as? NativeMemoryGalaxyError, .stale)
        }
    }

    func testSymlinkAndHardLinkNotesAreCountedWithoutFollowing() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        try fixture.folder("shared")
        let note = fixture.root.appendingPathComponent("shared/a.md")
        XCTAssertEqual(symlink("/nonexistent-outside-vault", note.path), 0)
        let linked = try NativeMemoryGalaxySnapshotReader().capture(fixture.selection(), operation: .init())
        XCTAssertTrue(linked.input.inventory.isEmpty)
        XCTAssertEqual(linked.input.skipped.symlinks, 1)
        try FileManager.default.removeItem(at: note)
        try fixture.note("shared/a.md", Data("same".utf8))
        XCTAssertEqual(link(note.path, fixture.root.appendingPathComponent("shared/b.md").path), 0)
        let hard = try NativeMemoryGalaxySnapshotReader().capture(fixture.selection(), operation: .init())
        XCTAssertTrue(hard.input.inventory.isEmpty)
        XCTAssertEqual(hard.input.skipped.hardLinkedMarkdown, 2)
    }

    func testGrowthAtAggregateLimitCannotReadPastAdmittedFileOrFourMillionBytes() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        for index in 0..<40 { try fixture.note("shared/\(String(format: "%03d", index)).md", Data(repeating: 65, count: 100_000)) }
        let io = GalaxyBudgetReadFileSystem(.grow(fixture.root.appendingPathComponent("shared/039.md"), after: 3_900_000))
        let operation = NativeMemoryGalaxyOperation(maximumReadBytes: 4_000_000)
        XCTAssertThrowsError(try NativeMemoryGalaxySnapshotReader(content: io).capture(fixture.selection(), operation: operation)) {
            XCTAssertEqual($0 as? NativeMemoryGalaxyError, .stale)
        }
        XCTAssertEqual(io.totalReturned, 4_000_000)
        XCTAssertEqual(operation.rawReadBytes, 4_000_000)
        XCTAssertTrue(io.reads.allSatisfy { $0.offset + $0.requested <= 100_000 && $0.returned <= $0.requested })
        XCTAssertFalse(io.reads.contains { $0.offset == 100_000 })
    }

    func testShortReadAndThrowRetainOperationAccountingWithoutEOFProbe() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        try fixture.note("shared/a.md", Data("abc".utf8))
        let short = GalaxyBudgetReadFileSystem(.short)
        let shortOperation = NativeMemoryGalaxyOperation()
        XCTAssertThrowsError(try NativeMemoryGalaxySnapshotReader(content: short).capture(fixture.selection(), operation: shortOperation)) {
            XCTAssertEqual($0 as? NativeMemoryGalaxyError, .stale)
        }
        XCTAssertEqual(shortOperation.rawReadBytes, 1)
        XCTAssertTrue(short.reads.allSatisfy { $0.offset + $0.requested <= 3 && $0.returned <= $0.requested })
        let failure = GalaxyBudgetReadFileSystem(.throwAfterRead)
        let failedOperation = NativeMemoryGalaxyOperation()
        XCTAssertThrowsError(try NativeMemoryGalaxySnapshotReader(content: failure).capture(fixture.selection(), operation: failedOperation))
        XCTAssertEqual(failure.totalReturned, 3)
        XCTAssertEqual(failedOperation.rawReadBytes, 3)
    }

    func testInjectedOverReturnIsRejectedAndCharged() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        try fixture.note("shared/a.md", Data("abc".utf8))
        let io = GalaxyBudgetReadFileSystem(.overReturn)
        let operation = NativeMemoryGalaxyOperation()
        XCTAssertThrowsError(try NativeMemoryGalaxySnapshotReader(content: io).capture(fixture.selection(), operation: operation)) {
            XCTAssertEqual($0 as? NativeMemoryGalaxyError, .invalidSnapshot)
        }
        XCTAssertEqual(io.reads.first?.requested, 3)
        XCTAssertEqual(operation.rawReadBytes, 4)
    }

    func testMultibytePathLimitCountsUTF8AndMetadataCannotExceedJSSafeInteger() throws {
        XCTAssertThrowsError(try NativeMemoryGalaxySnapshotReader.validatePath(["shared", String(repeating: "é", count: 127) + ".md"], directory: false))
        try NativeMemoryGalaxySnapshotReader.validatePath(["shared", String(repeating: "a", count: 117) + ".md"], directory: false)
        let safe: Int64 = 9_007_199_254_740_991
        var metadata = stat(); metadata.st_mode = S_IFREG; metadata.st_nlink = 1
        metadata.st_mtimespec.tv_sec = Int(safe / 1000)
        metadata.st_mtimespec.tv_nsec = Int((safe % 1000 + 1) * 1_000_000)
        XCTAssertThrowsError(try NativeMemoryGalaxySnapshotReader.summary(path: "shared/a.md", metadata: ProjectContentMetadata(metadata)))
        metadata.st_mtimespec.tv_sec = Int.max / 1000
        XCTAssertThrowsError(try NativeMemoryGalaxySnapshotReader.summary(path: "shared/a.md", metadata: ProjectContentMetadata(metadata)))
        metadata.st_mtimespec.tv_sec = 0; metadata.st_mtimespec.tv_nsec = 0; metadata.st_size = safe + 1
        XCTAssertThrowsError(try NativeMemoryGalaxySnapshotReader.summary(path: "shared/a.md", metadata: ProjectContentMetadata(metadata)))
    }

    func testNamesAreNeverTrimmedAndCancellationPreventsReads() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        try fixture.note("shared/a.md ", Data("not trimmed".utf8))
        // Unsupported names are disclosed without rewriting their filesystem identity.
        try fixture.folder("shared/trailing ")
        let capture = try NativeMemoryGalaxySnapshotReader().capture(fixture.selection(), operation: .init())
        XCTAssertTrue(capture.input.inventory.isEmpty)
        XCTAssertEqual(capture.input.skipped.nonMarkdownFiles, 1)
        XCTAssertEqual(capture.input.skipped.unsupportedEntries, 1)
        let operation = NativeMemoryGalaxyOperation(); operation.cancel()
        XCTAssertThrowsError(try NativeMemoryGalaxySnapshotReader().capture(fixture.selection(), operation: operation))
    }
    func testOrdinaryRootAndMixedTreeClassificationAndProgress() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        try fixture.note("Root.MD", Data("body".utf8))
        try fixture.note("shared/note.md", Data("body".utf8))
        try fixture.note("shared/data.json", Data("not markdown".utf8))
        let recorder = GalaxyProgressRecorder()
        let capture = try NativeMemoryGalaxySnapshotReader().capture(fixture.selection(), operation: .init(), progress: recorder.append)
        XCTAssertEqual(capture.input.layout, .markdown)
        XCTAssertEqual(capture.input.inventory.count, 2)
        XCTAssertEqual(capture.input.skipped.nonMarkdownFiles, 1)
        XCTAssertEqual(recorder.values.first?.stage, .inventory)
        XCTAssertTrue(recorder.values.contains(.init(stage: .reading, completed: 2, total: 2)))
        XCTAssertEqual(recorder.values.last?.stage, .building)
        XCTAssertFalse(NativeMemoryGalaxySnapshotReader.isFusionLayout(notes: [], directories: []))
        XCTAssertFalse(NativeMemoryGalaxySnapshotReader.isFusionLayout(notes: ["workspaces/direct.md"], directories: ["workspaces"]))
        XCTAssertFalse(NativeMemoryGalaxySnapshotReader.isFusionLayout(notes: [], directories: ["workspaces", "workspaces/Space Key"]))
    }

    func testGeneralPathsKeepByteIdentityAndRejectTraversalAndExclusions() throws {
        for path in ["Root.md", "Notes/Space Name.md", "Notes/Café.md", "Notes/Cafe\u{301}.md"] {
            try NativeMemoryGalaxySnapshotReader.validatePath(path.components(separatedBy: "/"), directory: false)
        }
        XCTAssertNotEqual(Data("Notes/Café.md".utf8), Data("Notes/Cafe\u{301}.md".utf8))
        for path in ["/Root.md", "../Root.md", "Notes/../Root.md", ".hidden.md", "node_modules/n.md", "Notes/a\u{200B}.md", "Notes/n.txt"] {
            XCTAssertThrowsError(try NativeMemoryGalaxySnapshotReader.validatePath(path.components(separatedBy: "/"), directory: false))
        }
        let long = Array(repeating: String(repeating: "a", count: 60), count: 63) + ["note.md"]
        try NativeMemoryGalaxySnapshotReader.validatePath(long, directory: false)
        XCTAssertThrowsError(try NativeMemoryGalaxySnapshotReader.validatePath(long + ["note.md"], directory: false))
        XCTAssertThrowsError(try NativeMemoryGalaxySnapshotReader.validatePath(Array(repeating: String(repeating: "a", count: 255), count: 17), directory: true))
    }

    func testV2DecoderPreservesCanonicalDistinctByteIdentities() throws {
        let paths = ["Café.md", "Cafe\u{301}.md"]
        let nodes: [MemoryGalaxyResultV2.Node] = paths.map {
            .init(id: "note:\($0)", kind: .note, scope: .vault, label: String($0.dropLast(3)), path: $0,
                  parentId: nil, workspaceKey: nil, size: 0, updatedAt: 1, referenceCount: 1, parseState: .parsed)
        }
        let edge = MemoryGalaxyResultV2.Edge(id: "reference:note:\(paths[0]):note:\(paths[1])",
                                             source: nodes[0].id, target: nodes[1].id, kind: .reference)
        let result = MemoryGalaxyResultV2(version: 2, snapshotId: "11111111-1111-1111-1111-111111111111",
            generatedAt: 1, status: .complete, parse: .init(eligibleDocuments: 2, parsedDocuments: 2,
                parsedUTF8Bytes: 0, readUTF8Bytes: 0, omitted: .init(documentLimit: 0, byteLimit: 0, fileTooLarge: 0, invalidUTF8: 0)),
            inventoryComplete: true, noteCount: 2, folderCount: 0, nodes: nodes, edges: [edge], layout: .markdown)
        let bytes = try JSONEncoder().encode(result)
        let decoded = try MemoryGalaxyResultV2.decode(bytes)
        XCTAssertEqual(Set(decoded.nodes.map { Data($0.id.utf8) }).count, 2)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        for key in ["layout", "skipped", "unresolvedLinks"] {
            var missing = raw; missing.removeValue(forKey: key)
            XCTAssertThrowsError(try MemoryGalaxyResultV2.decode(JSONSerialization.data(withJSONObject: missing)))
        }
        raw["version"] = 1
        XCTAssertThrowsError(try MemoryGalaxyResultV2.decode(JSONSerialization.data(withJSONObject: raw)))
    }

    func testV2DecoderRejectsCanonicalAliasForAbsentEndpoint() throws {
        let path = "Café.md"
        let node = MemoryGalaxyResultV2.Node(id: "note:\(path)", kind: .note, scope: .vault, label: "Café", path: path,
            parentId: nil, workspaceKey: nil, size: 0, updatedAt: 1, referenceCount: 2, parseState: .parsed)
        let edge = MemoryGalaxyResultV2.Edge(id: "reference:note:Café.md:note:Cafe\u{301}.md",
            source: node.id, target: "note:Cafe\u{301}.md", kind: .reference)
        let result = MemoryGalaxyResultV2(version: 2, snapshotId: "11111111-1111-1111-1111-111111111111",
            generatedAt: 1, status: .complete, parse: .init(eligibleDocuments: 1, parsedDocuments: 1,
                parsedUTF8Bytes: 0, readUTF8Bytes: 0, omitted: .init(documentLimit: 0, byteLimit: 0, fileTooLarge: 0, invalidUTF8: 0)),
            inventoryComplete: true, noteCount: 1, folderCount: 0, nodes: [node], edges: [edge], layout: .markdown)
        XCTAssertThrowsError(try MemoryGalaxyResultV2.decode(JSONEncoder().encode(result)))
    }

    func testActionPathValidationUsesCurrentSingleLinkMarkdownOnly() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        try fixture.note("Notes/Note.md", Data("untouched".utf8))
        let selection = try fixture.selection(); defer { selection.revoke() }
        let expected = fixture.root.appendingPathComponent("Notes/Note.md")
        XCTAssertEqual(try selection.validatedNoteURL(relativePath: "Notes/Note.md"), expected)
        XCTAssertEqual(try Data(contentsOf: expected), Data("untouched".utf8))
        for bad in ["../Note.md", "/Notes/Note.md", ".hidden/n.md", "node_modules/n.md", "Notes/Note.txt"] {
            XCTAssertThrowsError(try selection.validatedNoteURL(relativePath: bad))
        }
        XCTAssertEqual(link(expected.path, fixture.root.appendingPathComponent("Alias.md").path), 0)
        XCTAssertThrowsError(try selection.validatedNoteURL(relativePath: "Notes/Note.md"))
        XCTAssertEqual(symlink(expected.path, fixture.root.appendingPathComponent("Symlink.md").path), 0)
        XCTAssertThrowsError(try selection.validatedNoteURL(relativePath: "Symlink.md"))
        selection.revoke()
        XCTAssertThrowsError(try selection.validatedNoteURL(relativePath: "Notes/Note.md"))
    }

    func testActionPathRejectsReplacedSelectedRoot() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        try fixture.note("Note.md", Data("original".utf8))
        let selection = try fixture.selection(); defer { selection.revoke() }
        let moved = fixture.root.appendingPathExtension("moved")
        try FileManager.default.moveItem(at: fixture.root, to: moved)
        defer { try? FileManager.default.removeItem(at: moved) }
        try fixture.note("Note.md", Data("replacement".utf8))
        XCTAssertThrowsError(try selection.validatedNoteURL(relativePath: "Note.md"))
    }

    func testMaximumDepthUsesBoundedDescriptorBudget() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        let parts = Array(repeating: "d", count: NativeMemoryGalaxyLimits.maximumDepth - 1) + ["note.md"]
        let path = parts.joined(separator: "/")
        try fixture.note(path, Data("deep".utf8))
        let selection = try fixture.selection(); defer { selection.revoke() }
        let capture = try NativeMemoryGalaxySnapshotReader().capture(selection, operation: .init())
        XCTAssertEqual(capture.input.inventory.map(\.path), [path])
        XCTAssertEqual(capture.input.directories.count, 63)
        XCTAssertEqual(try selection.validatedNoteURL(relativePath: path), fixture.root.appendingPathComponent(path))
    }

    func testExcludedHiddenDescendantsDoNotEnterWitness() throws {
        let fixture = try GalaxyReaderFixture(); defer { fixture.remove() }
        try fixture.note("Visible.md", Data("visible".utf8))
        try fixture.note(".obsidian/cache.md", Data("old cache".utf8))
        let selection = try fixture.selection(); defer { selection.revoke() }
        let reader = NativeMemoryGalaxySnapshotReader()
        let capture = try reader.capture(selection, operation: .init())
        try fixture.note(".obsidian/cache.md", Data("new hidden cache".utf8))
        try fixture.note(".obsidian/new.md", Data("new hidden entry".utf8))
        try reader.validate(capture, selection: selection, operation: .init())
        XCTAssertEqual(capture.input.skipped.hiddenEntries, 1)
        XCTAssertEqual(capture.input.inventory.map(\.path), ["Visible.md"])
    }

}

private struct GalaxyReaderFixture {
    let root: URL
    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/fusion-galaxy-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    func folder(_ path: String) throws { try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true) }
    func note(_ path: String, _ bytes: Data) throws {
        try folder((path as NSString).deletingLastPathComponent)
        try bytes.write(to: root.appendingPathComponent(path))
    }
    func selection(vaultTypes: Bool = false) throws -> NativeMemoryGalaxySelection {
        try NativeMemoryGalaxySelection.open(root, profileID: LocalProfileID(), windowID: UUID(), vaultTypes: vaultTypes)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// Test-only wrapper records actual requests and injects a change after metadata
/// admission; production metadata/traversal still use the existing POSIX seams.
private final class GalaxyBudgetReadFileSystem: ProjectContentFileSystem, @unchecked Sendable {
    enum Behavior { case grow(URL, after: Int), short, overReturn, throwAfterRead }
    struct Read { let offset: Int; let requested: Int; let returned: Int }
    private let base = ProjectContentPOSIXFileSystem()
    private let behavior: Behavior
    private(set) var reads: [Read] = []
    private var didGrow = false
    var totalReturned: Int { reads.reduce(0) { $0 + $1.returned } }
    init(_ behavior: Behavior) { self.behavior = behavior }
    func metadata(of fd: Int32) throws -> ProjectContentMetadata { try base.metadata(of: fd) }
    func metadata(at name: Data, in fd: Int32) throws -> ProjectContentMetadata { try base.metadata(at: name, in: fd) }
    func metadataIfPresent(at name: Data, in fd: Int32) throws -> ProjectContentMetadata? { try base.metadataIfPresent(at: name, in: fd) }
    func isLocalAPFS(_ fd: Int32) throws -> Bool { try base.isLocalAPFS(fd) }
    func openDirectory(at name: Data, in fd: Int32) throws -> Int32 { try base.openDirectory(at: name, in: fd) }
    func openFile(at name: Data, in fd: Int32) throws -> Int32 { try base.openFile(at: name, in: fd) }
    func close(_ fd: Int32) { base.close(fd) }
    func read(_ fd: Int32, offset: Int, count: Int) throws -> Data {
        let bytes: Data
        switch behavior {
        case let .grow(url, after):
            if !didGrow && totalReturned >= after {
                didGrow = true
                try Data(repeating: 66, count: 100_001).write(to: url)
            }
            bytes = try base.read(fd, offset: offset, count: count)
        case .short: bytes = reads.isEmpty ? Data([65]) : Data()
        case .overReturn: bytes = Data(repeating: 65, count: count + 1)
        case .throwAfterRead: bytes = try base.read(fd, offset: offset, count: count)
        }
        reads.append(.init(offset: offset, requested: count, returned: bytes.count))
        if case .throwAfterRead = behavior { throw NativeMemoryGalaxyError.unavailable }
        return bytes
    }
}

private final class GalaxyProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [NativeMemoryGalaxyProgress] = []
    var values: [NativeMemoryGalaxyProgress] { lock.withLock { stored } }
    func append(_ value: NativeMemoryGalaxyProgress) { lock.withLock { stored.append(value) } }
}
