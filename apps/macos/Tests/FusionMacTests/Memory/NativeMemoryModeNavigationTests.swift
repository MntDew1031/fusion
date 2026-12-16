import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class NativeMemoryModeNavigationTests: XCTestCase {
    func testMemoryUsesDestinationNameAndModeHints() throws {
        XCTAssertEqual(NavigationDestination.memory.title, "Memory")
        var package = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { package.deleteLastPathComponent() }
        let view = try String(contentsOf: package.appendingPathComponent(
            "Sources/FusionMac/Views/Memory/NativeMemoryVaultView.swift"), encoding: .utf8)
        XCTAssertTrue(view.contains("Your Markdown notes"))
        XCTAssertTrue(view.contains("Connections between notes"))
    }

    func testVaultGalaxyRoundTripKeepsOpenNoteAndEditorScroll() async throws {
        // Workspace roots are opened without following symlinks. Use the same
        // physical synthetic volume as the recovery fixtures when available.
        let fixtureBase = URL(fileURLWithPath:
            ProcessInfo.processInfo.environment["FUSION_AGENT_RECOVERY_VOLUME"] ?? "/private/tmp",
            isDirectory: true).resolvingSymlinksInPath()
        let fixture = fixtureBase.appendingPathComponent("FusionMemoryRoundTrip-\(UUID().uuidString)", isDirectory: true)
        let folder = fixture.appendingPathComponent("Vault", isDirectory: true)
        let witness = fixture.appendingPathComponent("Witness", isDirectory: true)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? FileManager.default.trashItem(at: fixture, resultingItemURL: nil) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: witness, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let name = "Synthetic route.md"
        let note = (1...180).map { "Synthetic route line \($0)" }.joined(separator: "\n")
        try Data(note.utf8).write(to: folder.appendingPathComponent(name))

        let suite = "fusion.memory.round-trip.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: SyntheticVaultBookmarkScope())
        let access = NativeMemoryVaultAccess(bookmarks: bookmarks, importWitnessDirectory: witness)
        let profile = LocalProfileID(), windowID = UUID(), budget = ProjectResourceBudget()
        try await access.choose(folder, profile: profile)
        let editor = NativeMemoryVaultEditorState()
        try await editor.loadVault(access, profile: profile)
        XCTAssertTrue(editor.isPlainMarkdown)
        try await editor.open(name, in: try XCTUnwrap(editor.vault))

        let quit = NativeQuitCoordinator(present: { _, decide in decide(.cancel) })
        let session = NativeMemoryGalaxySession(profileID: profile, windowID: windowID,
            runtime: RoundTripFixtureRuntime(), budget: budget)
        let host = NSHostingView(rootView: NativeMemoryVaultDestinationView(profileID: profile, windowID: windowID,
            budget: budget, bookmarks: bookmarks, editorState: editor, galaxySession: session).environment(quit))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 570),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.close() }

        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func control() -> NSSegmentedControl? {
            descendants(host).compactMap { $0 as? NSSegmentedControl }.first {
                $0.segmentCount == 2 && $0.label(forSegment: 0) == "Vault" && $0.label(forSegment: 1) == "Galaxy"
            }
        }
        func viewport() -> NSScrollView? {
            descendants(host).compactMap { $0 as? NSTextView }
                .first { $0.string == note }?.enclosingScrollView
        }
        func settle(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            repeat {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            } while !condition() && ContinuousClock.now < deadline
            XCTAssertTrue(condition())
        }
        func switchMode(to segment: Int) async throws {
            let picker = try XCTUnwrap(control())
            picker.selectedSegment = segment
            XCTAssertTrue(picker.sendAction(try XCTUnwrap(picker.action), to: picker.target))
            try await settle { control()?.selectedSegment == segment }
        }

        try await settle { viewport() != nil && control()?.isEnabled == true }
        let initial = try XCTUnwrap(viewport())
        let clip = initial.contentView
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: 800))
        initial.reflectScrolledClipView(clip)
        let savedY = clip.bounds.minY
        XCTAssertGreaterThan(savedY, 400)

        try await switchMode(to: 1)
        try await switchMode(to: 0)
        try await settle { viewport() != nil }
        XCTAssertEqual(editor.selectedPath, name)
        XCTAssertEqual(editor.editorText, note)
        XCTAssertEqual(try XCTUnwrap(viewport()).contentView.bounds.minY, savedY, accuracy: 1)
        await session.clearSelection()
    }
}

private struct RoundTripFixtureRuntime: NativeMemoryGalaxyBuilding {
    func build(_ input: MemoryGalaxySnapshotV2, operation: NativeMemoryGalaxyOperation) async throws -> Data {
        throw NativeMemoryGalaxyError.unavailable
    }
}
