import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeAgentLargeFileHostTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/private/tmp/FusionAgentLargeFileTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    private func write(_ path: String, _ text: String) throws { try Data(text.utf8).write(to: root.appendingPathComponent(path)) }
    private func text(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
    private func hash(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    private func request(_ host: NativeAgentWorkspaceHost, _ tool: String, _ arguments: NativeWorkspaceToolArguments) -> NativeWorkspaceToolCall {
        .init(callID: UUID().uuidString.lowercased(), grantID: host.grantID, toolName: tool, arguments: arguments)
    }
    private func commit(_ host: NativeAgentWorkspaceHost, _ review: NativeAgentMutationReview) async throws -> NativeWorkspaceToolResult {
        await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
    }
    private func json(_ result: NativeWorkspaceToolResult) throws -> [String: Any] {
        XCTAssertTrue(result.success, result.output)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
    }
    private func rejected(_ host: NativeAgentWorkspaceHost, _ request: NativeWorkspaceToolCall, reason: String? = nil) async {
        do { _ = try await host.prepareMutation(request); XCTFail("Unexpected prepared mutation") }
        catch { if let reason { XCTAssertTrue(error.localizedDescription.contains(reason), error.localizedDescription) } }
    }
    private func readRange(_ host: NativeAgentWorkspaceHost, _ path: String, start: Int, count: Int = 200) async -> NativeWorkspaceToolResult {
        await host.execute(request(host, "readFileRange", .init(path: path, startLine: start, maxLines: count)))
    }

    func testExactMaximumCreateAndWorstEscapedWholeReadAreComplete() async throws {
        let contents = String(repeating: "\u{0001}", count: 262_144)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let review = try await host.prepareMutation(request(host, "createFile", .init(path: "large.txt", text: contents)))
        let created = try await commit(host, review)
        XCTAssertTrue(created.success, created.output)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("large.txt")), Data(contents.utf8))
        let result = await host.execute(request(host, "readFile", .init(path: "large.txt")))
        XCTAssertGreaterThan(result.output.utf8.count, 1_500_000)
        XCTAssertLessThanOrEqual(result.output.utf8.count, NativeWorkspaceToolLimits.maximumResultBytes)
        let object = try json(result)
        XCTAssertEqual(Set(object.keys), ["path", "text", "byteCount", "sha256"])
        XCTAssertEqual(object["text"] as? String, contents)
        XCTAssertEqual(object["byteCount"] as? Int, 262_144)
        XCTAssertEqual(object["sha256"] as? String, hash(contents))
    }
    func testLargeReplaceAndMovePreserveExactCompleteContents() async throws {
        let before = String(repeating: "héllo 🌍\n", count: 4000)
        let after = before + "let final = true\n"
        try write("source.swift", before)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let replacement = try await host.prepareMutation(request(host, "replaceFile", .init(path: "source.swift", text: after, expectedHash: hash(before))))
        XCTAssertEqual(replacement.oldText, before); XCTAssertEqual(replacement.newText, after)
        let replaced = try await commit(host, replacement)
        XCTAssertTrue(replaced.success, replaced.output); XCTAssertEqual(try text("source.swift"), after)
        var oldMetadata = stat(); XCTAssertEqual(lstat(root.appendingPathComponent("source.swift").path, &oldMetadata), 0)
        let movement = try await host.prepareMutation(request(host, "movePath", .init(path: "source.swift", destination: "moved.swift")))
        let moved = try await commit(host, movement)
        XCTAssertTrue(moved.success, moved.output); XCTAssertEqual(try text("moved.swift"), after)
        var newMetadata = stat(); XCTAssertEqual(lstat(root.appendingPathComponent("moved.swift").path, &newMetadata), 0)
        XCTAssertEqual(newMetadata.st_ino, oldMetadata.st_ino)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("source.swift").path))
    }
    func testOverMaximumCreateAndReadReturnNoPartialContents() async throws {
        let contents = String(repeating: "x", count: 262_145)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        await rejected(host, request(host, "createFile", .init(path: "new.txt", text: contents)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("new.txt").path))
        try write("existing.txt", contents)
        let result = await host.execute(request(host, "readFile", .init(path: "existing.txt")))
        XCTAssertFalse(result.success); XCTAssertTrue(result.output.contains("262144"))
        XCTAssertLessThan(result.output.utf8.count, NativeWorkspaceToolLimits.maximumFailureResultBytes)
    }
    func testRangePaginationPreservesCRLFUnicodeAndStableFullFileHash() async throws {
        let lines = (1...400).map { "line \($0): héllo 🌍\r\n" }
        let contents = lines.joined()
        try write("source.txt", contents)
        let host = try NativeAgentWorkspaceHost(rootURL: root)
        let first = try json(await readRange(host, "source.txt", start: 1))
        let second = try json(await readRange(host, "source.txt", start: 201))
        XCTAssertEqual(first["text"] as? String, lines.prefix(200).joined())
        XCTAssertEqual(first["startLine"] as? Int, 1); XCTAssertEqual(first["endLine"] as? Int, 200)
        XCTAssertEqual(first["nextStartLine"] as? Int, 201); XCTAssertEqual(first["truncated"] as? Bool, true)
        XCTAssertEqual(second["text"] as? String, lines.suffix(200).joined())
        XCTAssertEqual(second["endLine"] as? Int, 400); XCTAssertNil(second["nextStartLine"])
        XCTAssertEqual(second["truncated"] as? Bool, false)
        for object in [first, second] {
            XCTAssertEqual(object["totalLines"] as? Int, 400)
            XCTAssertEqual(object["fullFileByteCount"] as? Int, contents.utf8.count)
            XCTAssertEqual(object["sha256"] as? String, hash(contents))
            XCTAssertEqual(object["byteCount"] as? Int, (object["text"] as? String)?.utf8.count)
        }
    }
    func testRangeByteBudgetStopsAtACompleteUTF8LineAndReportsContinuation() async throws {
        let line = String(repeating: "🌍", count: 50) + "\n" // 201 UTF-8 bytes.
        try write("source.txt", String(repeating: line, count: 200))
        let host = try NativeAgentWorkspaceHost(rootURL: root)
        let object = try json(await readRange(host, "source.txt", start: 1))
        XCTAssertEqual(object["text"] as? String, String(repeating: line, count: 81))
        XCTAssertEqual(object["byteCount"] as? Int, 81 * 201)
        XCTAssertEqual(object["endLine"] as? Int, 81)
        XCTAssertEqual(object["nextStartLine"] as? Int, 82)
        XCTAssertEqual(object["truncated"] as? Bool, true)
    }
    func testExactly16KiBUnicodeLineAndEditFragmentsAreAccepted() async throws {
        let unicode = String(repeating: "🙂", count: 4096)
        try write("line.txt", unicode)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let range = try json(await readRange(host, "line.txt", start: 1))
        XCTAssertEqual(range["byteCount"] as? Int, 16_384)
        XCTAssertEqual(range["text"] as? String, unicode)
        XCTAssertEqual(range["truncated"] as? Bool, false)
        let oldFragment = String(repeating: "x", count: 16_384)
        let original = "prefix:" + oldFragment + ":suffix"
        try write("edit.txt", original)
        let review = try await host.prepareMutation(request(host, "editFile", .init(path: "edit.txt", expectedHash: hash(original), oldText: oldFragment, newText: unicode)))
        let result = try await commit(host, review)
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try text("edit.txt"), "prefix:" + unicode + ":suffix")
    }
    func testLongFirstRequestedLineFailsExplicitlyAndLaterLinesRemainReadable() async throws {
        try write("source.txt", String(repeating: "x", count: 16_385) + "\ntail\n")
        let host = try NativeAgentWorkspaceHost(rootURL: root)
        let rejected = await readRange(host, "source.txt", start: 1)
        XCTAssertFalse(rejected.success); XCTAssertTrue(rejected.output.contains("16384"))
        let tail = try json(await readRange(host, "source.txt", start: 2))
        XCTAssertEqual(tail["text"] as? String, "tail\n")
        XCTAssertEqual(tail["startLine"] as? Int, 2); XCTAssertEqual(tail["endLine"] as? Int, 2)
        XCTAssertEqual(tail["truncated"] as? Bool, false)
    }
    func testEmptyRangeAndRangeBoundariesAreExplicit() async throws {
        try write("empty.txt", ""); try write("lines.txt", "one\rtwo\nthree")
        let host = try NativeAgentWorkspaceHost(rootURL: root)
        let empty = try json(await readRange(host, "empty.txt", start: 1))
        XCTAssertEqual(empty["text"] as? String, ""); XCTAssertEqual(empty["byteCount"] as? Int, 0)
        XCTAssertEqual(empty["totalLines"] as? Int, 0); XCTAssertEqual(empty["endLine"] as? Int, 0)
        XCTAssertEqual(empty["startLine"] as? Int, 1); XCTAssertNil(empty["nextStartLine"])
        for (path, start, count) in [("empty.txt", 2, 1), ("lines.txt", 0, 1), ("lines.txt", 1, 201)] {
            let invalid = await readRange(host, path, start: start, count: count)
            XCTAssertFalse(invalid.success)
        }
        let middle = try json(await readRange(host, "lines.txt", start: 2, count: 1))
        XCTAssertEqual(middle["text"] as? String, "two\n"); XCTAssertEqual(middle["totalLines"] as? Int, 3)
        let pastEnd = try json(await readRange(host, "lines.txt", start: 4, count: 1))
        XCTAssertEqual(pastEnd["text"] as? String, "")
        XCTAssertEqual(pastEnd["byteCount"] as? Int, 0)
        XCTAssertEqual(pastEnd["totalLines"] as? Int, 3)
        XCTAssertEqual(pastEnd["startLine"] as? Int, 4)
        XCTAssertEqual(pastEnd["endLine"] as? Int, 3)
        XCTAssertEqual(pastEnd["truncated"] as? Bool, false)
        XCTAssertNil(pastEnd["nextStartLine"])
    }
    func testUniqueFragmentEditProducesReviewedFullLargeFileAndVerifiedReplacement() async throws {
        let before = String(repeating: "// unchanged 🌍\n", count: 3000) + "let value = 1\n"
        let after = String(repeating: "// unchanged 🌍\n", count: 3000) + "let value = 2\n"
        try write("source.swift", before)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let review = try await host.prepareMutation(request(host, "editFile", .init(path: "source.swift", expectedHash: hash(before), oldText: "let value = 1", newText: "let value = 2")))
        XCTAssertEqual(review.operation, .replaceFile); XCTAssertEqual(review.toolName, "editFile")
        XCTAssertEqual(review.oldText, before); XCTAssertEqual(review.newText, after)
        XCTAssertEqual(try text("source.swift"), before)
        let result = try await commit(host, review)
        XCTAssertTrue(result.success, result.output); XCTAssertEqual(try text("source.swift"), after)
        let receipt = try json(result)
        XCTAssertEqual(receipt["sha256"] as? String, hash(after))
        let recovery = try XCTUnwrap(receipt["recoveryPath"] as? String)
        XCTAssertEqual(try text(recovery + "/original"), before)
        XCTAssertEqual(try text(recovery + "/proposed"), before)
    }
    func testFragmentAmbiguityMissingTextAndStaleHashesNeverPrepareWrites() async throws {
        try write("source.txt", "aaa needle needle")
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        for fragment in ["aa", "needle"] {
            await rejected(host, request(host, "editFile", .init(path: "source.txt", expectedHash: hash("aaa needle needle"), oldText: fragment, newText: "replacement")), reason: "more than once")
        }
        await rejected(host, request(host, "editFile", .init(path: "source.txt", expectedHash: hash("aaa needle needle"), oldText: "missing", newText: "replacement")), reason: "not found")
        await rejected(host, request(host, "editFile", .init(path: "source.txt", expectedHash: hash("stale"), oldText: "aaa", newText: "replacement")))
        XCTAssertEqual(try text("source.txt"), "aaa needle needle")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["source.txt"])
    }
    func testFragmentMatchingUsesExactUTF8RatherThanUnicodeCanonicalEquivalence() async throws {
        let decomposed = "e\u{0301}"
        try write("source.txt", decomposed)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        await rejected(host, request(host, "editFile", .init(path: "source.txt", expectedHash: hash(decomposed), oldText: "é", newText: "changed")), reason: "not found")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("source.txt")), Data(decomposed.utf8))
    }
    func testFragmentAndResultLimitsPermitDeletionButRejectOversizeProposal() async throws {
        let maximum = String(repeating: "x", count: 262_143) + "z"
        try write("source.txt", maximum)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        await rejected(host, request(host, "editFile", .init(path: "source.txt", expectedHash: hash(maximum), oldText: "z", newText: "larger")), reason: "262144")
        await rejected(host, request(host, "editFile", .init(path: "source.txt", expectedHash: hash(maximum), oldText: "z", newText: String(repeating: "y", count: 16_385))))
        await rejected(host, request(host, "editFile", .init(path: "source.txt", expectedHash: hash(maximum), oldText: "", newText: "x")))
        let deletion = try await host.prepareMutation(request(host, "editFile", .init(path: "source.txt", expectedHash: hash(maximum), oldText: "z", newText: "")))
        let result = try await commit(host, deletion)
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("source.txt")), Data(String(repeating: "x", count: 262_143).utf8))
    }
    func testSearchKeepsIndependent16KiBAdmissionWhileWholeReadAllowsLargeFiles() async throws {
        let large = String(repeating: "x", count: 100_000) + "NEEDLE"
        try write("large.txt", large); try write("small.txt", "NEEDLE")
        let host = try NativeAgentWorkspaceHost(rootURL: root)
        let read = try json(await host.execute(request(host, "readFile", .init(path: "large.txt"))))
        XCTAssertEqual(read["text"] as? String, large)
        let search = try json(await host.execute(request(host, "searchFiles", .init(path: ".", query: "needle"))))
        XCTAssertEqual(search["skippedLargeFiles"] as? Int, 1)
        XCTAssertEqual(search["contentBytesRead"] as? Int, 6)
        let entries = try XCTUnwrap(search["entries"] as? [[String: Any]])
        XCTAssertEqual(entries.compactMap { $0["path"] as? String }, ["small.txt"])
    }
}
