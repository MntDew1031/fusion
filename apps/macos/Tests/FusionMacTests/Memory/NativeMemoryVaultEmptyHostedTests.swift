import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

/// The real Memory pane hosted with a synthetic profile and no selected folder.
@MainActor final class NativeMemoryVaultEmptyHostedTests: XCTestCase {
    func testEmptyVaultExplainsItselfWithOneChoiceAndNoUnavailableActions() async throws {
        let suite = "fusion.memory.empty.hosted.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = LocalProfileID()
        let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: SyntheticVaultBookmarkScope())
        let editor = NativeMemoryVaultEditorState()
        let window = host(profile: profile, bookmarks: bookmarks, editor: editor)
        defer { window.orderOut(nil); window.close() }

        let elements = try await settledElements(in: window)
        XCTAssertNil(bookmarks.record(profile))
        XCTAssertNil(editor.vault)
        let text = elements.compactMap(\.label).joined(separator: " ")
        XCTAssertTrue(text.contains("Notes Fusion and your models can read, kept in a folder you choose."), text)
        XCTAssertFalse(text.contains("Shared, Workspaces, Handoffs and Galaxy"), text)
        let identifiers = elements.compactMap(\.identifier)
        XCTAssertEqual(identifiers.filter { ["fusion.memory.vault.choose", "fusion.memory.vault.chooseEmpty"].contains($0) }.count,
                       1, "The empty pane should offer one folder choice")
        for hidden in ["fusion.memory.vault.refresh", "fusion.memory.vault.transfer", "fusion.memory.vault.recovery"] {
            XCTAssertFalse(identifiers.contains(hidden), "Unavailable control remains visible: \(hidden)")
        }
        XCTAssertFalse(identifiers.contains("fusion.memory.vault.allowEditing"))
    }

    func testLegacyReadOnlySelectionKeepsItsSeparateAllowEditingPath() async throws {
        let suite = "fusion.memory.legacy.hosted.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = LocalProfileID()
        let record = NativeMemoryGalaxyBookmarks.Record(version: 1, profileID: profile, id: UUID(),
            bookmark: Data("synthetic-legacy-bookmark".utf8), path: "/private/tmp")
        defaults.set(try JSONEncoder().encode(record), forKey: NativeMemoryGalaxyBookmarks.key(profile))
        let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: SyntheticVaultBookmarkScope())
        bookmarks.load(profile)
        XCTAssertEqual(bookmarks.record(profile)?.version, 1)
        let window = host(profile: profile, bookmarks: bookmarks, editor: NativeMemoryVaultEditorState())
        defer { window.orderOut(nil); window.close() }

        let identifiers = try await settledElements(in: window).compactMap(\.identifier)
        XCTAssertEqual(identifiers.filter { $0 == "fusion.memory.vault.allowEditing" }.count, 1)
        for absent in ["fusion.memory.vault.choose", "fusion.memory.vault.chooseEmpty",
                       "fusion.memory.vault.refresh", "fusion.memory.vault.transfer", "fusion.memory.vault.recovery"] {
            XCTAssertFalse(identifiers.contains(absent), "The legacy path exposed \(absent)")
        }
    }

    private func host(profile: LocalProfileID, bookmarks: NativeMemoryGalaxyBookmarks,
                      editor: NativeMemoryVaultEditorState) -> NSWindow {
        _ = NSApplication.shared
        let quit = NativeQuitCoordinator(present: { _, decide in decide(.cancel) })
        let hosted = NSHostingView(rootView: NativeMemoryVaultView(profileID: profile, bookmarks: bookmarks,
            editorState: editor, firstNoteRecord: .constant(nil), isActive: true)
            .environment(quit).frame(width: 840, height: 560))
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 840, height: 560),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosted
        window.orderFront(nil)
        return window
    }

    private struct Element {
        let identifier: String?
        let label: String?
    }

    private func settledElements(in window: NSWindow) async throws -> [Element] {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            let elements = accessibilityElements(in: window)
            if elements.contains(where: { $0.identifier == "fusion.memory.vault" }) &&
                elements.contains(where: { $0.identifier == "fusion.memory.vault.allowEditing" ||
                    $0.label?.contains("No writable vault chosen") == true ||
                    $0.label?.contains("Notes Fusion and your models can read") == true }) {
                return elements
            }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        return accessibilityElements(in: window)
    }

    private func accessibilityElements(in root: Any) -> [Element] {
        var pending: [Any] = [root]
        var visited = Set<ObjectIdentifier>()
        var elements: [Element] = []
        while let node = pending.popLast() {
            guard let accessible = node as? NSAccessibilityProtocol else { continue }
            guard visited.insert(ObjectIdentifier(accessible as AnyObject)).inserted else { continue }
            if visited.count > 10_000 { XCTFail("Hosted Memory accessibility tree did not settle"); break }
            let value = accessible.accessibilityValue()
            let valueText = (value as? String) ?? (value as? NSAttributedString)?.string
            elements.append(.init(identifier: accessible.accessibilityIdentifier(),
                                  label: [accessible.accessibilityLabel(), valueText].compactMap { $0 }.joined(separator: " ")))
            pending.append(contentsOf: accessible.accessibilityChildren() ?? [])
        }
        return elements
    }
}
