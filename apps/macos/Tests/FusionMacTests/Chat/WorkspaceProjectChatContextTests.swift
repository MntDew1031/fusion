import AppKit
import ApplicationServices
import Foundation
import FusionCore
import SwiftUI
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
                if let element = try sidebarCleanupFindAX(windowTitle: window.title, label: label, role: role) {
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
