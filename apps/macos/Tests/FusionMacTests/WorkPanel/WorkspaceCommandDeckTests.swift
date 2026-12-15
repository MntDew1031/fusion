import AppKit
import ApplicationServices
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class WorkspaceCommandDeckTests: XCTestCase {
    func testSearchMatchesWordsAndShortcutsWithoutHidingDisabledActions() {
        let actions = [
            WorkspaceDeckAction(title: "Quick Open File", shortcut: .quickOpen, isEnabled: false, run: {}),
            WorkspaceDeckAction(title: "Profile and Account Settings", run: {}),
            WorkspaceDeckAction(title: "Notifications Settings", run: {}),
        ]
        XCTAssertEqual(WorkspaceDeckAction.matches(actions, query: "file quick").map(\.title), ["Quick Open File"])
        XCTAssertEqual(WorkspaceDeckAction.matches(actions, query: "⌘P").map(\.isEnabled), [false])
        XCTAssertEqual(WorkspaceDeckAction.matches(actions, query: "settings").count, 2)
        XCTAssertTrue(WorkspaceDeckAction.matches(actions, query: "browser").isEmpty)
    }

    func testProductionDeckUsesMenuBindingsAndKeepsProblemsUnbound() throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        let actions = WorkspaceCommands.commandDeckActions(for: workspace,
            openSettings: { _ in }, openNewWindow: {})
        let bound = actions.compactMap { action in action.shortcut.map { (action.title, $0) } }
        XCTAssertFalse(bound.isEmpty)
        for (title, shortcut) in bound {
            XCTAssertEqual(shortcut.scope, .workspace, title)
            XCTAssertTrue(WorkspaceDeckAction.matches(actions, query: shortcut.hint).contains { $0.title == title })
        }
        XCTAssertEqual(WorkspaceDeckAction.matches(actions, query: "⇧⌘M").map(\.title), ["Choose Model…"])
        let problems = try XCTUnwrap(actions.first { $0.title == "Show Problems" })
        XCTAssertNil(problems.shortcut)
    }

    func testShortcutScopesKeepExistingBindingsAndHaveNoDuplicateKeys() {
        for (scope, shortcuts) in Dictionary(grouping: WorkspaceShortcut.allCases, by: \.scope) {
            XCTAssertEqual(Set(shortcuts.map(\.hint)).count, shortcuts.count, "\(scope)")
        }
        XCTAssertEqual(WorkspaceShortcut.newChat.hint, "⌘N")
        XCTAssertEqual(WorkspaceShortcut.commandDeck.hint, "⇧⌘K")
        XCTAssertEqual(WorkspaceShortcut.projectTools.hint, "⇧⌘P")
        XCTAssertEqual(WorkspaceShortcut.galaxyPrevious.hint, "⌘K")
        XCTAssertEqual(WorkspaceShortcut.galaxyNext.hint, "⌘J")
        XCTAssertEqual(WorkspaceShortcut.format.hint, "⌥⇧F")
        let workspaceHints = Set(WorkspaceShortcut.allCases.filter { $0.scope == .workspace }.map(\.hint))
        let galaxyHints = Set(WorkspaceShortcut.allCases.filter { $0.scope == .galaxy }.map(\.hint))
        XCTAssertTrue(workspaceHints.isDisjoint(with: galaxyHints))
    }

    func testSheetDismissalRestoresExactResponderBeforeRunningCommand() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 430),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let origin = NSTextView(frame: NSRect(x: 12, y: 12, width: 150, height: 100))
        try XCTUnwrap(window.contentView).addSubview(origin)
        window.makeKeyAndOrderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(origin))
        let deck = WorkspaceCommandDeck()
        let executed = expectation(description: "The action runs after the originating focus returns")
        let action = WorkspaceDeckAction(title: "Fixture action") {
            XCTAssertTrue(window.firstResponder === origin)
            XCTAssertNil(window.attachedSheet)
            executed.fulfill()
        }
        XCTAssertTrue(deck.present(in: window, actions: [action]))
        XCTAssertFalse(deck.present(in: window, actions: [action]))
        deck.dismiss(action: action)
        await fulfillment(of: [executed], timeout: 3)
        XCTAssertNil(deck.panel)
    }

    func testSettingsDestinationIsConsumedOnce() {
        let router = NativeSettingsWorkspaceRouter()
        router.requestSettingsTab(.notifications)
        XCTAssertEqual(router.consumeSettingsTab(), .notifications)
        XCTAssertNil(router.consumeSettingsTab())
    }

    func testProductionDeckFindsRunLedgerUtility() {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        let actions = WorkspaceCommands.commandDeckActions(for: workspace,
            openSettings: { _ in }, openNewWindow: {})
        XCTAssertEqual(WorkspaceDeckAction.matches(actions, query: "run ledger").map(\.title),
                       ["Open Run Ledger"])
    }

    func testRunLedgerDeckActionRoutesToExistingExecutionHistoryOnlyWhenLibraryReady() async {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        XCTAssertFalse(workspace.canShowRunLedger)
        workspace.requestRunLedger()
        XCTAssertFalse(workspace.isRunLedgerPresented)

        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: CommandDeckProfile(owner: owner),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        workspace.bindChatLibrary(library)

        let action = WorkspaceCommands.runLedgerDeckAction(for: workspace)
        XCTAssertEqual(action.title, "Open Run Ledger")
        XCTAssertTrue(action.isEnabled)
        XCTAssertEqual(WorkspaceDeckAction.matches([action], query: "run ledger").count, 1)
        action.run()
        XCTAssertTrue(workspace.isRunLedgerPresented)
        workspace.dismissRunLedger()
        XCTAssertFalse(workspace.isRunLedgerPresented)
    }

    func testRunLedgerPaletteDarkAndLightTenthScaleCapture() async throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_74B_PALETTE_CAPTURES"],
              DisposableTestRoot.isCapturePath(path, prefix: "fusion-74b-palette-") else {
            throw XCTSkip("Set FUSION_74B_PALETTE_CAPTURES to a fresh disposable capture directory")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: CommandDeckProfile(owner: owner),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        workspace.bindChatLibrary(library)
        let action = WorkspaceCommands.runLedgerDeckAction(for: workspace)
        XCTAssertTrue(action.isEnabled)

        for scheme: ColorScheme in [.dark, .light] {
            let size = CGSize(width: 460, height: 410)
            let host = NSHostingView(rootView: WorkspaceCommandDeckView(actions: [action],
                select: { _ in }, cancel: {}).environment(\.colorScheme, scheme))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Command Deck Run Ledger fixture \(UUID().uuidString)"
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.close() }
            let application = AXUIElementCreateApplication(getpid())
            _ = AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            try await Task.sleep(for: .milliseconds(250))
            host.layoutSubtreeIfNeeded()
            _ = window.accessibilityChildren()
            let actionButton = try sidebarCleanupFindAX(windowTitle: window.title,
                label: "Open Run Ledger", role: kAXButtonRole)
            XCTAssertNotNil(actionButton, "The captured palette must expose the action to accessibility")
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
                pixelsWide: 46, pixelsHigh: 41, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.size = size
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let name = scheme == .dark ? "run-ledger-palette-dark-0.1.png" : "run-ledger-palette-light-0.1.png"
            let target = root.appendingPathComponent(name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path), "Use a fresh evidence directory")
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: target, options: .withoutOverwriting)
        }
    }
}

private actor CommandDeckProfile: NativeDeviceProfileProviding {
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
