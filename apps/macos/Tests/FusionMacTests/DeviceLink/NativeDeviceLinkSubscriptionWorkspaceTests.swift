import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeDeviceLinkSubscriptionWorkspaceTests: XCTestCase {
    func testPhoneProducerUsesSelectedRegisteredCodexAccount() async throws {
        let recorder = PhoneSubscriptionRecorder()
        let admitted = PhoneCodexAccount(recorder: recorder)
        let proof = PhoneCodexAccount()
        let accounts = PhoneCodexAccountFactory(proof: proof, admitted: admitted)
        let registration = UUID()
        let host = "urn:uuid:" + UUID().uuidString.lowercased()
        let chatGPT = NativeChatGPTConnectionStore(backend: .init(snapshot: {
            .init(hostID: host, entry: .init(id: registration, status: .active))
        }, create: {
            XCTFail("Unexpected fixture registration creation")
            throw NativeChatGPTConnectionError.unavailable
        }, account: { receivedHost, receivedID, permit in
            XCTAssertEqual(receivedHost, host)
            XCTAssertEqual(receivedID, registration)
            XCTAssertNil(permit)
            return await accounts.next()
        }, signOut: { _, _ in
            XCTFail("Unexpected fixture sign-out")
        }, acknowledgeMerged: { _, _ in registration }),
            openBrowser: { _ in XCTFail("Unexpected fixture browser"); return false },
            projectCatalogLoader: { [.init(id: PhoneCodexAccount.model, displayName: "Fixture Codex",
                                           model: PhoneCodexAccount.model)] })
        let managed = NativeCodexSubscriptionStore(factory: { PhoneCodexAccount() },
            openBrowser: { _ in XCTFail("Unexpected fixture browser"); return false })
        let claude = NativeClaudeSubscriptionStore(factory: { PhoneClaudeAccount() },
            openBrowser: { _ in XCTFail("Unexpected fixture browser"); return false })
        addTeardownBlock {
            await chatGPT.cancelSignIn()
            await managed.disconnect()
            _ = await proof.disconnectState()
        }
        chatGPT.startUnifiedMigration(legacy: managed)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while chatGPT.activeMergedRegistrationID != registration ||
              chatGPT.legacyMigrationRegistrationID != registration ||
              chatGPT.subscription?.hasLoadedModels != true || chatGPT.subscription?.loadingModels == true ||
              chatGPT.subscription?.projectModels == nil || chatGPT.busy {
            guard clock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
        let generation = try XCTUnwrap(chatGPT.catalogGeneration(for: registration))
        let ticket = try XCTUnwrap(chatGPT.subscription?.chatAdmissionID)
        try await exercise(provider: .codex, model: PhoneCodexAccount.model, recorder: recorder,
            codex: managed, claude: claude, chatGPT: chatGPT) { models, key in
            try models.selectCodexConnection(.chatGPTRegistration(registration), for: key)
            try models.updateCatalog([.init(id: PhoneCodexAccount.model, displayName: "Fixture Codex")],
                for: .codex, routeID: generation, codexConnection: .chatGPTRegistration(registration))
        }
        let records = await recorder.records
        XCTAssertEqual(records.first?.ticket, ticket)
    }

    func testPhoneProducerUsesExplicitClaudeModelWithoutSavingChoice() async throws {
        let recorder = PhoneSubscriptionRecorder()
        let client = PhoneClaudeAccount(recorder: recorder)
        let claude = NativeClaudeSubscriptionStore(factory: { client },
            openBrowser: { _ in XCTFail("Unexpected fixture browser"); return false })
        let codex = NativeCodexSubscriptionStore(factory: { PhoneCodexAccount() },
            openBrowser: { _ in XCTFail("Unexpected fixture browser"); return false })
        addTeardownBlock { await claude.disconnect() }
        claude.reconnectSavedAccount()
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while !claude.hasLoadedModels || claude.loadingModels || !claude.isConnected {
            guard clock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
        let ticket = try XCTUnwrap(claude.chatAdmissionID)
        try await exercise(provider: .claude, model: PhoneClaudeAccount.model, recorder: recorder,
            codex: codex, claude: claude, usesExplicitModel: true) { models, _ in
            try models.updateCatalog([.init(id: PhoneClaudeAccount.model, displayName: "Fixture Claude")],
                                     for: .claude)
        }
        let records = await recorder.records
        XCTAssertEqual(records.first?.ticket, ticket)
    }

    private func exercise(provider: NativeLocalProviderKind, model: String, recorder: PhoneSubscriptionRecorder,
                          codex: NativeCodexSubscriptionStore, claude: NativeClaudeSubscriptionStore,
                          chatGPT: NativeChatGPTConnectionStore? = nil, usesExplicitModel: Bool = false,
                          configure: (NativeChatModelSelectionStore, NativeChatModelSelectionKey) throws -> Void)
        async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-phone-subscription-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let projectURL = root.appendingPathComponent("Synthetic project", isDirectory: true)
        let libraryURL = root.appendingPathComponent("History", isDirectory: true)
        for directory in [projectURL, libraryURL] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        try Data(PhoneSubscriptionRecorder.fileText.utf8)
            .write(to: projectURL.appendingPathComponent("marker.txt"))

        let metadata = SelectedProjectMetadataAccess(gates: RecoveryTestGates())
        let owner = try await metadata.loadProfile()
        let storage = NativeChatFolderThreadStorage(rootURL: libraryURL, owner: owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: PhoneSubscriptionProfile(owner: owner),
                                               storage: storage)
        await library.load()
        XCTAssertEqual(library.state, .ready)
        let suite = "FusionPhoneSubscription-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let local = NativeModelConnectionStore(preferences: UserDefaultsNativeModelPreferences(defaults: defaults),
                                               vault: PhoneSubscriptionVault())
        await local.load()
        let choicesFile = root.appendingPathComponent("Model choices.json")
        let models = NativeChatModelSelectionStore(defaults: defaults, synchronize: {
            // Flush into the fixture directory when the test sandbox blocks the preferences daemon.
            guard let data = defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey) else { return false }
            do {
                try data.write(to: choicesFile, options: .atomic)
                return try Data(contentsOf: choicesFile) == data
            } catch {
                return false
            }
        })
        models.load(local: local)
        let workspace = WorkspaceStore(makeChatRuntime: { PhoneUnusedLocalRuntime() },
            agentApprovalSettings: NativeAgentApprovalSettings(), chatApprovalPreferences: NativeChatApprovalPreferences(),
            isLinkedPhoneWorkspace: true)
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatModels(models, local: local, codex: codex, claude: claude, chatGPT: chatGPT)
        workspace.bindChatLibrary(library)
        addTeardownBlock {
            _ = await workspace.finishNativeClose()?.value
            let settled = await settleSubscriptionFixtureService(library)
            XCTAssertTrue(settled)
        }

        let projects = ProjectWindowStore(access: metadata,
            reader: RecoveryReaderStub(label: "phone-subscription", gates: RecoveryTestGates()),
            budget: ProjectResourceBudget())
        workspace.projects = projects
        projects.pickerCompleted(.success([projectURL]), request: try XCTUnwrap(projects.chooseFolder()))
        projects.rememberAccess = true
        projects.confirmConsent()
        await projects.waitForOpening()
        let selected = try XCTUnwrap(projects.selection, projects.errorMessage ?? "Project did not open")
        let reference = try XCTUnwrap(workspace.selectedChatProject)
        let thread = try await library.createThread(project: reference)
        try models.initializeLibrary(library)
        let key = NativeChatModelSelectionKey(ownerID: owner, threadID: thread.id)
        try configure(models, key)
        let phoneModel: NativeDeviceLinkBody.Model?
        if usesExplicitModel {
            let source = NativeDeviceLinkModelCatalogSource(selection: models, local: local,
                                                               codex: codex, claude: claude, chatGPT: chatGPT)
            phoneModel = try XCTUnwrap(source.catalog(profile: owner).models.first { $0.provider == provider.rawValue })
            XCTAssertNotEqual(models.provider(for: key), provider)
        } else {
            phoneModel = nil
            try models.selectProvider(provider, for: key)
            try models.selectModel(model, local: local, chat: key)
        }
        let priorChoice = models.choice(for: key)
        let priorDefault = models.choice(for: nil)

        let request = NativePhoneRunRequest(id: UUID().uuidString.lowercased(), chatID: "fixture-phone-chat",
            projectID: selected.grantID.rawValue.uuidString.lowercased(), mode: .approveForMe,
            prompt: PhoneSubscriptionRecorder.prompt, threadID: thread.id, modelID: phoneModel?.id)
        let handle = try await workspace.startLinkedPhoneRun(request, isCurrent: { true },
            decideLocally: { _, _, _ in false })
        defer { handle.stop() }
        XCTAssertEqual(handle.threadID, thread.id)
        if let phoneModel { XCTAssertEqual(handle.modelName, phoneModel.name) }
        let preparedRecords = await recorder.records
        XCTAssertTrue(preparedRecords.isEmpty, "The producer must wait for the host to make its mapping durable")
        try handle.begin()

        let stream = handle.events
        let events = try await withThrowingTaskGroup(of: [NativePhoneRunEvent].self) { group in
            group.addTask {
                var events: [NativePhoneRunEvent] = []
                for await event in stream { events.append(event) }
                return events
            }
            group.addTask {
                try await Task.sleep(for: .seconds(10))
                throw NativeRuntimeError.timedOut
            }
            defer { group.cancelAll() }
            let events = try await group.next()
            return try XCTUnwrap(events)
        }
        var reply = ""
        var finishes: [NativeDeviceLinkBody.FinishReason] = []
        for event in events {
            switch event {
            case .reply(let text): reply += text
            case .finished(let reason): finishes.append(reason)
            case .approval, .approvalEnded: XCTFail("The fixture only reads one file")
            }
        }
        XCTAssertEqual(reply, PhoneSubscriptionRecorder.answer)
        XCTAssertEqual(finishes, [.complete])
        let records = await recorder.records
        XCTAssertEqual(records.count, 1)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.model, model)
        XCTAssertEqual(models.choice(for: key), priorChoice)
        XCTAssertEqual(models.choice(for: nil), priorDefault)
        XCTAssertEqual(record.project, reference.displayName)
        XCTAssertTrue(record.input.contains(PhoneSubscriptionRecorder.prompt))
        XCTAssertTrue(record.readSucceeded)
        XCTAssertTrue(record.output.contains(PhoneSubscriptionRecorder.fileText))
        XCTAssertEqual(library.thread(id: thread.id)?.executions.last?.status, .complete)
        let saved = try await storage.syncSnapshot(threadID: thread.id)
        XCTAssertEqual(saved.messages.map(\.text), [PhoneSubscriptionRecorder.prompt, PhoneSubscriptionRecorder.answer])
    }
}

private actor PhoneSubscriptionProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0

    init(owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }

    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private struct PhoneSubscriptionVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {
        XCTFail("Unexpected fixture credential save")
    }
}

private struct PhoneUnusedLocalRuntime: NativeChatRuntime {
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        XCTFail("The phone producer must use the selected subscription")
        return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
    }

    func cancel(requestID: String) async {}
}

private actor PhoneSubscriptionRecorder {
    static let prompt = "Read the synthetic marker."
    static let fileText = "fixture-marker"
    static let answer = "The selected account read the marker."

    struct Record: Sendable {
        let model: String
        let ticket: String
        let input: String
        let project: String?
        let readSucceeded: Bool
        let output: String
    }

    private(set) var records: [Record] = []

    func read(model: String, input: String, binding: NativeSubscriptionRunBinding) async {
        let configuration = binding.workspace.configuration
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: configuration.grantId,
                                           toolName: "readFile", arguments: .init(path: "marker.txt"))
        let result = await binding.workspace.handler(call, .unmanaged)
        records.append(.init(model: model, ticket: binding.subscriptionConnectionID,
            input: input, project: configuration.projectName, readSucceeded: result.success, output: result.output))
    }
}

private actor PhoneCodexAccountFactory {
    private let proof: PhoneCodexAccount
    private let admitted: PhoneCodexAccount
    private var suppliedProof = false

    init(proof: PhoneCodexAccount, admitted: PhoneCodexAccount) {
        self.proof = proof
        self.admitted = admitted
    }

    func next() -> PhoneCodexAccount {
        if suppliedProof { return admitted }
        suppliedProof = true
        return proof
    }
}

private actor PhoneCodexAccount: NativeCodexAccountConnecting {
    static let model = "phone-fixture-codex"
    nonisolated let supportsWorkspaceReads = true
    private let recorder: PhoneSubscriptionRecorder?
    private let accountEvents = AsyncStream<NativeCodexAccountEvent>.makeStream()
    private var producer: Task<Void, Never>?
    private(set) var cleanupState = NativeRuntimeCleanupState.pending

    init(recorder: PhoneSubscriptionRecorder? = nil) { self.recorder = recorder }

    func prepare() {}
    func events() -> AsyncStream<NativeCodexAccountEvent> { accountEvents.stream }
    func readAccount() -> NativeCodexAccountSummary? { .init(plan: nil) }
    func login() throws -> NativeCodexLoginChallenge { throw NativeCodexTransportError.capabilityNotAdmitted }
    func cancelLogin(id: String) {}
    func models() -> [NativeCodexModel] { [.init(id: Self.model, displayName: "Fixture Codex", model: Self.model)] }

    func preparedWorkspaceEvents(model: String, reasoningEffort: String?, transcript: String,
        binding: NativeSubscriptionRunBinding, timeout: Duration,
        admission: NativeCodexPreparedNativeAdmission) async throws -> NativeCodexPreparedAccountRun {
        try admission.check()
        guard let recorder else {
            XCTFail("The producer used a Codex account other than the registered account")
            throw NativeCodexTransportError.capabilityNotAdmitted
        }
        let pair = AsyncThrowingStream<NativeCodexTextEvent, Error>.makeStream()
        let task = Task {
            pair.continuation.yield(.accepted)
            await recorder.read(model: model, input: transcript, binding: binding)
            guard !Task.isCancelled else {
                pair.continuation.finish(throwing: NativeRuntimeError.cancelled)
                return
            }
            pair.continuation.yield(.delta(PhoneSubscriptionRecorder.answer))
            pair.continuation.yield(.completed(PhoneSubscriptionRecorder.answer))
            pair.continuation.finish()
        }
        producer = task
        admission.install(.operation) { task.cancel() }
        return .init(events: pair.stream, waitForSettlement: {
            await task.value
            return .settled
        })
    }

    func disconnectState() async -> NativeRuntimeCleanupState {
        producer?.cancel()
        await producer?.value
        producer = nil
        accountEvents.continuation.finish()
        cleanupState = .settled
        return .settled
    }

    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { await disconnectState() }
    func disconnect() async -> Bool { await disconnectState() == .settled }
}

private actor PhoneClaudeAccount: NativeClaudeAccountConnecting {
    static let model = "claude-sonnet-4-5"
    nonisolated let supportsWorkspaceReads = true
    private let recorder: PhoneSubscriptionRecorder?
    private var active: PhoneClaudeRun?
    private(set) var cleanupState = NativeRuntimeCleanupState.pending

    init(recorder: PhoneSubscriptionRecorder? = nil) { self.recorder = recorder }

    func readAccount() -> NativeClaudeAccountSummary? { .init(authMethod: "claude.ai", subscriptionType: "pro") }
    func models() -> [NativeClaudeModel] { [.init(id: Self.model, displayName: "Fixture Claude")] }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) throws {
        throw NativeClaudeAccountError.invalidRequest
    }

    func reserveWorkspace(_ request: NativeRuntimeGenerateRequest, binding: NativeSubscriptionRunBinding)
        async throws -> NativeClaudeWorkspaceReservation {
        guard let recorder, active == nil, request.requestID == binding.requestID,
              request.subscriptionConnectionID == binding.subscriptionConnectionID else {
            throw NativeRuntimeError.unsafeCapabilities
        }
        let run = PhoneClaudeRun()
        active = run
        return .init(run: { sink in
            try await run.run {
                try sink(.accepted)
                await recorder.read(model: request.provider.modelId, input: request.prompt, binding: binding)
                try Task.checkCancellation()
                try sink(.delta(PhoneSubscriptionRecorder.answer))
                try sink(.completed(text: PhoneSubscriptionRecorder.answer, finishReason: "stop", usage: nil))
            }
        }, cleanup: { mode in
            await run.settle(mode)
        }, acknowledge: { [self] in
            await acknowledge(run)
        })
    }

    private func acknowledge(_ run: PhoneClaudeRun) -> Bool {
        guard active === run else { return false }
        active = nil
        return true
    }

    func disconnectState() async -> NativeRuntimeCleanupState {
        if let active { _ = await active.settle(.cancel) }
        active = nil
        cleanupState = .settled
        return .settled
    }

    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { await disconnectState() }
    func disconnect() async -> Bool { await disconnectState() == .settled }
}

private actor PhoneClaudeRun {
    private var task: Task<Void, Error>?
    private var cancelled = false

    func run(_ body: @escaping @Sendable () async throws -> Void) async throws {
        guard task == nil, !cancelled else { throw NativeRuntimeError.cancelled }
        let task = Task { try await body() }
        self.task = task
        try await task.value
    }

    func settle(_ mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState {
        if mode == .cancel {
            cancelled = true
            task?.cancel()
        }
        _ = await task?.result
        return .settled
    }
}
