import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeAgentWorkspaceHostTests: XCTestCase {
    private var fixture: URL!
    override func setUpWithError() throws {
        // Foundation can preserve the /var symlink even after resolving. Use
        // a physical path because production traversal rejects every symlink.
        fixture = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("FusionAgentWorkspaceTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: fixture) }

    private func call(_ host: NativeAgentWorkspaceHost, _ name: String, path: String = ".", query: String? = nil,
                      text: String? = nil, expectedHash: String? = nil) async -> NativeWorkspaceToolResult {
        await host.execute(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: name, arguments: .init(path: path, text: text, query: query, expectedHash: expectedHash)))
    }
    private func json(_ result: NativeWorkspaceToolResult) throws -> [String: Any] {
        XCTAssertTrue(result.success, result.output)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
    }
    private func write(_ name: String, _ text: String) throws {
        try Data(text.utf8).write(to: fixture.appendingPathComponent(name))
    }

    func testReadsCompleteUTF8AndExactHash() async throws {
        let text = "name: Fusion\nmessage: héllo 🌍\n"
        try write("test.yaml", text)
        let host = try NativeAgentWorkspaceHost(rootURL: fixture)
        let result = try json(await call(host, "readFile", path: "test.yaml"))
        XCTAssertEqual(result["text"] as? String, text)
        XCTAssertEqual(result["byteCount"] as? Int, text.utf8.count)
        XCTAssertEqual(result["sha256"] as? String, SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(NativeAgentWorkspaceHost.advertisedToolNames, ["listDirectory", "readFile", "readFileRange", "searchFiles"])
    }

    func testListingIsDeterministicAndReportsRemainingEntries() async throws {
        for index in (0..<55).reversed() { try write(String(format: "file%02d.txt", index), "") }
        let host = try NativeAgentWorkspaceHost(rootURL: fixture)
        let first = await call(host, "listDirectory")
        let second = await call(host, "listDirectory")
        XCTAssertEqual(first.success, second.success)
        XCTAssertEqual(first.output, second.output)
        let result = try json(first)
        let entries = try XCTUnwrap(result["entries"] as? [[String: Any]])
        XCTAssertEqual(entries.count, 50)
        XCTAssertEqual(entries.first?["name"] as? String, "file00.txt")
        XCTAssertEqual(result["hasMore"] as? Bool, true)
        XCTAssertEqual(result["totalEntries"] as? Int, 55)
        XCTAssertLessThanOrEqual(first.output.utf8.count, NativeWorkspaceToolLimits.maximumResultBytes)
    }

    func testSearchFindsNestedContentAndReportsSkippedFiles() async throws {
        try FileManager.default.createDirectory(at: fixture.appendingPathComponent("nested"), withIntermediateDirectories: false)
        try write("nested/source.swift", "let feature = \"Needle\"\n")
        try write("needle.txt", "named match")
        try write("large.txt", String(repeating: "x", count: 16385))
        try Data([0, 255, 1]).write(to: fixture.appendingPathComponent("binary.dat"))
        try FileManager.default.createSymbolicLink(at: fixture.appendingPathComponent("link"), withDestinationURL: fixture)
        let host = try NativeAgentWorkspaceHost(rootURL: fixture)
        let result = try json(await call(host, "searchFiles", query: "needle"))
        let entries = try XCTUnwrap(result["entries"] as? [[String: Any]])
        XCTAssertEqual(Set(entries.compactMap { $0["path"] as? String }), ["needle.txt", "nested/source.swift"])
        XCTAssertEqual(result["skippedLargeFiles"] as? Int, 1)
        XCTAssertEqual(result["skippedBinaryFiles"] as? Int, 1)
        XCTAssertEqual(result["skippedLinksAndSpecialFiles"] as? Int, 1)
        XCTAssertEqual(result["hasMore"] as? Bool, false)
    }

    func testRejectsSymlinkAncestorsLeavesAndGrantRoot() async throws {
        let selected = fixture.appendingPathComponent("selected")
        let outside = fixture.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try write("outside/secret.txt", "must never return this")
        try FileManager.default.createSymbolicLink(at: selected.appendingPathComponent("escape"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: selected.appendingPathComponent("secret.txt"), withDestinationURL: outside.appendingPathComponent("secret.txt"))
        let host = try NativeAgentWorkspaceHost(rootURL: selected)
        for path in ["escape/secret.txt", "secret.txt", "../outside/secret.txt", outside.appendingPathComponent("secret.txt").path] {
            let result = await call(host, "readFile", path: path)
            XCTAssertFalse(result.success)
            XCTAssertFalse(result.output.contains("must never return this"))
        }
        XCTAssertThrowsError(try NativeAgentWorkspaceHost(rootURL: selected.appendingPathComponent("escape")))
    }

    func testRejectsRootReplacementAndNestedSymlinkReplacement() async throws {
        let selected = fixture.appendingPathComponent("selected")
        try FileManager.default.createDirectory(at: selected.appendingPathComponent("nested"), withIntermediateDirectories: true)
        try write("selected/nested/value.txt", "original")
        let host = try NativeAgentWorkspaceHost(rootURL: selected)
        try FileManager.default.moveItem(at: selected, to: fixture.appendingPathComponent("old"))
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
        try write("selected/value.txt", "replacement")
        let replaced = await call(host, "listDirectory")
        XCTAssertFalse(replaced.success)
        try FileManager.default.removeItem(at: selected)
        try FileManager.default.moveItem(at: fixture.appendingPathComponent("old"), to: selected)
        try FileManager.default.moveItem(at: selected.appendingPathComponent("nested"), to: fixture.appendingPathComponent("detached"))
        try FileManager.default.createSymbolicLink(at: selected.appendingPathComponent("nested"), withDestinationURL: fixture.appendingPathComponent("detached"))
        let linked = await call(host, "readFile", path: "nested/value.txt")
        XCTAssertFalse(linked.success)
    }

    func testRejectsSpecialBinaryAndOversizeFilesWithoutPartialContent() async throws {
        try write("large.txt", String(repeating: "x", count: NativeWorkspaceToolLimits.maximumTextBytes + 1))
        try Data([0xff, 0xfe]).write(to: fixture.appendingPathComponent("invalid.txt"))
        XCTAssertEqual(Darwin.mkfifo(fixture.appendingPathComponent("pipe").path, 0o600), 0)
        let host = try NativeAgentWorkspaceHost(rootURL: fixture)
        for path in ["large.txt", "invalid.txt", "pipe"] {
            let result = await call(host, "readFile", path: path)
            XCTAssertFalse(result.success, path)
            XCTAssertLessThan(result.output.utf8.count, 1024)
        }
    }

    func testRevokedWrongGrantAndCancelledCallsReturnNoContent() async throws {
        try write("test.txt", "private contents")
        let host = try NativeAgentWorkspaceHost(rootURL: fixture)
        let foreign = await host.execute(.init(callID: UUID().uuidString.lowercased(), grantID: UUID().uuidString.lowercased(),
            toolName: "readFile", arguments: .init(path: "test.txt")))
        XCTAssertFalse(foreign.success)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await host.execute(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
                toolName: "readFile", arguments: .init(path: "test.txt")))
        }
        let cancelled = await task.value
        XCTAssertFalse(cancelled.success)
        XCTAssertTrue(cancelled.output.contains("cancelled"))
        await host.revoke()
        let revoked = await call(host, "readFile", path: "test.txt")
        XCTAssertFalse(revoked.success)
        XCTAssertTrue(revoked.output.contains("revoked"))
    }

    func testWritesRemainUnavailableEvenWithPlausibleHash() async throws {
        try write("test.txt", "unchanged")
        let host = try NativeAgentWorkspaceHost(rootURL: fixture)
        let result = await call(host, "replaceFile", path: "test.txt", text: "changed", expectedHash: String(repeating: "0", count: 64))
        XCTAssertFalse(result.success)
        XCTAssertEqual(try String(contentsOf: fixture.appendingPathComponent("test.txt")), "unchanged")
    }
}
