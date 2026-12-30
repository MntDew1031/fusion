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
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let projectURL = root.appendingPathComponent("Synthetic project", isDirectory: true)
        let libraryURL = root.appendingPathComponent("library", isDirectory: true)
        for directory in [projectURL, libraryURL] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }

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
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let projectURL = root.appendingPathComponent("test", isDirectory: true)
        let libraryURL = root.appendingPathComponent("library", isDirectory: true)
        for directory in [projectURL, libraryURL] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }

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
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let projectURL = root.appendingPathComponent("Synthetic project", isDirectory: true)
        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])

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
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let projectURL = root.appendingPathComponent("Synthetic project", isDirectory: true)
        let libraryURL = root.appendingPathComponent("Chat library", isDirectory: true)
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

    // MARK: - A chat from the library list

    func testRouterContinuesOnlyAListedChatOfTheNamedProject() async throws {
        let f = try await makeNamedChats()
        let made = try await f.makeListedChat(project: f.reference)
        let elsewhere = try await f.makeListedChat(project: XCTUnwrap(NativeChatProjectReference.forFolder(
            URL(fileURLWithPath: "/synthetic/other", isDirectory: true), displayName: "Other")))
        let projectless = try await f.makeListedChat(project: nil)
        let archived = try await f.makeListedChat(project: f.reference)
        try await f.library.setListFlag(threadID: archived.id, revision: XCTUnwrap(f.library.thread(id: archived.id)?.revision),
                                        flag: .archived, value: true)
        let count = f.library.threads.count

        for (name, thread) in [("unknown", UUID()), ("other project", elsewhere.id), ("no project", projectless.id),
                               ("archived", archived.id)] {
            await f.expect(.chatUnavailable, name) { _ = try await f.start(thread) }
        }
        // The project comes first, also when the chat is unknown.
        for thread in [made.id, UUID()] {
            await f.expect(.projectUnavailable, "unknown project") { _ = try await f.start(thread, project: UUID()) }
        }
        XCTAssertEqual(f.library.threads.count, count, "No replacement chat is made")
        XCTAssertTrue(f.workspaces.list.isEmpty)

        let first = try await f.start(made.id)
        XCTAssertEqual(first.threadID, made.id)
        await f.expect(.runBusy, "while a run is prepared") { _ = try await f.start(made.id, link: "second-link") }
        try first.begin()
        await f.runtime.releaseReply()
        _ = try await collect(first.events)
        // Another linked device goes on in the same chat.
        let second = try await f.start(made.id, link: "second-link")
        XCTAssertEqual(second.threadID, made.id)
        XCTAssertEqual(f.workspaces.list.count, 1)
        try second.begin()
        _ = try await collect(second.events)
        f.router.endPhoneChatAccess(.link("first-link"))
        XCTAssertFalse(try XCTUnwrap(f.workspaces.list.first).isClosed, "The second device used the chat last")
        f.router.endPhoneChatAccess(.link("second-link"))
        XCTAssertTrue(try XCTUnwrap(f.workspaces.list.first).isClosed)
    }

    func testProjectlessPhoneReplyUsesOriginalThreadWithoutProjectAccess() async throws {
        let model = try await makeNamedChatModels([.init(id: "synthetic-phone", displayName: "Synthetic phone")])
        let f = try await makeNamedChats(models: model, allowsProjectless: true)
        let original = try await f.makeListedChat(project: nil)
        let unrelated = try await f.makeListedChat(project: f.reference)
        try model.models.initializeLibrary(f.library)
        let key = NativeChatModelSelectionKey(ownerID: f.owner, threadID: original.id)
        try model.models.selectProvider(.llamacpp, for: key)
        try model.models.selectModel("synthetic-phone", local: model.local, chat: key)
        let initial = f.library.threads.map(\.id).sorted { $0.uuidString < $1.uuidString }

        for id in ["first", "second"] {
            let handle = try await f.startProjectless(original.id, link: id)
            XCTAssertEqual(handle.threadID, original.id)
            XCTAssertNil(f.workspaces.list.last?.projects?.selection)
            try handle.begin()
            await f.runtime.releaseReply()
            let result = try await collect(handle.events)
            XCTAssertTrue(result.contains { if case .finished(.complete) = $0 { true } else { false } })
            XCTAssertFalse(result.contains { if case .approval = $0 { true } else { false } })
        }
        XCTAssertEqual(f.library.threads.map(\.id).sorted { $0.uuidString < $1.uuidString }, initial)
        let saved = try XCTUnwrap(f.library.thread(id: original.id))
        XCTAssertEqual(saved.messages.map(\.role), [.user, .assistant, .user, .assistant])
        XCTAssertTrue(f.library.thread(id: unrelated.id)?.messages.isEmpty == true)
        XCTAssertEqual(f.workspaces.list.count, 2)
        XCTAssertTrue(f.workspaces.list.allSatisfy(\.isClosed))
        let requests = await f.runtime.requests
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            XCTAssertNil(request.workspace)
            XCTAssertNil(request.fileAssistance)
            XCTAssertNil(request.memory)
            XCTAssertNil(request.browserBinding)
            XCTAssertNil(request.extensionBinding)
            XCTAssertTrue(request.attachments.isEmpty)
        }
        XCTAssertEqual(f.resolved.count, 0)
    }

    func testLinkedPhoneNeverReceivesSplitOrCompletedInternalHandoff() async throws {
        let model = try await makeNamedChatModels([.init(id: "synthetic-phone", displayName: "Synthetic phone")])
        let f = try await makeNamedChats(models: model, allowsProjectless: true)
        let thread = try await f.makeListedChat(project: nil)
        try model.models.initializeLibrary(f.library)
        let key = NativeChatModelSelectionKey(ownerID: f.owner, threadID: thread.id)
        try model.models.selectProvider(.llamacpp, for: key)
        try model.models.selectModel("synthetic-phone", local: model.local, chat: key)
        let handle = try await f.startProjectless(thread.id)
        try handle.begin()
        var received: [String] = []
        var finish: NativeDeviceLinkBody.FinishReason?
        let receive = Task { @MainActor in
            for await event in handle.events {
                if case .reply(let part) = event { received.append(part) }
                if case .finished(let reason) = event { finish = reason }
            }
        }
        defer { receive.cancel() }
        let prefix = "Visible reply.\n"
        let block = "<fusion-task-handoff>\nSynthetic internal detail\n</fusion-task-handoff>\n"
        let firstPart = prefix + block.prefix(12)
        try await f.runtime.injectReply(.delta(firstPart))
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while received.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(received.joined(), "Visible reply.", "A marker and its separator must stay private")
        try await f.runtime.injectReply(.delta(String(block.dropFirst(12))))
        let restoredText = "Back to the answer."
        try await f.runtime.injectReply(.completed(text: prefix + block + restoredText, finishReason: "stop", usage: nil))
        let finishDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while finish == nil && ContinuousClock.now < finishDeadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(finish, .complete)
        XCTAssertEqual(received.joined(), prefix + restoredText)
    }

    func testProjectlessPhoneReplyRefusesStaleBusyAndProjectThreads() async throws {
        let model = try await makeNamedChatModels([.init(id: "synthetic-phone", displayName: "Synthetic phone")])
        let f = try await makeNamedChats(models: model, allowsProjectless: true)
        let valid = try await f.makeListedChat(project: nil)
        let moved = try await f.makeListedChat(project: f.reference)
        try model.models.initializeLibrary(f.library)
        let key = NativeChatModelSelectionKey(ownerID: f.owner, threadID: valid.id)
        try model.models.selectProvider(.llamacpp, for: key)
        try model.models.selectModel("synthetic-phone", local: model.local, chat: key)
        let archived = try await f.makeListedChat(project: nil)
        try await f.library.setListFlag(threadID: archived.id, revision: archived.revision, flag: .archived, value: true)
        for id in [moved.id, archived.id, UUID()] {
            await f.expect(.chatUnavailable, "not an available projectless thread") { _ = try await f.startProjectless(id) }
        }
        await f.expect(.approvalModeForbidden, "tools-free mode required") {
            _ = try await f.startProjectless(valid.id, mode: .fullAccessV2)
        }
        let held = try await f.startProjectless(valid.id)
        await f.expect(.runBusy, "already reserved") { _ = try await f.startProjectless(valid.id, link: "other-link") }
        try await f.library.setListFlag(threadID: valid.id, revision: valid.revision, flag: .archived, value: true)
        XCTAssertThrowsError(try held.begin())
        XCTAssertTrue(f.workspaces.list.allSatisfy(\.isClosed))
        let requests = await f.runtime.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testLibrarySourcesResolveOnlySharedFolders() async throws {
        let f = try await makeNamedChats()
        let made = try await f.makeListedChat(project: f.reference)
        let empty = try await f.library.createThread(project: f.reference)
        let shared = await f.router.linkedLibrarySources(profileID: f.owner, projectServices: f.services, library: f.library,
                                                         sharedProjectIDs: [f.projectID])
        let sources = try XCTUnwrap(shared)
        XCTAssertEqual(sources.projects.map(\.reference.key), [f.reference.key])
        XCTAssertNotNil(sources.projects.first?.lastUsedAtMilliseconds)
        let head = try XCTUnwrap(sources.chatHeads.first { $0.id == made.id })
        XCTAssertEqual(head.madeElsewhere, false)
        XCTAssertEqual(sources.projects.first?.lastUsedAtMilliseconds, head.updatedAtMilliseconds)
        XCTAssertFalse(sources.chatHeads.contains { $0.id == empty.id })
        XCTAssertTrue(sources.activityByThreadID.isEmpty)
        f.resolved.count = 0
        let none = await f.router.linkedLibrarySources(profileID: f.owner, projectServices: f.services, library: f.library,
                                                       sharedProjectIDs: [])
        XCTAssertEqual(none?.projects.count, 0)
        XCTAssertEqual(f.resolved.count, 0, "A folder that is not shared is not looked up")
    }

    func testANamedChatKeepsItsSavedModelOrIsRefused() async throws {
        let fixture = try await makeNamedChatModels([.init(id: "fixture-a", displayName: "Fixture A"),
                                                     .init(id: "fixture-b", displayName: "Fixture B")])
        let models = fixture.models
        let f = try await makeNamedChats(models: fixture)
        let made = try await f.makeListedChat(project: f.reference)
        try models.initializeLibrary(f.library)
        let key = NativeChatModelSelectionKey(ownerID: f.owner, threadID: made.id)
        try models.selectProvider(.llamacpp, for: key)
        try models.selectModel("fixture-b", local: fixture.local, chat: key)

        let handle = try await f.start(made.id)
        XCTAssertEqual(handle.modelName, "Fixture B", "The chat's own model, not the default")
        handle.stop()
        f.router.endPhoneChatAccess(.link("first-link"))

        try models.updateCatalog([.init(id: "fixture-a", displayName: "Fixture A")], for: .llamacpp, routeID: fixture.route)
        await f.expect(.modelUnavailable, "its model is gone") { _ = try await f.start(made.id) }
        XCTAssertEqual(models.choice(for: key)?.modelID, "fixture-b", "The saved choice stays")
    }

    func testANamedChatIsRefusedWithoutAModelList() async throws {
        let f = try await makeNamedChats(bindsModels: false)
        let made = try await f.makeListedChat(project: f.reference)
        await f.expect(.modelUnavailable, "no model list") { _ = try await f.start(made.id) }
        let requests = await f.runtime.requests
        XCTAssertTrue(requests.isEmpty)
    }

    /// Full access of one device never reaches the next device in the same chat, in either order.
    func testEachDeviceOnlyHasItsOwnAccessInASharedChat() async throws {
        let f = try await makeNamedChats()
        let made = try await f.makeListedChat(project: f.reference)
        var earlier: [NativeWorkspaceRunBinding] = []

        for (round, device) in ["full", "asks", "full", "asks"].enumerated() {
            let mayDoAll = device == "full"
            await f.runtime.holdReplies()
            let handle = try await f.start(made.id, link: device, mode: mayDoAll ? .fullAccessV2 : .askForApproval)
            XCTAssertEqual(f.workspaces.list.count, 1, "The chat keeps its workspace")
            let approvals = PhoneApprovals(handle)
            try handle.begin()
            let binding = try await f.binding(round)
            XCTAssertEqual(binding.configuration.allowsOutsidePaths == true, mayDoAll)
            for (index, old) in earlier.enumerated() {
                let late = await old.create("late-\(round)-\(index).txt")
                XCTAssertFalse(late.success, "An earlier run cannot use this one's access")
                XCTAssertFalse(f.fileExists("late-\(round)-\(index).txt"))
            }
            XCTAssertEqual(approvals.asked, 0)

            if mayDoAll {
                let made = await binding.create("full-\(round).txt")
                XCTAssertTrue(made.success, made.output)
                XCTAssertEqual(approvals.asked, 0)
            } else {
                approvals.answer = false
                let declined = await binding.create("declined-\(round).txt")
                XCTAssertFalse(declined.success)
                XCTAssertFalse(f.fileExists("declined-\(round).txt"))
                XCTAssertEqual(approvals.asked, 1, "The second device is asked")
                // The first device is unlinked while the second one's run goes on.
                f.router.endPhoneChatAccess(.link("full"))
                approvals.answer = true
                for name in ["allowed-\(round).txt", "again-\(round).txt"] {
                    let allowed = await binding.create(name)
                    XCTAssertTrue(allowed.success, allowed.output)
                    XCTAssertTrue(f.fileExists(name))
                }
                XCTAssertEqual(approvals.asked, 3, "One answer allows one action")
            }
            XCTAssertFalse(try XCTUnwrap(f.workspaces.list.first).isClosed)
            await f.runtime.releaseReply()
            let finish = try await approvals.finish()
            XCTAssertEqual(finish, .complete)
            earlier.append(binding)
        }
        f.router.endPhoneChatAccess(.link("asks"))
        XCTAssertTrue(try XCTUnwrap(f.workspaces.list.first).isClosed)
        // Every write kept its records in this test's own folders, not in those of the installed app.
        let opened = open(f.folder.path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(opened, 0)
        defer { close(opened) }
        let identity = try ProjectDescriptorIdentity.read(opened).fileIdentity
        let saved = try await f.checkpoints.list(project: .init(profileID: f.owner, rootIdentity: identity))
        XCTAssertEqual(saved.count, 6, "One checkpoint for each file")
        XCTAssertTrue(saved.allSatisfy(\.isVerified))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: f.recovery.path).isEmpty)
    }

    func testFileChangesKeepTheirRecoveryRecordsInApplicationSupportByDefault() {
        let access = NativeAgentWorkspaceAccessStore(approvalSettings: NativeAgentApprovalSettings())
        guard case .applicationSupport = access.recoveryLocation else { return XCTFail("The default changed") }
    }

    /// Answers a run's questions the way its device would.
    @MainActor private final class PhoneApprovals {
        var answer = false
        private(set) var asked = 0
        private var reason: NativeDeviceLinkBody.FinishReason?

        init(_ handle: NativePhoneRunHandle) {
            Task { @MainActor [self] in
                for await event in handle.events {
                    switch event {
                    case .approval(let id, _): asked += 1; handle.decide(id, answer)
                    case .finished(let value): reason = value
                    case .reply, .approvalEnded: break
                    }
                }
            }
        }

        func finish() async throws -> NativeDeviceLinkBody.FinishReason {
            for _ in 0..<400 {
                if let reason { await Task.yield(); return reason }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw NativeRuntimeError.timedOut
        }
    }

    private struct NamedChatModels {
        let models: NativeChatModelSelectionStore
        let local: NativeModelConnectionStore
        let route: UUID
        let bind: @MainActor (WorkspaceStore) -> Void
    }

    private func makeNamedChatModels(_ options: [NativeChatModelOption]) async throws -> NamedChatModels {
        let suite = "FusionNamedChatModel-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let local = NativeModelConnectionStore(preferences: PerChatMemoryPreferences(), vault: NamedChatVault())
        await local.load()
        try await local.save(kind: .llamacpp, baseURL: "http://127.0.0.1:31079/v1",
                             modelID: XCTUnwrap(options.first).id, apiKeyUpdate: .unchanged)
        // This fixture only checks model choices within one offline test process.
        let models = NativeChatModelSelectionStore(defaults: defaults, synchronize: { true })
        models.load(local: local)
        try models.selectProvider(.llamacpp)
        let route = try XCTUnwrap(local.catalogRouteID(for: .llamacpp))
        try models.updateCatalog(options, for: .llamacpp, routeID: route)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                 openBrowser: { _ in XCTFail("Unexpected browser launch"); return false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                   openBrowser: { _ in XCTFail("Unexpected browser launch"); return false })
        return .init(models: models, local: local, route: route,
                     bind: { $0.bindChatModels(models, local: local, codex: codex, claude: claude, chatGPT: nil) })
    }

    @MainActor private final class NamedChatWorkspaces { var list: [WorkspaceStore] = [] }
    @MainActor private final class ResolvedFolders { var count = 0 }

    @MainActor private struct NamedChats {
        let owner: LocalProfileID
        let library: NativeChatLibraryService
        let services: NativeProjectServices
        let router: NativeSettingsWorkspaceRouter
        let reference: NativeChatProjectReference
        let projectID: String
        let runtime: LinkedPhoneWorkspaceRuntime
        let workspaces: NamedChatWorkspaces
        let resolved: ResolvedFolders
        let folder: URL
        let checkpoints: NativeProjectCheckpointStore
        let recovery: URL
        let run: (NativePhoneRunRequest) async throws -> NativePhoneRunHandle

        func makeListedChat(project: NativeChatProjectReference?) async throws -> NativeChatThreadRecord {
            let chat = try await library.createThread(project: project)
            return try await library.rename(threadID: chat.id, expectedRevision: chat.revision, title: "Saved fixture chat")
        }

        func fileExists(_ name: String) -> Bool {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path)
        }

        /// The project access that the model got for one run.
        func binding(_ index: Int) async throws -> NativeWorkspaceRunBinding {
            for _ in 0..<400 {
                let bindings = await runtime.bindings
                if bindings.count > index { return bindings[index] }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw NativeRuntimeError.timedOut
        }

        func start(_ thread: UUID, project: UUID? = nil, link: String = "first-link",
                   mode: NativeDeviceLinkMode = .askForApproval) async throws -> NativePhoneRunHandle {
            try await run(.init(id: UUID().uuidString.lowercased(), chatID: "chat-" + link,
                                projectID: project?.uuidString.lowercased() ?? projectID, mode: mode,
                                prompt: "Go on", threadID: thread, linkID: link, namesChat: true))
        }

        func startProjectless(_ thread: UUID, link: String = "first-link",
                              mode: NativeDeviceLinkMode = .askForApproval) async throws -> NativePhoneRunHandle {
            try await run(.init(id: UUID().uuidString.lowercased(), chatID: "chat-" + link, projectID: nil,
                                mode: mode, prompt: "Go on", threadID: thread, linkID: link, namesChat: true))
        }

        func expect(_ code: NativeDeviceLinkBody.ErrorCode, _ name: String, _ start: () async throws -> Void) async {
            do {
                try await start()
                XCTFail("\(name) must be refused")
            } catch {
                XCTAssertEqual((error as? NativePhoneRunAdmissionError)?.reason, code, name)
            }
        }
    }

    private func makeNamedChats(models: NamedChatModels? = nil, bindsModels: Bool = true,
                                allowsProjectless: Bool = false) async throws -> NamedChats {
        var fixture = models
        if fixture == nil, bindsModels {
            fixture = try await makeNamedChatModels([.init(id: "synthetic-phone", displayName: "Synthetic phone")])
        }
        let bindModels = fixture?.bind
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-named-chats-\(UUID())", isDirectory: true)
        let projectURL = root.appendingPathComponent("Synthetic project", isDirectory: true)
        let libraryURL = root.appendingPathComponent("library", isDirectory: true)
        for directory in [root, projectURL, libraryURL] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let owner = LocalProfileID(), budget = ProjectResourceBudget()
        let access = ProjectAccessService(storage: ProjectGrantStorage(rootURL: root.appendingPathComponent("grants"), budget: budget),
                                          bookmarks: PhoneRouterBookmarks(project: projectURL), budget: budget, profileID: owner)
        _ = try await access.loadProfile()
        let window = UUID()
        let selection = try await access.prepareSelection(pickerURL: projectURL, windowID: window, requestID: UUID(),
                                                          persistence: .rememberedWithAgentReading)
        _ = try await access.publishSelection(selection)
        try await access.acknowledgeSelection(selection)
        addTeardownBlock { try await access.closeWindow(window) }
        let grants = try await access.rememberedGrants()
        let record = try XCTUnwrap(grants.first)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(projectURL, displayName: record.displayName))
        let services = NativeProjectServices(profileID: owner, budget: budget, access: access,
            readerFactory: { _ in RecoveryReaderStub(label: "named-chats", gates: RecoveryTestGates()) })
        let library = NativeChatLibraryService(ownerID: owner, profile: LinkedPhoneWorkspaceProfile(owner: owner),
            storage: NativeChatFolderThreadStorage(rootURL: libraryURL, owner: owner))
        await library.load()
        XCTAssertEqual(library.state, .ready)
        let resolved = ResolvedFolders(), workspaces = NamedChatWorkspaces()
        let runtime = LinkedPhoneWorkspaceRuntime(allowsProjectless: allowsProjectless)
        let router = NativeSettingsWorkspaceRouter(activateForNotification: {}, resolvePhoneProjectReference: { grant in
            resolved.count += 1
            guard grant == record else { throw NativePhoneRunAdmissionError(.projectUnavailable) }
            return reference
        })
        let host = NativeDeviceLinkHost(storage: PhoneRouterUnusedSecretStorage())
        let quit = NativeQuitCoordinator(present: { _, _ in XCTFail("This fixture never requests application quit") })
        let stop = NativeAgentRunStopCoordinator()
        let notifications = NativeChatNotificationCoordinator(center: NativeInertChatNotificationCenter(),
            isActive: { true }, isEnabled: { _ in false })
        let provider = NativeLocalModelProvider(kind: .ollama, providerId: "ollama", modelId: "synthetic-phone",
                                                baseUrl: "http://127.0.0.1:3410")
        let checkpoints = NativeProjectCheckpointStore(rootURL: root.appendingPathComponent("checkpoints", isDirectory: true))
        let recovery = root.appendingPathComponent("recovery", isDirectory: true)
        let makeWorkspace: @MainActor (NativeChatLibraryService, NativeProjectServices) -> WorkspaceStore = { library, services in
            let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatProvider: provider,
                agentApprovalSettings: NativeAgentApprovalSettings(), chatApprovalPreferences: NativeChatApprovalPreferences(),
                isLinkedPhoneWorkspace: true)
            workspace.nativeCloseIsProtected = { true }
            workspace.nativeCompositionIsClear = { true }
            workspace.configureAgentLeases(projectServices: services)
            let configure = workspace.chatAccess.configure
            workspace.chatAccess.configure = { access in
                configure(access)
                access.checkpointStore = checkpoints
                access.recoveryLocation = .custom(recovery)
            }
            for access in workspace.chatAccess.all { workspace.chatAccess.configure(access) }
            bindModels?(workspace)
            workspace.bindChatLibrary(library)
            workspace.projects = services.makeWindow()
            workspaces.list.append(workspace)
            return workspace
        }
        addTeardownBlock { @MainActor in
            router.endPhoneChatAccess(.all)
            for workspace in workspaces.list { _ = await workspace.finishNativeClose()?.value }
        }
        return .init(owner: owner, library: library, services: services, router: router, reference: reference,
                     projectID: record.id.rawValue.uuidString.lowercased(), runtime: runtime, workspaces: workspaces,
                     resolved: resolved, folder: projectURL, checkpoints: checkpoints, recovery: recovery, run: { request in
            try await router.startPhoneRun(request, profileID: owner, projectServices: services, library: library, host: host,
                quit: quit, agentStop: stop, notifications: notifications, makeWorkspace: makeWorkspace, isCurrent: { true })
        })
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

private struct NamedChatVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {
        XCTFail("Unexpected fixture credential write")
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

private extension NativeWorkspaceRunBinding {
    func create(_ name: String) async -> NativeWorkspaceToolResult {
        await handler(.init(callID: UUID().uuidString.lowercased(), grantID: configuration.grantId, toolName: "createFile",
                            arguments: .init(path: name, text: "synthetic")), .unmanaged)
    }
}

private actor LinkedPhoneWorkspaceRuntime: LegacyPreparedTestRuntime {
    static let answer = "The synthetic project is ready."
    private(set) var requests: [NativeRuntimeGenerateRequest] = []
    private(set) var bindings: [NativeWorkspaceRunBinding] = []
    private var pending: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?
    private var replyReleased = false
    private let allowsProjectless: Bool

    init(allowsProjectless: Bool = false) { self.allowsProjectless = allowsProjectless }

    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        guard allowsProjectless, request.provider.modelId == "synthetic-phone", request.workspace == nil,
              request.fileAssistance == nil, request.memory == nil, request.browserBinding == nil,
              request.extensionBinding == nil, request.attachments.isEmpty else {
            return AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.unsafeCapabilities) }
        }
        return AsyncThrowingStream { continuation in
            Task { await respond(to: request, binding: nil, continuation: continuation) }
        }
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
            Task { await respond(to: request, binding: workspaceBinding, continuation: continuation) }
        }
    }

    private func respond(to request: NativeRuntimeGenerateRequest, binding: NativeWorkspaceRunBinding?,
                         continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        requests.append(request)
        if let binding { bindings.append(binding) }
        continuation.yield(.accepted)
        pending = continuation
        publishReplyIfReady()
    }

    func injectReply(_ event: NativeRuntimeEvent) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while pending == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard let continuation = pending else { throw NativeRuntimeError.timedOut }
        continuation.yield(event)
        if case .completed = event {
            pending = nil
            continuation.finish()
        }
    }

    func holdReplies() { replyReleased = false }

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
