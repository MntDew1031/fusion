import AppKit
import ApplicationServices
import Foundation
import FusionCore
import SwiftUI
import Vision
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceProjectChatContextTests: XCTestCase {
    func testReferenceLimitsKeepTheExistingListAndDeduplicateBeforeRefusing() throws {
        var context = NativeProjectChatContext()
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: try ProjectFileIdentity(bytes: Data([1])),
            displayName: "Fixture", persistence: .sessionOnly)
        let entries = try (0...NativeProjectChatContext.maximumItems).map { index in
            NativeProjectChatContext.Item(path: try .checkpointPath("nested/file\(index).swift"), symbol: nil, line: nil)
        }
        for item in entries.dropLast() { XCTAssertEqual(context.add(item, selection: selection), .added) }
        XCTAssertEqual(context.add(entries[0], selection: selection), .alreadyAdded)
        XCTAssertEqual(context.add(entries.last!, selection: selection), .itemLimit)
        XCTAssertEqual(context.items, Array(entries.dropLast()))
        context.remove(entries[0])
        XCTAssertEqual(context.add(entries.last!, selection: selection), .added)

        var byteContext = NativeProjectChatContext()
        let name = try ProjectRawName(bytes: Data(repeating: 65, count: ProjectLimits.maximumNameBytes))
        let long = NativeProjectChatContext.Item(path: try ProjectRelativePath(components: Array(repeating: name, count: 9)),
            symbol: nil, line: nil)
        XCTAssertEqual(byteContext.add(entries[0], selection: selection), .added)
        XCTAssertEqual(byteContext.add(long, selection: selection), .byteLimit)
        XCTAssertEqual(byteContext.items, [entries[0]])
    }

    func testExactTreeAndSearchReferencesReachFreshChatWithoutSendingOrReadingAnAttachment() async throws {
        let files = try ProjectDirectoryFixture()
        defer { try? files.remove() }
        let root = files.root.appendingPathComponent("repository", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("// synthetic file body\nstruct FixtureSymbol {}".utf8)
            .write(to: root.appendingPathComponent("source.swift"))
        let fixture = ProjectSearchTestWindow(metadataRoot: files.root.appendingPathComponent("grants"))
        do {
            try await exerciseContext(fixture: fixture, root: root)
        } catch {
            await fixture.close()
            throw error
        }
        await fixture.close()
        XCTAssertEqual(fixture.budget.snapshot().reservations, 0)
    }

    func testHostedSearchButtonsOpenOrAddExactFileAndSymbolAndRefuseNinthReference() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let files = try ProjectDirectoryFixture()
        defer { try? files.remove() }
        let root = files.root.appendingPathComponent("repository", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        for index in 0..<8 {
            try Data("// Fixture\nstruct CatalogSymbol\(index) {}".utf8)
                .write(to: root.appendingPathComponent("caseFile\(index).swift"))
        }

        let fixture = ProjectSearchTestWindow(metadataRoot: files.root.appendingPathComponent("grants"))
        do {
            try await exerciseHostedSearch(fixture: fixture, root: root)
        } catch {
            await fixture.close()
            throw error
        }
        await fixture.close()
        XCTAssertEqual(fixture.budget.snapshot().reservations, 0)
    }

    func testMentionTargetsTheFocusedComposerWhenTwoChatsAreVisible() async throws {
        let files = try ProjectDirectoryFixture()
        defer { try? files.remove() }
        let root = files.root.appendingPathComponent("repository", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("// synthetic file bytes stay local\n".utf8).write(to: root.appendingPathComponent("source.swift"))
        let fixture = ProjectSearchTestWindow(metadataRoot: files.root.appendingPathComponent("grants"))
        addTeardownBlock { @MainActor in await fixture.close() }

        let workspace = WorkspaceStore()
        workspace.projects = fixture.owner
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.requestPreset(.chatCode)
        let code = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code }))
        _ = try await fixture.open(root: root, paneID: code.id)
        let library = NativeChatLibraryService(ownerID: fixture.profileID, profile: ContextTestProfile(fixture.profileID),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        workspace.bindChatLibrary(library)
        addTeardownBlock { @MainActor in
            if let drain = workspace.finishNativeClose() { _ = await drain.value }
        }
        workspace.add(.chat)
        let panes = workspace.layout.panes.filter { $0.kind == .chat && workspace.isPaneVisible($0.id) }
        XCTAssertEqual(panes.count, 2, "The control requires two visible composers")
        guard panes.count == 2 else { return }
        let first = try XCTUnwrap(workspace.chatStore(for: panes[0].id))
        let second = try XCTUnwrap(workspace.chatStore(for: panes[1].id))

        workspace.focus(first.paneID)
        first.draft = "Inspect @sour"
        second.draft = "Other composer"
        XCTAssertNil(workspace.projectChatContextTarget,
                     "Editor actions with no composer origin still require a unique visible chat")
        let input = NativeProjectMention.input(workspace: workspace, chat: first)
        XCTAssertEqual(input.target?.paneID, first.paneID)
        XCTAssertNotNil(input.selection)
        guard input.selection != nil else { return }
        XCTAssertNil(NativeProjectMention.input(workspace: workspace, chat: second).selection)

        let mention = NativeProjectMention()
        defer { mention.close() }
        mention.update(input, workspace: workspace)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while mention.rows.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let offered = try XCTUnwrap(mention.rows.first)
        XCTAssertEqual(offered.entry.id.relativePath.checkpointDisplayPath, "source.swift")
        workspace.focus(second.paneID)
        XCTAssertFalse(mention.pick(offered, workspace: workspace, chat: first), "Old proposals cannot follow focus")
        XCTAssertTrue(second.projectChatContext.items.isEmpty)
        XCTAssertEqual(second.draft, "Other composer")

        workspace.focus(first.paneID)
        XCTAssertTrue(mention.pick(offered, workspace: workspace, chat: first))
        XCTAssertEqual(first.projectChatContext.items.map(\.label), ["source.swift"])
        XCTAssertEqual(first.draft, "Inspect ")
        XCTAssertTrue(first.composerAttachments.isEmpty)
        XCTAssertTrue(second.projectChatContext.items.isEmpty)
        XCTAssertEqual(fixture.owner.filePreview?.state, .idle)
        XCTAssertTrue(library.recentThreads.isEmpty, "Choosing a reference never sends")
        mention.close()
        if let drain = workspace.finishNativeClose() { _ = await drain.value }
        await fixture.close()
    }

    func testComposerMentionProposesOnlyTheGrantedProjectFileWithoutReadingOrSending() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let files = try ProjectDirectoryFixture()
        defer { try? files.remove() }
        let root = files.root.appendingPathComponent("repository", isDirectory: true)
        let outside = files.root.appendingPathComponent("outside", isDirectory: true)
        for folder in [root, outside] {
            let source = folder.appendingPathComponent("src", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        }
        try Data("// granted project body\n".utf8)
            .write(to: root.appendingPathComponent("src/source.swift"))
        try Data("// same name outside the grant\n".utf8)
            .write(to: outside.appendingPathComponent("src/source.swift"))

        let fixture = ProjectSearchTestWindow(metadataRoot: files.root.appendingPathComponent("grants"))
        do {
            try await exerciseHostedComposerMention(fixture: fixture, root: root)
        } catch {
            await fixture.close()
            throw error
        }
        await fixture.close()
        XCTAssertEqual(fixture.budget.snapshot().reservations, 0)
    }

    func testProjectMentionListIsAboveTheDraftInTheNativeComposer() async throws {
        let files = try ProjectDirectoryFixture()
        defer { try? files.remove() }
        let root = files.root.appendingPathComponent("repository", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        for name in ["Source Garden", "Source Lake", "Source Orchard", "Source Pond", "Source Trail", "Source Wood"] {
            try Data("Synthetic project file\n".utf8).write(to: root.appendingPathComponent(name + ".txt"))
        }
        let fixture = ProjectSearchTestWindow(metadataRoot: files.root.appendingPathComponent("grants"))
        do {
            try await exerciseHostedComposerMention(fixture: fixture, root: root, verifyGeometry: true)
        } catch {
            await fixture.close()
            throw error
        }
        await fixture.close()
    }

    private func exerciseHostedComposerMention(fixture: ProjectSearchTestWindow, root: URL,
                                               verifyGeometry: Bool = false) async throws {
        let suite = "FusionProjectMention-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = WorkspaceStore()
        workspace.projects = fixture.owner
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.requestPreset(.chatCode)
        let codeID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
        _ = try await fixture.open(root: root, paneID: codeID)
        let selection = try XCTUnwrap(fixture.owner.selection)
        let library = NativeChatLibraryService(ownerID: fixture.profileID, profile: ContextTestProfile(fixture.profileID),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let models = NativeModelConnectionStore(preferences: UserDefaultsNativeModelPreferences(defaults: defaults),
            vault: ContextMentionVault())
        await models.load()
        let modelSelection = NativeChatModelSelectionStore(defaults: defaults, synchronize: { true })
        modelSelection.load(local: models)
        try modelSelection.initializeLibrary(library)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
            openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
            openBrowser: { _ in false })
        workspace.bindChatLibrary(library)
        addTeardownBlock { @MainActor in
            if let drain = workspace.finishNativeClose() { _ = await drain.value }
        }
        let target = try XCTUnwrap(workspace.projectChatContextTarget)
        let chat = try XCTUnwrap(workspace.chatStore(for: target.paneID))
        let view = ContextMentionChatPane(workspace: workspace, paneID: target.paneID)
            .environment(library).environment(models).environment(modelSelection)
            .environment(codex).environment(claude).defaultAppStorage(defaults)
            .frame(width: 700, height: 600)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 700, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Project mention proposal \(UUID())"
        window.isReleasedWhenClosed = false
        window.contentView = host
        if verifyGeometry { window.orderBack(nil) }
        else { window.makeKeyAndOrderFront(nil) }
        defer { window.orderOut(nil); window.close() }
        host.layoutSubtreeIfNeeded()
        if verifyGeometry {
            chat.draft = "Compare these notes @sour"
            let request = VNRecognizeTextRequest()
            let deadline = ContinuousClock.now + .seconds(4)
            func line(_ text: String) -> CGRect? {
                request.results?.first {
                    $0.topCandidates(1).first?.string.localizedCaseInsensitiveContains(text) == true
                }?.boundingBox
            }
            repeat {
                try await Task.sleep(for: .milliseconds(50))
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage)).perform([request])
                if line("Source Wood") != nil, line("Compare these notes") != nil { break }
            } while ContinuousClock.now < deadline

            let recognized = request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
            let draft = try XCTUnwrap(line("Compare these notes"), "Draft missing from native render: \(recognized)")
            for name in ["Source Garden", "Source Lake", "Source Orchard", "Source Pond", "Source Trail", "Source Wood"] {
                let row = try XCTUnwrap(line(name), "Proposal missing from native render: \(recognized)")
                XCTAssertGreaterThan(row.minY, draft.maxY, "\(name) should be completely above the draft")
            }
            return
        }

        let welcome = "Ask a question about \(selection.displayName)."
        let welcomeDeadline = ContinuousClock.now + .seconds(2)
        var projectWelcome: AXUIElement?
        repeat {
            host.layoutSubtreeIfNeeded()
            projectWelcome = try sidebarCleanupFindAX(window: window, label: welcome)
            if projectWelcome != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < welcomeDeadline
        XCTAssertNotNil(projectWelcome, "The empty chat must name the project that's already open")

        // A draft update follows the same binding as ordinary typing in the real composer.
        chat.draft = "Inspect @sour"
        let proposalID = "chat.composer.projectMention.proposal.src/source.swift"
        let deadline = ContinuousClock.now + .seconds(4)
        var proposal: AXUIElement?
        repeat {
            host.layoutSubtreeIfNeeded()
            proposal = try sidebarCleanupFindAX(window: window, label: proposalID, role: kAXButtonRole)
            if proposal != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        let button = try XCTUnwrap(proposal, "Typing @sour must offer the file in the open project")
        XCTAssertNil(try sidebarCleanupFindAX(window: window,
            label: "chat.composer.projectMention.proposal.outside/src/source.swift", role: kAXButtonRole))
        XCTAssertTrue(chat.projectChatContext.items.isEmpty)
        XCTAssertTrue(chat.composerAttachments.isEmpty)
        XCTAssertEqual(fixture.owner.filePreview?.state, .idle)
        XCTAssertFalse(workspace.hasChatProjectReadAccess(paneID: target.paneID))
        XCTAssertTrue(library.recentThreads.isEmpty)
        XCTAssertEqual(chat.state, .idle)
        XCTAssertFalse(chat.draft.contains("granted project body"))
        XCTAssertFalse(chat.draft.contains("same name outside the grant"))

        XCTAssertEqual(AXUIElementPerformAction(button, kAXPressAction as CFString), .success)
        XCTAssertEqual(chat.projectChatContext.items.map(\.label), ["src/source.swift"])
        XCTAssertEqual(chat.projectChatContext.selection, selection)
        XCTAssertTrue(chat.composerAttachments.isEmpty)
        XCTAssertEqual(fixture.owner.filePreview?.state, .idle)
        XCTAssertTrue(library.recentThreads.isEmpty)
        XCTAssertEqual(chat.state, .idle)
    }

    private func exerciseHostedSearch(fixture: ProjectSearchTestWindow, root: URL) async throws {
        let workspace = WorkspaceStore()
        workspace.projects = fixture.owner
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        let codeID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
        let tree = try await fixture.open(root: root, paneID: codeID)
        let access = try XCTUnwrap(fixture.owner.selection)
        let library = NativeChatLibraryService(ownerID: fixture.profileID, profile: ContextTestProfile(fixture.profileID),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        workspace.bindChatLibrary(library)
        let target = try XCTUnwrap(workspace.projectChatContextTarget)
        let chat = try XCTUnwrap(workspace.chatStore(for: target.paneID))
        var opened: [ProjectRepositorySearch.Hit] = []
        let view = ProjectTreeView(tree: tree, title: "Repository", rootPath: nil,
            makeDiscovery: { fixture.owner.makeQuickOpenDiscovery(paneID: codeID, purpose: .explorer) },
            onChooseFolder: {}, onShowHidden: { _ in }, onFocus: {}, canReadFile: true,
            onReadDiscoveredFile: { hit, _ in opened.append(hit) },
            onAddSearchContext: { hit, discovery in
                workspace.addProjectChatContext(entry: hit.entry, hit: hit, discovery: discovery,
                    paneID: codeID, owner: fixture.owner, tree: tree, selection: access, target: target)
            }).frame(width: 360, height: 740)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 360, height: 740),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Repository search actions \(UUID())"
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }
        host.layoutSubtreeIfNeeded()

        func element(_ label: String, role: String? = nil) async throws -> AXUIElement {
            let deadline = ContinuousClock.now + .seconds(4)
            repeat {
                if let element = try sidebarCleanupFindAX(window: window, label: label, role: role) {
                    return element
                }
                try await Task.sleep(for: .milliseconds(25))
            } while ContinuousClock.now < deadline
            return try XCTUnwrap(nil, "Expected separately actionable \(role ?? "element"): \(label)")
        }

        func press(_ label: String, role: String = kAXButtonRole) async throws {
            let control = try await element(label, role: role)
            XCTAssertEqual(AXUIElementPerformAction(control, kAXPressAction as CFString), .success)
            try await Task.sleep(for: .milliseconds(25))
        }

        func searchField(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.placeholderString == "Search project…" { return field }
            return view.subviews.lazy.compactMap(searchField(in:)).first
        }

        func query(_ value: String) throws {
            let field = try XCTUnwrap(searchField(in: host))
            XCTAssertTrue(window.makeFirstResponder(field))
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.selectAll(nil)
            editor.insertText(value)
        }

        let cap = "Project context is limited to 8 references. Remove one from Chat to add another."
        try query("caseFile0")
        try await press("Add caseFile0.swift to Chat context")
        XCTAssertEqual(chat.projectChatContext.items.map(\.label), ["caseFile0.swift"])
        XCTAssertTrue(opened.isEmpty)
        try await press("Open caseFile0.swift")
        XCTAssertEqual(opened.map(\.entry.displayName), ["caseFile0.swift"])
        XCTAssertEqual(chat.projectChatContext.items.count, 1)

        try await press("Symbols", role: kAXRadioButtonRole)
        try query("CatalogSymbol0")
        try await press("Add CatalogSymbol0 to Chat context")
        XCTAssertEqual(chat.projectChatContext.items.map(\.label), ["caseFile0.swift", "CatalogSymbol0 · caseFile0.swift:2"])
        XCTAssertEqual(opened.count, 1)
        try await press("Open CatalogSymbol0")
        XCTAssertEqual(opened.map(\.line), [nil, 2])
        XCTAssertEqual(chat.projectChatContext.items.count, 2)

        try await press("Names", role: kAXRadioButtonRole)
        for index in 1...7 {
            try query("caseFile\(index)")
            try await press("Add caseFile\(index).swift to Chat context")
            XCTAssertEqual(chat.projectChatContext.items.count, min(index + 2, 8))
        }
        _ = try await element(cap)
        XCTAssertFalse(chat.projectChatContext.items.contains { $0.label == "caseFile7.swift" })
        XCTAssertEqual(opened.count, 2)
        XCTAssertEqual(chat.state, .idle)
    }

    private func exerciseContext(fixture: ProjectSearchTestWindow, root: URL) async throws {
        let workspace = WorkspaceStore()
        workspace.projects = fixture.owner
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        let codeID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
        let tree = try await fixture.open(root: root, paneID: codeID)
        let access = try XCTUnwrap(fixture.owner.selection)
        let profile = ContextTestProfile(fixture.profileID)
        let library = NativeChatLibraryService(ownerID: fixture.profileID, profile: profile, storage: NativeChatThreadMemoryStorage())
        await library.load()
        workspace.bindChatLibrary(library)
        let target = try XCTUnwrap(workspace.projectChatContextTarget)
        let chat = try XCTUnwrap(workspace.chatStore(for: target.paneID))
        XCTAssertNil(target.threadID)
        chat.draft = "Inspect the code"
        let entry = try XCTUnwrap(tree.loadedRegularFiles.first)

        XCTAssertNotNil(workspace.addProjectChatContext(entry: entry, paneID: UUID(), owner: fixture.owner,
            tree: tree, selection: access, target: target))
        XCTAssertNil(workspace.addProjectChatContext(entry: entry, paneID: codeID, owner: fixture.owner,
            tree: tree, selection: access, target: target))

        let discovery = try XCTUnwrap(fixture.owner.makeQuickOpenDiscovery(paneID: codeID, purpose: .explorer))
        var hits: [ProjectRepositorySearch.Hit] = []
        discovery.startRepositorySearch(query: "FixtureSymbol", mode: .symbols) { results, _ in hits = results }
        await discovery.waitForScan()
        let hit = try XCTUnwrap(hits.first)
        XCTAssertEqual(hit.symbol, "FixtureSymbol")
        XCTAssertEqual(hit.line, 2)
        var forged = hit
        forged.line = 3
        XCTAssertNotNil(workspace.addProjectChatContext(entry: hit.entry, hit: forged, discovery: discovery,
            paneID: codeID, owner: fixture.owner, tree: tree, selection: access, target: target))
        XCTAssertNil(workspace.addProjectChatContext(entry: hit.entry, hit: hit, discovery: discovery,
            paneID: codeID, owner: fixture.owner, tree: tree, selection: access, target: target))
        XCTAssertEqual(chat.projectChatContext.items.map(\.label), ["source.swift", "FixtureSymbol · source.swift:2"])
        XCTAssertEqual(chat.draft, "Inspect the code")
        XCTAssertNil(chat.fileAssistance?.contextPresentation)
        XCTAssertEqual(fixture.owner.filePreview?.state, .idle)
        XCTAssertFalse(workspace.hasChatProjectReadAccess(paneID: target.paneID))

        XCTAssertNil(workspace.insertProjectChatContextInPrompt(selection: access, target: target))
        XCTAssertTrue(chat.draft.contains("FixtureSymbol · source.swift:2"))
        XCTAssertFalse(chat.draft.contains("synthetic file body"))
        XCTAssertTrue(library.recentThreads.isEmpty)
        XCTAssertEqual(chat.state, .idle)

        chat.select(threadID: try await library.createThread().id)
        XCTAssertTrue(chat.projectChatContext.items.isEmpty)
        XCTAssertNotNil(workspace.addProjectChatContext(entry: entry, paneID: codeID, owner: fixture.owner,
            tree: tree, selection: access, target: target))
        let newTarget = try XCTUnwrap(workspace.projectChatContextTarget)
        await discovery.retire().value
        XCTAssertNotNil(workspace.addProjectChatContext(entry: hit.entry, hit: hit, discovery: discovery,
            paneID: codeID, owner: fixture.owner, tree: tree, selection: access, target: newTarget))
        XCTAssertTrue(chat.projectChatContext.items.isEmpty)
    }
}

@MainActor
struct ProjectSearchTestWindow {
    let profileID = LocalProfileID()
    let budget = ProjectResourceBudget()
    let reader: LocalDirectoryReader
    let owner: ProjectWindowStore

    init(metadataRoot: URL) {
        let windowID = UUID()
        let service = ProjectAccessService(storage: ProjectGrantStorage(rootURL: metadataRoot, budget: budget),
            bookmarks: WriteAccessBookmarks(), budget: budget, profileID: profileID)
        let preview = ProjectFilePreviewStore(windowID: windowID, access: service,
            reader: LocalProjectFileContentReader(budget: budget), budget: budget)
        reader = LocalDirectoryReader(budget: budget)
        owner = ProjectWindowStore(windowID: windowID, access: service, reader: reader, budget: budget, filePreview: preview)
    }

    func open(root: URL, paneID: UUID) async throws -> ProjectTreeStore {
        await owner.syncPanes([paneID])
        let request = try XCTUnwrap(owner.chooseFolder())
        owner.pickerCompleted(.success([root]), request: request)
        owner.confirmConsent()
        await owner.waitForOpening()
        let tree = try XCTUnwrap(owner.trees[paneID])
        tree.openRoot()
        await tree.waitForPendingRequests()
        return tree
    }

    func close() async {
        _ = await owner.close()
        await reader.shutdown()
    }
}

private actor ContextTestProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private struct ContextMentionChatPane: View {
    let workspace: WorkspaceStore
    let paneID: UUID
    @FocusState private var focus: PaneKeyboardTarget?
    var body: some View {
        ChatPaneView(workspace: workspace, paneID: paneID, keyboardFocus: $focus, localWorker: nil)
    }
}

private struct ContextMentionVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}
