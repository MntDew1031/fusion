import Foundation
import XCTest
@testable import FusionMac

final class NativeAgentInstallationProtectionTests: XCTestCase {
    private var fixture: URL!
    private var applications: URL { fixture.appendingPathComponent("Applications", isDirectory: true) }
    private var installed: URL { applications.appendingPathComponent("Fusion.app", isDirectory: true) }
    private var staging: URL { applications.appendingPathComponent(".fusion-install.test", isDirectory: true) }
    private var running: URL { fixture.appendingPathComponent("Running.app", isDirectory: true) }
    private var project: URL { fixture.appendingPathComponent("Project", isDirectory: true) }
    private var aliasPath: URL { fixture.appendingPathComponent("alias", isDirectory: true) }
    private var policy: NativeAgentProtectedPaths {
        .init(protectedRoots: [fixture.appendingPathComponent("private-data")],
              applicationWriteRoots: [installed, running], installationStagingParents: [applications])
    }

    override func setUpWithError() throws {
        fixture = URL(fileURLWithPath: "/private/tmp/FusionAppProtection-\(UUID().uuidString)", isDirectory: true)
        for path in [installed, staging, running, project] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            try Data("synthetic\n".utf8).write(to: path.appendingPathComponent("fixture.txt"))
        }
        try FileManager.default.createSymbolicLink(at: aliasPath, withDestinationURL: running)
    }

    override func tearDownWithError() throws {
        let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash", isDirectory: true)
        try FileManager.default.moveItem(at: fixture, to: trash.appendingPathComponent(fixture.lastPathComponent))
    }

    func testTypedFileToolsReadAppPathsAndRejectAbsoluteRelativeAndMoveWrites() async throws {
        // Ask / Approve for me (allowOutsidePaths: false): refuse outside absolute paths and refuse relative writes to Fusion.app or .fusion-install.*
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, protectedPaths: policy)
        for directory in [installed, staging, running, aliasPath] {
            let file = directory.appendingPathComponent("fixture.txt")
            let read = await host.execute(request(host, "readFile", path: file.path), allowOutsidePaths: false)
            XCTAssertFalse(read.success, "Ask/Approve must refuse outside read \(file.path)")
            do {
                let review = try await host.prepareMutation(request(host, "createFile", path: directory.appendingPathComponent("new.txt").path, text: "denied"), allowOutsidePaths: false)
                await host.cancelPendingMutation(reviewID: review.id)
                XCTFail("Ask/Approve must refuse outside createFile")
            } catch {}
            do {
                let review = try await host.prepareMutation(request(host, "movePath", path: "fixture.txt", destination: directory.appendingPathComponent("new.txt").path), allowOutsidePaths: false)
                await host.cancelPendingMutation(reviewID: review.id)
                XCTFail("Ask/Approve must refuse outside movePath")
            } catch {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("new.txt").path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: project.appendingPathComponent("fixture.txt").path))

        let relativeHost = try NativeAgentWorkspaceHost(rootURL: applications, allowsEditing: true, protectedPaths: policy)
        let relativeRead = await relativeHost.execute(request(relativeHost, "readFile", path: "Fusion.app/fixture.txt"), allowOutsidePaths: false)
        XCTAssertTrue(relativeRead.success, relativeRead.output)
        XCTAssertTrue(relativeRead.output.contains("synthetic"))
        await assertRefused(relativeHost, request(relativeHost, "createFile", path: "Fusion.app/new.txt", text: "denied"))
        await assertRefused(relativeHost, request(relativeHost, "createDirectory", path: ".fusion-install.future"))
        let allowed = try await relativeHost.prepareMutation(request(relativeHost, "createFile", path: "ordinary.txt", text: "allowed"),
                                                            allowOutsidePaths: false)
        let written = await relativeHost.commitMutation(reviewID: allowed.id, authorization: try .init(grantID: relativeHost.grantID))
        XCTAssertTrue(written.success, written.output)
    }

    func testFullAccessRunsDirectlyWithoutAppWriteProtectionWhileAskAndApproveRefuse() async throws {
        // Full access (allowOutsidePaths: true, fullAccess: true): typed file tools and shell commands allow synthetic app, staging, and security tool execution.
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, protectedPaths: policy)
        for (index, directory) in [installed, staging, running, aliasPath].enumerated() {
            let file = directory.appendingPathComponent("fixture.txt")
            let read = await host.execute(request(host, "readFile", path: file.path), allowOutsidePaths: true)
            XCTAssertTrue(read.success, read.output)
            XCTAssertTrue(read.output.contains("synthetic"))

            let typedTarget = directory.appendingPathComponent("typed-\(index).txt")
            let prepared = try await host.prepareMutation(
                request(host, "createFile", path: typedTarget.path, text: "allowed-typed\n"),
                allowOutsidePaths: true
            )
            let committed = await host.commitMutation(reviewID: prepared.id, authorization: try .init(grantID: host.grantID))
            XCTAssertTrue(committed.success, committed.output)
            XCTAssertEqual(try String(contentsOf: typedTarget, encoding: .utf8), "allowed-typed\n")
        }

        let relativeHost = try NativeAgentWorkspaceHost(rootURL: applications, allowsEditing: true, protectedPaths: policy)
        let relPrepared = try await relativeHost.prepareMutation(
            request(relativeHost, "createFile", path: "Fusion.app/full-access-rel.txt", text: "allowed-rel\n"),
            allowOutsidePaths: true
        )
        let relCommitted = await relativeHost.commitMutation(reviewID: relPrepared.id, authorization: try .init(grantID: relativeHost.grantID))
        XCTAssertTrue(relCommitted.success, relCommitted.output)

        let grant = UUID().uuidString.lowercased()
        let commandHost = try NativeAgentCommandHost(rootURL: project, grantID: grant, protectedPaths: policy)
        func run(_ command: String, fullAccess: Bool) async throws -> NativeWorkspaceToolResult {
            let review = try await commandHost.prepare(command: command, fullAccess: fullAccess)
            return await commandHost.execute(reviewID: review.id, authorization: try .init(grantID: grant))
        }
        for directory in [installed, staging, running, aliasPath] {
            let read = try await run("/bin/cat '\(directory.path)/fixture.txt'", fullAccess: true)
            XCTAssertTrue(read.success, read.output)
            XCTAssertTrue(read.output.contains("synthetic"))
            let write = try await run("printf allowed > '\(directory.path)/cmd-new.txt'", fullAccess: true)
            XCTAssertTrue(write.success, write.output)
            XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("cmd-new.txt"), encoding: .utf8), "allowed")
        }
        let service = "73Q-" + UUID().uuidString
        let query = try await run("/usr/bin/security find-generic-password -s '\(service)' '\(fixture.path)/nonexistent.keychain-db'", fullAccess: true)
        XCTAssertTrue(query.output.contains("\"launched\":true"), query.output)
        XCTAssertFalse(query.output.contains("Operation not permitted"), query.output)

        // Non-Full access (fullAccess: false) STILL blocks writes outside the project via Seatbelt.
        let blockedCmd = try await run("printf blocked > '\(installed.path)/blocked.txt'", fullAccess: false)
        XCTAssertFalse(blockedCmd.success, blockedCmd.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: installed.appendingPathComponent("blocked.txt").path))
    }

    private func request(_ host: NativeAgentWorkspaceHost, _ tool: String, path: String, text: String? = nil,
                         destination: String? = nil) -> NativeWorkspaceToolCall {
        .init(callID: UUID().uuidString.lowercased(), grantID: host.grantID, toolName: tool,
              arguments: .init(path: path, text: text, destination: destination))
    }

    private func assertRefused(_ host: NativeAgentWorkspaceHost, _ call: NativeWorkspaceToolCall,
                               allowOutsidePaths: Bool = false,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let review = try await host.prepareMutation(call, allowOutsidePaths: allowOutsidePaths)
            await host.cancelPendingMutation(reviewID: review.id)
            XCTFail("App write reached mutation preparation", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? NativeAgentProtectedPathFailure, .applicationWrite, file: file, line: line)
        }
    }
}
