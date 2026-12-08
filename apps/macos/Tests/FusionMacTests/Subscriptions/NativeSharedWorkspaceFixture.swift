import Foundation
import FusionCore
import XCTest
@testable import FusionMac

#if DEBUG
/// The real workspace fixture used by the subscription command-ownership tests,
/// extracted unchanged so shared-run native settlement tests can build the same
/// actual `NativeAgentWorkspaceHost`, temporary project, command lease and
/// publication fence. Nothing here is new behaviour: the body is the one that
/// already backed those tests.
@MainActor final class NativeSharedWorkspaceFixture {
    let root: URL
    let host: NativeAgentWorkspaceHost
    let commands: NativeAgentCommandHost
    let store = NativeAgentWorkspaceAccessStore()
    let binding: NativeWorkspaceRunBinding
    var releases = 0

    init() async throws {
        root = URL(fileURLWithPath: "/private/tmp/FusionSubscriptionOwnership-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        commands = try NativeAgentCommandHost(rootURL: root, grantID: host.grantID)
        let selected = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: host.rootIdentity,
            displayName: host.displayName, persistence: .sessionOnly)
        await store.replaceHost(host, selection: selected, commands: commands)
        store.requireApprovalForSession()
        binding = try XCTUnwrap(store.binding(selection: selected, isCurrent: { true }))
        store.acquireCommandLease = { [weak self] _ in NativeAgentEditorMutationLease { self?.releases += 1 } }
    }

    func call(command: String = "printf owned > changed.txt; cat changed.txt", callID: String = UUID().uuidString.lowercased()) -> NativeWorkspaceToolCall {
        .init(callID: callID, grantID: host.grantID, toolName: "runCommand",
              arguments: .init(path: ".", command: command))
    }

    func approve() async throws {
        for _ in 0..<300 {
            if let review = store.pendingCommandReview {
                store.resolveReview(id: review.id, approved: true); return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NativeAgentCommandFailure.unavailable
    }

    func cleanUp() { store.disconnect(); try? FileManager.default.removeItem(at: root) }
}
#endif
