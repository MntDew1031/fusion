import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeGitIndexMutationSandboxTests: XCTestCase {
    private func prepared(_ fixture: GitSandboxFixture, _ tool: NativeGitToolLocator.Tool) throws -> NativeGitIndexMutationSandbox.Description {
        try FileManager.default.createDirectory(at: fixture.home.appendingPathComponent("objects"), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return try NativeGitIndexMutationSandbox.prepare(tool: tool, repository: fixture.repo, scratch: fixture.home)
    }
    private func run(_ fixture: GitSandboxFixture, _ description: NativeGitIndexMutationSandbox.Description,
                     _ command: NativeGitIndexMutationSandbox.Command) async throws -> NativeOwnedReadProcess.Capture {
        let invocation = try description.invocation(for: command)
        try invocation.revalidate()
        return try await fixture.run(invocation.executable, invocation.arguments, environment: invocation.environment)
    }
    func testActualScratchStageRemoveAndClosedReadCommandsPreserveRepository() async throws {
        let fixture = try GitSandboxFixture(); defer { fixture.removeIfSettled() }
        let tool = try await fixture.locate(); try await fixture.setupRepository(tool)
        let description = try prepared(fixture, tool)
        let content = Data("sealed\r\nbytes\n".utf8)
        let path = Data("-comma,tab\tline\n.txt".utf8)
        try content.write(to: fixture.repo.appendingPathComponent(String(decoding: path, as: UTF8.self)))
        try content.write(to: description.sealedInput)
        XCTAssertEqual(chmod(description.sealedInput.path, 0o400), 0)
        let before = try snapshot(fixture.repo)
        let empty = try await run(fixture, description, .emptyIndex); XCTAssertTrue(fixture.isComplete(empty))
        let hashed = try await run(fixture, description, .hashCapturedBlob); XCTAssertTrue(fixture.isComplete(hashed))
        let oid = Data(Insecure.SHA1.hash(data: Data("blob \(content.count)\0".utf8) + content))
        XCTAssertEqual(String(decoding: hashed.stdout, as: UTF8.self), oid.map { String(format: "%02x", $0) }.joined() + "\n")
        let staged = try await run(fixture, description, .cacheInfo(path: path, mode: 0o100644, objectID: oid))
        XCTAssertTrue(fixture.isComplete(staged), String(decoding: staged.stderr, as: UTF8.self))
        let stagedIndex = try Data(contentsOf: description.candidateIndex)
        XCTAssertTrue(stagedIndex.range(of: path) != nil)
        let removed = try await run(fixture, description, .remove(path: path)); XCTAssertTrue(fixture.isComplete(removed))
        XCTAssertNil(try Data(contentsOf: description.candidateIndex).range(of: path))
        let status = try await run(fixture, description, .status); XCTAssertTrue(fixture.isComplete(status))
        XCTAssertTrue(status.stdout.range(of: path) != nil) // Original index remains unborn/untracked.
        let config = try await run(fixture, description, .configuration); XCTAssertTrue(fixture.isComplete(config))
        let head = try await run(fixture, description, .head)
        XCTAssertEqual(head.exitCode, 1); XCTAssertTrue(head.snapshot.readersClosed)
        XCTAssertEqual(try snapshot(fixture.repo), before)
    }
    func testCapturedHeadTreeEntryAndLiteralArgumentFraming() async throws {
        let fixture = try GitSandboxFixture(); defer { fixture.removeIfSettled() }
        let tool = try await fixture.locate(); try await fixture.setupRepository(tool)
        let path = "-x,\t\n"; try Data("a".utf8).write(to: fixture.repo.appendingPathComponent(path))
        try await fixture.git(tool, ["add", "--", path])
        try await fixture.git(tool, ["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "commit", "--quiet", "-m", "fixture"])
        let description = try prepared(fixture, tool)
        let head = try await run(fixture, description, .head); XCTAssertTrue(fixture.isComplete(head))
        let hex = String(decoding: head.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let chars = Array(hex.utf8)
        let oid = Data(stride(from: 0, to: chars.count, by: 2).map { UInt8(String(decoding: chars[$0..<$0+2], as: UTF8.self), radix: 16)! })
        let tree = try await run(fixture, description, .treeEntry(capturedOID: oid, path: Data(path.utf8)))
        XCTAssertTrue(fixture.isComplete(tree)); XCTAssertEqual(Data(tree.stdout.suffix(path.utf8.count + 1)), Data(path.utf8) + Data([0]))
        let invocation = try description.invocation(for: .treeEntry(capturedOID: oid, path: Data(path.utf8)))
        XCTAssertEqual(invocation.arguments.last, path)
        XCTAssertNil(invocation.environment["GIT_INDEX_FILE"])
        XCTAssertNil(invocation.environment["GIT_OBJECT_DIRECTORY"])
        XCTAssertEqual(invocation.arguments.filter { $0 == NativeGitReadSandbox.profile }.count, 1)
    }
    func testMalformedPathsObjectsModesAndScratchInputsRefuse() async throws {
        let fixture = try GitSandboxFixture(); defer { fixture.removeIfSettled() }
        let tool = try await fixture.locate(); let description = try prepared(fixture, tool)
        let oid = Data(repeating: 1, count: 20)
        for path in [Data(), Data([255]), Data("../x".utf8), Data("/x".utf8), Data("a//b".utf8), Data("a/.GIT/x".utf8), Data([97,0]), Data(repeating: 97, count: 4097)] {
            XCTAssertThrowsError(try description.invocation(for: .treeEntry(capturedOID: oid, path: path)))
        }
        for bad in [Data(), Data(repeating: 0, count: 20), Data(repeating: 1, count: 21)] {
            XCTAssertThrowsError(try description.invocation(for: .treeEntry(capturedOID: bad, path: Data("x".utf8))))
        }
        XCTAssertThrowsError(try description.invocation(for: .cacheInfo(path: Data("x".utf8), mode: 0o120000, objectID: oid)))
        XCTAssertThrowsError(try description.invocation(for: .remove(path: Data("x".utf8))))
        try Data("x".utf8).write(to: description.sealedInput)
        XCTAssertThrowsError(try description.invocation(for: .hashCapturedBlob)) // Must be sealed read-only.
        XCTAssertEqual(chmod(description.sealedInput.path, 0o400), 0)
        XCTAssertNoThrow(try description.invocation(for: .hashCapturedBlob))
        try FileManager.default.linkItem(at: description.sealedInput, to: fixture.home.appendingPathComponent("alias"))
        XCTAssertThrowsError(try description.invocation(for: .hashCapturedBlob))
    }
    func testInvocationReplacementAndObjectsRetargetRefuse() async throws {
        let fixture = try GitSandboxFixture(); defer { fixture.removeIfSettled() }
        let tool = try await fixture.locate(); let description = try prepared(fixture, tool)
        let absent = try description.invocation(for: .emptyIndex)
        try Data(repeating: 0, count: 32).write(to: description.candidateIndex)
        XCTAssertThrowsError(try absent.revalidate())
        let removal = try description.invocation(for: .remove(path: Data("x".utf8)))
        try FileManager.default.removeItem(at: description.candidateIndex)
        try Data(repeating: 1, count: 32).write(to: description.candidateIndex)
        XCTAssertThrowsError(try removal.revalidate())
        try FileManager.default.moveItem(at: description.objects, to: fixture.home.appendingPathComponent("old-objects"))
        try FileManager.default.createDirectory(at: description.objects, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try description.revalidate())
    }
    func testOverlapSymlinkAndCandidateSizeBounds() async throws {
        let fixture = try GitSandboxFixture(); defer { fixture.removeIfSettled() }
        let tool = try await fixture.locate(); let description = try prepared(fixture, tool)
        XCTAssertThrowsError(try NativeGitIndexMutationSandbox.prepare(tool: tool, repository: fixture.root, scratch: fixture.home))
        let alias = fixture.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.home)
        XCTAssertThrowsError(try NativeGitIndexMutationSandbox.prepare(tool: tool, repository: fixture.repo, scratch: alias))
        let fd = open(description.candidateIndex.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0); defer { Darwin.close(fd) }
        XCTAssertEqual(ftruncate(fd, 64 * 1_048_576 + 1), 0)
        XCTAssertThrowsError(try description.invocation(for: .remove(path: Data("x".utf8))))
        XCTAssertEqual(ftruncate(fd, 31), 0)
        XCTAssertThrowsError(try description.invocation(for: .remove(path: Data("x".utf8))))
    }
    func testIdenticalPolicyDeniesLiveIndexWrite() async throws {
        let fixture = try GitSandboxFixture(); defer { fixture.removeIfSettled() }
        let tool = try await fixture.locate(); try await fixture.setupRepository(tool)
        let description = try prepared(fixture, tool)
        let before = try snapshot(fixture.repo)
        // Explicit test-only existing kernel probe omits scratch redirects. This
        // is not an available production Command or an unsandboxed fallback.
        let denied = try await fixture.rawSandboxGit(tool, ["read-tree", "--empty"])
        XCTAssertNotEqual(denied.exitCode, 0)
        XCTAssertTrue(denied.snapshot.readersClosed)
        XCTAssertEqual(try snapshot(fixture.repo), before)
        let allowed = try await run(fixture, description, .emptyIndex)
        XCTAssertTrue(fixture.isComplete(allowed))
    }
    private func snapshot(_ root: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])!
        for case let url as URL in enumerator {
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                result[String(url.path.dropFirst(root.path.count))] = try Data(contentsOf: url)
            }
        }
        return result
    }
}
