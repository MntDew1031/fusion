import Foundation
import FusionCore
import Network
import XCTest
@testable import FusionMac

@MainActor
final class NativeDeviceLinkAccessPolicyTests: XCTestCase {
    func testFullPhoneRunUsesNativePrivilegesOnlyWhileCurrent() async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-phone-policy-\(UUID())", isDirectory: true)
        let project = root.appendingPathComponent("project", isDirectory: true)
        let recovery = root.appendingPathComponent("recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        for directory in [project, recovery] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }

        let policy = NativeAgentProtectedPaths(protectedRoots: [recovery], recoveryRoots: [recovery])
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, protectedPaths: policy)
        let commands = try NativeAgentCommandHost(rootURL: project, grantID: host.grantID, protectedPaths: policy)
        let docker = try NativeAgentDockerActionHost(rootURL: project, grantID: host.grantID, protectedPaths: policy)
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: host.rootIdentity,
            displayName: host.displayName, persistence: .sessionOnly)
        let access = NativeAgentWorkspaceAccessStore(approvalSettings: NativeAgentApprovalSettings())
        access.selectChatApprovalMode(.askForApproval)
        access.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease {} }
        access.acquireCommandLease = { _ in NativeAgentEditorMutationLease {} }
        await access.replaceHost(host, selection: selection, commands: commands, docker: docker)
        defer { access.disconnect() }

        var current = true
        access.linkedPhoneReview = .init(id: "fixture-full", mode: .fullAccess, isCurrent: { current },
            decideLocally: { _, _ in false }, event: { event in
                if case .approval = event { XCTFail("The native policy should run these actions directly") }
            })
        let full = try XCTUnwrap(access.binding(selection: selection, isCurrent: { true }))
        XCTAssertEqual(full.configuration.allowsOutsidePaths, true)
        XCTAssertEqual(full.configuration.dockerApprovalMode, .fullAccess)
        XCTAssertEqual(access.chatApprovalMode, .askForApproval)

        let outside = root.appendingPathComponent("note.txt")
        let written = await execute("createFile", .init(path: outside.path, text: "synthetic\n"), through: full)
        XCTAssertTrue(written.success, written.output)
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "synthetic\n")
        let deniedPath = recovery.appendingPathComponent("sentinel.txt")
        let denied = await execute("createFile", .init(path: deniedPath.path, text: "synthetic\n"), through: full)
        XCTAssertFalse(denied.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: deniedPath.path))

        let (server, port) = try await startLoopbackServer()
        defer { server.cancel() }
        let network = NativeWorkspaceToolArguments(path: ".", command: "curl -sSI http://127.0.0.1:\(port)/",
                                                   timeoutSeconds: 8, requestsNetwork: true)
        let reply = await execute("runCommand", network, through: full)
        XCTAssertTrue(reply.success, reply.output)
        XCTAssertTrue(reply.output.contains("200 OK"), reply.output)

        current = false
        let revoked = await execute("readFile", .init(path: outside.path), through: full)
        XCTAssertFalse(revoked.success)
        access.linkedPhoneReview = .init(id: "fixture-lower", mode: .approveForMe, isCurrent: { true },
            decideLocally: { _, _ in false }, event: { _ in })
        let lower = try XCTUnwrap(access.binding(selection: selection, isCurrent: { true }))
        XCTAssertNil(lower.configuration.allowsOutsidePaths)
        XCTAssertNil(lower.configuration.allowsOutsideEdits)
        XCTAssertNil(lower.configuration.dockerApprovalMode)
        let restricted = await execute("runCommand", network, through: lower)
        XCTAssertFalse(restricted.success)
        let lowerWrite = await execute("createFile", .init(path: outside.path, text: "unexpected"), through: lower)
        XCTAssertFalse(lowerWrite.success)
        access.linkedPhoneReview = nil
        XCTAssertEqual(access.approvalMode, .askForApproval)
    }

    private func execute(_ name: String, _ arguments: NativeWorkspaceToolArguments,
                         through binding: NativeWorkspaceRunBinding) async -> NativeWorkspaceToolResult {
        await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: binding.configuration.grantId,
                                    toolName: name, arguments: arguments), .unmanaged)
    }

    private func startLoopbackServer() async throws -> (NWListener, UInt16) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "fusion.test.phone-policy.http")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                let response = Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        let port = try await withCheckedThrowingContinuation { (ready: CheckedContinuation<UInt16, Error>) in
            listener.stateUpdateHandler = { [weak listener] state in
                guard let listener else { return }
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    ready.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    ready.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        return (listener, port)
    }
}
