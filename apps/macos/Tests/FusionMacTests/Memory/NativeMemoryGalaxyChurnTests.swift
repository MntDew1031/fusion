import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// A large, entirely synthetic APFS vault exercises the same native reader and
/// packaged JavaScript graph builder as the selected-vault UI.
@MainActor final class NativeMemoryGalaxyChurnTests: XCTestCase {
    func testSavedRecordParityAndConcurrentVaultChanges() async throws {
        let owner = try DisposableTestRoot()
        let fixture = try GalaxyChurnFixture(root: owner.url.appendingPathComponent("vault", isDirectory: true))
        defer { try? owner.remove() }
        try fixture.populate()

        // The record versions differ in their write grant. Galaxy presents the
        // same ordinary Markdown scan for both after restoring the saved root.
        let (readOnly, writable) = try await savedRecordGraphs(fixture)
        XCTAssertEqual(readOnly.layout, .markdown)
        XCTAssertEqual(writable.layout, .markdown)
        XCTAssertEqual(readOnly.noteCount, 3_000)
        XCTAssertEqual(readOnly.folderCount, 2_601)
        XCTAssertEqual(readOnly.parse.parsedDocuments, 3_000)
        XCTAssertEqual(readOnly.skipped.nonMarkdownFiles, 30_000)
        XCTAssertEqual(readOnly.skipped.hiddenEntries, 1)
        let readOnlySignature = try graphSignature(readOnly)
        let writableSignature = try graphSignature(writable)
        XCTAssertEqual(readOnlySignature, writableSignature,
                       "Saved v1 and v2 records must show identical notes, folders, references and omissions")
        print("GALAXY77H2-PARITY: notes=\(readOnly.noteCount) folders=\(readOnly.folderCount) " +
              "ignored=\(readOnly.skipped.nonMarkdownFiles) graphEqual=\(readOnlySignature == writableSignature)")

        // New text, JSON and hidden entries never enter the Markdown inventory.
        // Directory metadata and skipped counts change, but no warning appears.
        let ignored = try await loadWhileWriting(fixture, mode: .ignored)
        XCTAssertGreaterThanOrEqual(ignored.readingStarts, 1)
        XCTAssertGreaterThan(ignored.writes, 0)
        XCTAssertFalse(ignored.vaultChangedDuringScan)
        XCTAssertEqual(ignored.graph.noteCount, 3_000)
        XCTAssertGreaterThanOrEqual(ignored.graph.skipped.nonMarkdownFiles, 30_000)
        XCTAssertGreaterThanOrEqual(ignored.graph.skipped.hiddenEntries, 1)
        print("GALAXY77H2-IGNORED: notes=\(ignored.graph.noteCount) attemptsReading=\(ignored.readingStarts) " +
              "writes=\(ignored.writes) changed=\(ignored.vaultChangedDuringScan) status=\(ignored.graph.status.rawValue)")

        // Every capture attempt gets a fresh Markdown note after its initial
        // inventory, and the writer continues roughly every 200 ms. The store
        // must publish a real graph with the nonblocking changed-vault signal.
        let markdown = try await loadWhileWriting(fixture, mode: .markdown)
        XCTAssertGreaterThanOrEqual(markdown.readingStarts, 1)
        XCTAssertGreaterThanOrEqual(markdown.writes, markdown.readingStarts)
        XCTAssertTrue(markdown.vaultChangedDuringScan)
        XCTAssertGreaterThanOrEqual(markdown.graph.noteCount, 3_000)
        XCTAssertGreaterThan(markdown.graph.nodes.count, 3_000)
        XCTAssertEqual(markdown.graph.status, .complete)
        XCTAssertTrue(markdown.graph.inventoryComplete)
        print("GALAXY77H2-MARKDOWN: notes=\(markdown.graph.noteCount) attemptsReading=\(markdown.readingStarts) " +
              "writes=\(markdown.writes) changed=\(markdown.vaultChangedDuringScan) status=\(markdown.graph.status.rawValue)")
    }

    private func savedRecordGraphs(_ fixture: GalaxyChurnFixture) async throws
        -> (MemoryGalaxyResultV2, MemoryGalaxyResultV2) {
        let suite = "fusion.galaxy.77h2.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let scope = GalaxyChurnBookmarkScope()
        let profile = LocalProfileID()
        let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: scope)
        let v1 = try await bookmarks.remember(fixture.root, profile: profile,
                                               intent: bookmarks.beginIntent(profile))
        XCTAssertEqual(v1.version, 1)
        let restoredV1 = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: scope)
        restoredV1.load(profile)
        let first = try await loadRestored(restoredV1, record: v1, profile: profile)
        let v2 = try await bookmarks.rememberPickedFolder(fixture.root, profile: profile,
                                                           intent: bookmarks.beginIntent(profile))
        XCTAssertEqual(v2.version, 2)
        let restoredV2 = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: scope)
        restoredV2.load(profile)
        let second = try await loadRestored(restoredV2, record: v2, profile: profile)
        return (first, second)
    }

    private func loadRestored(_ bookmarks: NativeMemoryGalaxyBookmarks,
                              record: NativeMemoryGalaxyBookmarks.Record, profile: LocalProfileID)
        async throws -> MemoryGalaxyResultV2 {
        let root = try await bookmarks.restoreURL(record, profile: profile)
        let session = try runtimeSession(profile: profile)
        do {
            // This matches the selected settings container for either record version.
            try await session.select(root)
            let graph = try await session.load(selectionGeneration: 1)
            await session.clearSelection()
            let settled = await session.cleanup()
            XCTAssertTrue(settled)
            return graph
        } catch {
            await session.clearSelection()
            let settled = await session.cleanup()
            XCTAssertTrue(settled)
            throw error
        }
    }

    private func loadWhileWriting(_ fixture: GalaxyChurnFixture, mode: GalaxyChurnFixture.WriteMode)
        async throws -> GalaxyChurnObservation {
        let session = try runtimeSession(profile: LocalProfileID())
        let store = NativeMemoryGalaxyStore(loader: session)
        try await session.select(fixture.root)
        var readingStarts = 0, writes = 0
        var writeError: Error?
        session.progressHandler = { generation, progress in
            store.updateProgress(progress, generation: generation)
            guard progress.stage == .reading, progress.completed == 0 else { return }
            readingStarts += 1
            do { try fixture.write(mode); writes += 1 }
            catch { writeError = error }
        }
        let writer = Task { @MainActor in
            while !Task.isCancelled {
                do { try fixture.write(mode); writes += 1 }
                catch { writeError = error; break }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        store.beginSelection()
        let deadline = ContinuousClock.now.advanced(by: .seconds(150))
        while store.phase == .loading && ContinuousClock.now < deadline && writeError == nil {
            try? await Task.sleep(for: .milliseconds(20))
        }
        writer.cancel()
        await writer.value
        session.progressHandler = nil
        let phase = store.phase, graph = store.result, changed = store.vaultChangedDuringScan
        await session.clearSelection()
        let settled = await session.cleanup()
        XCTAssertTrue(settled, "The reader and runtime must settle before the fixture is removed")
        if let writeError { throw writeError }
        XCTAssertEqual(phase, .ready)
        guard let graph, phase == .ready else { throw NativeMemoryGalaxyError.unavailable }
        return .init(graph: graph, vaultChangedDuringScan: changed, readingStarts: readingStarts, writes: writes)
    }

    private func runtimeSession(profile: LocalProfileID) throws -> NativeMemoryGalaxySession {
        let locator: any NativeRuntimeExecutableLocating
        if let selected = ProcessInfo.processInfo.environment["FUSION_TEST_NATIVE_CLI_BUNDLE"] {
            let bundle = URL(fileURLWithPath: selected)
            guard !selected.isEmpty, selected.hasPrefix("/"),
                  selected == bundle.standardizedFileURL.path,
                  selected.hasSuffix("/Fusion.app/Contents/Resources/fusion-native-runtime.cjs") else {
                XCTFail("Packaged Galaxy CLI selection is invalid")
                throw NativeMemoryGalaxyError.unavailable
            }
            locator = BundledNativeRuntimeExecutableLocator(resourcesURL: bundle.deletingLastPathComponent(),
                                                              nodeCandidates: [NativeMemoryFixtureNode.executableURL])
            let location = try locator.locate()
            XCTAssertEqual(location.arguments, [selected])
            XCTAssertEqual(location.currentDirectoryURL?.standardizedFileURL,
                           bundle.deletingLastPathComponent().standardizedFileURL)
        } else {
            var repository = URL(fileURLWithPath: #filePath)
            for _ in 0..<6 { repository.deleteLastPathComponent() }
            locator = StaticNativeRuntimeExecutableLocator(location: .init(
                executableURL: NativeMemoryFixtureNode.executableURL,
                arguments: ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types",
                            "--import=./scripts/register-ts-test-loader.mjs", "apps/macos/Runtime/cli.ts"],
                currentDirectoryURL: repository))
        }
        return NativeMemoryGalaxySession(profileID: profile, windowID: UUID(),
            runtime: NativeMemoryGalaxyRuntime(locator: locator))
    }

    private func graphSignature(_ graph: MemoryGalaxyResultV2) throws -> Data {
        struct Signature: Encodable {
            let status: MemoryGalaxyResultV2.Status
            let layout: MemoryGalaxyResultV2.VaultLayout
            let parse: MemoryGalaxyResultV2.Parse
            let skipped: MemoryGalaxyResultV2.Skipped
            let noteCount: Int
            let folderCount: Int
            let unresolvedLinks: Int
            let nodes: [MemoryGalaxyResultV2.Node]
            let edges: [MemoryGalaxyResultV2.Edge]
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Signature(status: graph.status, layout: graph.layout,
            parse: graph.parse, skipped: graph.skipped, noteCount: graph.noteCount,
            folderCount: graph.folderCount, unresolvedLinks: graph.unresolvedLinks,
            nodes: graph.nodes.sorted { $0.id < $1.id }, edges: graph.edges.sorted { $0.id < $1.id }))
    }
}

@MainActor private struct GalaxyChurnObservation {
    let graph: MemoryGalaxyResultV2
    let vaultChangedDuringScan: Bool
    let readingStarts: Int
    let writes: Int
}

@MainActor private final class GalaxyChurnFixture {
    enum WriteMode { case markdown, ignored }
    let root: URL
    private var markdownSerial = 0, ignoredSerial = 0
    init(root: URL) throws { self.root = root }

    func populate() throws {
        let notes = root.appendingPathComponent("Notes", isDirectory: true)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: notes, withIntermediateDirectories: true)
        for folder in 0..<2_600 {
            let directory = notes.appendingPathComponent(String(format: "g%04d", folder), isDirectory: true)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
            let first = Data("# Synthetic \(folder)\n".utf8)
            try first.write(to: directory.appendingPathComponent(String(format: "N%04d.md", folder)))
            if folder < 400 {
                try Data("# Extra \(folder)\n".utf8).write(to:
                    directory.appendingPathComponent(String(format: "X%04d.md", folder)))
            }
            for item in 0..<12 where folder * 12 + item < 30_000 {
                let index = folder * 12 + item
                let ext = index.isMultiple(of: 2) ? "txt" : "json"
                try Data("ignored \(index)\n".utf8).write(to:
                    directory.appendingPathComponent(String(format: "I%05d", index) + "." + ext))
            }
        }
        try Data("hidden synthetic\n".utf8).write(to: notes.appendingPathComponent(".hidden.txt"))
    }

    func write(_ mode: WriteMode) throws {
        let directory = root.appendingPathComponent("Notes/g0000", isDirectory: true)
        switch mode {
        case .markdown:
            markdownSerial += 1
            try Data("# Churn \(markdownSerial)\n".utf8).write(to:
                directory.appendingPathComponent(String(format: "C%06d.md", markdownSerial)))
        case .ignored:
            ignoredSerial += 1
            let stem = String(format: "U%06d", ignoredSerial)
            try Data("ignored text revision \(ignoredSerial)\n".utf8).write(to:
                directory.appendingPathComponent(stem + ".txt"))
            try Data("{\"revision\":\(ignoredSerial)}\n".utf8).write(to:
                directory.appendingPathComponent(stem + ".json"))
            try FileManager.default.createDirectory(at:
                root.appendingPathComponent("Notes/.ignored-" + stem, isDirectory: true),
                withIntermediateDirectories: false)
        }
    }
}

private struct GalaxyChurnBookmarkScope: SecurityScopedBookmarking {
    func start(_ url: URL) -> Bool { true }
    func stop(_ url: URL) {}
    func createReadOnly(_ url: URL) throws -> Data { Data(("read:" + url.path).utf8) }
    func createReadWrite(_ url: URL) throws -> Data { Data(("write:" + url.path).utf8) }
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
        let text = String(decoding: data, as: UTF8.self)
        guard text.hasPrefix("read:") || text.hasPrefix("write:") else { throw NativeMemoryGalaxyError.savedVaultUnavailable }
        let path = String(text.drop(while: { $0 != ":" }).dropFirst())
        return .init(url: URL(fileURLWithPath: path, isDirectory: true), isStale: false)
    }
}
