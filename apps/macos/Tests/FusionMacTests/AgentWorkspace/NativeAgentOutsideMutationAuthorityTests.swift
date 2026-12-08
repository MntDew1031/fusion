import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeAgentOutsideMutationAuthorityTests: XCTestCase {
    private var fixture: URL!
    private var project: URL { fixture.appendingPathComponent("project") }
    private var outside: URL { fixture.appendingPathComponent("outside") }
    private var policy: NativeAgentProtectedPaths { .init(protectedRoots: [fixture.appendingPathComponent("private-data")]) }

    override func setUpWithError() throws {
        fixture = URL(fileURLWithPath: "/private/tmp/FusionOutsideAuthority-" + UUID().uuidString)
        for directory in [project, outside] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
        try FileManager.default.moveItem(at: fixture, to: trash.appendingPathComponent(fixture.lastPathComponent))
    }

    func testExactFolderSelectionEnablesOneCreateAndCannotReplay() async throws {
        let host = try host()
        let destination = outside.appendingPathComponent("new.txt")
        let call = request(host, path: destination.path)
        let authority = try NativeAgentOutsideMutationAuthority(call: call, projectRoot: project, protectedPaths: policy)
        XCTAssertEqual(authority.requiredFolders.map(\.path), [outside.path])
        XCTAssertFalse(authority.requiresHumanConsent)
        XCTAssertThrowsError(try authority.acceptFolder(fixture))
        try authority.acceptFolder(outside)
        let review = try await host.prepareMutation(call, allowOutsidePaths: true, enforceProtectedPaths: true, outsideAuthority: authority)
        XCTAssertEqual(review.path, destination.path)
        XCTAssertEqual(review.newText, "fixture")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let result = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "fixture")
        XCTAssertThrowsError(try authority.consume(for: call, projectRoot: project))
        await host.revoke()
    }

    func testRestrictedOutsideWriteRequiresFolderConsentAndRejectsDifferentExactCall() async throws {
        let host = try host()
        let call = request(host, path: outside.appendingPathComponent("new.txt").path)
        let authority = try NativeAgentOutsideMutationAuthority(call: call, projectRoot: project, protectedPaths: policy)
        await assertPrepareRefused(host, call, authority: nil)
        await assertPrepareRefused(host, call, authority: authority)
        try authority.acceptFolder(outside)
        let changed = NativeWorkspaceToolCall(callID: call.callID, grantID: call.grantID, toolName: call.toolName,
            arguments: .init(path: call.arguments.path, text: "different"))
        await assertPrepareRefused(host, changed, authority: authority)
        let review = try await host.prepareMutation(call, allowOutsidePaths: true, enforceProtectedPaths: true, outsideAuthority: authority)
        await host.cancelPendingMutation(reviewID: review.id)
        await host.revoke()
    }

    func testApproveAutomaticallyAcceptsOnlyOrdinaryCreates() async throws {
        let host = try host()
        let ordinary = request(host, path: outside.appendingPathComponent("ordinary.txt").path)
        let authority = try NativeAgentOutsideMutationAuthority(call: ordinary, projectRoot: project, protectedPaths: policy)
        try authority.acceptAutomatically()
        let review = try await host.prepareMutation(ordinary, allowOutsidePaths: true, enforceProtectedPaths: true, outsideAuthority: authority)
        let result = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertTrue(result.success, result.output)
        for path in [".env", "credentials.txt"] {
            let sensitive = try NativeAgentOutsideMutationAuthority(call: request(host, path: outside.appendingPathComponent(path).path), projectRoot: project, protectedPaths: policy)
            XCTAssertTrue(sensitive.requiresHumanConsent)
            XCTAssertThrowsError(try sensitive.acceptAutomatically())
        }
        let replace = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: host.grantID, toolName: "replaceFile",
            arguments: .init(path: ordinary.arguments.path, text: "replacement", expectedHash: hash("fixture")))
        let replacement = try NativeAgentOutsideMutationAuthority(call: replace, projectRoot: project, protectedPaths: policy)
        XCTAssertTrue(replacement.requiresHumanConsent)
        XCTAssertThrowsError(try replacement.acceptAutomatically())
        try replacement.acceptFolder(outside)
        let replaced = try await host.prepareMutation(replace, allowOutsidePaths: true, enforceProtectedPaths: true, outsideAuthority: replacement)
        XCTAssertEqual(replaced.oldText, "fixture")
        let replacedResult = await host.commitMutation(reviewID: replaced.id, authorization: try .init(grantID: host.grantID))
        XCTAssertTrue(replacedResult.success, replacedResult.output)
        XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("ordinary.txt"), encoding: .utf8), "replacement")
        await host.revoke()
    }

    func testAutomaticCreatesRequireAnOrdinaryDataRootAndRejectAliasEscapes() async throws {
        let documents = fixture.appendingPathComponent("Documents")
        let library = fixture.appendingPathComponent("Library")
        for directory in [documents, library] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        let host = try host()
        let approved = try NativeAgentOutsideMutationAuthority(
            call: request(host, path: documents.appendingPathComponent("ordinary.txt").path),
            projectRoot: project, protectedPaths: policy, automaticCreationRoots: [documents])
        XCTAssertFalse(approved.requiresHumanConsent)
        try approved.acceptAutomatically()
        for destination in [library.appendingPathComponent("ordinary.txt"),
                            fixture.appendingPathComponent("Documents-sibling/ordinary.txt"), documents] {
            let authority = try NativeAgentOutsideMutationAuthority(call: request(host, path: destination.path),
                projectRoot: project, protectedPaths: policy, automaticCreationRoots: [documents])
            XCTAssertTrue(authority.requiresHumanConsent)
            XCTAssertTrue(authority.reason.contains("outside temporary storage"))
            XCTAssertThrowsError(try authority.acceptAutomatically())
        }
        let alias = documents.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: library)
        XCTAssertFalse(NativeAgentOutsideMutationAuthority.isWithinAutomaticCreationRoots(
            alias.appendingPathComponent("ordinary.txt"), roots: [documents]))
        let rootAlias = fixture.appendingPathComponent("data-alias")
        try FileManager.default.createSymbolicLink(at: rootAlias, withDestinationURL: library)
        XCTAssertFalse(NativeAgentOutsideMutationAuthority.isWithinAutomaticCreationRoots(
            rootAlias.appendingPathComponent("ordinary.txt"), roots: [rootAlias]))
        await host.revoke()
    }

    func testMoveRequiresBothExactOutsideFoldersAndCannotAutoApprove() async throws {
        let second = fixture.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
        let source = outside.appendingPathComponent("source.txt")
        try Data("source".utf8).write(to: source)
        let host = try host()
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: host.grantID, toolName: "movePath",
            arguments: .init(path: source.path, destination: second.appendingPathComponent("moved.txt").path))
        let authority = try NativeAgentOutsideMutationAuthority(call: call, projectRoot: project, protectedPaths: policy)
        XCTAssertEqual(authority.requiredFolders.map(\.path), [outside.path, second.path])
        XCTAssertTrue(authority.requiresHumanConsent)
        XCTAssertThrowsError(try authority.acceptAutomatically())
        try authority.acceptFolder(outside)
        await assertPrepareRefused(host, call, authority: authority)
        try authority.acceptFolder(second)
        let review = try await host.prepareMutation(call, allowOutsidePaths: true, enforceProtectedPaths: true, outsideAuthority: authority)
        let result = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertTrue(result.success, result.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try String(contentsOf: second.appendingPathComponent("moved.txt"), encoding: .utf8), "source")
        await host.revoke()
    }

    func testFolderReplacementAfterReviewRefusesBothOriginalAndReplacement() async throws {
        let host = try host()
        let call = request(host, path: outside.appendingPathComponent("new.txt").path)
        let authority = try NativeAgentOutsideMutationAuthority(call: call, projectRoot: project, protectedPaths: policy)
        try authority.acceptFolder(outside)
        let review = try await host.prepareMutation(call, allowOutsidePaths: true, enforceProtectedPaths: true, outsideAuthority: authority)
        let moved = fixture.appendingPathComponent("moved-original")
        try FileManager.default.moveItem(at: outside, to: moved)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let result = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("new.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved.appendingPathComponent("new.txt").path))
        await host.revoke()
    }

    func testProtectedOutsidePathsCannotMintAuthorityAndFullAccessStillWorks() async throws {
        let host = try host()
        for name in [".git", ".codex", ".agents", ".aws", "private-data"] {
            let folder = fixture.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let call = request(host, path: folder.appendingPathComponent("new.txt").path)
            XCTAssertThrowsError(try NativeAgentOutsideMutationAuthority(call: call, projectRoot: project, protectedPaths: policy))
            let review = try await host.prepareMutation(call, allowOutsidePaths: true)
            let result = await host.commitMutation(reviewID: review.id, authorization: try .init(grantID: host.grantID))
            XCTAssertTrue(result.success, result.output)
        }
        await host.revoke()
    }

    private func host() throws -> NativeAgentWorkspaceHost {
        try .init(rootURL: project, allowsEditing: true, protectedPaths: policy)
    }
    private func request(_ host: NativeAgentWorkspaceHost, path: String) -> NativeWorkspaceToolCall {
        .init(callID: UUID().uuidString.lowercased(), grantID: host.grantID, toolName: "createFile", arguments: .init(path: path, text: "fixture"))
    }
    private func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func assertPrepareRefused(_ host: NativeAgentWorkspaceHost, _ call: NativeWorkspaceToolCall,
                                       authority: NativeAgentOutsideMutationAuthority?, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let review = try await host.prepareMutation(call, allowOutsidePaths: true, enforceProtectedPaths: true, outsideAuthority: authority)
            await host.cancelPendingMutation(reviewID: review.id)
            XCTFail("Unapproved outside edit reached review", file: file, line: line)
        } catch {}
    }
}
