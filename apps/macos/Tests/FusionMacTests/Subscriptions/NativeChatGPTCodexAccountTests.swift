import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatGPTCodexAccountTests: XCTestCase {
    @MainActor func test75GUnifiedNormalSendQueuesOriginalProjectGrantWhileCatalogRemainsUsable() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        await fixture.transport.changeTokenResponse(["expires_in": 600])
        _ = try await fixture.signIn()
        let gate = ChatGPTQueuedSettlementGate(), catalogGate = ChatGPT75GCatalogGate()
        let probe = ChatGPTAccountRunProbe(finishHold: { await gate.hold() }, readProject: true)
        let account = makeAccount(session: fixture.session, probe: probe)
        let registration = UUID(), host = "urn:uuid:" + UUID().uuidString.lowercased()
        let chatGPT = NativeChatGPTConnectionStore(backend: .init(snapshot: {
            .init(hostID: host, entry: .init(id: registration, status: .active, unifiedChatGPT: true))
        }, create: { throw NativeChatGPTConnectionError.unavailable }, account: { _, _, _ in account },
            signOut: { _, _ in }), openBrowser: { _ in XCTFail("No browser"); return false },
            projectCatalogLoader: { await catalogGate.load() })
        let managed = NativeCodexSubscriptionStore(factory: { throw NativeCodexTransportError.invalidRequest },
            openBrowser: { _ in false })
        chatGPT.startUnifiedMigration(legacy: managed)
        let f = try await PerChatSelectionFixture.make()
        let root = URL(fileURLWithPath: "/private/tmp/Fusion75GUnified-" + UUID().uuidString, isDirectory: true)
        let x = root.appendingPathComponent("Project X"), y = root.appendingPathComponent("Project Y")
        for project in [x, y] {
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            try Data(project.lastPathComponent.utf8).write(to: project.appendingPathComponent("value.txt"))
        }
        let a = try await f.library.createThread(project: XCTUnwrap(NativeChatProjectReference.forFolder(x, displayName: "Project X")))
        let b = try await f.library.createThread(project: XCTUnwrap(NativeChatProjectReference.forFolder(y, displayName: "Project Y")))
        let workspace = WorkspaceStore(makeChatRuntime: { NativeRuntimeProcessSupervisor(locator: Catalog75GNoRuntime()) })
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatModels(f.selection, local: f.local, codex: managed,
            claude: NativeClaudeSubscriptionStore(factory: { throw NativeClaudeAccountError.loginFailed }, openBrowser: { _ in false }),
            chatGPT: chatGPT)
        workspace.bindChatLibrary(f.library)
        workspace.selectChat(threadID: b.id)
        addTeardownBlock {
            await gate.release(); await catalogGate.release()
            _ = await workspace.finishNativeClose()?.value
            await chatGPT.cancelSignIn()
            // Retain disposable evidence; no installed state participates.
        }
        try await wait75G { chatGPT.subscription?.hasLoadedModels == true && chatGPT.subscription?.loadingModels == false && chatGPT.activeMergedRegistrationID == registration && !chatGPT.busy }
        let subscription = try XCTUnwrap(chatGPT.subscription)
        try f.selection.initializeLibrary(f.library)
        let reference = NativeCodexConnectionReference.chatGPTRegistration(registration)
        try f.selection.updateCatalog([.init(id: "new-model", displayName: "Fixture")], for: .codex,
            routeID: XCTUnwrap(chatGPT.catalogGeneration(for: registration)), codexConnection: reference)
        for thread in [a.id, b.id] {
            try f.selection.selectProvider(.codex, for: f.key(thread))
            try f.selection.selectCodexConnection(reference, for: f.key(thread))
            try f.selection.selectModel("new-model", local: f.local, chat: f.key(thread))
        }
        let budget = ProjectResourceBudget()
        let services = NativeProjectServices(profileID: f.library.ownerID, budget: budget,
            projectStorage: ProjectGrantStorage(rootURL: root.appendingPathComponent("grants"), budget: budget))
        let owner = services.makeWindow(); workspace.projects = owner
        let paneID = workspace.layout.workPanel.primaryPaneID
        await owner.cancelProjectRestoration()
        for project in [y, x] {
            let picker = try XCTUnwrap(owner.chooseFolder())
            owner.pickerCompleted(.success([project]), request: picker)
            owner.rememberAccess = true
            owner.confirmConsent()
            await owner.waitForOpening()
            try await wait75G { workspace.selectedChatProject?.displayName == project.lastPathComponent }
            if project == y { try await wait75G { workspace.hasChatProjectReadAccess(paneID: paneID) } }
        }
        workspace.selectChat(threadID: a.id)
        try await wait75G { workspace.hasChatProjectReadAccess(paneID: paneID) }
        let first = try XCTUnwrap(workspace.chatStore(for: paneID))
        first.draft = "Read only Project X"
        try await wait75G { workspace.canSubmitChat(from: paneID) }
        await catalogGate.holdNext()
        subscription.loadModels()
        try await wait75G { subscription.loadingModels }
        XCTAssertEqual(try workspace.currentChatConfiguration(paneID: paneID).provider.modelId, "new-model",
                       "Same-account refresh must preserve the last usable catalog")
        workspace.sendChat(from: paneID)
        XCTAssertEqual(probe.launchCount, 0, "Send must join existing discovery before native admission")
        await catalogGate.release()
        do { try await wait75G { probe.finishCount >= 1 } }
        catch {
            print("75G first state=\(first.state) error=\(first.errorMessage ?? "none") launches=\(probe.launchCount) canSend=\(workspace.canSubmitChat(from: paneID))")
            throw error
        }
        await gate.entered()
        XCTAssertEqual(probe.launchCount, 1)
        workspace.selectChat(threadID: b.id)
        let second = try XCTUnwrap(workspace.chatStore(for: paneID))
        second.draft = "Read only Project Y"
        try await wait75G { workspace.hasChatProjectReadAccess(paneID: paneID) && workspace.canSubmitChat(from: paneID) }
        XCTAssertNil(subscription.projectModelProblem(for: "new-model"))
        XCTAssertEqual(try workspace.currentChatConfiguration(paneID: paneID).provider.modelId, "new-model")
        subscription.refreshModelsIfStale(now: Date().addingTimeInterval(600))
        XCTAssertFalse(subscription.loadingModels, "Reserved connection must keep its last good catalog without starting discovery")
        workspace.sendChat(from: paneID)
        try await wait75G { second.connectionQueueMessage != nil }
        XCTAssertEqual(second.connectionQueueMessage, "Waiting for another ChatGPT chat…")
        XCTAssertEqual(probe.launchCount, 1)
        XCTAssertTrue(first.isRunning)
        await gate.release()
        try await wait75G { f.library.canStartRun(threadID: a.id) && f.library.canStartRun(threadID: b.id) }
        XCTAssertEqual(probe.launchCount, 2)
        XCTAssertEqual(Set(probe.workspaceGrants).count, 2)
        XCTAssertEqual(probe.projectReads.count, 2)
        XCTAssertTrue(probe.projectReads[0].contains("Project X"))
        XCTAssertFalse(probe.projectReads[0].contains("Project Y"))
        XCTAssertTrue(probe.projectReads[1].contains("Project Y"))
        XCTAssertFalse(probe.projectReads[1].contains("Project X"))
        XCTAssertEqual(f.library.thread(id: a.id)?.executions.last?.status, .complete)
        XCTAssertEqual(f.library.thread(id: b.id)?.executions.last?.status, .complete)
    }

    @MainActor private func wait75G(file: StaticString = #filePath, line: UInt = #line, _ predicate: () -> Bool) async throws {
        for _ in 0..<1_000 { if predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("75G phase timed out", file: file, line: line)
        throw NativeRuntimeError.timedOut
    }

    @MainActor func test75FNormalChatGPTStoreQueuesUntilExactNativeSettlement() async throws {
        try await checkNormalChatGPTQueue(cancelQueued: false)
    }

    @MainActor func test75FNormalChatGPTQueuedCancellationKeepsRunningGrant() async throws {
        try await checkNormalChatGPTQueue(cancelQueued: true)
    }

    @MainActor private func checkNormalChatGPTQueue(cancelQueued: Bool) async throws {
        let fixture = try NativeChatGPTSessionFixture()
        _ = try await fixture.signIn()
        let gate = ChatGPTQueuedSettlementGate()
        let probe = ChatGPTAccountRunProbe(finishHold: { await gate.hold() })
        let account = makeAccount(session: fixture.session, probe: probe)
        let store = NativeCodexSubscriptionStore(factory: { account }, openBrowser: { _ in false }, usesChatGPTAccount: true)
        addTeardownBlock { await gate.release(); await store.disconnect() }
        store.reconnectSavedAccount()
        for _ in 0..<600 {
            if store.isConnected && store.hasLoadedModels && !store.loadingModels { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(store.isConnected)
        let connection = try XCTUnwrap(store.chatAdmissionID)
        let runtime = try XCTUnwrap(store.makeChatRuntime() as? NativeCodexChatRuntime)
        func prepare(_ id: String) throws -> (NativePreparedRuntimeRun, NativeWorkspaceRunBinding) {
            let request = try NativeRuntimeGenerateRequest(requestID: id, prompt: id,
                provider: .init(kind: .codex, providerId: "codex", modelId: "new-model", baseUrl: ""),
                timeout: .seconds(10), subscriptionConnectionID: connection)
            let workspace = try NativeWorkspaceRunBinding(configuration: .init(grantID: UUID().uuidString.lowercased(),
                tools: ["readFile"])) { _, _ in .init(success: true, output: id) }
            let binding = NativeSubscriptionRunBinding(requestID: id, subscriptionConnectionID: connection,
                workspace: workspace, isCurrent: { true })
            return (try runtime.prepareRun(for: request, toolHandler: nil, subscriptionBinding: binding,
                workspaceBinding: nil), workspace)
        }
        let (a, workspaceA) = try prepare("A")
        store.loadModels()
        XCTAssertFalse(store.loadingModels, "Catalog refresh must not race a reserved, undispatched run")
        let firstConsumer = Task { () -> [NativeRuntimeEvent] in
            var events: [NativeRuntimeEvent] = []
            do { for try await event in a.events() { events.append(event) } } catch {}
            return events
        }
        await gate.entered()
        XCTAssertEqual(probe.launchCount, 1)
        var b: NativePreparedRuntimeRun?
        var workspaceB: NativeWorkspaceRunBinding?
        do { (b, workspaceB) = try prepare("B") }
        catch { XCTFail("Normal ChatGPT Store must queue its second grant instead of rejecting busy: \(error)") }
        let secondConsumer = Task { () -> [NativeRuntimeEvent] in
            guard let b else { return [] }; var events: [NativeRuntimeEvent] = []
            do { for try await event in b.events() { events.append(event) } } catch {}
            return events
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(probe.launchCount, 1, "Native cleanup is held after generation has returned")
        if cancelQueued { b?.requestCancellation() }
        XCTAssertTrue(workspaceA.publicationFence.authorize(grantID: workspaceA.configuration.grantId))
        await gate.release()
        let firstEvents = await firstConsumer.value, secondEvents = await secondConsumer.value
        XCTAssertTrue(firstEvents.contains { if case .completed = $0 { return true }; return false })
        XCTAssertTrue(secondEvents.contains { if case .waitingForConnection(.codex) = $0 { return true }; return false })
        XCTAssertEqual(secondEvents.contains { if case .completed = $0 { return true }; return false }, !cancelQueued)
        XCTAssertEqual(probe.launchCount, cancelQueued ? 1 : 2)
        if let workspaceB {
            XCTAssertEqual(workspaceB.publicationFence.authorize(grantID: workspaceB.configuration.grantId), !cancelQueued)
        }
        for _ in 0..<600 {
            let aState = await a.cleanup(.finish), bState = await b?.cleanup(.finish) ?? .settled
            if aState == .settled && bState == .settled { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(a.acknowledgeCleanup()); if let b { XCTAssertTrue(b.acknowledgeCleanup()) }
        XCTAssertTrue(store.isConnected)
        await store.disconnect()
    }


    func testOwnedAccountPassesOriginalDispatchRecordToTextAndWorkspaceChild() async throws {
        for workspaceEnabled in [false, true] {
            let fixture = try NativeChatGPTSessionFixture()
            _ = try await fixture.signIn()
            let request = try NativeRuntimeGenerateRequest(prompt: "fixture",
                provider: .init(kind: .codex, providerId: "codex", modelId: "new-model", baseUrl: ""),
                subscriptionConnectionID: UUID().uuidString)
            let evidence = try XCTUnwrap(NativeSubscriptionDispatchRecord.capture(request))
            let probe = ChatGPTAccountRunProbe()
            let account = makeAccount(session: fixture.session, probe: probe)
            try await account.prepare()
            let connection: any NativeCodexAccountConnecting = account
            let run: NativeCodexPreparedAccountRun
            if workspaceEnabled {
                let workspace = try NativeWorkspaceRunBinding(configuration: .init(grantID: UUID().uuidString.lowercased(),
                    tools: ["readFile"])) { _, _ in .init(success: true, output: "unused") }
                let binding = NativeSubscriptionRunBinding(requestID: request.requestID,
                    subscriptionConnectionID: try XCTUnwrap(request.subscriptionConnectionID), workspace: workspace, isCurrent: { true })
                run = try await connection.preparedWorkspaceEvents(model: "new-model", reasoningEffort: nil,
                    transcript: "fixture", binding: binding, timeout: .seconds(5), admission: .init(), dispatchEvidence: evidence)
            } else {
                run = try await connection.preparedTextEvents(model: "new-model", reasoningEffort: nil,
                    transcript: "fixture", timeout: .seconds(5), admission: .init(), dispatchEvidence: evidence)
            }
            let events = try await collect(run.events)
            let settled = await run.waitForSettlement()
            XCTAssertEqual(events.last, .completed("reply"))
            XCTAssertEqual(settled, .settled)
            XCTAssertEqual(probe.evidenceSnapshots, [evidence.snapshot])
            XCTAssertEqual(probe.launchCount, 1)
            XCTAssertEqual(probe.models, ["new-model"])
            XCTAssertEqual(evidence.snapshot.inputWrite, .notAttempted, "An injected child cannot manufacture actual-write evidence")
            _ = await account.disconnectState()
        }
    }
    func testAppServerCancellationBeforeStartPreventsLaunchAndSettlesOwner() async throws {
        let client = NativeCodexAppServerClient(allowTextOperations: true)
        client.cancelAdmission()
        let missing = try disposablePath("fusion-siwc-nonexistent")
        do {
            try await client.start(executable: missing, arguments: [],
                directory: missing.deletingLastPathComponent(),
                version: NativeCodexProtocol.supportedVersion)
            XCTFail("Cancelled admission launched a child")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .cancelled)
        }
        await client.cancel()
        let cleanup = await client.cleanupState
        XCTAssertEqual(cleanup, .settled)
    }

    func testChildSpawnGateRejectsBeforeDisposableMarkerAndDrainsResources() throws {
        let root = try disposablePath("fusion-siwc-denied-spawn")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let marker = root.appendingPathComponent("fusion-siwc-denied-spawn-" + UUID().uuidString)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        let resources = NativeCodexChildResources(lifetime: nil, closeSpawnDescriptor: { Darwin.close($0) })
        do {
            _ = try NativeCodexChildProcess(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "touch " + marker.path], directory: root,
                resources: resources, admitSpawn: { throw NativeCodexTransportError.cancelled })
            XCTFail("Denied spawn returned a child")
        } catch {
            XCTAssertEqual(error as? NativeCodexTransportError, .cancelled)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertEqual(resources.cleanupState, .settled)
    }

    func testCapturedCatalogModelAndBearerStayOnOneTextRunAndStopDoesNotSignOut() async throws {
        let fixture = try NativeChatGPTSessionFixture(subject: "account-A", accessToken: "dummy-account-A")
        _ = try await fixture.signIn()
        let probe = ChatGPTAccountRunProbe()
        let account = makeAccount(session: fixture.session, probe: probe)
        try await account.prepare()
        let summary = try await account.readAccount()
        XCTAssertNil(summary?.plan)
        let catalog = try await account.models()
        XCTAssertEqual(catalog.map(\.id), ["new-model"])

        let run = try await account.preparedTextEvents(model: catalog[0].id, reasoningEffort: nil,
            transcript: "hello", timeout: .seconds(5), admission: .init())
        let events = try await collect(run.events)
        let settlement = await run.waitForSettlement()
        XCTAssertEqual(events, [.accepted, .delta("reply"), .completed("reply")])
        XCTAssertEqual(settlement, .settled)
        XCTAssertEqual(probe.tokens, ["dummy-account-A"])
        XCTAssertEqual(probe.models, ["new-model"])
        XCTAssertEqual(probe.prompts, ["hello"])
        XCTAssertEqual(probe.launchCount, 1)
        XCTAssertEqual(probe.finishCount, 1)

        let stop = await account.disconnectState()
        let sessionState = await fixture.session.state
        let requests = await fixture.transport.requests
        XCTAssertEqual(stop, .settled)
        XCTAssertEqual(sessionState, .retired)
        XCTAssertEqual(fixture.persistence.writes, 1)
        XCTAssertFalse(requests.contains { $0.url?.path == "/revoke" })
    }

    func testCompletedBrokerTurnRemovesItsRunBeforePublishing() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        _ = try await fixture.signIn()
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-broker-turn-" + UUID().uuidString, isDirectory: true)
        let probe = ChatGPTAccountRunProbe()
        let account = makeAccount(session: fixture.session, probe: probe, makeLease: {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            let run = try NativeSubscriptionRunDirectory(root: root, executable: URL(fileURLWithPath: "/bin/sleep"))
            let descriptor = Darwin.open("/dev/null", O_RDONLY)
            guard descriptor >= 0 else { throw NativeCodexTransportError.launchFailed }
            return NativeCodexStateLease(descriptor, runDirectory: run)
        })
        try await account.prepare()
        let run = try await account.preparedTextEvents(model: "new-model", reasoningEffort: nil,
            transcript: "Fixture only", timeout: .seconds(5), admission: .init())
        var completed = false
        for try await event in run.events {
            if case .completed = event {
                completed = true
                XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
            }
        }
        XCTAssertTrue(completed)
        let settled = await run.waitForSettlement()
        XCTAssertEqual(settled, .settled)
        _ = await account.disconnectState()
    }

    func testCancellationDuringCatalogRefreshPreventsCredentialHandoffAndLaunch() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        _ = try await fixture.signIn()
        let probe = ChatGPTAccountRunProbe()
        let account = makeAccount(session: fixture.session, probe: probe)
        try await account.prepare()
        await fixture.transport.holdNext(path: "/v1/models")
        let admission = NativeCodexPreparedNativeAdmission()
        let run = try await account.preparedTextEvents(model: "new-model", reasoningEffort: nil,
            transcript: "cancel me", timeout: .seconds(5), admission: admission)
        await fixture.transport.waitUntilHeld()
        admission.cancel()
        await fixture.transport.release()
        do { _ = try await collect(run.events); XCTFail("Cancelled run completed") }
        catch { }
        let settlement = await run.waitForSettlement()
        XCTAssertEqual(settlement, .settled)
        XCTAssertEqual(probe.launchCount, 0)
        XCTAssertTrue(probe.tokens.isEmpty)
        XCTAssertEqual(probe.childCount, 0)
    }

    func testUnknownChildCleanupClosesOnlyItsAccountAndRefusesAnotherRun() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        _ = try await fixture.signIn()
        let probe = ChatGPTAccountRunProbe(childSettlement: .ownershipUnknown)
        let account = makeAccount(session: fixture.session, probe: probe)
        try await account.prepare()
        let run = try await account.preparedTextEvents(model: "new-model", reasoningEffort: nil,
            transcript: "hello", timeout: .seconds(5), admission: .init())
        let settlement = await run.waitForSettlement()
        let sessionState = await fixture.session.state
        XCTAssertEqual(settlement, .ownershipUnknown)
        XCTAssertEqual(sessionState, .cleanupIncomplete)
        XCTAssertEqual(probe.launchCount, 1)
        do {
            _ = try await account.preparedTextEvents(model: "new-model", reasoningEffort: nil,
                transcript: "second", timeout: .seconds(5), admission: .init())
            XCTFail("Unknown cleanup admitted another run")
        } catch { }
        XCTAssertEqual(probe.launchCount, 1)
        let stop = await account.disconnectState()
        XCTAssertEqual(stop, .ownershipUnknown)
        XCTAssertNotNil(fixture.persistence.saved)
    }

    func testTwoSessionsCannotBorrowEachOthersCredentialAndMissingModelNeverLaunches() async throws {
        let first = try NativeChatGPTSessionFixture(subject: "account-A", accessToken: "dummy-account-A")
        let second = try NativeChatGPTSessionFixture(subject: "account-B", accessToken: "dummy-account-B")
        let firstIdentity = try await first.signIn()
        let secondIdentity = try await second.signIn()
        XCTAssertNotEqual(firstIdentity.subject, secondIdentity.subject)
        let firstProbe = ChatGPTAccountRunProbe(), secondProbe = ChatGPTAccountRunProbe()
        let firstAccount = makeAccount(session: first.session, probe: firstProbe)
        let secondAccount = makeAccount(session: second.session, probe: secondProbe)
        try await firstAccount.prepare(); try await secondAccount.prepare()

        let missing = try await secondAccount.preparedTextEvents(model: "not-in-catalog", reasoningEffort: nil,
            transcript: "no model", timeout: .seconds(5), admission: .init())
        do { _ = try await collect(missing.events); XCTFail("Missing model completed") }
        catch { }
        let missingSettlement = await missing.waitForSettlement()
        XCTAssertEqual(missingSettlement, .settled)
        XCTAssertEqual(secondProbe.launchCount, 0)

        let firstRun = try await firstAccount.preparedTextEvents(model: "new-model", reasoningEffort: nil,
            transcript: "first", timeout: .seconds(5), admission: .init())
        let secondRun = try await secondAccount.preparedTextEvents(model: "new-model", reasoningEffort: nil,
            transcript: "second", timeout: .seconds(5), admission: .init())
        _ = try await collect(firstRun.events); _ = try await collect(secondRun.events)
        let firstSettlement = await firstRun.waitForSettlement()
        let secondSettlement = await secondRun.waitForSettlement()
        XCTAssertEqual(firstSettlement, .settled)
        XCTAssertEqual(secondSettlement, .settled)
        XCTAssertEqual(firstProbe.tokens, ["dummy-account-A"])
        XCTAssertEqual(secondProbe.tokens, ["dummy-account-B"])
        XCTAssertEqual(firstProbe.models, ["new-model"])
        XCTAssertEqual(secondProbe.models, ["new-model"])
    }

    func testWorkspaceRunForwardsOriginalBindingWithoutAddingAuthority() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        _ = try await fixture.signIn()
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
            .init(success: true, output: "unused")
        }
        let binding = NativeSubscriptionRunBinding(requestID: "fixture-request", subscriptionConnectionID: "fixture-connection",
            workspace: workspace, isCurrent: { true })
        let probe = ChatGPTAccountRunProbe(expectedFence: ObjectIdentifier(workspace.publicationFence))
        let account = makeAccount(session: fixture.session, probe: probe)
        try await account.prepare()
        let run = try await account.preparedWorkspaceEvents(model: "new-model", reasoningEffort: nil,
            transcript: "read", binding: binding, timeout: .seconds(5), admission: .init())
        let events = try await collect(run.events)
        let settlement = await run.waitForSettlement()
        XCTAssertEqual(events.last, .completed("reply"))
        XCTAssertEqual(settlement, .settled)
        XCTAssertEqual(probe.workspaceFencesMatch, [true])
        XCTAssertEqual(probe.workspaceTools, [["readFile"]])
        XCTAssertEqual(probe.tokens, ["synthetic-access"])
    }

    func testRevokedPublicationFenceCannotPublishCompletionEvenWhenBindingClaimsCurrent() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        _ = try await fixture.signIn()
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        let workspace = try NativeWorkspaceRunBinding(configuration: configuration) { _, _ in
            .init(success: true, output: "unused")
        }
        let binding = NativeSubscriptionRunBinding(requestID: "revoked-fence", subscriptionConnectionID: "fixture-connection",
            workspace: workspace, isCurrent: { true })
        let probe = ChatGPTAccountRunProbe(finishHook: { workspace.publicationFence.revoke() })
        let account = makeAccount(session: fixture.session, probe: probe)
        try await account.prepare()
        let run = try await account.preparedWorkspaceEvents(model: "new-model", reasoningEffort: nil,
            transcript: "read", binding: binding, timeout: .seconds(5), admission: .init())
        var events: [NativeCodexTextEvent] = []
        do {
            for try await event in run.events { events.append(event) }
            XCTFail("Revoked fence delivered a completed turn")
        } catch { }
        let settlement = await run.waitForSettlement()
        XCTAssertEqual(settlement, .settled)
        XCTAssertTrue(events.contains(.accepted))
        XCTAssertFalse(events.contains { if case .completed = $0 { return true }; return false })
        XCTAssertFalse(workspace.publicationFence.authorize(grantID: configuration.grantId))
    }

    func testUncertainLeaseClosePreventsCompletionAndCannotCloseDescriptorTwice() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        _ = try await fixture.signIn()
        let closeProbe = ChatGPTAccountCloseProbe()
        let probe = ChatGPTAccountRunProbe()
        let account = makeAccount(session: fixture.session, probe: probe, makeLease: {
            let fd = Darwin.open("/dev/null", O_RDONLY)
            guard fd >= 0 else { throw NativeCodexTransportError.launchFailed }
            return NativeCodexStateLease(fd, close: { descriptor in
                closeProbe.record()
                _ = Darwin.close(descriptor)
                return -1
            })
        })
        try await account.prepare()
        let run = try await account.preparedTextEvents(model: "new-model", reasoningEffort: nil,
            transcript: "hello", timeout: .seconds(5), admission: .init())
        var events: [NativeCodexTextEvent] = []
        do {
            for try await event in run.events { events.append(event) }
            XCTFail("Uncertain lease close delivered a completed turn")
        } catch { }
        let settlement = await run.waitForSettlement()
        let sessionState = await fixture.session.state
        XCTAssertEqual(settlement, .ownershipUnknown)
        XCTAssertEqual(sessionState, .cleanupIncomplete)
        XCTAssertEqual(closeProbe.calls, 1)
        XCTAssertFalse(events.contains { if case .completed = $0 { return true }; return false })
        let firstStop = await account.disconnectState()
        let secondStop = await account.disconnectState()
        XCTAssertEqual(firstStop, .ownershipUnknown)
        XCTAssertEqual(secondStop, .ownershipUnknown)
        XCTAssertEqual(closeProbe.calls, 1)
    }

    private func makeAccount(session: NativeChatGPTAccountSession, probe: ChatGPTAccountRunProbe,
                             makeLease: (@Sendable () throws -> NativeCodexStateLease)? = nil) -> NativeChatGPTCodexAccount {
        NativeChatGPTCodexAccount(session: session, checkOwnership: {}, retireOwner: { do { try await session.retire(); return .settled } catch { return .ownershipUnknown } }, makeLaunch: { _, credential, forbidden in
            let token = try credential.takeAccessTokenForSpawn()
            probe.recordLaunch(token: token, forbidden: forbidden)
            let lease: NativeCodexStateLease
            if let makeLease { lease = try makeLease() }
            else {
                let fd = Darwin.open("/dev/null", O_RDONLY)
                guard fd >= 0 else { throw NativeCodexTransportError.launchFailed }
                lease = NativeCodexStateLease(fd)
            }
            return NativeCodexAccountLaunch(arguments: [], directory: FileManager.default.temporaryDirectory,
                environment: [:], lease: lease)
        }, makeWorkspace: { binding, accepted, delta in
            probe.recordWorkspace(binding)
            return probe.operation(accepted: accepted, delta: delta, binding: binding)
        }, makeText: { accepted, delta in
            probe.operation(accepted: accepted, delta: delta)
        })
    }

    private func collect(_ stream: AsyncThrowingStream<NativeCodexTextEvent, Error>) async throws -> [NativeCodexTextEvent] {
        var values: [NativeCodexTextEvent] = []
        for try await event in stream { values.append(event) }
        return values
    }
}

private final class ChatGPTAccountRunProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let childSettlement: NativeRuntimeCleanupState
    private let expectedFence: ObjectIdentifier?
    private let finishHook: (@Sendable () -> Void)?
    private let finishHold: (@Sendable () async -> Void)?
    private let readProject: Bool
    private var recordedGrants: [String] = []
    private var recordedReads: [String] = []
    var workspaceGrants: [String] { lock.withLock { recordedGrants } }
    var projectReads: [String] { lock.withLock { recordedReads } }
    private var recordedTokens: [String] = []
    private var recordedModels: [String] = []
    private var recordedPrompts: [String] = []
    private var recordedChildren: [ChatGPTAccountFakeChild] = []
    private var recordedFenceMatches: [Bool] = []
    private var recordedTools: [[String]] = []
    private var recordedEvidence: [NativeSubscriptionDispatchSnapshot] = []
    var evidenceSnapshots: [NativeSubscriptionDispatchSnapshot] { lock.withLock { recordedEvidence } }
    private var recordedForbidden: [[URL]] = []
    init(childSettlement: NativeRuntimeCleanupState = .settled, expectedFence: ObjectIdentifier? = nil,
         finishHook: (@Sendable () -> Void)? = nil, finishHold: (@Sendable () async -> Void)? = nil, readProject: Bool = false) {
        self.readProject = readProject; self.childSettlement = childSettlement; self.expectedFence = expectedFence; self.finishHook = finishHook; self.finishHold = finishHold
    }
    var tokens: [String] { lock.withLock { recordedTokens } }
    var models: [String] { lock.withLock { recordedModels } }
    var prompts: [String] { lock.withLock { recordedPrompts } }
    var launchCount: Int { lock.withLock { recordedForbidden.count } }
    var childCount: Int { lock.withLock { recordedChildren.count } }
    var finishCount: Int { lock.withLock { recordedChildren.reduce(0) { $0 + $1.finishCount } } }
    var workspaceFencesMatch: [Bool] { lock.withLock { recordedFenceMatches } }
    var workspaceTools: [[String]] { lock.withLock { recordedTools } }
    func recordLaunch(token: String, forbidden: [URL]) {
        lock.withLock { recordedTokens.append(token); recordedForbidden.append(forbidden) }
    }
    func recordWorkspace(_ binding: NativeSubscriptionRunBinding) {
        lock.withLock {
            recordedFenceMatches.append(expectedFence == ObjectIdentifier(binding.workspace.publicationFence))
            recordedTools.append(binding.workspace.configuration.tools.sorted())
            recordedGrants.append(binding.workspace.configuration.grantId)
        }
    }
    func operation(accepted: @escaping @Sendable () throws -> Void,
                   delta: @escaping @Sendable (String) throws -> Void, binding: NativeSubscriptionRunBinding? = nil) -> NativeCodexAccountWorkspaceOperation {
        let child = ChatGPTAccountFakeChild(settlement: childSettlement, finishHook: finishHook, finishHold: finishHold)
        lock.withLock { recordedChildren.append(child) }
        let run: @Sendable (NativeCodexAccountLaunch, String, String?, String, Duration) async throws -> String = { _, model, effort, prompt, _ in
            guard effort == nil else { throw NativeCodexTransportError.invalidRequest }
            self.lock.withLock { self.recordedModels.append(model); self.recordedPrompts.append(prompt) }
            if self.readProject, let binding {
                let result = await binding.workspace.handler(.init(callID: UUID().uuidString.lowercased(),
                    grantID: binding.workspace.configuration.grantId, toolName: "readFile",
                    arguments: .init(path: "value.txt")), .unmanaged)
                XCTAssertTrue(result.success, result.output)
                self.lock.withLock { self.recordedReads.append(result.output) }
            }
            try accepted(); try delta("reply")
            return "reply"
        }
        return .init(child: child, run: run, runWithDispatchEvidence: { launch, model, effort, prompt, remaining, evidence in
            if let evidence { self.lock.withLock { self.recordedEvidence.append(evidence.snapshot) } }
            return try await run(launch, model, effort, prompt, remaining)
        })
    }
}

private final class ChatGPTAccountFakeChild: NativeCodexAccountWorkspaceOwning, @unchecked Sendable {
    private let lock = NSLock()
    private let settlement: NativeRuntimeCleanupState
    private let finishHook: (@Sendable () -> Void)?
    private let finishHold: (@Sendable () async -> Void)?
    private var finishes = 0
    init(settlement: NativeRuntimeCleanupState, finishHook: (@Sendable () -> Void)?, finishHold: (@Sendable () async -> Void)? = nil) {
        self.settlement = settlement; self.finishHook = finishHook; self.finishHold = finishHold
    }
    var finishCount: Int { lock.withLock { finishes } }
    func cancelAdmission() {}
    func cancelAndDrain() async -> Bool { settlement == .settled }
    func finishAndDrain() async -> Bool { await finishAndDrainState() == .settled }
    var cleanupState: NativeRuntimeCleanupState { get async { settlement } }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState { settlement }
    func finishAndDrainState() async -> NativeRuntimeCleanupState {
        lock.withLock { finishes += 1 }
        finishHook?()
        await finishHold?()
        return settlement
    }
}

private final class ChatGPTAccountCloseProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.withLock { count } }
    func record() { lock.withLock { count += 1 } }
}

private actor ChatGPTQueuedSettlementGate {
    private var reached = false, released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func hold() async {
        reached = true; entryWaiters.forEach { $0.resume() }; entryWaiters.removeAll()
        if !released { await withCheckedContinuation { waiters.append($0) } }
    }
    func entered() async {
        if !reached { await withCheckedContinuation { entryWaiters.append($0) } }
    }
    func release() {
        released = true; waiters.forEach { $0.resume() }; waiters.removeAll()
    }
}

private struct Catalog75GNoRuntime: NativeRuntimeExecutableLocating {
    func locate() throws -> NativeRuntimeExecutableLocation { throw NativeRuntimeError.unsafeCapabilities }
}

private actor ChatGPT75GCatalogGate {
    private var held = false
    private var continuation: CheckedContinuation<Void, Never>?
    func holdNext() { held = true }
    func release() { held = false; continuation?.resume(); continuation = nil }
    func load() async -> [NativeCodexModel] {
        if held { await withCheckedContinuation { continuation = $0 } }
        return [.init(id: "new-model", displayName: "Fixture", model: "new-model")]
    }
}
