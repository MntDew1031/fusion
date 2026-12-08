import AppKit
import Observation
import os
import SwiftUI
import XCTest
@testable import FusionMac

/// Composed picker lifecycle with only synthetic account/catalog data. No sign-in or model send.
@MainActor final class NativeCodex174PickerAdmissionTests: XCTestCase {
    func testCommittedConnectionPopulatesPickerBeforeAndAfterMount() async throws {
        for (connectBeforeMount, failsFirstProjectLoad) in [(true, false), (false, false), (true, true)] {
            let base = try await PerChatSelectionFixture.make()
            try base.selection.initializeLibrary(base.library)
            let key = base.key(base.a), id = UUID(), initialGeneration = UUID()
            let reference = NativeCodexConnectionReference.chatGPTRegistration(id)
            let project = try NativeCodexModel.parse(NativeCodex174CatalogFixture.data).filter { !$0.isHidden }
            let account = project.map { NativeCodexModel(id: $0.id, displayName: $0.displayName,
                reasoningEfforts: $0.reasoningEfforts, defaultReasoningEffort: $0.defaultReasoningEffort) }
            // A real saved chat can precede its account's current admission.
            base.selection.bindChatGPTConnections(registered: { $0 == id }, generation: { _ in initialGeneration })
            try base.selection.updateCatalog([.init(id: "unknown-saved-model", displayName: "Unknown saved model")],
                for: .codex, routeID: initialGeneration, codexConnection: reference)
            try base.selection.selectCodexConnection(reference, for: key)
            try base.selection.selectModel("unknown-saved-model", local: base.local, chat: key)
            let projectCatalog = StartupProjectCatalogFixture(models: project, failsFirst: failsFirstProjectLoad)
            let hostID = "urn:uuid:" + UUID().uuidString.lowercased()
            let owner = NativeChatGPTConnectionStore(backend: .init(snapshot: {
                .init(hostID: hostID, entry: .init(id: id, status: .active, unifiedChatGPT: true),
                      legacyMigrationRegistrationID: id)
            }, create: { XCTFail("No registration creation"); throw NativeChatGPTConnectionError.unavailable },
            account: { host, registration, permit in
                guard host == hostID, registration == id, permit == nil else {
                    throw NativeChatGPTConnectionError.changedRegistration
                }
                let fake = FakeAccountClient(existing: true)
                await fake.setModels(account)
                return fake
            }, signOut: { _, _ in XCTFail("No sign out") }, acknowledgeMerged: { _, _ in id }),
                openBrowser: { _ in XCTFail("No browser"); return false }, projectCatalogLoader: { try await projectCatalog.load() })
            let legacy = NativeCodexSubscriptionStore(factory: {
                XCTFail("Acknowledged connection must not probe legacy"); throw NativeChatGPTConnectionError.unavailable
            }, openBrowser: { _ in false })
            let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                openBrowser: { _ in false })
            base.selection.bindChatGPTConnections(registered: { owner.isRegistered($0) },
                generation: { owner.catalogGeneration(for: $0) })
            let completedWorkObservation = OSAllocatedUnfairLock(initialState: false)
            func connect() {
                owner.startUnifiedMigration(legacy: legacy)
                withObservationTracking {
                    XCTAssertTrue(owner.busy)
                    XCTAssertNil(owner.activeMergedRegistrationID)
                } onChange: { completedWorkObservation.withLock { $0 = true } }
            }
            if connectBeforeMount {
                connect()
                try await settle { owner.activeMergedRegistrationID == id && owner.subscription?.loadingModels == false }
            }
            if failsFirstProjectLoad {
                let attempts = await projectCatalog.attempts
                XCTAssertEqual(attempts, 1)
                XCTAssertNil(owner.subscription?.projectModels)
            }
            _ = NSApplication.shared
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 160),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Synthetic Codex picker admission"
            let host = NSHostingView(rootView: ChatModelPicker(disabled: false, hasProjectReadAccess: true, chatKey: key)
                .environment(base.local).environment(base.selection).environment(legacy).environment(claude)
                .environment(\.chatGPTConnections, owner).defaultAppStorage(base.defaults))
            window.contentView = host
            window.orderFront(nil)
            if !connectBeforeMount { connect() }
            do {
                try await settle {
                    base.selection.currentCatalog(for: .codex, local: base.local, codexConnection: reference)?.count == 11 &&
                    base.selection.choice(for: key)?.modelID == "gpt-6.2-sol"
                }
                XCTAssertTrue(completedWorkObservation.withLock { $0 }, "Joined work must publish the final admission transition")
                XCTAssertEqual(owner.activeMergedRegistrationID, id)
                XCTAssertEqual(owner.mergedState, .connected(plan: "plus"))
                XCTAssertNil(owner.subscription?.projectModelProblem(for: "gpt-6-luna"))
                XCTAssertEqual(base.selection.effectiveCodexConnection(for: key), reference)
                XCTAssertEqual(base.selection.currentCatalog(for: .codex, local: base.local, codexConnection: reference)?.map(\.id), project.map(\.id))
            } catch {
                XCTFail("Committed synthetic picker missing: beforeMount=\(connectBeforeMount), busy=\(owner.busy), admitted=\(owner.activeMergedRegistrationID == id), catalogCount=\(base.selection.currentCatalog(for: .codex, local: base.local, codexConnection: reference)?.count ?? -1), replaced=\(base.selection.choice(for: key)?.modelID == "gpt-6.2-sol")")
            }
            window.close()
            let attempts = await projectCatalog.attempts
            XCTAssertEqual(attempts, failsFirstProjectLoad ? 2 : 1)
            await owner.cancelSignIn()
        }
    }

    private func settle(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw NativeCodexTransportError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor StartupProjectCatalogFixture {
    let models: [NativeCodexModel]
    let failsFirst: Bool
    private(set) var attempts = 0

    init(models: [NativeCodexModel], failsFirst: Bool) {
        self.models = models
        self.failsFirst = failsFirst
    }

    func load() throws -> [NativeCodexModel] {
        attempts += 1
        if failsFirst, attempts == 1 { throw NativeCodexTransportError.timedOut }
        return models
    }
}
