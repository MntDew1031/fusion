import AppKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeDeviceLinkWorkspaceTests: XCTestCase {
    func testRouterKeepsExactProjectAcrossSequentialPhoneRunsUntilLinkEnds() async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-phone-router-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let projectURL = root.appendingPathComponent("Synthetic project", isDirectory: true)
        let libraryURL = root.appendingPathComponent("library", isDirectory: true)
        for directory in [projectURL, libraryURL] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        addTeardownBlock { try FileManager.default.trashItem(at: root, resultingItemURL: nil) }

        let owner = LocalProfileID()
        let budget = ProjectResourceBudget()
        let bookmarks = PhoneRouterBookmarks(project: projectURL)
        let storage = ProjectGrantStorage(rootURL: root.appendingPathComponent("grants"), budget: budget)
        let access = ProjectAccessService(storage: storage, bookmarks: bookmarks, budget: budget, profileID: owner)
        _ = try await access.loadProfile()
        let seedWindow = UUID()
        let seedSelection = try await access.prepareSelection(pickerURL: projectURL, windowID: seedWindow,
            requestID: UUID(), persistence: .rememberedWithAgentReading)
        _ = try await access.publishSelection(seedSelection)
        try await access.acknowledgeSelection(seedSelection)
        addTeardownBlock { try await access.closeWindow(seedWindow) }
        let records = try await access.rememberedGrants()
        let record = try XCTUnwrap(records.first)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(projectURL, displayName: record.displayName))
        let services = NativeProjectServices(profileID: owner, budget: budget, access: access,
            readerFactory: { _ in RecoveryReaderStub(label: "phone-router", gates: RecoveryTestGates()) })
        let library = NativeChatLibraryService(ownerID: owner, profile: LinkedPhoneWorkspaceProfile(owner: owner),
            storage: NativeChatFolderThreadStorage(rootURL: libraryURL, owner: owner))
        await library.load()
        XCTAssertEqual(library.state, .ready)
        // A recent project chat triggers the old foreground auto-restore race
        // when a new background workspace binds its library before its project.
        let recent = try await library.createThread(project: reference)
        let runtime = LinkedPhoneWorkspaceRuntime()
        let provider = NativeLocalModelProvider(kind: .ollama, providerId: "ollama", modelId: "synthetic-phone",
                                                baseUrl: "http://127.0.0.1:3410")
        let router = NativeSettingsWorkspaceRouter(activateForNotification: {}, resolvePhoneProjectReference: { grant in
            guard grant == record else { throw NativePhoneRunAdmissionError(.projectUnavailable) }
            return reference
        })
        let host = NativeDeviceLinkHost(storage: PhoneRouterUnusedSecretStorage())
        let quit = NativeQuitCoordinator(present: { _, _ in XCTFail("This fixture never requests application quit") })
        let stop = NativeAgentRunStopCoordinator()
        let notifications = NativeChatNotificationCoordinator(center: NativeInertChatNotificationCenter(),
            isActive: { true }, isEnabled: { _ in false })
        var assemblies: [WorkspaceStore] = []
        var modelAvailable = true
        let makeWorkspace: @MainActor (NativeChatLibraryService, NativeProjectServices) -> WorkspaceStore = { library, services in
            let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatProvider: provider,
                chatConfiguration: {
                    guard modelAvailable else { throw NativeModelConnectionError.notConfigured }
                    return NativeModelConfiguration(provider: provider)
                },
                agentApprovalSettings: NativeAgentApprovalSettings(), chatApprovalPreferences: NativeChatApprovalPreferences(),
                isLinkedPhoneWorkspace: true)
            workspace.nativeCloseIsProtected = { true }
            workspace.nativeCompositionIsClear = { true }
            workspace.configureAgentLeases(projectServices: services)
            // Match the app factory ordering; assigning projects must not race
            // an automatic restore of the most recent foreground conversation.
            workspace.bindChatLibrary(library)
            XCTAssertNil(workspace.focusedChatThreadID)
            workspace.projects = services.makeWindow()
            assemblies.append(workspace)
            return workspace
        }
        addTeardownBlock { @MainActor in
            router.endPhoneChatAccess(.link("synthetic-router-link"))
            for workspace in assemblies { _ = await workspace.finishNativeClose()?.value }
        }
        func request(_ id: String, threadID: UUID?) -> NativePhoneRunRequest {
            .init(id: id, chatID: "synthetic-router-chat", projectID: record.id.rawValue.uuidString.lowercased(),
                  mode: .askForApproval, prompt: id, threadID: threadID, linkID: "synthetic-router-link")
        }
        func start(_ request: NativePhoneRunRequest) async throws -> NativePhoneRunHandle {
            try await router.startPhoneRun(request, profileID: owner, projectServices: services, library: library,
                host: host, quit: quit, agentStop: stop, notifications: notifications,
                makeWorkspace: makeWorkspace, isCurrent: { true })
        }

        let first = try await start(request("first synthetic request", threadID: nil))
        XCTAssertNotEqual(first.threadID, recent.id)
        let workspace = try XCTUnwrap(assemblies.first)
        let projects = try XCTUnwrap(workspace.projects)
        let selection = try XCTUnwrap(projects.selection)
        XCTAssertEqual(selection.grantID, record.id)
        try await access.closeWindow(seedWindow)
        try first.begin()
        await runtime.releaseReply()
        let firstEvents = try await collect(first.events)
        XCTAssertEqual(firstEvents.compactMap { event -> NativeDeviceLinkBody.FinishReason? in
            if case .finished(let reason) = event { return reason }; return nil
        }, [.complete])
        XCTAssertFalse(workspace.isClosed)
        XCTAssertEqual(projects.selection, selection)
        XCTAssertEqual(bookmarks.counts().stops, 0)

        let second = try await start(request("second synthetic request", threadID: first.threadID))
        XCTAssertEqual(second.threadID, first.threadID)
        XCTAssertEqual(assemblies.count, 1, "A phone chat owns one workspace across completed runs")
        XCTAssertTrue(assemblies.first === workspace)
        XCTAssertTrue(workspace.projects === projects)
        XCTAssertEqual(projects.selection, selection)
        try second.begin()
        let secondEvents = try await collect(second.events)
        XCTAssertEqual(secondEvents.compactMap { event -> NativeDeviceLinkBody.FinishReason? in
            if case .finished(let reason) = event { return reason }; return nil
        }, [.complete])
        let requests = await runtime.requests
        XCTAssertEqual(requests.map(\.prompt), ["first synthetic request", "second synthetic request"])
        XCTAssertTrue(requests.allSatisfy { $0.workspace?.projectName == reference.displayName })
        XCTAssertEqual(projects.selection, selection)
        XCTAssertEqual(bookmarks.counts().starts, 1)
        XCTAssertEqual(bookmarks.counts().stops, 0)

        modelAvailable = false
        do {
            _ = try await start(request("no model available", threadID: first.threadID))
            XCTFail("Expected admission to fail before a run started")
        } catch let failure as NativePhoneRunAdmissionError {
            XCTAssertEqual(failure.reason, .modelUnavailable)
        }
        let requestsAfterRejection = await runtime.requests
        XCTAssertEqual(requestsAfterRejection.count, 2)

        router.endPhoneChatAccess(.link("synthetic-router-link"))
        XCTAssertTrue(workspace.isClosed)
        let drained = await workspace.finishClosedWindowCleanup()
        XCTAssertTrue(drained)
        XCTAssertNil(projects.selection)
        XCTAssertEqual(bookmarks.counts().stops, 1)
        let remaining = try await access.rememberedGrants()
        XCTAssertEqual(remaining, [record], "Ending a link releases live access without forgetting user consent")
    }

    func testUpdateProceedsWithRetainedFinishedApproveForMeLinkedPhoneChat() async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-78q-update-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let projectURL = root.appendingPathComponent("test", isDirectory: true)
        let libraryURL = root.appendingPathComponent("library", isDirectory: true)
        for directory in [projectURL, libraryURL] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        addTeardownBlock { try FileManager.default.trashItem(at: root, resultingItemURL: nil) }

        let owner = LocalProfileID()
        let budget = ProjectResourceBudget()
        let bookmarks = PhoneRouterBookmarks(project: projectURL)
        let storage = ProjectGrantStorage(rootURL: root.appendingPathComponent("grants"), budget: budget)
        let access = ProjectAccessService(storage: storage, bookmarks: bookmarks, budget: budget, profileID: owner)
        _ = try await access.loadProfile()
        let services = NativeProjectServices(profileID: owner, budget: budget, access: access,
            readerFactory: { _ in RecoveryReaderStub(label: "78q-update", gates: RecoveryTestGates()) })
        let library = NativeChatLibraryService(ownerID: owner, profile: LinkedPhoneWorkspaceProfile(owner: owner),
            storage: NativeChatFolderThreadStorage(rootURL: libraryURL, owner: owner))
        await library.load()
        XCTAssertEqual(library.state, .ready)

        // Mirror the visible foreground window: project "test", Approve for me, Code tab open and empty.
        let approvals = NativeAgentApprovalSettings()
        approvals.setMode(.approveForMe)
        let foreground = WorkspaceStore(agentApprovalSettings: approvals,
                                        chatApprovalPreferences: NativeChatApprovalPreferences())
        foreground.nativeCloseIsProtected = { true }
        foreground.nativeCompositionIsClear = { true }
        foreground.configureAgentLeases(projectServices: services)
        foreground.bindChatLibrary(library)
        let fgProjects = services.makeWindow()
        foreground.projects = fgProjects
        let openReq = try XCTUnwrap(fgProjects.chooseFolder())
        fgProjects.pickerCompleted(.success([projectURL]), request: openReq)
        fgProjects.rememberAccess = true
        fgProjects.confirmConsent()
        await fgProjects.waitForOpening()
        let fgSelection = try XCTUnwrap(fgProjects.selection, fgProjects.errorMessage ?? "Foreground project did not open")
        XCTAssertTrue(fgSelection.persistence.isRemembered)
        let grants = try await access.rememberedGrants()
        let record = try XCTUnwrap(grants.first)
        let reference = try XCTUnwrap(foreground.selectedChatProject)
        foreground.select(.code)

        let runtime = LinkedPhoneWorkspaceRuntime()
        let provider = NativeLocalModelProvider(kind: .ollama, providerId: "ollama", modelId: "synthetic-phone",
                                                baseUrl: "http://127.0.0.1:3410")
        let router = NativeSettingsWorkspaceRouter(activateForNotification: {}, resolvePhoneProjectReference: { grant in
            guard grant == record else { throw NativePhoneRunAdmissionError(.projectUnavailable) }
            return reference
        })
        let host = NativeDeviceLinkHost(storage: PhoneRouterUnusedSecretStorage())
        let quit = NativeQuitCoordinator(present: { _, _ in XCTFail("No unsaved changes expected") })
        let stop = NativeAgentRunStopCoordinator()
        let notifications = NativeChatNotificationCoordinator(center: NativeInertChatNotificationCenter(),
            isActive: { true }, isEnabled: { _ in false })
        quit.register(id: fgProjects.windowID, owner: foreground,
            refusalReason: { [weak foreground] in foreground?.nativeQuitRefusalReason },
            prepareForUpdate: { [weak foreground] in foreground?.prepareForNativeUpdate() },
            prepare: { [weak foreground] in foreground?.prepareForNativeQuit() })

        // Mirror FusionMacApp.makeLinkedPhoneWorkspace: headless phone workspace without manual nativeCloseIsProtected.
        var phoneWorkspaces: [WorkspaceStore] = []
        let makeWorkspace: @MainActor (NativeChatLibraryService, NativeProjectServices) -> WorkspaceStore = { library, services in
            let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatProvider: provider,
                agentApprovalSettings: approvals, chatApprovalPreferences: NativeChatApprovalPreferences(),
                isLinkedPhoneWorkspace: true)
            workspace.configureAgentLeases(projectServices: services)
            workspace.bindChatLibrary(library)
            workspace.projects = services.makeWindow()
            phoneWorkspaces.append(workspace)
            return workspace
        }
        addTeardownBlock { @MainActor in
            router.endPhoneChatAccess(.all)
            _ = await foreground.finishNativeClose()?.value
            for workspace in phoneWorkspaces { _ = await workspace.finishNativeClose()?.value }
        }

        let request = NativePhoneRunRequest(
            id: "78q-run", chatID: "78q-chat",
            projectID: record.id.rawValue.uuidString.lowercased(),
            mode: .approveForMe, prompt: "what files are in this project?",
            threadID: nil, linkID: "lost-phone-link"
        )
        let handle = try await router.startPhoneRun(request, profileID: owner, projectServices: services, library: library,
            host: host, quit: quit, agentStop: stop, notifications: notifications,
            makeWorkspace: makeWorkspace, isCurrent: { true })
        try handle.begin()
        await runtime.releaseReply()
        let events = try await collect(handle.events)
        XCTAssertEqual(events.compactMap { event -> NativeDeviceLinkBody.FinishReason? in
            if case .finished(let reason) = event { return reason }; return nil
        }, [.complete])
        // Allow the run observer's defer block to invoke onFinish() and releaseLinkedPhoneRunAccess().
        await Task.yield()

        // The link was lost on the phone without unlinking on Mac, so the phone workspace stays retained.
        let phoneWorkspace = try XCTUnwrap(phoneWorkspaces.first)
        XCTAssertFalse(phoneWorkspace.isClosed)
        XCTAssertTrue(phoneWorkspace.nativeCloseIsProtected())

        let accepted = expectation(description: "update termination accepted")
        var didAccept = false
        let decision = quit.requestTermination(forUpdate: true, prepareToAccept: { true }, reply: { value in
            didAccept = value
            accepted.fulfill()
        })
        XCTAssertEqual(decision, .terminateLater, "Unexpected refusal: \(quit.errorMessage ?? "nil")")
        await fulfillment(of: [accepted], timeout: 5)
        XCTAssertTrue(didAccept, "Update termination failed: \(quit.errorMessage ?? "nil")")
        XCTAssertNil(quit.errorMessage)

        // Real windowed workspaces remain closed-protected until attached to a window.
        let unattached = WorkspaceStore()
        XCTAssertNil(unattached.prepareForNativeUpdate())
    }

    func testLinkedPhonesOpenFolderRemembersProjectAndRefreshesAvailableList() async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-linked-phones-open-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let projectURL = root.appendingPathComponent("Synthetic project", isDirectory: true)
        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.trashItem(at: root, resultingItemURL: nil) }

        let owner = LocalProfileID()
        let budget = ProjectResourceBudget()
        let bookmarks = PhoneRouterBookmarks(project: projectURL)
        let storage = ProjectGrantStorage(rootURL: root.appendingPathComponent("grants"), budget: budget)
        let access = ProjectAccessService(storage: storage, bookmarks: bookmarks, budget: budget, profileID: owner)
        _ = try await access.loadProfile()
        let services = NativeProjectServices(profileID: owner, budget: budget, access: access,
            readerFactory: { _ in RecoveryReaderStub(label: "linked-phones-open", gates: RecoveryTestGates()) })

        let router = NativeSettingsWorkspaceRouter()
        XCTAssertFalse(router.canManageFolderAccess)
        XCTAssertFalse(router.openProject())

        let workspace = WorkspaceStore(agentApprovalSettings: NativeAgentApprovalSettings(),
                                       chatApprovalPreferences: NativeChatApprovalPreferences())
        let projects = services.makeWindow()
        workspace.projects = projects
        addTeardownBlock { @MainActor in
            router.unregister(workspace: workspace)
            _ = await workspace.finishNativeClose()?.value
        }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.orderOut(nil); window.close() }
        router.register(window: window, workspace: workspace)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)

        let host = NativeDeviceLinkHost(storage: PhoneRouterUnusedSecretStorage())
        let connection = NativeConnectionStore(
            client: LinkedPhonesInertAuthClient(),
            vault: LinkedPhonesInertVault(),
            metadata: LinkedPhonesInertMetadata(),
            browser: LinkedPhonesInertBrowser()
        )
        host.bind(connection: connection, profileID: owner, projects: {
            try await NativeSettingsWorkspaceRouter.phoneProjects(profileID: owner, projectServices: services)
        }, start: { _, _ in throw NativePhoneRunAdmissionError(.deviceOff) })
        await host.refreshProjects()
        XCTAssertTrue(host.availableProjects.isEmpty)
        XCTAssertTrue(router.canManageFolderAccess)

        // Run the exact action wired to the Linked phones empty-state "Open a Project" button.
        let view = NativeLinkedPhonesSettingsView(
            host: host,
            canOpenFolder: router.canManageFolderAccess,
            onOpenFolder: { _ = router.openProject() }
        )
        XCTAssertTrue(view.canOpenFolder)
        view.onOpenFolder?()
        XCTAssertTrue(projects.isChoosingFolder)
        XCTAssertTrue(projects.rememberAccess, "Linked phones Open a Project flow must default Remember this project on")

        let request = try XCTUnwrap(projects.requestID)
        projects.pickerCompleted(.success([projectURL]), request: request)
        XCTAssertTrue(projects.isShowingConsent)
        XCTAssertTrue(projects.rememberAccess)

        projects.confirmConsent()
        await projects.waitForOpening()
        XCTAssertEqual(projects.remembered.count, 1)

        await host.refreshProjects()
        XCTAssertEqual(host.availableProjects.map(\.name), ["Synthetic project"])
        XCTAssertEqual(host.availableProjects.first?.isAllowed, false)
    }

    func testPhonePromptUsesExactProjectWithoutReadingTheFocusedDraft() async throws {
        // The chat and project writers require owner-verified temporary storage.
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-device-link-workspace-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let projectURL = root.appendingPathComponent("Synthetic project", isDirectory: true)
        let libraryURL = root.appendingPathComponent("Chat library", isDirectory: true)
        addTeardownBlock { try FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        for directory in [projectURL, libraryURL] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }

        let metadata = SelectedProjectMetadataAccess(gates: RecoveryTestGates())
        let owner = try await metadata.loadProfile()
        let profile = LinkedPhoneWorkspaceProfile(owner: owner)
        let storage = NativeChatFolderThreadStorage(rootURL: libraryURL, owner: owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        XCTAssertEqual(library.state, .ready)

        let runtime = LinkedPhoneWorkspaceRuntime()
        let provider = NativeLocalModelProvider(kind: .ollama, providerId: "ollama", modelId: "synthetic-phone",
                                                baseUrl: "http://127.0.0.1:3410")
        let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatProvider: provider,
            agentApprovalSettings: NativeAgentApprovalSettings(), chatApprovalPreferences: NativeChatApprovalPreferences(),
            isLinkedPhoneWorkspace: true)
        addTeardownBlock { @MainActor in _ = await workspace.finishNativeClose()?.value }
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)

        let projects = ProjectWindowStore(access: metadata,
            reader: RecoveryReaderStub(label: "linked-phone-workspace", gates: RecoveryTestGates()),
            budget: ProjectResourceBudget())
        workspace.projects = projects
        projects.pickerCompleted(.success([projectURL]), request: try XCTUnwrap(projects.chooseFolder()))
        projects.rememberAccess = true
        projects.confirmConsent()
        await projects.waitForOpening()

        let selection = try XCTUnwrap(projects.selection, projects.errorMessage ?? "The fixture project did not open.")
        let reference = try XCTUnwrap(workspace.selectedChatProject)
        XCTAssertEqual(selection.profileID, owner)
        XCTAssertTrue(selection.persistence.isRemembered)
        XCTAssertTrue(selection.allowsAgentReading)
        let exactGrant = selection.grantID.rawValue.uuidString.lowercased()
        let prompt = "Summarize this synthetic project."
        func request(projectID: String) -> NativePhoneRunRequest {
            .init(id: UUID().uuidString.lowercased(), chatID: "synthetic-phone-chat",
                  projectID: projectID, mode: .fullAccessV2, prompt: prompt, threadID: nil)
        }

        do {
            _ = try await workspace.startLinkedPhoneRun(request(projectID: UUID().uuidString.lowercased()),
                isCurrent: { true }, decideLocally: { _, _, _ in false })
            XCTFail("An unrelated project identifier must be refused")
        } catch let failure as NativePhoneRunAdmissionError {
            XCTAssertEqual(failure.reason, .projectUnavailable)
        }

        let foreground = WorkspaceStore()
        foreground.nativeCompositionIsClear = { true }
        foreground.nativeCloseIsProtected = { true }
        foreground.bindChatLibrary(library)
        defer { _ = foreground.finishNativeClose() }
        let localThread = try await library.createThread()
        foreground.selectChat(threadID: localThread.id)
        let focusedPane = foreground.layout.focusedPaneID
        let foregroundChat = try XCTUnwrap(foreground.chatStore(for: focusedPane))
        let localDraft = "Synthetic draft already open on the Mac."
        foregroundChat.draft = localDraft
        XCTAssertEqual(foregroundChat.draft, localDraft)

        let handle = try await workspace.startLinkedPhoneRun(request(projectID: exactGrant),
            isCurrent: { true }, decideLocally: { _, _, _ in false })
        defer { handle.stop() }
        XCTAssertEqual(workspace.focusedChatThreadID, handle.threadID)
        XCTAssertEqual(library.thread(id: handle.threadID)?.project, reference)
        XCTAssertEqual(workspace.chatApprovalMode(for: workspace.layout.focusedPaneID), .askForApproval)
        let preparedRequests = await runtime.requests
        XCTAssertTrue(preparedRequests.isEmpty, "Preparing a phone chat must wait for the host to save its mapping")

        try handle.begin()
        XCTAssertEqual(workspace.agentAccess(for: workspace.layout.focusedPaneID).approvalMode, .fullAccess)
        XCTAssertEqual(foreground.layout.focusedPaneID, focusedPane)
        XCTAssertEqual(foregroundChat.selectedThreadID, localThread.id)
        XCTAssertEqual(foregroundChat.draft, localDraft)
        let sameChat = NativePhoneRunRequest(id: "same-chat-run", chatID: "synthetic-phone-chat",
            projectID: exactGrant, mode: .askForApproval, prompt: "Another synthetic request.", threadID: handle.threadID)
        do {
            _ = try await workspace.startLinkedPhoneRun(sameChat, isCurrent: { true }, decideLocally: { _, _, _ in false })
            XCTFail("Only this active conversation should refuse an overlapping run")
        } catch let failure as NativePhoneRunAdmissionError {
            XCTAssertEqual(failure.reason, .runBusy)
        }
        await runtime.releaseReply()
        let events = try await collect(handle.events)
        var reply = ""
        var finishes: [NativeDeviceLinkBody.FinishReason] = []
        for event in events {
            switch event {
            case .reply(let text): reply += text
            case .finished(let reason): finishes.append(reason)
            case .approval, .approvalEnded: XCTFail("The fixture requested no tool approval")
            }
        }
        XCTAssertEqual(reply, LinkedPhoneWorkspaceRuntime.answer)
        XCTAssertEqual(finishes, [.complete])

        let requests = await runtime.requests
        XCTAssertEqual(requests.map(\.prompt), [prompt])
        XCTAssertEqual(requests.first?.workspace?.projectName, reference.displayName)
        XCTAssertEqual(requests.first?.workspace?.allowsOutsidePaths, true)
        XCTAssertEqual(Set(library.threads.map(\.id)), [localThread.id, handle.threadID])
        XCTAssertEqual(foregroundChat.draft, localDraft)
        XCTAssertEqual(workspace.chatStore(for: workspace.layout.focusedPaneID)?.draft, "")
        XCTAssertEqual(library.thread(id: handle.threadID)?.executions.last?.status, .complete)
        XCTAssertEqual(workspace.chatApprovalMode(for: workspace.layout.focusedPaneID), .askForApproval)
        let saved = try await storage.syncSnapshot(threadID: handle.threadID)
        XCTAssertEqual(saved.messages.map(\.text), [prompt, LinkedPhoneWorkspaceRuntime.answer])
    }

    private func collect(_ stream: AsyncStream<NativePhoneRunEvent>) async throws -> [NativePhoneRunEvent] {
        try await withThrowingTaskGroup(of: [NativePhoneRunEvent].self) { group in
            group.addTask {
                var events: [NativePhoneRunEvent] = []
                for await event in stream { events.append(event) }
                return events
            }
            group.addTask {
                try await Task.sleep(for: .seconds(8))
                throw NativeRuntimeError.timedOut
            }
            defer { group.cancelAll() }
            guard let events = try await group.next() else { throw NativeRuntimeError.cancelled }
            return events
        }
    }
}

private actor LinkedPhoneWorkspaceProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var nextSequence: UInt64 = 0

    init(owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }

    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        nextSequence += 1
        return try NativeChatMutationID(sequence: nextSequence)
    }
}

/// Simulates only OS bookmark transport. The real access actor still owns the
/// exact remembered grant, directory descriptor, window references and cleanup.
private final class PhoneRouterBookmarks: SecurityScopedBookmarking, @unchecked Sendable {
    private let project: URL
    private let lock = NSLock()
    private var starts = 0
    private var stops = 0
    private let bookmark = Data("synthetic-phone-router-bookmark".utf8)

    init(project: URL) { self.project = project }
    func counts() -> (starts: Int, stops: Int) {
        lock.lock(); defer { lock.unlock() }
        return (starts, stops)
    }
    func start(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard url == project else { return false }
        starts += 1
        return true
    }
    func stop(_ url: URL) {
        lock.lock(); defer { lock.unlock() }
        if url == project { stops += 1 }
    }
    func createReadOnly(_ url: URL) throws -> Data {
        guard url == project else { throw ProjectError.permissionLost }
        return bookmark
    }
    func createReadWrite(_ url: URL) throws -> Data { try createReadOnly(url) }
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
        guard data == bookmark else { throw ProjectError.rootContinuityUnproven }
        return .init(url: project, isStale: false)
    }
}

private struct PhoneRouterUnusedSecretStorage: NativeDeviceLinkSecretStorage {
    func load() throws -> Data? { nil }
    func save(_ data: Data) throws { throw NativeDeviceLinkStorageError.unavailable }
    func delete() throws { }
}

private actor LinkedPhoneWorkspaceRuntime: LegacyPreparedTestRuntime {
    static let answer = "The synthetic project is ready."
    private(set) var requests: [NativeRuntimeGenerateRequest] = []
    private var pending: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?
    private var replyReleased = false

    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
    }

    nonisolated func events(for request: NativeRuntimeGenerateRequest,
                            toolHandler: NativeWorkspaceToolHandler?,
                            subscriptionBinding: NativeSubscriptionRunBinding?,
                            workspaceBinding: NativeWorkspaceRunBinding?) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        guard let workspaceBinding, request.workspace == workspaceBinding.configuration,
              subscriptionBinding == nil, request.provider.modelId == "synthetic-phone" else {
            return events(for: request)
        }
        return AsyncThrowingStream { continuation in
            Task { await respond(to: request, continuation: continuation) }
        }
    }

    private func respond(to request: NativeRuntimeGenerateRequest,
                         continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        requests.append(request)
        continuation.yield(.accepted)
        pending = continuation
        publishReplyIfReady()
    }

    func releaseReply() {
        replyReleased = true
        publishReplyIfReady()
    }

    private func publishReplyIfReady() {
        guard replyReleased, let continuation = pending else { return }
        pending = nil
        continuation.yield(.delta(Self.answer))
        continuation.yield(.completed(text: Self.answer, finishReason: "stop", usage: nil))
        continuation.finish()
    }

    func cancel(requestID: String) {
        pending?.finish(throwing: NativeRuntimeError.cancelled)
        pending = nil
    }
}

private struct LinkedPhonesInertAuthClient: NativeAuthClient {
    func start(_ attempt: NativeAuthAttempt) async throws -> NativeAuthStart { throw NativeIdentityError.transportUnavailable }
    func exchange(start: NativeAuthStart, code: String, attempt: NativeAuthAttempt) async throws -> NativeSessionGrant { throw NativeIdentityError.transportUnavailable }
    func session(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws -> NativeSession { throw NativeIdentityError.transportUnavailable }
    func cancel(start: NativeAuthStart, attempt: NativeAuthAttempt) async throws {}
    func revoke(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws {}
    func capabilities(issuer: NativeIssuer) async throws -> NativeCapabilityDescriptor { throw NativeIdentityError.transportUnavailable }
}

private struct LinkedPhonesInertVault: NativeCredentialVault {
    func save(_ token: NativeAccessToken, for key: NativeCredentialKey) async throws {}
    func load(for key: NativeCredentialKey) async throws -> NativeAccessToken? { nil }
    func remove(for key: NativeCredentialKey) async throws {}
}

private struct LinkedPhonesInertMetadata: NativeAccountMetadataStorage {
    func load() async throws -> [NativeStoredAccount] { [] }
    func upsert(_ account: NativeStoredAccount) async throws {}
    func replace(_ account: NativeStoredAccount, expecting prior: NativeStoredAccount?) async throws -> Bool { true }
    func remove(key: NativeAccountKey, matchingSessionId: UUID) async throws {}
    func restore(_ prior: NativeStoredAccount?, replacing: NativeStoredAccount) async throws {}
}

@MainActor
private final class LinkedPhonesInertBrowser: NativeBrowserAuthenticating {
    func authenticate(at url: URL, callbackScheme: String) async throws -> URL { throw NativeIdentityError.invalidCallback }
    func cancel() {}
}
