import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Production chooser, workspace, router and writer with inert account boundaries.
@MainActor final class NativeChatGPTPreparedLibraryIntegrationTests: XCTestCase {
    func testFreshProjectChatOffersReviewedRunnerFromExactMergedDefault() async throws {
        let fixture = try await makeFixture()
        let paneID = fixture.pane.paneID
        let reference = NativeCodexConnectionReference.chatGPTRegistration(fixture.registration)
        try fixture.selection.selectProvider(.codex)
        try fixture.selection.selectCodexConnection(reference)
        try fixture.selection.selectModel("same", local: fixture.local)
        fixture.pane.select(threadID: nil)
        let project = try XCTUnwrap(NativeChatProjectReference.forFolder(
            FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), displayName: "Fixture"))
        XCTAssertEqual(fixture.workspace.projectToolPresentation(paneID: paneID), .codexReviewedCommands)
        fixture.workspace.createChat(in: project)
        try await eventually { fixture.pane.selectedThreadID != nil }
        let thread = try XCTUnwrap(fixture.pane.selectedThreadID)
        XCTAssertEqual(fixture.library.thread(id: thread)?.project, project)
        let key = NativeChatModelSelectionKey(ownerID: fixture.owner, threadID: thread)
        XCTAssertEqual(fixture.selection.effectiveCodexConnection(for: key), reference)
        XCTAssertEqual(fixture.workspace.projectToolPresentation(paneID: paneID), .codexReviewedCommands)
        let configuration = try fixture.workspace.currentChatConfiguration(paneID: paneID)
        XCTAssertEqual(configuration.subscriptionConnectionID, fixture.chatGPT.subscription?.chatAdmissionID)
        XCTAssertTrue(configuration.admitsWorkspaceBinding)
    }

    func testProjectRouteFailurePreservesMergedConnection() async throws {
        try await checkProjectFailure(.unexpectedResponse, authentication: false)
    }

    func testProjectAuthenticationFailureClosesMergedConnectionWithFixedCode() async throws {
        try await checkProjectFailure(.signedOut, authentication: true)
    }

    func testProjectCatalogRefusesAccountOnlyModelBeforeDispatch() async throws {
        try await checkProjectFailure(.unexpectedResponse, authentication: false, refuseBeforeDispatch: true)
    }

    private func checkProjectFailure(_ error: NativeCodexTransportError, authentication: Bool,
                                     refuseBeforeDispatch: Bool = false) async throws {
        let projectCatalog: (@Sendable () async throws -> [NativeCodexModel])? = refuseBeforeDispatch ? { @Sendable in [] } : nil
        let fixture = try await makeFixture(projectCatalog: projectCatalog)
        let account = try XCTUnwrap(fixture.chatGPT.connection(for: fixture.registration))
        let ticket = try XCTUnwrap(account.chatAdmissionID)
        let request = try NativeRuntimeGenerateRequest(requestID: UUID().uuidString, prompt: "Fixture",
            provider: .init(kind: .codex, providerId: "codex", modelId: "same", baseUrl: ""), subscriptionConnectionID: ticket)
        let workspace = try NativeWorkspaceRunBinding(configuration: NativeWorkspaceConfiguration(
            grantID: UUID().uuidString.lowercased(), tools: ["readFile"])) { _, _ in
                XCTFail("Failed project run executed a tool")
                return .init(success: false, output: "unused")
            }
        let binding = NativeSubscriptionRunBinding(requestID: request.requestID, subscriptionConnectionID: ticket,
            workspace: workspace, isCurrent: { true })
        await fixture.ownedAccount.setWorkspaceFailure(error)
        let run = try account.makeChatRuntime().prepareRun(for: request, toolHandler: nil,
            subscriptionBinding: binding, workspaceBinding: nil)
        do {
            for try await _ in run.events() {}
            XCTFail("Failed project run completed")
        } catch {
            if refuseBeforeDispatch {
                XCTAssertEqual(error.localizedDescription,
                    "That model is not listed by Codex for project chats. Choose a listed model before sending.")
            }
        }
        try await eventually { await run.cleanup(.finish) == .settled }
        XCTAssertTrue(run.acknowledgeCleanup())
        let attempts = await fixture.ownedAccount.workspaceAttempts
        XCTAssertEqual(attempts, refuseBeforeDispatch ? 0 : 1)
        XCTAssertFalse(workspace.publicationFence.authorize(grantID: workspace.configuration.grantId))
        if authentication {
            XCTAssertEqual(fixture.chatGPT.mergedState, .signInAgain)
            XCTAssertNil(fixture.chatGPT.connection(for: fixture.registration))
            XCTAssertEqual(fixture.chatGPT.connectionDiagnostic?.message, "Diagnostic: [chatgpt-reply-authorization-rejected].")
        } else {
            XCTAssertEqual(fixture.chatGPT.mergedState, .connected(plan: nil))
            XCTAssertEqual(fixture.chatGPT.connection(for: fixture.registration)?.chatAdmissionID, ticket)
            XCTAssertNil(fixture.chatGPT.connectionDiagnostic)
        }
    }

    func testSavedManagedCodexChatOpensAndSendsThroughMergedHostAccount() async throws {
        let fixture = try await makeFixture()
        let key = NativeChatModelSelectionKey(ownerID: fixture.owner, threadID: fixture.threadID)
        try fixture.selection.selectCodexConnection(.managedCodex, for: key)
        try fixture.selection.promoteManagedCodexChoices(to: fixture.registration)
        try fixture.selection.selectModel("same", local: fixture.local, chat: key)
        let reopened = try fixture.workspace.currentChatConfiguration(paneID: fixture.pane.paneID)
        XCTAssertEqual(reopened.provider.modelId, "same")
        XCTAssertEqual(reopened.subscriptionConnectionID, fixture.chatGPT.subscription?.chatAdmissionID,
                       "An old managed Codex chat must open on the merged host-owned account")
        fixture.pane.draft = "Synthetic migrated chat request"
        try await eventually { fixture.pane.canSend }
        XCTAssertTrue(fixture.pane.send())
        await fixture.gate.release()
        try await eventually { fixture.pane.state == .idle && fixture.library.canStartRun(threadID: fixture.threadID) }
        let ownedModels = await fixture.ownedAccount.capturedModels
        let managedModels = await fixture.managedAccount.capturedModels
        XCTAssertEqual(ownedModels, ["same"])
        XCTAssertTrue(managedModels.isEmpty)
    }

    func testRegisteredAccountKeepsCapturedModelWhenChooserSwitchesToLocalRoute() async throws {
        let fixture = try await makeFixture()
        let key = NativeChatModelSelectionKey(ownerID: fixture.owner, threadID: fixture.threadID)
        let captured = try fixture.workspace.currentChatConfiguration(paneID: fixture.pane.paneID)
        XCTAssertEqual(captured.subscriptionConnectionID, fixture.chatGPT.subscription?.chatAdmissionID)
        XCTAssertNotEqual(captured.subscriptionConnectionID, fixture.managed.chatAdmissionID)
        fixture.pane.draft = "Synthetic registered account request"
        try await eventually { fixture.pane.canSend }
        XCTAssertTrue(fixture.pane.send())
        try await eventually { await fixture.gate.entered }
        let activeExecution = try XCTUnwrap(fixture.library.thread(id: fixture.threadID)?.executions.last)
        XCTAssertEqual(activeExecution.status, .running)

        try fixture.selection.selectProvider(.ollama, for: key)
        let changed = try fixture.workspace.currentChatConfiguration(paneID: fixture.pane.paneID)
        XCTAssertEqual(changed.provider.kind, .ollama)
        XCTAssertNil(changed.subscriptionConnectionID)
        XCTAssertNotEqual(changed.provider.modelId, "same")
        let active = await fixture.ownedAccount.capturedModels
        let competing = await fixture.managedAccount.capturedModels
        XCTAssertEqual(active, ["same"])
        XCTAssertTrue(competing.isEmpty)
        await fixture.gate.release()
        try await eventually { fixture.pane.state == .idle && fixture.library.canStartRun(threadID: fixture.threadID) }
        let disk = NativeChatFolderStore(rootURL: fixture.historyRoot, ownerID: fixture.owner)
        let head = try await disk.metadata(threadID: fixture.threadID)
        let page = try await disk.page(threadID: fixture.threadID)
        let durable = try NativeChatFolderThreadStorage.project(head, page.records)
        XCTAssertEqual(durable.executions.map(\.status), [.complete])
        XCTAssertEqual(durable.executions.map(\.executionID), [activeExecution.executionID])
        XCTAssertEqual(durable.messages.map(\.content),
                       ["Synthetic registered account request", "Registered fixture answer"])
        let final = await fixture.ownedAccount.capturedModels
        let managedFinal = await fixture.managedAccount.capturedModels
        XCTAssertEqual(final, ["same"])
        XCTAssertTrue(managedFinal.isEmpty)
        XCTAssertNil(fixture.pane.errorMessage)
    }

    func testStaleThenRemovedRegistrationRefusesWithoutManagedOrLocalFallback() async throws {
        let fixture = try await makeFixture()
        let key = NativeChatModelSelectionKey(ownerID: fixture.owner, threadID: fixture.threadID)
        let reference = fixture.selection.codexConnection(for: key)
        await fixture.chatGPT.cancelSignIn()
        XCTAssertEqual(fixture.chatGPT.registrationID, fixture.registration)
        XCTAssertThrowsError(try fixture.workspace.currentChatConfiguration(paneID: fixture.pane.paneID))
        fixture.pane.draft = "Must not fall back after disconnect"
        XCTAssertFalse(fixture.pane.send())
        await fixture.chatGPT.signOut()
        XCTAssertNil(fixture.chatGPT.registrationID)
        XCTAssertEqual(fixture.selection.codexConnection(for: key), reference)
        XCTAssertThrowsError(try fixture.workspace.currentChatConfiguration(paneID: fixture.pane.paneID))
        fixture.pane.draft = "Must not fall back after removal"
        XCTAssertFalse(fixture.pane.send())
        let owned = await fixture.ownedAccount.capturedModels
        let managed = await fixture.managedAccount.capturedModels
        XCTAssertTrue(owned.isEmpty)
        XCTAssertTrue(managed.isEmpty)
        XCTAssertTrue(fixture.library.thread(id: fixture.threadID)?.executions.isEmpty == true)
    }

    func testFreshCatalogWithoutEffortRefusesBeforeCredentialOrChildWork() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        _ = try await fixture.signIn()
        let account = NativeChatGPTCodexAccount(session: fixture.session, checkOwnership: {},
            retireOwner: {
                do { try await fixture.session.retire(); return .settled }
                catch { return .ownershipUnknown }
            }, makeLaunch: { _, _, _ in
                XCTFail("Unsupported effort must not consume a launch credential")
                throw NativeCodexTransportError.invalidRequest
            }, makeWorkspace: { _, _, _ in
                XCTFail("Unsupported effort must not construct a workspace child")
                throw NativeCodexTransportError.invalidRequest
            }, makeText: { _, _ in
                XCTFail("Unsupported effort must not construct a text child")
                throw NativeCodexTransportError.invalidRequest
            })
        addTeardownBlock { _ = await account.disconnectState() }
        try await account.prepare()
        let before = await fixture.transport.requests.filter { $0.url?.path == "/v1/models" }.count
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
            XCTFail("Unsupported effort must not execute a tool")
            return .init(success: false, output: "unused")
        }
        let binding = NativeSubscriptionRunBinding(requestID: UUID().uuidString,
            subscriptionConnectionID: UUID().uuidString, workspace: workspace, isCurrent: { true })
        for workspaceRun in [false, true] {
            let run: NativeCodexPreparedAccountRun
            if workspaceRun {
                run = try await account.preparedWorkspaceEvents(model: "new-model", reasoningEffort: "high",
                    transcript: "synthetic", binding: binding, timeout: .seconds(5), admission: .init())
            } else {
                run = try await account.preparedTextEvents(model: "new-model", reasoningEffort: "high",
                    transcript: "synthetic", timeout: .seconds(5), admission: .init())
            }
            do {
                for try await _ in run.events { XCTFail("Unsupported effort must not publish an event") }
                XCTFail("Unsupported effort admitted")
            } catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .unavailable) }
            let settlement = await run.waitForSettlement()
            XCTAssertEqual(settlement, .settled)
        }
        let after = await fixture.transport.requests.filter { $0.url?.path == "/v1/models" }.count
        XCTAssertEqual(after, before + 2)
        let state = await fixture.session.state
        XCTAssertEqual(state, .ready)
    }

    private struct Fixture {
        let workspace: WorkspaceStore
        let pane: NativeChatPaneStore
        let library: NativeChatLibraryService
        let historyRoot: URL
        let owner: LocalProfileID
        let threadID: UUID
        let registration: UUID
        let selection: NativeChatModelSelectionStore
        let local: NativeModelConnectionStore
        let chatGPT: NativeChatGPTConnectionStore
        let managed: NativeCodexSubscriptionStore
        let ownedAccount: ChatGPTLibraryAccount
        let managedAccount: ChatGPTLibraryAccount
        let gate: ChatGPTLibraryGate
    }

    private func makeFixture(
        projectCatalog: (@Sendable () async throws -> [NativeCodexModel])? = nil
    ) async throws -> Fixture {
        let workspace = WorkspaceStore(makeChatRuntime: { ChatGPTLibraryUnusedLocal() })
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let pane = try XCTUnwrap(workspace.chatStore(for: paneID))
        let gate = ChatGPTLibraryGate()
        let owned = ChatGPTLibraryAccount(gate: gate), competitor = ChatGPTLibraryAccount(gate: nil)
        let proof = ChatGPTLibraryAccount(gate: nil)
        let accounts = ChatGPTLibraryAccountFactory(proof: proof, admitted: owned)
        let registration = UUID(), host = "urn:uuid:" + UUID().uuidString.lowercased()
        let chatGPT = NativeChatGPTConnectionStore(backend: .init(snapshot: {
            .init(hostID: host, entry: .init(id: registration, status: .active))
        }, create: {
            XCTFail("Restoration must not create registration")
            throw NativeChatGPTConnectionError.unavailable
        }, account: { receivedHost, receivedID, permit in
            XCTAssertEqual(receivedHost, host); XCTAssertEqual(receivedID, registration)
            XCTAssertNil(permit)
            return await accounts.next()
        }, signOut: { receivedHost, receivedID in
            XCTAssertEqual(receivedHost, host); XCTAssertEqual(receivedID, registration)
        }, acknowledgeMerged: { receivedHost, receivedID in
            XCTAssertEqual(receivedHost, host); XCTAssertEqual(receivedID, registration)
            return registration
        }), openBrowser: { _ in XCTFail("Fixture must not open authorization"); return false },
            projectCatalogLoader: projectCatalog)
        let managed = NativeCodexSubscriptionStore(factory: { competitor },
            openBrowser: { _ in XCTFail("Fixture must not open authorization"); return false })
        addTeardownBlock {
            await gate.release()
            _ = await proof.disconnectState()
            await chatGPT.cancelSignIn()
            await managed.disconnect()
        }
        chatGPT.startUnifiedMigration(legacy: managed)
        try await eventually {
            chatGPT.subscription?.hasLoadedModels == true && chatGPT.subscription?.loadingModels == false
                && chatGPT.activeMergedRegistrationID == registration &&
                chatGPT.legacyMigrationRegistrationID == registration && !chatGPT.busy
        }
        let suite = "FusionChatGPTLibrary-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let local = NativeModelConnectionStore(preferences: UserDefaultsNativeModelPreferences(defaults: defaults),
            vault: ChatGPTLibraryVault())
        await local.load()
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: local)
        workspace.bindChatModels(selection, local: local, codex: managed,
            claude: NativeClaudeSubscriptionStore(), chatGPT: chatGPT)
        let files = try ProjectDirectoryFixture()
        let profile = NativeDeviceProfileStore(rootURL: files.root)
        let owner = try await profile.bootstrap()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile,
            storage: NativeChatFolderThreadStorage(rootURL: files.root, owner: owner))
        addTeardownBlock {
            await gate.release()
            await pane.retire().value
            let settled = await settleSubscriptionFixtureService(library)
            if settled && (self.testRun?.failureCount ?? 1) == 0 { try? files.remove() }
            else {
                if !settled { _ = Unmanaged.passRetained(library) }
                print("Registered-account folder fixture preserved: \(files.root.path)")
            }
            XCTAssertTrue(settled, "Registered-account folder fixture did not settle")
        }
        await library.load()
        let thread = try await library.createThread()
        XCTAssertTrue(library.usesFolderStorage)
        XCTAssertFalse(library.hasEarlierArchivedHistory(threadID: thread.id))
        workspace.bindChatLibrary(library)
        try selection.initializeLibrary(library)
        let key = NativeChatModelSelectionKey(ownerID: owner, threadID: thread.id)
        try selection.selectProvider(.codex, for: key)
        try selection.updateCatalog([.init(id: "same", displayName: "Managed same"),
                                     .init(id: "other", displayName: "Other")], for: .codex)
        try selection.selectCodexConnection(.chatGPTRegistration(registration), for: key)
        let generation = try XCTUnwrap(chatGPT.catalogGeneration(for: registration))
        try selection.updateCatalog([.init(id: "same", displayName: "Registered same")], for: .codex,
            routeID: generation, codexConnection: .chatGPTRegistration(registration))
        try selection.selectModel("same", local: local, chat: key)
        XCTAssertEqual(pane.selectedThreadID, thread.id)
        return Fixture(workspace: workspace, pane: pane, library: library, historyRoot: files.root, owner: owner,
            threadID: thread.id, registration: registration, selection: selection, local: local,
            chatGPT: chatGPT, managed: managed, ownedAccount: owned, managedAccount: competitor, gate: gate)
    }

    private func eventually(_ condition: @escaping @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor ChatGPTLibraryGate {
    private(set) var entered = false
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func hold() async {
        entered = true
        if !released { await withCheckedContinuation { waiters.append($0) } }
    }
    func release() {
        released = true
        let current = waiters; waiters = []
        current.forEach { $0.resume() }
    }
}

private actor ChatGPTLibraryAccountFactory {
    private let proof: ChatGPTLibraryAccount
    private let admitted: ChatGPTLibraryAccount
    private var count = 0
    init(proof: ChatGPTLibraryAccount, admitted: ChatGPTLibraryAccount) {
        self.proof = proof; self.admitted = admitted
    }
    func next() -> ChatGPTLibraryAccount {
        count += 1
        XCTAssertLessThanOrEqual(count, 2, "Migration must use one proof account and one admitted account")
        return count == 1 ? proof : admitted
    }
}

private actor ChatGPTLibraryAccount: NativeCodexAccountConnecting {
    nonisolated let supportsWorkspaceReads = true
    nonisolated let supportsWorkspaceMutations = true
    nonisolated let supportsWorkspaceCommands = true
    private var workspaceFailure: NativeCodexTransportError?
    private(set) var workspaceAttempts = 0
    func setWorkspaceFailure(_ error: NativeCodexTransportError) { workspaceFailure = error }
    func preparedWorkspaceEvents(model: String, reasoningEffort: String?, transcript: String, binding: NativeSubscriptionRunBinding,
        timeout: Duration, admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun {
        try admission.check()
        workspaceAttempts += 1
        let failure = try XCTUnwrap(workspaceFailure)
        return .init(events: AsyncThrowingStream { $0.finish(throwing: failure) }, waitForSettlement: { .settled })
    }
    private let gate: ChatGPTLibraryGate?
    private let stream = AsyncStream<NativeCodexAccountEvent>.makeStream()
    private(set) var capturedModels: [String] = []
    private var producer: Task<Void, Never>?
    private var activeRunID: UUID?
    init(gate: ChatGPTLibraryGate?) { self.gate = gate }
    func prepare() async throws {}
    func events() async -> AsyncStream<NativeCodexAccountEvent> { stream.stream }
    func readAccount() async throws -> NativeCodexAccountSummary? { .init(plan: nil) }
    func login() async throws -> NativeCodexLoginChallenge {
        XCTFail("Fixture must not authorize"); throw NativeCodexTransportError.capabilityNotAdmitted
    }
    func cancelLogin(id: String) async {}
    func models() async throws -> [NativeCodexModel] {
        ["same", "other"].map { .init(id: $0, displayName: $0, model: $0) }
    }
    func preparedTextEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration,
                            admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun {
        try admission.check()
        XCTAssertNil(reasoningEffort)
        capturedModels.append(model)
        let id = UUID()
        activeRunID = id
        let pair = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream()
        let task = Task { [gate] in
            pair.continuation.yield(.accepted)
            await gate?.hold()
            guard !Task.isCancelled else { pair.continuation.finish(throwing: CancellationError()); return }
            pair.continuation.yield(.completed("Registered fixture answer"))
            pair.continuation.finish()
        }
        producer = task
        admission.install(.operation) { task.cancel() }
        return .init(events: pair.stream, waitForSettlement: { [self] in
            await task.value
            await didJoin(id)
            return .settled
        })
    }
    func disconnect() async -> Bool { await disconnectState() == .settled }
    func disconnectState() async -> NativeRuntimeCleanupState {
        producer?.cancel(); await gate?.release(); await producer?.value
        activeRunID = nil; producer = nil
        stream.continuation.finish()
        return .settled
    }
    private func didJoin(_ id: UUID) {
        guard activeRunID == id else { return }
        activeRunID = nil; producer = nil
    }
    var cleanupState: NativeRuntimeCleanupState { get async { activeRunID == nil ? .settled : .pending } }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { await disconnectState() }
}

private struct ChatGPTLibraryUnusedLocal: NativeChatRuntime {
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        XCTFail("Registered account must not fall back to local inference")
        return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
    }
    func cancel(requestID: String) async { XCTFail("Registered account must not cancel local inference") }
}

private struct ChatGPTLibraryVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {
        XCTFail("Fixture must not write credentials")
    }
}
