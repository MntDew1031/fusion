import AppKit
import Darwin
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

final class ChatFileImporterGeometryFeedbackTests: XCTestCase {
    func testUserIntentBeforeGeometryInvalidatesQueuedFollowRequest() throws {
        var controller = ChatTranscriptFollowController()
        let signal = ChatTranscriptScrollSignal(
            transcriptRevision: 1,
            streamingRevision: 1,
            hasError: false
        )
        let queued = try XCTUnwrap(controller.observeContent(signal))

        // ChatPane supplies this conservative pair until both optional
        // preferences have emitted their first real measurements.
        controller.beginUserScroll(bottomPosition: 0, viewportHeight: 0)

        XCTAssertFalse(controller.consume(queued))
        XCTAssertFalse(controller.isFollowing)
    }

    @MainActor
    func testBottomPreferenceDistinguishesAbsenceFromMeasuredZero() async throws {
        let observer = FileImporterGeometryPreferenceObserver()
        let hosting = NSHostingView(rootView: FileImporterGeometryPreferenceProbe(
            showsMeasurement: false,
            measurement: 17,
            observer: observer
        ))
        hosting.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))

        func render(showsMeasurement: Bool, measurement: CGFloat) async throws {
            hosting.rootView = FileImporterGeometryPreferenceProbe(
                showsMeasurement: showsMeasurement,
                measurement: measurement,
                observer: observer
            )
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
        }

        try await render(showsMeasurement: true, measurement: 17)
        try await render(showsMeasurement: false, measurement: 17)
        try await render(showsMeasurement: true, measurement: 0)
        try await render(showsMeasurement: true, measurement: -11)
        try await render(showsMeasurement: false, measurement: -11)
        try await render(showsMeasurement: true, measurement: 23)

        XCTAssertEqual(observer.finiteMeasurements, [17, 0, -11, 23])
    }

    func testInertHostSettlesWhilePresentingProjectFolderImporter() throws {
        try assertSheetWorkerSettles(mode: "inert")
    }

    func testRestoredChatHostSettlesWhilePresentingProjectFolderImporter() throws {
        try assertSheetWorkerSettles(mode: "chat")
    }

    func testMaximumRestoredChatHostSettlesWhilePresentingProjectFolderImporter() throws {
        try assertSheetWorkerSettles(mode: "maximum")
    }

    private func assertSheetWorkerSettles(mode: String) throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        child.arguments = [
            "xctest", "-XCTest",
            "FusionMacTests.ChatFileImporterGeometryFeedbackTests/testSheetWorker",
            Bundle(for: Self.self).bundleURL.path,
        ]
        var environment = ProcessInfo.processInfo.environment
        environment["FUSION_FILE_IMPORTER_GEOMETRY_WORKER"] = mode
        child.environment = environment

        let log = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("FusionFileImporterGeometry-\(mode)-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let output = try FileHandle(forWritingTo: log)
        defer {
            try? output.close()
            try? FileManager.default.removeItem(at: log)
        }
        child.standardOutput = output
        child.standardError = output
        try child.run()

        let deadline = Date().addingTimeInterval(12)
        while child.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        let timedOut = child.isRunning
        if timedOut {
            let sampleURL = URL(fileURLWithPath: "/private/tmp")
                .appendingPathComponent("fusion-file-importer-\(mode)-\(child.processIdentifier)-sample.txt")
            let sample = Process()
            sample.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            sample.arguments = [String(child.processIdentifier), "1", "-file", sampleURL.path]
            if (try? sample.run()) != nil { sample.waitUntilExit() }
            print("FUSION_FILE_IMPORTER_TIMEOUT_SAMPLE=\(sampleURL.path)")
            kill(child.processIdentifier, SIGKILL)
        }
        child.waitUntilExit()
        let text = (try? String(contentsOf: log)) ?? ""
        for diagnostic in text.split(separator: "\n").filter({
            $0.hasPrefix("FUSION_FILE_IMPORTER_WINDOW ") ||
                $0.hasPrefix("FUSION_FILE_IMPORTER_GEOMETRY chatHost=") ||
                $0.hasPrefix("FUSION_FILE_IMPORTER_MAXIMUM ")
        }) {
            print(diagnostic)
        }
        XCTAssertFalse(timedOut, "\(mode) file-importer host exceeded 12s:\n\(text.suffix(4_000))")
        XCTAssertEqual(child.terminationStatus, 0, String(text.suffix(4_000)))
        XCTAssertTrue(text.contains("FUSION_FILE_IMPORTER_PRESENTED \(mode)"), String(text.suffix(4_000)))
        XCTAssertTrue(text.contains("FUSION_FILE_IMPORTER_SETTLED \(mode)"), String(text.suffix(4_000)))
        XCTAssertTrue(text.contains("FUSION_FILE_IMPORTER_CLOSED \(mode)"), String(text.suffix(4_000)))
    }

    @MainActor
    func testSheetWorker() async throws {
        guard let mode = ProcessInfo.processInfo.environment["FUSION_FILE_IMPORTER_GEOMETRY_WORKER"] else {
            return
        }
        let restoredChat = mode == "chat" || mode == "maximum"
        let maximumTranscript = mode == "maximum"
        XCTAssertTrue(restoredChat || mode == "inert")

        let workerStart = DispatchTime.now().uptimeNanoseconds
        let fixture = try await FileImporterGeometryFixture(
            restoredChat: restoredChat,
            restoredMessageCount: maximumTranscript ? NativeChatLibraryLimits.maximumMessagesPerThread : 16
        )
        let residentBeforeHost = try Self.residentMemoryBytes()
        let panelWidth = FileImporterGeometryPanelWidth()
        let root = FileImporterGeometryHarness(
            workspace: restoredChat ? fixture.workspace : nil,
            projects: fixture.projects,
            panelWidth: panelWidth
        )
        .environment(fixture.library)
        .environment(fixture.models)
        .environment(fixture.chatModels)
        .environment(fixture.codex)
        .environment(fixture.claude)
        .defaultAppStorage(fixture.defaults)
        let hosting = NSHostingView(rootView: root)
        let previousActivationPolicy = NSApp.activationPolicy()
        let regularApplication = previousActivationPolicy == .regular || NSApp.setActivationPolicy(.regular)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_268, height: 840),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        if regularApplication { NSApp.activate(ignoringOtherApps: true) }
        window.makeKeyAndOrderFront(nil)
        defer {
            for panel in NSApp.windows.compactMap({ $0 as? NSOpenPanel }) {
                panel.cancel(nil)
            }
            window.orderOut(nil)
            fixture.defaults.removePersistentDomain(forName: fixture.defaultsSuite)
            _ = fixture.workspace.finishNativeClose()
            if previousActivationPolicy != NSApp.activationPolicy() {
                _ = NSApp.setActivationPolicy(previousActivationPolicy)
            }
        }

        if regularApplication {
            let activationDeadline = ContinuousClock.now.advanced(by: .seconds(1))
            while (!NSApp.isActive || !window.isKeyWindow || !window.isMainWindow),
                  ContinuousClock.now < activationDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(NSApp.activationPolicy(), .regular)
            if NSApp.isActive {
                XCTAssertTrue(window.isKeyWindow)
                XCTAssertTrue(window.isMainWindow)
            }
        }
        Self.mark(
            "FUSION_FILE_IMPORTER_WINDOW active=\(NSApp.isActive) " +
            "key=\(window.isKeyWindow) main=\(window.isMainWindow) policy=\(NSApp.activationPolicy().rawValue)"
        )
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        hosting.layoutSubtreeIfNeeded()
        if restoredChat {
            let paneContainer = try XCTUnwrap(Self.descendants(hosting).compactMap {
                $0 as? NativePaneScrollView.PaneScrollContainer
            }.first)
            let chatPaneID = try XCTUnwrap(fixture.workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
            let threadID = try XCTUnwrap(fixture.workspace.chatStore(for: chatPaneID)?.selectedThreadID)
            let selectionKey = NativeChatModelSelectionKey(ownerID: fixture.library.ownerID, threadID: threadID)
            let chatHost = try XCTUnwrap(paneContainer.paneHost(for: chatPaneID))
            XCTAssertTrue(fixture.models.isLoaded)
            XCTAssertTrue(fixture.chatModels.isLoaded)
            XCTAssertTrue(fixture.codex.isConnected)
            XCTAssertEqual(fixture.chatModels.provider(for: selectionKey), .codex)
            XCTAssertEqual(
                fixture.chatModels.modelID(for: .codex, local: fixture.models, chat: selectionKey),
                FileImporterGeometryCodexAccount.model.id
            )
            XCTAssertEqual(
                fixture.chatModels.options(for: .codex, local: fixture.models, chat: selectionKey),
                [.init(
                    id: FileImporterGeometryCodexAccount.model.id,
                    displayName: FileImporterGeometryCodexAccount.model.displayName,
                    supportsVision: true
                )]
            )
            let catalogDeadline = ContinuousClock.now.advanced(by: .seconds(1))
            while fixture.codex.models.isEmpty, ContinuousClock.now < catalogDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(fixture.codex.models, [FileImporterGeometryCodexAccount.model])
            XCTAssertEqual(fixture.workspace.layout.panes.map(\.kind), [.chat])
            fixture.workspace.openProject()
            XCTAssertEqual(fixture.workspace.layout.panes.map(\.kind), [.chat, .code])
            XCTAssertTrue(fixture.workspace.layout.isWorkPanelVisible)
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            hosting.layoutSubtreeIfNeeded()

            let codePaneID = try XCTUnwrap(fixture.workspace.layout.panes.first(where: { $0.kind == .code })?.id)
            let codeHost = try XCTUnwrap(paneContainer.paneHost(for: codePaneID))
            let split = try XCTUnwrap(Self.descendants(paneContainer).compactMap { $0 as? NSSplitView }.first)
            XCTAssertEqual(codeHost.bounds.width, split.arrangedSubviews[1].bounds.width - 2 * Spectrum.Space.md, accuracy: 0.5)
            // The narrower gutters preserve the original 476-point transcript stress width in a narrower host.
            let targetChatHostWidth: CGFloat = 525
            panelWidth.value = Double(split.bounds.width - targetChatHostWidth - split.dividerThickness)
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            hosting.layoutSubtreeIfNeeded()

            let scrollViews = Self.descendants(chatHost).compactMap { $0 as? NSScrollView }
            let transcriptScrollView = try XCTUnwrap(scrollViews.filter(\.hasVerticalScroller).max(by: {
                $0.contentView.bounds.width * $0.contentView.bounds.height <
                    $1.contentView.bounds.width * $1.contentView.bounds.height
            }))
            // Per-view fixture; never changes the system preference. Matches the 17 pt legacy scrollbar budget.
            transcriptScrollView.scrollerStyle = .legacy
            hosting.layoutSubtreeIfNeeded()
            let verticalViewport = transcriptScrollView.contentView.bounds.width
            let transcriptContentWidth = verticalViewport - 2 * Spectrum.Space.lg
            let overflowingHorizontal = scrollViews.filter { scrollView in
                guard scrollView.hasHorizontalScroller,
                      let document = scrollView.documentView else { return false }
                return document.frame.width > scrollView.contentView.bounds.width + 1
            }
            let horizontalGeometry = maximumTranscript
                ? "horizontalCount=\(overflowingHorizontal.count)"
                : "horizontal=\(overflowingHorizontal.map { "\($0.documentView?.frame.width ?? -1)>\($0.contentView.bounds.width)" })"
            Self.mark(
                "FUSION_FILE_IMPORTER_GEOMETRY chatHost=\(chatHost.bounds.width) " +
                "verticalViewport=\(verticalViewport) content=\(transcriptContentWidth) \(horizontalGeometry)"
            )
            XCTAssertEqual(chatHost.bounds.width, targetChatHostWidth, accuracy: 0.5)
            XCTAssertEqual(verticalViewport, 508, accuracy: 0.5)
            XCTAssertEqual(transcriptContentWidth, 476, accuracy: 0.5)
            XCTAssertFalse(overflowingHorizontal.isEmpty, "Fixture did not create a scrollable horizontal code viewport")
            if maximumTranscript {
                XCTAssertEqual(
                    fixture.restoredMessageCount,
                    NativeChatLibraryLimits.maximumMessagesPerThread
                )
                let document = try XCTUnwrap(transcriptScrollView.documentView)
                let viewport = transcriptScrollView.contentView
                let step = max(1, viewport.bounds.height / 4)
                let shortestCodeBlock = try XCTUnwrap(overflowingHorizontal.map(\.frame.height).filter { $0 > 0 }.min())
                // Allow a partially visible block at each edge of one viewport.
                let viewportCapacity = Int(viewport.bounds.height / shortestCodeBlock) + 2
                var renderedIDs = Set<UUID>()
                var peakMounted = 0
                var offset: CGFloat = 0
                var reachedEnd = false
                for _ in 0..<(NativeChatLibraryLimits.maximumMessagesPerThread * 4) {
                    viewport.scroll(to: NSPoint(x: 0, y: offset))
                    transcriptScrollView.reflectScrolledClipView(viewport)
                    hosting.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(5))
                    hosting.layoutSubtreeIfNeeded()
                    let mounted = Self.descendants(chatHost).compactMap { $0 as? NSScrollView }.filter { scrollView in
                        guard scrollView.hasHorizontalScroller,
                              let code = scrollView.documentView else { return false }
                        return code.frame.width > scrollView.contentView.bounds.width + 1
                    }
                    peakMounted = max(peakMounted, mounted.count)
                    XCTAssertLessThanOrEqual(mounted.count, viewportCapacity, "Lazy transcript mounted more than one viewport of code blocks")
                    for code in mounted {
                        let (text, _) = Self.accessibilityText(in: code.documentView)
                        let ids = Set(text.components(separatedBy: "message-id:").dropFirst().compactMap {
                            UUID(uuidString: String($0.prefix(36)))
                        })
                        XCTAssertLessThanOrEqual(ids.count, 1, "One rendered code block exposed multiple durable message IDs")
                        if let id = ids.first { renderedIDs.insert(id) }
                    }
                    let bottom = max(0, document.bounds.height - viewport.bounds.height)
                    if offset >= bottom {
                        reachedEnd = true
                        break
                    }
                    offset = min(bottom, offset + step)
                }
                XCTAssertTrue(reachedEnd, "Transcript did not reach its end within 400 viewport samples")
                XCTAssertEqual(renderedIDs, fixture.restoredMessageIDs)
                let (_, traversedAXNodes) = Self.accessibilityText(in: window)
                XCTAssertGreaterThan(traversedAXNodes, 1, "Window accessibility traversal did not visit its children")
                let residentAfterRender = try Self.residentMemoryBytes()
                Self.mark(
                    "FUSION_FILE_IMPORTER_MAXIMUM messages=\(fixture.restoredMessageCount) " +
                    "codeBlocks=\(renderedIDs.count) peakMounted=\(peakMounted) viewportCapacity=\(viewportCapacity) accessibilityTraversal=complete " +
                    "residentBeforeHost=\(residentBeforeHost) " +
                    "residentAfterRender=\(residentAfterRender)"
                )
            }
        } else {
            XCTAssertNotNil(fixture.projects.chooseFolder())
        }
        XCTAssertEqual(fixture.projects.phase, .picking)

        let cancellation = Task { @MainActor in
            try await Task.sleep(for: .milliseconds(500))
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while ContinuousClock.now < deadline {
                if let panel = NSApp.windows.compactMap({ $0 as? NSOpenPanel }).first(where: {
                    $0.sheetParent === window
                }) {
                    Self.mark("FUSION_FILE_IMPORTER_PRESENTED \(mode)")
                    panel.cancel(nil)
                    return true
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            return false
        }
        let panelWasPresented = try await cancellation.value
        XCTAssertTrue(panelWasPresented, "SwiftUI never presented the project folder importer")

        let settleDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while fixture.projects.phase == .picking, ContinuousClock.now < settleDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(fixture.projects.phase, .idle)
        hosting.layoutSubtreeIfNeeded()
        if restoredChat {
            XCTAssertEqual(fixture.workspace.layout.panes.map(\.kind), [.chat, .code])
            XCTAssertTrue(fixture.workspace.layout.isWorkPanelVisible)
        }
        Self.mark("FUSION_FILE_IMPORTER_SETTLED \(mode)")
        window.close()
        XCTAssertFalse(window.isVisible)
        let closeOutcome = await fixture.workspace.finishNativeClose()?.value
        XCTAssertTrue(fixture.workspace.isClosed)
        XCTAssertFalse(closeOutcome?.cleanupWarning ?? true)
        await fixture.codex.disconnect()
        if maximumTranscript {
            let elapsedMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - workerStart) / 1_000_000
            Self.mark("FUSION_FILE_IMPORTER_MAXIMUM elapsedMilliseconds=\(elapsedMilliseconds)")
        }
        Self.mark("FUSION_FILE_IMPORTER_CLOSED \(mode)")
    }

    private static func mark(_ value: String) {
        FileHandle.standardOutput.write(Data((value + "\n").utf8))
    }

    @MainActor
    private static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }

    @MainActor
    private static func accessibilityText(in root: Any?) -> (String, Int) {
        var pending = root.map { [$0] } ?? []
        var visited = Set<ObjectIdentifier>()
        var text: [String] = []
        while let element = pending.popLast() {
            guard let accessible = element as? NSAccessibilityProtocol else { continue }
            guard visited.insert(ObjectIdentifier(accessible as AnyObject)).inserted else { continue }
            if visited.count > 10_000 {
                XCTFail("Accessibility traversal exceeded 10,000 nodes")
                break
            }
            if let label = accessible.accessibilityLabel() { text.append(label) }
            let value = accessible.accessibilityValue()
            if let value = value as? String { text.append(value) }
            else if let value = value as? NSAttributedString { text.append(value.string) }
            pending.append(contentsOf: accessible.accessibilityChildren() ?? [])
        }
        return (text.joined(separator: " "), visited.count)
    }

    private static func residentMemoryBytes() throws -> UInt64 {
        var info = mach_task_basic_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { throw FileImporterGeometryError.memoryUnavailable }
        return UInt64(info.resident_size)
    }
}

@MainActor
private final class FileImporterGeometryPreferenceObserver {
    private(set) var finiteMeasurements: [CGFloat] = []

    func receive(_ value: Any) {
        guard let value = value as? CGFloat, value.isFinite else { return }
        finiteMeasurements.append(value)
    }
}

private struct FileImporterGeometryPreferenceProbe: View {
    let showsMeasurement: Bool
    let measurement: CGFloat
    let observer: FileImporterGeometryPreferenceObserver

    var body: some View {
        Group {
            if showsMeasurement {
                Color.clear.preference(
                    key: ChatTranscriptBottomPreferenceKey.self,
                    value: measurement
                )
            } else {
                Color.clear
            }
        }
        .onPreferenceChange(ChatTranscriptBottomPreferenceKey.self) {
            observer.receive($0 as Any)
        }
    }
}

// This test host runs outside the SwiftUI scene lifecycle. Drive the pane through its
// real binding so SwiftUI updates cannot reset the stress geometry to zero.
@Observable
private final class FileImporterGeometryPanelWidth {
    var value = 0.0
}

private struct FileImporterGeometryHarness: View {
    let workspace: WorkspaceStore?
    @Bindable var projects: ProjectWindowStore
    @Bindable var panelWidth: FileImporterGeometryPanelWidth

    var body: some View {
        NavigationSplitView {
            Text("Projects")
                .navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 300)
        } detail: {
            if let workspace {
                NativePaneScrollView(workspace: workspace, preferredPanelWidth: $panelWidth.value)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            } else {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 760, minHeight: 540)
        .background { ProjectPickerPresenter(projects: projects) }
    }
}

@MainActor
private final class FileImporterGeometryFixture {
    let workspace: WorkspaceStore
    let projects: ProjectWindowStore
    let library: NativeChatLibraryService
    let models: NativeModelConnectionStore
    let chatModels: NativeChatModelSelectionStore
    let codex: NativeCodexSubscriptionStore
    let claude: NativeClaudeSubscriptionStore
    let defaults: UserDefaults
    let defaultsSuite: String
    private(set) var restoredMessageCount = 0
    private(set) var restoredMessageIDs = Set<UUID>()

    init(restoredChat: Bool, restoredMessageCount: Int) async throws {
        defaultsSuite = "FusionFileImporterGeometry-" + UUID().uuidString
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))

        let modelStore = NativeModelConnectionStore(
            preferences: FileImporterGeometryModelPreferences(),
            vault: FileImporterGeometryModelVault(),
            catalog: FileImporterGeometryModelCatalog()
        )
        let selectionStore = NativeChatModelSelectionStore(defaults: defaults)
        let codexAccount = FileImporterGeometryCodexAccount()
        let codexStore = NativeCodexSubscriptionStore(
            factory: { codexAccount },
            openBrowser: { _ in
                XCTFail("Saved-account restoration must not open a browser")
                return false
            }
        )
        let claudeStore = NativeClaudeSubscriptionStore()
        let projectStore = ProjectWindowStore(
            access: FileImporterGeometryAccess(),
            reader: FileImporterGeometryReader(),
            budget: ProjectResourceBudget()
        )
        let workspaceStore = WorkspaceStore(makeChatRuntime: { FileImporterGeometryRuntime() })

        // Match WorkspaceRootView startup order. This makes ChatModelPicker use
        // the real loaded/selected branches instead of its disabled placeholder.
        workspaceStore.bindModelConnections(modelStore)
        await modelStore.load()
        selectionStore.load(local: modelStore)
        try selectionStore.selectProvider(.codex)
        try selectionStore.updateCatalog([
            .init(
                id: FileImporterGeometryCodexAccount.model.id,
                displayName: FileImporterGeometryCodexAccount.model.displayName
            ),
        ], for: .codex)
        codexStore.reconnectSavedAccount()
        let connectionDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        while !codexStore.isConnected, ContinuousClock.now < connectionDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(codexStore.isConnected)
        workspaceStore.bindChatModels(
            selectionStore,
            local: modelStore,
            codex: codexStore,
            claude: claudeStore
        )

        models = modelStore
        chatModels = selectionStore
        codex = codexStore
        claude = claudeStore
        projects = projectStore

        let owner = LocalProfileID()
        let thread = try Self.restoredThread(messageCount: restoredMessageCount)
        let storage = NativeChatThreadMemoryStorage(
            document: try NativeChatLibraryDocument(ownerID: owner, threads: [thread])
        )
        library = NativeChatLibraryService(
            ownerID: owner,
            profile: FileImporterGeometryProfile(owner: owner),
            storage: storage
        )
        await library.load()
        try selectionStore.initializeLibrary(library)

        workspaceStore.bindChatLibrary(library)
        workspaceStore.projects = projectStore
        workspace = workspaceStore
        if restoredChat {
            let paneID = try XCTUnwrap(workspaceStore.layout.panes.first(where: { $0.kind == .chat })?.id)
            let chat = try XCTUnwrap(workspaceStore.chatStore(for: paneID))
            chat.select(threadID: thread.id)
            XCTAssertEqual(chat.transcriptItems.count, thread.messages.count)
            self.restoredMessageCount = thread.messages.count
            self.restoredMessageIDs = Set(thread.messages.map(\.id))
            let selectedIDs = Set(chat.transcriptItems.compactMap { item -> UUID? in
                guard case .message(let message, _) = item else { return nil }
                return message.id
            })
            XCTAssertEqual(selectedIDs, restoredMessageIDs)
        }
    }

    private static func restoredThread(messageCount: Int) throws -> NativeChatThreadRecord {
        precondition(messageCount.isMultiple(of: 2))
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let overflowLine = String(repeating: "0123456789", count: 20)
        let markdown = """
        The reviewed operation completed and the result was read back from disk.

        ```text
        \(overflowLine)
        ```

        - The requested path stayed inside the selected project.
        - The complete contents matched the reviewed preview.
        - No unrelated files changed.
        """
        var messages: [NativeChatMessageRecord] = []
        for index in 0..<(messageCount / 2) {
            let promptDate = created.addingTimeInterval(Double(index * 2 + 1))
            let answerDate = created.addingTimeInterval(Double(index * 2 + 2))
            let promptID = UUID()
            let answerID = UUID()
            let prompt = if messageCount == NativeChatLibraryLimits.maximumMessagesPerThread {
                """
                Review synthetic project operation \(index + 1), preserve exact UTF-8 contents, and report the verified result.

                ```sh
                # message-id:\(promptID.uuidString)
                printf '%s\n' 'operation-\(index + 1)-\(overflowLine)' > Sources/overflow-fixture-\(index + 1).txt
                ```
                """
            } else if index == 7 {
                """
                Review this synthetic project command, preserve exact contents, and report the verified result.

                ```sh
                printf '%s\n' '\(overflowLine)' > Sources/overflow-fixture.txt
                ```
                """
            } else {
                "Review project operation \(index + 1), preserve exact contents, and report the verified result."
            }
            messages.append(try NativeChatMessageRecord(
                id: promptID,
                role: .user,
                content: prompt,
                createdAt: promptDate
            ))
            messages.append(try NativeChatMessageRecord(
                id: answerID,
                role: .assistant,
                content: messageCount == NativeChatLibraryLimits.maximumMessagesPerThread
                    ? "## Verified operation \(index + 1)\n\n" + markdown.replacingOccurrences(
                        of: overflowLine, with: "message-id:\(answerID.uuidString)\n" + overflowLine
                    )
                    : Array(repeating: markdown, count: 3).joined(separator: "\n"),
                createdAt: answerDate
            ))
        }
        return try NativeChatThreadRecord(
            revision: UInt64(messages.count + 1),
            title: "Restored reviewed operation",
            createdAt: created,
            updatedAt: try XCTUnwrap(messages.last?.createdAt),
            messages: messages
        )
    }
}

@MainActor
private struct FileImporterGeometryModelPreferences: NativeModelPreferences {
    func read() throws -> Data? { nil }
    func write(_ value: Data) throws {}
}

private actor FileImporterGeometryModelVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}

private struct FileImporterGeometryModelCatalog: NativeModelCatalog {
    func models(
        kind: NativeLocalProviderKind,
        baseURL: String,
        apiKey: String?
    ) async throws -> [String] {
        ["example-legacy-qwen3.8:27b"]
    }
}

private actor FileImporterGeometryCodexAccount: NativeCodexAccountConnecting {
    static let model = NativeCodexModel(id: "gpt-5.6-luna", displayName: "GPT-5.6-Luna")
    private var cleanup: NativeRuntimeCleanupState = .pending

    func prepare() async throws {}
    func events() async -> AsyncStream<NativeCodexAccountEvent> { AsyncStream { _ in } }
    func readAccount() async throws -> NativeCodexAccountSummary? { .init(plan: "plus") }
    func login() async throws -> NativeCodexLoginChallenge {
        throw NativeCodexTransportError.capabilityNotAdmitted
    }
    func cancelLogin(id: String) async {}
    func models() async throws -> [NativeCodexModel] { [Self.model] }
    func disconnect() async -> Bool { cleanup = .settled; return true }
    var cleanupState: NativeRuntimeCleanupState { cleanup }
    func disconnectState() async -> NativeRuntimeCleanupState {
        _ = await disconnect()
        return cleanup
    }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState {
        _ = await disconnect()
        return cleanup
    }
}

private actor FileImporterGeometryProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0

    init(owner: LocalProfileID) { self.owner = owner }

    func bootstrap() -> LocalProfileID { owner }

    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw FileImporterGeometryError.unused }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private actor FileImporterGeometryRuntime: NativeChatRuntime {
    nonisolated func events(
        for request: NativeRuntimeGenerateRequest
    ) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: FileImporterGeometryError.unused)
        }
    }

    func cancel(requestID: String) {}
}

private actor FileImporterGeometryAccess: ProjectAccessServing {
    private let owner = LocalProfileID()

    func loadProfile() async throws -> LocalProfileID { owner }
    func rememberedGrants() async throws -> [ProjectGrantRecord] { [] }
    func prepareSelection(
        pickerURL: URL,
        windowID: UUID,
        requestID: UUID,
        persistence: ProjectGrantPersistence
    ) async throws -> ProjectSelectionContext { throw FileImporterGeometryError.unused }
    func publishSelection(_ selection: ProjectSelectionContext) async throws -> ProjectSelectionContext {
        throw FileImporterGeometryError.unused
    }
    func acknowledgeSelection(_ selection: ProjectSelectionContext) async throws {
        throw FileImporterGeometryError.unused
    }
    func cancelSelection(requestID: UUID, windowID: UUID) async throws {}
    func childLease(grantID: ProjectGrantID, windowID: UUID) async throws -> any ProjectReaderRootLease {
        throw FileImporterGeometryError.unused
    }
    func closeWindow(_ windowID: UUID) async throws {}
    func forget(_ prior: ProjectGrantRecord) async throws {}
}

private actor FileImporterGeometryReader: ProjectDirectoryReading {
    func start(root: any ProjectReaderRootLease, binding: ProjectCursorBinding) async throws -> DirectoryPage {
        throw FileImporterGeometryError.unused
    }
    func next(_ cursor: DirectoryCursor, expecting: ProjectCursorBinding) async throws -> DirectoryPage {
        throw FileImporterGeometryError.unused
    }
    func close(_ cursor: DirectoryCursor) async {}
    func cancel(windowID: UUID, paneID: UUID) async {}
    func quiesce(windowID: UUID, paneID: UUID) async {}
    func shutdown() async {}
}

private enum FileImporterGeometryError: Error {
    case unused, memoryUnavailable
}
