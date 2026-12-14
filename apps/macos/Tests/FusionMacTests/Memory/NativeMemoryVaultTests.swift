import Foundation
import XCTest
import FusionCore
@testable import FusionMac

final class NativeMemoryVaultTests: XCTestCase {
    private func fixture() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-vault312-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)

        return root
    }

    private func witness(in root: URL) -> URL {
        root.appendingPathComponent(".fixture-import-witness", isDirectory: true)
    }

    func testTreeMoveDeleteAndRecoverInEveryScope() async throws {
        let root = try fixture()
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let vault = try NativeMemoryVault(url: root, importWitnessDirectory: witness(in: root))
        try await vault.makeFolder("workspaces/fixture")
        for scope in ["shared", "workspaces/fixture", "handoffs"] {
            let folder = scope + "/Nested"
            try await vault.makeFolder(folder)
            _ = try await vault.save(folder + "/Note.md", text: "synthetic", expectedHash: nil)
            try await vault.move(folder + "/Note.md", to: folder + "/Renamed.md")
            let moved = scope + "/Moved"
            try await vault.move(folder, to: moved)
            try await vault.move(moved + "/Renamed.md", to: scope + "/Loose.md")
            try await vault.togglePin(scope + "/Loose.md")
            try await vault.remove(scope + "/Loose.md")
            let items = try await vault.recovery()
            try await vault.recover(XCTUnwrap(items.first { $0.path == scope + "/Loose.md" }))
            try await vault.move(scope + "/Loose.md", to: moved + "/Renamed.md")
            try await vault.remove(moved)
            let folderItems = try await vault.recovery()
            try await vault.recover(XCTUnwrap(folderItems.first { $0.path == moved }))
            let restored = try await vault.read(moved + "/Renamed.md")
            XCTAssertEqual(restored.text, "synthetic")
        }
    }

    func testAgentDefaultOverrideAndNoTraversal() async throws {
        let root = try fixture()
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let outside = try fixture()
        defer { try? FileManager.default.trashItem(at: outside, resultingItemURL: nil) }
        let vault = try NativeMemoryVault(url: root, importWitnessDirectory: witness(in: root))
        try await vault.makeFolder("shared/Notes")
        try await vault.setDefault("shared/Notes")
        let first = try await vault.writeFromAgent("A.md", text: "default", expectedHash: nil, destination: nil)
        let next = try await vault.writeFromAgent("B.md", text: "override", expectedHash: nil, destination: "handoffs")
        XCTAssertEqual(first.path, "shared/Notes/A.md")
        XCTAssertEqual(next.path, "handoffs/B.md")
        try Data("untouched".utf8).write(to: outside.appendingPathComponent("B.md"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("shared/link"), withDestinationURL: outside)
        for path in ["/B.md", "../B.md", "./B.md", ".../B.md", "link/B.md", "a\\b.md", "a//b.md",
                     "Agent.txt", "Agent.json", "Agent.yaml", "Agent.yml"] {
            do {
                _ = try await vault.writeFromAgent(path, text: "bad", expectedHash: nil, destination: "shared")
                XCTFail("accepted an invalid or unowned path")
            } catch {}
        }
        XCTAssertEqual(try Data(contentsOf: outside.appendingPathComponent("B.md")), Data("untouched".utf8))
    }

    func testOutsideEditRefusesSaveAndPreservesBothCopies() async throws {
        let root = try fixture()
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let vault = try NativeMemoryVault(url: root, importWitnessDirectory: witness(in: root))
        let path = "handoffs/Conflict.md"
        let opened = try await vault.save(path, text: "before", expectedHash: nil)
        try Data("external".utf8).write(to: root.appendingPathComponent(path), options: .atomic)
        do {
            _ = try await vault.save(path, text: "mine", expectedHash: opened.hash)
            XCTFail("overwrote an outside edit")
        } catch NativeMemoryVault.Failure.conflict {}
        let reloaded = try await vault.read(path)
        XCTAssertEqual(reloaded.text, "external")
        let copy = try await vault.keepCopy(path, text: "mine")
        XCTAssertNotEqual(copy.path, path)
        XCTAssertEqual(copy.text, "mine")
        let untouched = try await vault.read(path)
        XCTAssertEqual(untouched.hash, reloaded.hash)
    }

    @MainActor func testMemoryToolsRefuseOutsideLinkAndHiddenTraversalName() async throws {
        let root = try fixture()
        let outside = try fixture()
        defer { for url in [root, outside] { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) } }
        let suite = "fusion.test.vault322." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = LocalProfileID()
        let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: SyntheticVaultBookmarkScope())
        let access = NativeMemoryVaultAccess(bookmarks: bookmarks, importWitnessDirectory: witness(in: root))
        try await access.choose(root, profile: profile)
        let vault = try await access.vault(profile)
        try await vault.ensureScopes()
        let canary = Data("SYNTHETIC_OUTSIDE_CANARY".utf8)
        let target = outside.appendingPathComponent("Canary.md")
        try canary.write(to: target)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("shared/External.md"), withDestinationURL: target)
        try Data("SYNTHETIC_HIDDEN_CANARY".utf8).write(to: root.appendingPathComponent("shared/..Hidden.md"))
        let binding = try NativeMemoryRunBinding(profile: profile, record: XCTUnwrap(access.grant(profile)),
            destination: nil, workspaceKey: "", access: access)
        func execute(_ tool: String, _ arguments: [String: String]) async throws -> NativeMemoryToolResult {
            let input = try JSONSerialization.data(withJSONObject: arguments)
            let decoded = try JSONDecoder().decode(NativeMemoryToolArguments.self, from: input)
            return await binding.execute(.init(callID: UUID().uuidString.lowercased(),
                grantID: binding.configuration.grantId, toolName: tool, arguments: decoded))
        }
        let tree = try await vault.entries()
        XCTAssertFalse(tree.contains { $0.path.contains("External.md") || $0.path.contains("..Hidden.md") })
        let inspection = try await execute("memory_inspect", [:])
        XCTAssertTrue(inspection.success)
        for name in ["External.md", "..Hidden.md"] {
            XCTAssertFalse(inspection.output.contains(name))
            let read = try await execute("memory_read", ["path": "shared/" + name])
            XCTAssertFalse(read.success)
            XCTAssertFalse(read.output.contains("SYNTHETIC_"))
            let write = try await execute("memory_write", ["relativePath": name, "destination": "shared", "text": "refused"])
            XCTAssertFalse(write.success)
            print("VAULT322-ISOLATION \(name): absent from tree and inspect; read and write refused")
        }
        XCTAssertEqual(try Data(contentsOf: target), canary)
    }

    @MainActor func testTreeAndGalaxyUseSameRootAndOldGrantIsRevoked() async throws {
        let root = try fixture()
        let second = try fixture()
        defer { for url in [root, second] { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) } }
        let suite = "fusion.test.vault312." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = LocalProfileID()
        let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: SyntheticVaultBookmarkScope())
        let access = NativeMemoryVaultAccess(bookmarks: bookmarks, importWitnessDirectory: witness(in: root))
        try await access.choose(root, profile: profile)
        let exactGrant = try XCTUnwrap(access.grant(profile))
        XCTAssertNil(access.grant(LocalProfileID()))
        let vault = try await access.vault(profile, matching: exactGrant)
        _ = try await vault.save("shared/Observed.md", text: "# Synthetic note", expectedHash: nil)
        let sameURL = try await bookmarks.restoreURL(exactGrant, profile: profile)
        let selection = try NativeMemoryGalaxySelection.open(sameURL, profileID: profile, windowID: UUID())
        let capture = try NativeMemoryGalaxySnapshotReader().capture(selection, operation: .init())
        XCTAssertEqual(capture.input.inventory.map(\.path), ["shared/Observed.md"])
        try await access.choose(second, profile: profile)
        do { _ = try await vault.read("shared/Observed.md"); XCTFail("superseded vault remains readable") }
        catch NativeMemoryVault.Failure.unavailable {}
        do { _ = try await access.vault(profile, matching: exactGrant); XCTFail("old grant followed replacement") }
        catch {}
    }

    func testRevokedRunCannotWrite() async throws {
        let root = try fixture()
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let vault = try NativeMemoryVault(url: root, importWitnessDirectory: witness(in: root))
        try await vault.ensureScopes()
        let id = UUID().uuidString.lowercased()
        let fence = try NativeWorkspacePublicationFence(grantID: id)
        fence.revoke()
        do {
            _ = try await vault.writeFromAgent("Cancelled.md", text: "must not write",
                expectedHash: nil, destination: "shared", authorize: .init(fence: fence, grantID: id))
            XCTFail("a revoked run wrote a note")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("shared/Cancelled.md").path))
    }
}

struct SyntheticVaultBookmarkScope: SecurityScopedBookmarking {
    func start(_ url: URL) -> Bool { true }
    func stop(_ url: URL) {}
    func createReadOnly(_ url: URL) throws -> Data { Data(url.path.utf8) }
    func createReadWrite(_ url: URL) throws -> Data { Data(url.path.utf8) }
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
        .init(url: URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), isStale: false)
    }
}
