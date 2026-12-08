import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeAgentRestrictedFileWriteTests: XCTestCase {
    private var fixture: URL!
    private var project: URL { fixture.appendingPathComponent("project") }

    override func setUpWithError() throws {
        fixture = URL(fileURLWithPath: "/private/tmp/FusionRestrictedFiles-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
        try FileManager.default.moveItem(at: fixture, to: trash.appendingPathComponent(fixture.lastPathComponent))
    }

    func testRestrictedProjectWritesRejectEveryProtectedComponentAndMoveEndpoint() async throws {
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, protectedPaths: .init(protectedRoots: []))
        try Data("ordinary".utf8).write(to: project.appendingPathComponent("ordinary.txt"))
        for component in [".git", ".codex", ".agents", ".aws", ".GiT"] {
            let directory = project.appendingPathComponent("nested/" + component)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            await assertRefused(host, tool: "createFile", path: "nested/\(component)/new.txt", text: "blocked")
            await assertRefused(host, tool: "movePath", path: "ordinary.txt", destination: "nested/\(component)/moved.txt")
            await assertRefused(host, tool: "createDirectory", path: "nested/\(component)/new-folder")
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("new.txt").path))
        }
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("ordinary.txt"), encoding: .utf8), "ordinary")
        await host.revoke()
    }

    func testGitPointerAndCommonDirectoryRemainProtectedWithoutDotGitComponent() async throws {
        let admin = project.appendingPathComponent("metadata/worktree")
        let common = project.appendingPathComponent("metadata/common")
        try FileManager.default.createDirectory(at: admin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: common, withIntermediateDirectories: true)
        try Data("gitdir: metadata/worktree\n".utf8).write(to: project.appendingPathComponent(".git"))
        try Data("../common\n".utf8).write(to: admin.appendingPathComponent("commondir"))
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, protectedPaths: .init(protectedRoots: []))
        await assertRefused(host, tool: "createFile", path: "metadata/worktree/index", text: "blocked")
        await assertRefused(host, tool: "createFile", path: "metadata/common/config", text: "blocked")
        await host.revoke()
    }

    func testGitPointerRetargetBeforeCommitRefusesNewlyProtectedDestination() async throws {
        try FileManager.default.createDirectory(at: project.appendingPathComponent("metadata"), withIntermediateDirectories: false)
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, protectedPaths: .init(protectedRoots: []))
        let review = try await host.prepareMutation(request(host, tool: "createFile", path: "metadata/index", text: "blocked"))
        try Data("gitdir: metadata\n".utf8).write(to: project.appendingPathComponent(".git"))
        let result = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("metadata/index").path))
        await host.revoke()
    }

    func testMalformedGitPointerFailsClosedBeforeMutationReview() async throws {
        try Data("gitdir: \n".utf8).write(to: project.appendingPathComponent(".git"))
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, protectedPaths: .init(protectedRoots: []))
        await assertRefused(host, tool: "createFile", path: "ordinary.txt", text: "blocked")
        await host.revoke()
    }

    func testOrdinaryProjectFilesAndFullAccessRetainTheirExistingBehavior() async throws {
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, protectedPaths: .init(protectedRoots: []))
        for (path, full) in [("AGENTS.md", false), ("package.json", false), (".env", false), (".codex", true)] {
            let review = try await host.prepareMutation(request(host, tool: "createFile", path: path, text: "fixture"), allowOutsidePaths: full)
            let result = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
            XCTAssertTrue(result.success, result.output)
            XCTAssertEqual(try String(contentsOf: project.appendingPathComponent(path), encoding: .utf8), "fixture")
        }
        await host.revoke()
    }

    private func request(_ host: NativeAgentWorkspaceHost, tool: String, path: String, text: String? = nil,
                         destination: String? = nil) -> NativeWorkspaceToolCall {
        .init(callID: UUID().uuidString.lowercased(), grantID: host.grantID, toolName: tool,
              arguments: .init(path: path, text: text, destination: destination))
    }

    private func assertRefused(_ host: NativeAgentWorkspaceHost, tool: String, path: String, text: String? = nil,
                               destination: String? = nil, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let review = try await host.prepareMutation(request(host, tool: tool, path: path, text: text, destination: destination))
            await host.cancelPendingMutation(reviewID: review.id)
            XCTFail("Protected write reached review: \(path)", file: file, line: line)
        } catch {
            XCTAssertTrue(error is NativeAgentProtectedPathFailure, "Unexpected refusal: \(error)", file: file, line: line)
        }
    }
}
