import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeAgentProvenanceTests: XCTestCase {
    func testReviewedEditCommitsWhenTheSystemProvenanceDiffersFromTheReviewSnapshot() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("trail.txt")
        try Data("trail = open\n".utf8).write(to: source)
        XCTAssertEqual(chmod(source.path, 0o640), 0)
        let project = try AgentWorkspaceRoot(url: root)
        let grant = UUID().uuidString.lowercased()
        let prepared = try project.prepareMutation(.init(callID: UUID().uuidString.lowercased(), grantID: grant,
            toolName: "editFile", arguments: .init(path: "trail.txt", expectedHash: hash("trail = open\n"),
                                                    oldText: "open", newText: "closed")))
        // Keep the real descriptor identities and the reviewed byte/hash pair. Substitute
        // just the earlier provenance observation to model a differently tagged file.
        let earlierProvenance = Data([9, 3, 2, 1])
        XCTAssertNotEqual(try Self.readProvenance(source), earlierProvenance)
        let approved = NativeAgentPreparedMutation(review: prepared.review, parentPath: prepared.parentPath,
            leaf: prepared.leaf, parentChain: prepared.parentChain, originalIdentity: prepared.originalIdentity,
            provenance: earlierProvenance, destination: prepared.destination)

        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "trail = open\n")
        let result = project.commitMutation(approved, authorization: try .init(grantID: grant), checkpoint: { _ in })
        XCTAssertTrue(result.toolResult.success, result.toolResult.output)
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "trail = closed\n")
        XCTAssertNotEqual(try Self.readProvenance(source), earlierProvenance)
        var metadata = stat()
        XCTAssertEqual(lstat(source.path, &metadata), 0)
        XCTAssertEqual(metadata.st_mode & 0o777, 0o640)
        XCTAssertEqual(metadata.st_uid, geteuid())
    }

    func testUnsupportedAttributeIsRefusedBeforeReturningAnEditToReview() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("trail.txt")
        try Data("trail = open\n".utf8).write(to: source)
        let attribute = Data([42])
        XCTAssertEqual(attribute.withUnsafeBytes { setxattr(source.path, "invalid.example.fixture", $0.baseAddress, $0.count, 0, 0) }, 0)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, protectedPaths: .init(protectedRoots: []))
        do {
            _ = try await host.prepareMutation(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
                toolName: "replaceFile", arguments: .init(path: "trail.txt", text: "trail = closed\n",
                                                           expectedHash: hash("trail = open\n"))))
            XCTFail("Unknown attributes must be refused before asking for an edit review")
        } catch NativeAgentMutationFailure.metadata {}
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "trail = open\n")
    }

    func testReadOnlyParentIsRefusedBeforeReturningAnEditToReview() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appendingPathComponent("subfolder")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        let source = parent.appendingPathComponent("trail.txt")
        try Data("trail = open\n".utf8).write(to: source)
        XCTAssertEqual(chmod(parent.path, 0o500), 0)
        defer { _ = chmod(parent.path, 0o700) }
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, protectedPaths: .init(protectedRoots: []))
        do {
            _ = try await host.prepareMutation(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
                toolName: "replaceFile", arguments: .init(path: "subfolder/trail.txt", text: "trail = closed\n",
                                                           expectedHash: hash("trail = open\n"))))
            XCTFail("Read-only parent must be refused before asking for an edit review")
        } catch NativeAgentMutationFailure.unavailable {}
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "trail = open\n")
    }

    private func fixture() throws -> URL {
        let base = ProcessInfo.processInfo.environment["FUSION_PROVENANCE_TEST_ROOT"] ?? "/private/tmp"
        let root = URL(fileURLWithPath: base).appendingPathComponent("FusionProvenance-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }

    private func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func readProvenance(_ url: URL) throws -> Data? {
        let size = getxattr(url.path, "com.apple.provenance", nil, 0, 0, 0)
        if size < 0 && errno == ENOATTR { return nil }
        guard size > 0, size <= 256 else { throw CocoaError(.fileReadUnknown) }
        var bytes = Data(count: size)
        let actual = bytes.withUnsafeMutableBytes {
            getxattr(url.path, "com.apple.provenance", $0.baseAddress, $0.count, 0, 0)
        }
        guard actual == size else { throw CocoaError(.fileReadUnknown) }
        return bytes
    }
}
