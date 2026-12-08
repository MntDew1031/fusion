import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeMemoryVault315StorageTests: XCTestCase {
    private func fixture() throws -> URL {
        let url = URL(fileURLWithPath: "/private/tmp/fusion-vault315-storage-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    func testSearchMatchesPathAndTextWithWebLimitAndNoSymlinkEscape() async throws {
        let root = try fixture(), outside = try fixture()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        let vault = try NativeMemoryVault(url: root)
        _ = try await vault.save("shared/Title Needle.md", text: "first", expectedHash: nil)
        _ = try await vault.save("shared/Text.md", text: "before needle after", expectedHash: nil)
        for number in 0..<22 {
            _ = try await vault.save("shared/Match \(number).md", text: "needle", expectedHash: nil)
        }
        try Data("needle outside".utf8).write(to: outside.appendingPathComponent("Outside.md"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("shared/Outside.md"),
                                                   withDestinationURL: outside.appendingPathComponent("Outside.md"))
        let results = try await vault.search("needle", limit: 100)
        XCTAssertEqual(results.count, 20)
        let title = try await vault.search("Title Needle")
        let text = try await vault.search("before needle")
        XCTAssertEqual(title.map(\.path), ["shared/Title Needle.md"])
        XCTAssertEqual(text.map(\.path), ["shared/Text.md"])
        XCTAssertFalse(results.contains { $0.path == "shared/Outside.md" })
        let empty = try await vault.search("needle", limit: 0)
        XCTAssertTrue(empty.isEmpty)
    }

    func testHistoryReadRestoreConflictAndDeletedRecovery() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try NativeMemoryVault(url: root)
        let path = "shared/Revision.md"
        let one = try await vault.save(path, text: "first", expectedHash: nil)
        let two = try await vault.save(path, text: "second", expectedHash: one.hash)
        let versions = try await vault.history(path)
        XCTAssertEqual(versions.count, 1)
        let readVersion = try await vault.readRevision(path, id: versions[0].id)
        XCTAssertEqual(readVersion.text, "first")
        try Data("outside".utf8).write(to: root.appendingPathComponent(path), options: .atomic)
        do {
            _ = try await vault.restoreRevision(path, id: versions[0].id, expectedHash: two.hash,
                                                expectedRevision: two.revision)
            XCTFail("Restored over an outside change")
        } catch NativeMemoryVault.Failure.conflict {}
        let outside = try await vault.read(path)
        let restored = try await vault.restoreRevision(path, id: versions[0].id, expectedHash: outside.hash,
                                                       expectedRevision: outside.revision)
        XCTAssertEqual(restored.text, "first")
        let newVersions = try await vault.history(path)
        var retainedOutside = false
        for revision in newVersions {
            if try await vault.readRevision(path, id: revision.id).text == "outside" { retainedOutside = true }
        }
        XCTAssertTrue(retainedOutside)
        try await vault.remove(path)
        let recovered = try await vault.restoreRevision(path, id: versions[0].id, expectedHash: nil)
        XCTAssertEqual(recovered.text, "first")
    }

    func testDeletedNoteWithoutEarlierSaveHasRecoverableRevision() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try NativeMemoryVault(url: root)
        let path = "handoffs/Only.md"
        _ = try await vault.save(path, text: "last version", expectedHash: nil)
        try await vault.remove(path)
        let versions = try await vault.history(path)
        XCTAssertEqual(versions.count, 1)
        let previous = try await vault.readRevision(path, id: versions[0].id)
        XCTAssertEqual(previous.text, "last version")
        let restored = try await vault.restoreRevision(path, id: versions[0].id, expectedHash: nil)
        XCTAssertEqual(restored.text, "last version")
        do {
            _ = try await vault.restoreRevision(path, id: versions[0].id, expectedHash: nil)
            XCTFail("overwrote a recreated note")
        } catch NativeMemoryVault.Failure.conflict {}
    }

    func testPinnedContextLimitBudgetFormatAndWorkspaceIsolation() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try NativeMemoryVault(url: root)
        try await vault.makeFolder("workspaces/thread")
        try await vault.makeFolder("workspaces/other")
        for (path, text) in [
            ("shared/A.md", String(repeating: "a", count: 16_000)),
            ("handoffs/B.md", String(repeating: "b", count: 16_000)),
            ("shared/C.md", "left out"),
            ("workspaces/other/Secret.md", "PRIVATE_MARKER_315")
        ] {
            _ = try await vault.save(path, text: text, expectedHash: nil)
            try await vault.togglePin(path)
        }
        let context = try await vault.context(workspaceKey: "thread")
        XCTAssertEqual(context.bytes, 32_000)
        XCTAssertEqual(context.loaded.map(\.path), ["shared/A.md", "handoffs/B.md"])
        XCTAssertEqual(context.omitted, ["shared/C.md"])
        XCTAssertEqual(context.outsideWorkspace, ["workspaces/other/Secret.md"])
        XCTAssertTrue(context.formatted.contains("--- shared/A.md ---\n"))
        XCTAssertTrue(context.formatted.contains("[Memory: shared/path.md]"))
        XCTAssertTrue(context.formatted.contains("Some pinned files exceeded the preload budget."))
        XCTAssertFalse(context.formatted.contains("PRIVATE_MARKER_315"))
        let chatContext = try await vault.context(workspaceKey: "")
        XCTAssertEqual(chatContext.loaded.map(\.path), context.loaded.map(\.path))
        XCTAssertTrue(chatContext.formatted.contains("Current workspace key: none"))
        let isolatedContext = try await vault.context(workspaceKey: "", canInspect: false)
        XCTAssertTrue(isolatedContext.outsideWorkspace.isEmpty)
        XCTAssertFalse(isolatedContext.formatted.contains("Secret.md"))
        do { _ = try await vault.context(workspaceKey: "../other"); XCTFail("accepted an unsafe workspace key") }
        catch NativeMemoryVault.Failure.invalidPath {}
        for number in 0..<12 {
            let path = "shared/Extra \(number).md"
            _ = try await vault.save(path, text: "extra", expectedHash: nil)
            try await vault.togglePin(path)
        }
        _ = try await vault.save("shared/Too Many.md", text: "extra", expectedHash: nil)
        do { try await vault.togglePin("shared/Too Many.md"); XCTFail("accepted a seventeenth pin") }
        catch NativeMemoryVault.Failure.capacity {}
    }

    @MainActor
    func testBacklinksResolveEveryWebVaultFileType() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try NativeMemoryVault(url: root)
        let extensions = ["md", "txt", "json", "yaml", "yml"]
        for ext in extensions {
            _ = try await vault.save("shared/Note.\(ext)", text: "body", expectedHash: nil)
        }
        _ = try await vault.save("shared/Links.md", text: extensions.map { "[link](Note.\($0))" }.joined(separator: " "), expectedHash: nil)
        var repository = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { repository.deleteLastPathComponent() }
        let runtime = NativeMemoryGalaxyRuntime(locator: StaticNativeRuntimeExecutableLocator(location: .init(
            executableURL: NativeMemoryFixtureNode.executableURL,
            arguments: ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types",
                        "--import=./scripts/register-ts-test-loader.mjs", "apps/macos/Runtime/cli.ts"],
            currentDirectoryURL: repository)))
        let links = try await vault.connected("shared/Links.md", budget: 10, runtime: runtime)
        XCTAssertEqual(Set(links.outgoing), Set(extensions.map { "shared/Note.\($0)" }))
        for ext in extensions {
            let backlinks = try await vault.connected("shared/Note.\(ext)", budget: 10, runtime: runtime)
            XCTAssertEqual(backlinks.incoming, ["shared/Links.md"])
        }
    }

    @MainActor
    func testBacklinksMatchGalaxyAndReportPartialBudget() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try NativeMemoryVault(url: root)
        _ = try await vault.save("shared/A.md", text: "[[B]] [[Missing]]", expectedHash: nil)
        _ = try await vault.save("shared/B.md", text: "[[A]]", expectedHash: nil)
        _ = try await vault.save("shared/C.md", text: "[A](A.md)", expectedHash: nil)
        var repository = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { repository.deleteLastPathComponent() }
        let locator = StaticNativeRuntimeExecutableLocator(location: .init(
            executableURL: NativeMemoryFixtureNode.executableURL,
            arguments: ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types",
                        "--import=./scripts/register-ts-test-loader.mjs", "apps/macos/Runtime/cli.ts"],
            currentDirectoryURL: repository))
        let runtime = NativeMemoryGalaxyRuntime(locator: locator)
        let full = try await vault.connected("shared/A.md", budget: 10, runtime: runtime)
        XCTAssertEqual(full.outgoing, ["shared/B.md"])
        XCTAssertEqual(full.incoming, ["shared/B.md", "shared/C.md"])
        XCTAssertFalse(full.partial)
        XCTAssertFalse(full.outgoing.contains("shared/Missing.md"))
        let bounded = try await vault.connected("shared/A.md", budget: 1, runtime: runtime)
        XCTAssertTrue(bounded.partial)
        XCTAssertEqual(bounded.outgoing.count + bounded.incoming.count, 1)

        let session = NativeMemoryGalaxySession(profileID: LocalProfileID(), windowID: UUID(), runtime: runtime)
        try await session.select(root)
        let graph = try await session.load(selectionGeneration: 1)
        let edges = graph.edges.filter { $0.kind == .reference }
        let outgoing = edges.filter { $0.source == "note:shared/A.md" && $0.target.hasPrefix("note:") }
            .map { String($0.target.dropFirst(5)) }
        let incoming = edges.filter { $0.target == "note:shared/A.md" && $0.source.hasPrefix("note:") }
            .map { String($0.source.dropFirst(5)) }
        XCTAssertEqual(Set(full.outgoing), Set(outgoing))
        XCTAssertEqual(Set(full.incoming), Set(incoming))
        XCTAssertEqual(full.unresolved, graph.unresolvedLinks)
        await session.clearSelection()
        let cleanedUp = await session.cleanup()
        XCTAssertTrue(cleanedUp)
    }
}
