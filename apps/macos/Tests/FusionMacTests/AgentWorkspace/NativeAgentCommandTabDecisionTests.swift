import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeAgentCommandTabDecisionTests: XCTestCase {
    private func fixture() throws -> (URL, NativeAgentWorkspaceHost, NativeAgentCommandHost, ProjectSelectionContext) {
        let root = URL(fileURLWithPath: "/private/tmp/FusionCommandTabDecision-" + UUID().uuidString,
            isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let commands = try NativeAgentCommandHost(rootURL: root, grantID: host.grantID)
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: host.rootIdentity,
            displayName: host.displayName, persistence: .sessionOnly)
        return (root, host, commands, selection)
    }

    private func blocker() -> NativeAgentCommandTabBlocker {
        .init(windowID: UUID(), paneID: UUID(), bufferID: UUID(), sourceGeneration: UUID(), revision: 7)
    }

    private func awaitReview(_ store: NativeAgentWorkspaceAccessStore) async throws -> NativeAgentCommandReview {
        for _ in 0..<300 {
            if let review = store.pendingCommandReview { return review }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NativeAgentCommandFailure.unavailable
    }

    func testFullAccessDirtyTabForcesExactCloseDecisionBeforeCommandLaunch() async throws {
        let (root, host, commands, selection) = try fixture()
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let affected = blocker()
        let marker = root.appendingPathComponent("ran.txt")
        let store = NativeAgentWorkspaceAccessStore()
        var closed: [NativeAgentCommandTabBlocker] = []
        var acquired = false
        store.commandEditorControls = .init(blockers: { actualSelection, scope in
            XCTAssertEqual(actualSelection, selection)
            XCTAssertEqual(scope, .fullAccess)
            return [affected]
        }, closeTabs: { actualSelection, scope, expected, isCurrent in
            XCTAssertEqual(actualSelection, selection)
            XCTAssertEqual(scope, .fullAccess)
            XCTAssertEqual(expected, [affected])
            XCTAssertTrue(isCurrent())
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
            closed = expected
        }, acquire: { actualSelection, scope in
            XCTAssertEqual(actualSelection, selection)
            XCTAssertEqual(scope, .fullAccess)
            XCTAssertEqual(closed, [affected])
            acquired = true
            return NativeAgentEditorMutationLease {}
        })
        await store.replaceHost(host, selection: selection, commands: commands)
        store.selectChatApprovalMode(.fullAccess)
        let binding = try XCTUnwrap(store.binding(selection: selection, isCurrent: { true }))
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "runCommand", arguments: .init(path: ".", command: "printf ran > ran.txt"))
        let task = Task { await binding.handler(call, .unmanaged) }
        let review = try await awaitReview(store)
        XCTAssertEqual(review.command, call.arguments.command)
        XCTAssertEqual(review.tabBlockers, [affected])
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertFalse(acquired)
        store.resolveReview(id: review.id, approved: true)
        let result = await task.value
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(closed, [affected])
        XCTAssertTrue(acquired)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "ran")
        store.disconnect()
    }

    func testDeniedDirtyTabDecisionDoesNotCloseOrAcquire() async throws {
        let (root, host, commands, selection) = try fixture()
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let affected = blocker()
        let marker = root.appendingPathComponent("ran.txt")
        let store = NativeAgentWorkspaceAccessStore()
        store.commandEditorControls = .init(blockers: { _, _ in [affected] },
            closeTabs: { _, _, _, _ in XCTFail("Denied decision closed tabs") },
            acquire: { _, _ in XCTFail("Denied decision acquired lease"); throw NativeAgentCommandFailure.unavailable })
        await store.replaceHost(host, selection: selection, commands: commands)
        store.selectChatApprovalMode(.fullAccess)
        let binding = try XCTUnwrap(store.binding(selection: selection, isCurrent: { true }))
        let task = Task { await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "runCommand", arguments: .init(path: ".", command: "printf ran > ran.txt")), .unmanaged) }
        let review = try await awaitReview(store)
        XCTAssertEqual(review.tabBlockers, [affected])
        store.resolveReview(id: review.id, approved: false)
        let result = await task.value
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        store.disconnect()
    }

    func testChangedOfferedBlockerFailsClosedBeforeLeaseOrLaunch() async throws {
        let (root, host, commands, selection) = try fixture()
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let affected = blocker()
        let marker = root.appendingPathComponent("ran.txt")
        let store = NativeAgentWorkspaceAccessStore()
        store.commandEditorControls = .init(blockers: { _, _ in [affected] },
            closeTabs: { _, _, expected, _ in
                XCTAssertEqual(expected, [affected])
                throw NativeAgentEditorMutationError.openCommandFiles
            }, acquire: { _, _ in
                XCTFail("Changed tab acquired execution lease")
                throw NativeAgentCommandFailure.unavailable
            })
        await store.replaceHost(host, selection: selection, commands: commands)
        store.selectChatApprovalMode(.fullAccess)
        let binding = try XCTUnwrap(store.binding(selection: selection, isCurrent: { true }))
        let task = Task { await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "runCommand", arguments: .init(path: ".", command: "printf ran > ran.txt")), .unmanaged) }
        let review = try await awaitReview(store)
        store.resolveReview(id: review.id, approved: true)
        let result = await task.value
        XCTAssertFalse(result.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        store.disconnect()
    }

    func testLateDirtyTabGetsCloseDecisionForSamePreparedCommand() async throws {
        let (root, host, commands, selection) = try fixture()
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let affected = blocker()
        let marker = root.appendingPathComponent("ran.txt")
        let store = NativeAgentWorkspaceAccessStore()
        var blockerChecks = 0
        var closed = false
        store.commandEditorControls = .init(blockers: { actualSelection, scope in
            XCTAssertEqual(actualSelection, selection)
            XCTAssertEqual(scope, .project(rootPath: root.path))
            blockerChecks += 1
            return blockerChecks == 1 ? [] : [affected]
        }, closeTabs: { _, _, expected, isCurrent in
            XCTAssertEqual(expected, [affected])
            XCTAssertTrue(isCurrent())
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
            closed = true
        }, acquire: { _, _ in
            XCTAssertTrue(closed)
            return NativeAgentEditorMutationLease {}
        })
        await store.replaceHost(host, selection: selection, commands: commands)
        store.requireApprovalForSession()
        let binding = try XCTUnwrap(store.binding(selection: selection, isCurrent: { true }))
        let task = Task { await binding.handler(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "runCommand", arguments: .init(path: ".", command: "printf ran > ran.txt")), .unmanaged) }
        let first = try await awaitReview(store)
        XCTAssertTrue(first.tabBlockers.isEmpty)
        store.resolveReview(id: first.id, approved: true)
        let second = try await awaitReview(store)
        XCTAssertEqual(second.id, first.id)
        XCTAssertEqual(second.command, first.command)
        XCTAssertEqual(second.tabBlockers, [affected])
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        store.resolveReview(id: second.id, approved: true)
        let result = await task.value
        XCTAssertTrue(result.success, result.output)
        XCTAssertTrue(closed)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "ran")
        store.disconnect()
    }
}
