import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeAgentProtectedPathsTests: XCTestCase {
    private var fixture: URL!
    private var storage: URL!

    override func setUpWithError() throws {
        fixture = URL(fileURLWithPath: "/private/tmp/FusionProtectedPaths-" + UUID().uuidString)
        storage = fixture.appendingPathComponent("Library/Application Support/Fusion/Subscriptions")
        try FileManager.default.createDirectory(at: storage.appendingPathComponent("Codex/home"),
                                                withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: fixture) }

    func testReadEditAndIndependentCommandHostsRejectEveryOverlappingRoot() throws {
        let policy = NativeAgentProtectedPaths(protectedRoots: [storage])
        for root in [URL(fileURLWithPath: "/"), fixture!, storage.deletingLastPathComponent(),
                     storage!, storage.appendingPathComponent("Codex/home")] {
            for editing in [false, true] {
                XCTAssertThrowsError(try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: editing,
                                                                 protectedPaths: policy)) {
                    XCTAssertEqual($0 as? NativeAgentProtectedPathFailure, .privateStorage)
                }
            }
            // No workspace host is constructed first: command admission must
            // independently enforce the same private-storage boundary.
            XCTAssertThrowsError(try NativeAgentCommandHost(rootURL: root,
                grantID: UUID().uuidString.lowercased(), protectedPaths: policy)) {
                XCTAssertEqual($0 as? NativeAgentProtectedPathFailure, .privateStorage)
            }
        }
    }

    func testPrefixSiblingAndNormalProjectRemainUsable() async throws {
        let policy = NativeAgentProtectedPaths(protectedRoots: [storage])
        for root in [storage.deletingLastPathComponent().appendingPathComponent("Subscriptions-demo"),
                     fixture.appendingPathComponent("Projects/Demo")] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data("synthetic project text".utf8).write(to: root.appendingPathComponent("README.md"))
            let reader = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, protectedPaths: policy)
            let result = await reader.execute(.init(callID: UUID().uuidString.lowercased(), grantID: reader.grantID,
                toolName: "readFile", arguments: .init(path: "README.md")))
            XCTAssertTrue(result.success, result.output)
            XCTAssertTrue(result.output.contains("synthetic project text"))
            let command = try NativeAgentCommandHost(rootURL: root, grantID: reader.grantID, protectedPaths: policy)
            let review = try await command.prepare(command: "printf fixture")
            XCTAssertEqual(review.command, "printf fixture")
            await command.cancelPending(reviewID: review.id)
            await command.revoke(); await reader.revoke()
        }
    }

    func testFutureStorageIsProtectedBeforeAnyCredentialDirectoryExists() throws {
        let future = fixture.appendingPathComponent("future/Subscriptions")
        let policy = NativeAgentProtectedPaths(protectedRoots: [future])
        XCTAssertThrowsError(try NativeAgentWorkspaceHost(rootURL: fixture, protectedPaths: policy)) {
            XCTAssertEqual($0 as? NativeAgentProtectedPathFailure, .privateStorage)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: future.path))
    }

    func testOpenedDescriptorPathAndIdentityAreRecheckedIndependentlyOfURLSpelling() throws {
        let policy = NativeAgentProtectedPaths(protectedRoots: [storage])
        let ordinary = fixture.appendingPathComponent("ordinary")
        try FileManager.default.createDirectory(at: ordinary, withIntermediateDirectories: false)
        XCTAssertNoThrow(try policy.validateGrantRoot(ordinary))
        for protected in [storage.deletingLastPathComponent(), storage!, storage.appendingPathComponent("Codex/home")] {
            let descriptor = try AgentWorkspaceRoot.openAbsoluteDirectory(protected.path)
            XCTAssertThrowsError(try policy.validateGrantRoot(ordinary, openedRootDescriptor: descriptor.value)) {
                XCTAssertEqual($0 as? NativeAgentProtectedPathFailure, .privateStorage)
            }
        }
    }

    func testCaseUnicodeAndSymbolicAliasCannotBypassPolicy() throws {
        let policy = NativeAgentProtectedPaths(protectedRoots: [storage])
        XCTAssertThrowsError(try policy.validateGrantRoot(URL(fileURLWithPath: storage.path.uppercased()))) {
            XCTAssertEqual($0 as? NativeAgentProtectedPathFailure, .privateStorage)
        }
        let composed = fixture.appendingPathComponent("Subscríptions")
        let unicodePolicy = NativeAgentProtectedPaths(protectedRoots: [composed])
        XCTAssertThrowsError(try unicodePolicy.validateGrantRoot(URL(fileURLWithPath:
            composed.path.decomposedStringWithCanonicalMapping))) {
            XCTAssertEqual($0 as? NativeAgentProtectedPathFailure, .privateStorage)
        }
        let alias = fixture.appendingPathComponent("storage-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: storage)
        XCTAssertThrowsError(try NativeAgentWorkspaceHost(rootURL: alias, protectedPaths: policy)) {
            XCTAssertEqual($0 as? NativeAgentProtectedPathFailure, .privateStorage)
        }
        XCTAssertThrowsError(try NativeAgentCommandHost(rootURL: alias.appendingPathComponent("Codex"),
            grantID: UUID().uuidString.lowercased(), protectedPaths: policy)) {
            XCTAssertEqual($0 as? NativeAgentProtectedPathFailure, .privateStorage)
        }
    }

    @MainActor
    func testAutomaticBroadHomeDenialIsActionableAndClearsPreparingState() async throws {
        // Only the Home path is compared and stat metadata inspected. No actual
        // credential directory or file is created, opened, or read by this test.
        let fixtureHost = try NativeAgentWorkspaceHost(rootURL: fixture)
        let selected = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: fixtureHost.rootIdentity,
            displayName: "Broad folder fixture", persistence: .sessionOnly)
        await fixtureHost.revoke()
        let access = NativeAgentWorkspaceAccessStore()
        access.adoptSelectedFolder(url: FileManager.default.homeDirectoryForCurrentUser,
                                  selection: selected, isCurrent: { true })
        XCTAssertTrue(access.isPreparingReadAccess(for: selected))
        for _ in 0..<100 where access.isPreparingReadAccess(for: selected) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(access.isPreparingReadAccess(for: selected))
        XCTAssertFalse(access.isEnabled(for: selected))
        XCTAssertEqual(access.errorMessage, NativeAgentProtectedPathFailure.privateStorage.errorDescription)
        access.disconnect()
    }
}
