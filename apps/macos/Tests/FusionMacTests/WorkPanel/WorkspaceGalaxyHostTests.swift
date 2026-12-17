import AppKit
import FusionCore
import SceneKit
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class WorkspaceGalaxyHostTests: XCTestCase {
    func testWorkPanelTopControlStaysInsideTheViewportAtBothWidths() async throws {
        let workspace = WorkspaceStore()
        workspace.requestPreset(.chatCode)
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 490),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        window.orderFront(nil)
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        container.setGalaxyContent(.init(id: "top-control", makeView: {
            AnyView(WorkPanelMemoryPickerFixture())
        }))
        container.workPanelTabBar.openGalaxyTab()

        func settle() async throws {
            container.configure(workspace: workspace, preferredWidth: 1)
            for _ in 0..<4 {
                container.needsLayout = true
                container.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        func checkTopControl(below minimumY: CGFloat) throws -> CGFloat {
            let viewport = try XCTUnwrap(container.visibleGalaxyFrame)
            XCTAssertGreaterThanOrEqual(viewport.minY, minimumY - 0.5)
            let control = try XCTUnwrap(descendants(container).compactMap { $0 as? NSSegmentedControl }.first {
                $0.segmentCount == 2 && $0.label(forSegment: 0) == "Vault" && $0.label(forSegment: 1) == "Galaxy"
            })
            let frame = control.convert(control.bounds, to: container)
            XCTAssertGreaterThanOrEqual(frame.minY, viewport.minY - 0.5, "The first control must fit below the tab bar")
            XCTAssertLessThanOrEqual(frame.maxY, viewport.maxY + 0.5)
            XCTAssertGreaterThanOrEqual(frame.minX, viewport.minX - 0.5)
            XCTAssertLessThanOrEqual(frame.maxX, viewport.maxX + 0.5)
            let center = container.convert(NSPoint(x: frame.midX, y: frame.midY), to: container.superview)
            let hit = container.hitTest(center)
            XCTAssertTrue(hit === control || hit?.isDescendant(of: control) == true,
                          "The first control must accept a hit at the initial offset")
            return viewport.width
        }

        try await settle()
        let narrow = try checkTopControl(below: container.workPanelTabBar.frame.maxY)
        XCTAssertLessThan(narrow, 280)
        let expand = try XCTUnwrap(container.workPanelTabBar.subviews.compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Expand work panel" })
        expand.performClick(nil)
        try await settle()
        let wide = try checkTopControl(below: container.workPanelTabBar.frame.maxY)
        XCTAssertGreaterThan(wide, narrow)

        workspace.select(.memory)
        try await settle()
        XCTAssertGreaterThan(try checkTopControl(below: container.bounds.minY), wide)
    }

    func testProductionMemoryModeClearsWorkPanelTabBarAtNarrowAndExpandedWidths() async throws {
        let suite = "FusionMemoryHost77H-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("FusionMemoryHost77H-\(UUID().uuidString)", isDirectory: true)
        let root = fixture.appendingPathComponent("Vault", isDirectory: true)
        let witness = fixture.appendingPathComponent("ImportWitness", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("shared", isDirectory: true),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: witness, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.trashItem(at: fixture, resultingItemURL: nil) }
        try Data("Synthetic host geometry note".utf8)
            .write(to: root.appendingPathComponent("shared/Synthetic.md"))
        let profile = LocalProfileID()
        let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: MemoryHost77HBookmarkScope())
        let record = try await bookmarks.remember(root, profile: profile,
                                                  intent: bookmarks.beginIntent(profile), writable: true)
        let lease = NativeMemoryVault.Lease()
        let vault = try NativeMemoryVault(url: root, lease: lease, importWitnessDirectory: witness)
        bookmarks.writableVaults[profile] = (record.id, vault, lease)
        let access = NativeMemoryVaultAccess(bookmarks: bookmarks)
        let editor = NativeMemoryVaultEditorState()
        try await editor.loadVault(access, profile: profile)
        let quit = NativeQuitCoordinator(present: { _, decide in decide(.cancel) })
        let memoryWindowID = UUID(), budget = ProjectResourceBudget()
        let workspace = WorkspaceStore()
        workspace.requestPreset(.chatCode)
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 490),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        window.orderFront(nil)
        defer { window.orderOut(nil); window.close(); _ = workspace.finishNativeClose() }
        container.setGalaxyContent(.init(id: "memory-host-77h", makeView: {
            AnyView(NativeMemoryVaultDestinationView(profileID: profile, windowID: memoryWindowID,
                budget: budget, bookmarks: bookmarks, editorState: editor)
                .environment(quit))
        }))
        container.workPanelTabBar.openGalaxyTab()

        func settle() async throws {
            container.configure(workspace: workspace, preferredWidth: 1)
            for _ in 0..<4 {
                container.needsLayout = true
                container.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
        }

        func memoryModeControl() throws -> NSSegmentedControl {
            try XCTUnwrap(descendants(container).compactMap { $0 as? NSSegmentedControl }.first {
                $0.segmentCount == 2 && $0.label(forSegment: 0) == "Vault" && $0.label(forSegment: 1) == "Galaxy"
            }, "Production fusion.memory.mode segmented control did not mount")
        }

        // NSWindow's content view can be flipped; normalize both frames into
        // content-window coordinates with the origin at the visible top edge.
        func topOriginFrame(of view: NSView) throws -> NSRect {
            let content = try XCTUnwrap(window.contentView)
            let frame = view.convert(view.bounds, to: content)
            return content.isFlipped ? frame : NSRect(x: frame.minX, y: content.bounds.height - frame.maxY,
                                                       width: frame.width, height: frame.height)
        }

        func check(_ phase: String, selected: Int) throws -> CGFloat {
            let host = try XCTUnwrap(container.visibleGalaxyFrame)
            let control = try memoryModeControl()
            let pickerFrame = try topOriginFrame(of: control)
            let tabFrame = try topOriginFrame(of: container.workPanelTabBar)
            let content = try XCTUnwrap(window.contentView)
            let convertedHost = container.convert(host, to: content)
            let hostFrame = content.isFlipped ? convertedHost : NSRect(
                x: convertedHost.minX, y: content.bounds.height - convertedHost.maxY,
                width: convertedHost.width, height: convertedHost.height)
            let center = control.convert(NSPoint(x: control.bounds.midX, y: control.bounds.midY), to: container.superview)
            let hit = container.hitTest(center)
            let hitPicker = hit === control || hit?.isDescendant(of: control) == true
            let clipsChrome = container.workPanelTabBar.clipsToBounds
            print("MEMORY77H \(phase) host=\(NSStringFromRect(hostFrame)) picker=\(NSStringFromRect(pickerFrame)) tab=\(NSStringFromRect(tabFrame)) centerHit=\(hitPicker) chromeClipped=\(clipsChrome)")
            XCTAssertEqual(control.selectedSegment, selected, "Actual Memory mode must follow the picker action")
            XCTAssertGreaterThanOrEqual(pickerFrame.minY, tabFrame.maxY,
                "fusion.memory.mode must stay below the work-panel tab bar in window coordinates")
            XCTAssertLessThanOrEqual(pickerFrame.maxY, hostFrame.maxY + 0.5)
            XCTAssertTrue(clipsChrome, "The tab strip must clip its drawing to the reserved height")
            XCTAssertTrue(hitPicker,
                          "fusion.memory.mode must receive a center hit through the actual host")
            return host.width
        }

        func switchMode(to segment: Int) async throws {
            let control = try memoryModeControl()
            control.selectedSegment = segment
            XCTAssertTrue(control.sendAction(try XCTUnwrap(control.action), to: control.target))
            try await settle()
        }

        try await settle()
        let narrow = try check("narrow-vault", selected: 0)
        XCTAssertLessThan(narrow, 320, "Exercise the work panel's narrowest slot")
        try await switchMode(to: 1)
        _ = try check("narrow-galaxy", selected: 1)
        try await switchMode(to: 0)
        _ = try check("narrow-vault-return", selected: 0)

        let expand = try XCTUnwrap(container.workPanelTabBar.subviews.compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Expand work panel" })
        expand.performClick(nil)
        try await settle()
        let expanded = try check("expanded-vault", selected: 0)
        XCTAssertGreaterThan(expanded, narrow)
        try await switchMode(to: 1)
        _ = try check("expanded-galaxy", selected: 1)
        try await switchMode(to: 0)
        _ = try check("expanded-vault-return", selected: 0)
    }

    func testGalaxyKeepsOneMountedHostWhenMovingBetweenPanelAndFullDestination() async throws {
        let workspace = WorkspaceStore()
        workspace.requestPreset(.chatCode)
        let code = try XCTUnwrap(workspace.layout.workPanel.selectedTabID)
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        let appeared = expectation(description: "Galaxy mounts once")
        appeared.assertForOverFulfill = true
        let disappeared = expectation(description: "Galaxy retires when both presentations close")
        disappeared.assertForOverFulfill = true
        var mountCount = 0
        var retirementCount = 0
        container.setGalaxyContent(.init(id: "fixture-galaxy", makeView: {
            AnyView(Text("Galaxy fixture")
                .onAppear { mountCount += 1; appeared.fulfill() }
                .onDisappear { retirementCount += 1; disappeared.fulfill() })
        }))
        window.orderFront(nil)
        func layout() {
            container.configure(workspace: workspace)
            container.needsLayout = true
            container.layoutSubtreeIfNeeded()
        }

        container.workPanelTabBar.openGalaxyTab()
        layout()
        await fulfillment(of: [appeared], timeout: 3)
        let panel = try XCTUnwrap(container.visibleGalaxyFrame)
        XCTAssertGreaterThan(panel.minX, 0)
        XCTAssertFalse(workspace.isPaneVisible(code))
        XCTAssertTrue(try XCTUnwrap(container.paneHost(for: code)).isHidden)

        workspace.select(.memory)
        layout()
        let full = try XCTUnwrap(container.visibleGalaxyFrame)
        XCTAssertGreaterThan(full.width, panel.width)
        XCTAssertEqual(full.minX, 0, accuracy: 1)
        workspace.select(.chat)
        layout()
        XCTAssertEqual(try XCTUnwrap(container.visibleGalaxyFrame).width, panel.width, accuracy: 1)
        XCTAssertEqual(mountCount, 1)
        XCTAssertEqual(retirementCount, 0)

        container.workPanelTabBar.closeGalaxyTab()
        layout()
        await fulfillment(of: [disappeared], timeout: 3)
        XCTAssertNil(container.visibleGalaxyFrame)
        XCTAssertTrue(workspace.isPaneVisible(code))
        XCTAssertEqual(retirementCount, 1)
    }

    func testProductionMemoryModeRetainsGraphCameraAndFiltersUntilVaultChanges() async throws {
        let fixture = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("FusionMemoryHost77I-\(UUID().uuidString)", isDirectory: true)
        let root = fixture.appendingPathComponent("Vault", isDirectory: true)
        let witness = fixture.appendingPathComponent("ImportWitness", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Notes", isDirectory: true),
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: fixture, resultingItemURL: nil) }
        try FileManager.default.createDirectory(at: witness, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try Data("# First\n[[Second]]\n".utf8).write(to: root.appendingPathComponent("First.md"))
        try Data("# Second\n".utf8).write(to: root.appendingPathComponent("Notes/Second.md"))
        try Data("Ignored fixture".utf8).write(to: root.appendingPathComponent("Notes/Ignored.txt"))

        let suite = "FusionMemoryHost77I-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: MemoryHost77HBookmarkScope())
        let profile = LocalProfileID(), windowID = UUID(), budget = ProjectResourceBudget()
        let record = try await bookmarks.rememberPickedFolder(root, profile: profile, intent: bookmarks.beginIntent(profile))
        let lease = NativeMemoryVault.Lease()
        let vault = try NativeMemoryVault(url: root, lease: lease, importWitnessDirectory: witness)
        bookmarks.writableVaults[profile] = (record.id, vault, lease)
        let editor = NativeMemoryVaultEditorState()
        let runtime = MemoryHostCountingRuntime()
        let session = NativeMemoryGalaxySession(profileID: profile, windowID: windowID, runtime: runtime, budget: budget)
        let store = NativeMemoryGalaxyStore(loader: session)
        let quit = NativeQuitCoordinator(present: { _, decide in decide(.cancel) })
        let workspace = WorkspaceStore()
        workspace.requestPreset(.chatCode)
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 680),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        window.orderFront(nil)
        defer { window.orderOut(nil); window.close(); _ = workspace.finishNativeClose() }
        container.setGalaxyContent(.init(id: "memory-host-77i", makeView: {
            AnyView(NativeMemoryVaultDestinationView(profileID: profile, windowID: windowID,
                budget: budget, bookmarks: bookmarks, editorState: editor, galaxySession: session, galaxyStore: store)
                .environment(quit))
        }))
        container.workPanelTabBar.openGalaxyTab()
        container.configure(workspace: workspace, preferredWidth: 1)

        func settle(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while !condition() && ContinuousClock.now < deadline {
                container.needsLayout = true
                container.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(condition(), "The synthetic Memory host did not settle")
        }
        func modeControl() -> NSSegmentedControl? {
            descendants(container).compactMap { $0 as? NSSegmentedControl }.first {
                $0.segmentCount == 2 && $0.label(forSegment: 0) == "Vault" && $0.label(forSegment: 1) == "Galaxy"
            }
        }
        func switchMode(to segment: Int) throws {
            let control = try XCTUnwrap(modeControl())
            control.selectedSegment = segment
            XCTAssertTrue(control.sendAction(try XCTUnwrap(control.action), to: control.target))
        }
        func scene() -> NativeMemoryGalaxy3DSceneKitView? {
            descendants(container).compactMap { $0 as? NativeMemoryGalaxy3DSceneKitView }.first
        }

        try await settle { editor.vault != nil }
        XCTAssertTrue(editor.isPlainMarkdown)
        let vaultNoteCount = editor.entries.filter { !$0.isFolder }.count
        let scansBeforeGalaxy = await runtime.calls
        XCTAssertEqual(scansBeforeGalaxy, 0)
        editor.isWorking = true
        try await settle { modeControl()?.isEnabled == false }
        editor.isWorking = false
        try await settle { modeControl()?.isEnabled == true }
        try switchMode(to: 1)
        try await settle { store.phase == .ready && store.layout3DCache != nil && scene() != nil }
        XCTAssertEqual(vaultNoteCount, 2)
        XCTAssertEqual(store.result?.noteCount, vaultNoteCount)
        let firstSnapshot = try XCTUnwrap(store.result?.snapshotId)
        let firstPositions = try XCTUnwrap(store.layout3DCache?.layout.positions)
        let firstGeneration = store.selectionGeneration
        let firstScene = try XCTUnwrap(scene())
        store.scopeFilter = .vault
        store.showHierarchy = true
        firstScene.orbit(deltaX: 65, deltaY: 22)
        let savedCamera = try XCTUnwrap(store.camera3D?.pose)
        let savedPosition = try XCTUnwrap(firstScene.pointOfView?.simdPosition)
        let firstScan = await runtime.calls
        XCTAssertEqual(firstScan, 1)

        try switchMode(to: 0)
        try await settle { !firstScene.isPlaying }
        try switchMode(to: 1)
        try await settle { firstScene.isPlaying && !session.isBusy }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(scene() === firstScene)
        XCTAssertEqual(store.selectionGeneration, firstGeneration)
        XCTAssertEqual(store.result?.snapshotId, firstSnapshot)
        XCTAssertEqual(store.layout3DCache?.layout.positions, firstPositions)
        XCTAssertEqual(store.camera3D?.pose, savedCamera)
        XCTAssertEqual(firstScene.pointOfView?.simdPosition, savedPosition)
        XCTAssertEqual(store.scopeFilter, .vault)
        XCTAssertTrue(store.showHierarchy)
        let unchangedSwitchScans = await runtime.calls
        XCTAssertEqual(unchangedSwitchScans, 1)

        try switchMode(to: 0)
        try await settle { !firstScene.isPlaying }
        // Another editor writes directly to the selected folder. No bookmark
        // notification is sent, so the retained revision witness detects it.
        try Data("# Added\n".utf8).write(to: root.appendingPathComponent("Added.md"))
        try switchMode(to: 1)
        try await settle { store.phase == .loading && firstScene.isPlaying }
        XCTAssertEqual(store.result?.snapshotId, firstSnapshot)
        XCTAssertTrue(scene() === firstScene)
        XCTAssertEqual(firstScene.pointOfView?.simdPosition, savedPosition)
        try await settle { store.phase == .ready && store.result?.noteCount == 3 }
        try await Task.sleep(for: .milliseconds(100))
        let changedVaultScans = await runtime.calls
        let maximumConcurrent = await runtime.maximumConcurrent
        XCTAssertEqual(changedVaultScans, 2)
        XCTAssertEqual(maximumConcurrent, 1)
        print("MEMORY77I-HOST vaultNotes=\(vaultNoteCount) initial=\(firstScan) afterSwitch=\(unchangedSwitchScans) afterExternalWrite=\(changedVaultScans) maxConcurrent=\(maximumConcurrent)")
        await session.clearSelection()
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}

private actor MemoryHostCountingRuntime: NativeMemoryGalaxyBuilding {
    private(set) var calls = 0
    private(set) var maximumConcurrent = 0
    private var active = 0

    func build(_ input: MemoryGalaxySnapshotV2, operation: NativeMemoryGalaxyOperation) async throws -> Data {
        calls += 1
        active += 1
        maximumConcurrent = max(active, maximumConcurrent)
        defer { active -= 1 }
        if calls == 2 { try await Task.sleep(for: .milliseconds(250)) }
        var repository = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { repository.deleteLastPathComponent() }
        let locator = StaticNativeRuntimeExecutableLocator(location: .init(
            executableURL: NativeMemoryFixtureNode.executableURL,
            arguments: ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types",
                        "--import=./scripts/register-ts-test-loader.mjs", "apps/macos/Runtime/cli.ts"],
            currentDirectoryURL: repository))
        return try await NativeMemoryGalaxyRuntime(locator: locator).build(input, operation: operation)
    }
}

private struct WorkPanelMemoryPickerFixture: View {
    @State private var selection = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Memory view", selection: $selection) {
                    Text("Vault").tag(0)
                    Text("Galaxy").tag(1)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 240)
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            ScrollView { Color.clear.frame(height: 620) }
        }
    }
}

private struct MemoryHost77HBookmarkScope: SecurityScopedBookmarking {
    func start(_ url: URL) -> Bool { true }
    func stop(_ url: URL) {}
    func createReadOnly(_ url: URL) throws -> Data { Data(url.path.utf8) }
    func createReadWrite(_ url: URL) throws -> Data { Data(url.path.utf8) }
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
        .init(url: URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), isStale: false)
    }
}
