import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeQuitReviewHostingTests: XCTestCase {
    func testSelectableTranscriptRemainsIdleDuringQuitReviewAndSaveSettles() async throws {
        _ = NSApplication.shared
        let content = QuitTranscriptHost(rootView: ScrollView {
            Text(String(repeating: "Synthetic transcript paragraph with selectable text.\n", count: 600))
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding()
        })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = content
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))
        let delegate = NativeApplicationDelegate()
        let owner = NSObject()
        var dirty = true, saved = false, finished = false, reply: Bool?
        delegate.quitCoordinator.register(id: UUID(), owner: owner, prepare: {
            NativeQuitPreparation(hasUnsavedChanges: dirty, isCurrent: { true }, freeze: { true },
                cancel: {}, drain: { !dirty }, finish: { finished = true },
                save: { dirty = false; saved = true; return true })
        })
        var startPasses: Int?, measuredPasses: Int?, usedNestedModal = false, foundReview = false
        let timer = Timer(timeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated {
                let review = window.attachedSheet ?? NSApp.modalWindow
                guard let review else { return }
                foundReview = true
                usedNestedModal = usedNestedModal || NSApp.modalWindow != nil
                guard let start = startPasses else { startPasses = content.layoutPasses; return }
                measuredPasses = content.layoutPasses - start
                if NSApp.modalWindow != nil { NSApp.stopModal(withCode: .alertThirdButtonReturn) }
                else { Self.button("Save", in: review.contentView)?.performClick(nil) }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        XCTAssertEqual(delegate.quitCoordinator.requestTermination { reply = $0 }, .terminateLater)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while reply == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(foundReview)
        XCTAssertFalse(usedNestedModal, "Quit review must not start a nested AppKit modal event loop")
        // Twenty layouts per second permits initial sheet/accessibility settling but rejects a sustained display-rate loop.
        let passes = try XCTUnwrap(measuredPasses)
        print("Quit review hosted layout passes over one second: \(passes)")
        XCTAssertLessThanOrEqual(passes, 20)
        XCTAssertEqual(reply, true)
        XCTAssertTrue(saved)
        XCTAssertFalse(dirty)
        delegate.quitCoordinator.applicationWillTerminate()
        XCTAssertTrue(finished)
    }

    func testHostedCancelAndDontSaveKeepTheirDistinctSemantics() async throws {
        _ = NSApplication.shared
        for title in ["Cancel", "Discard"] {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            let delegate = NativeApplicationDelegate(), owner = NSObject()
            var saved = false, drained = false, reply: Bool?
            delegate.quitCoordinator.register(id: UUID(), owner: owner, prepare: {
                NativeQuitPreparation(hasUnsavedChanges: true, isCurrent: { true }, freeze: { true },
                    cancel: {}, drain: { drained = true; return true },
                    save: { saved = true; return true })
            })
            XCTAssertEqual(delegate.quitCoordinator.requestTermination { reply = $0 }, .terminateLater)
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while window.attachedSheet == nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let sheet = try XCTUnwrap(window.attachedSheet)
            try XCTUnwrap(Self.button(title, in: sheet.contentView)).performClick(nil)
            while reply == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(reply, title == "Discard")
            XCTAssertEqual(drained, title == "Discard")
            XCTAssertFalse(saved)
        }
    }

    func testKeepFromTerminalPopOutReviewsInItsWorkspaceAndRetainsBeforeClosing() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main?.visibleFrame)
        let parent = NSWindow(contentRect: NSRect(origin: screen.origin, size: NSSize(width: 700, height: 500)),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        let frame = try XCTUnwrap(WorkspacePaneFrame(x: screen.minX, y: screen.minY, width: 500, height: 400))
        let popup = try XCTUnwrap(NativeWorkbenchPaneWindow(frame: frame, parent: parent, visibleScreens: [screen]))
        parent.makeKeyAndOrderFront(nil)
        popup.makeKeyAndOrderFront(nil)
        defer { popup.close(); parent.close() }
        XCTAssertTrue(NativeApplicationDelegate.quitReviewParent(for: popup, mainWindow: nil) === parent)

        let delegate = NativeApplicationDelegate(), owner = NSObject()
        var kept = false, saved = false, reply: Bool?
        delegate.quitCoordinator.register(id: UUID(), owner: owner, prepare: {
            NativeQuitPreparation(hasUnsavedChanges: true,
                isCurrent: { popup.attachedSheet == nil }, freeze: { kept },
                cancel: {}, drain: { kept }, save: { saved = true; return true },
                keep: { kept = true; return true })
        })
        XCTAssertEqual(delegate.quitCoordinator.requestTermination { reply = $0 }, .terminateLater)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while parent.attachedSheet == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(popup.attachedSheet)
        try XCTUnwrap(Self.button("Keep", in: parent.attachedSheet?.contentView)).performClick(nil)
        while reply == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(reply, true)
        XCTAssertTrue(kept)
        XCTAssertFalse(saved)
    }

    private static func button(_ title: String, in view: NSView?) -> NSButton? {
        guard let view else { return nil }
        if let button = view as? NSButton, button.title == title { return button }
        return view.subviews.lazy.compactMap { button(title, in: $0) }.first
    }
}

@MainActor
private final class QuitTranscriptHost<Content: View>: NSHostingView<Content> {
    var layoutPasses = 0
    override func layout() { layoutPasses += 1; super.layout() }
}
