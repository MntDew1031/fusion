import AppKit
import SwiftUI

@main @MainActor
struct FusionProjectAccessFixture {
    static func main() {
        let app = NSApplication.shared
        let delegate = FixtureApplicationDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
        withExtendedLifetime(delegate) {}
    }
}

/// A single explicitly owned NSWindow makes close/quit wait for serialized scope
/// cleanup. A probe in progress cannot be interrupted by the fixture's controls.
@MainActor
final class FixtureApplicationDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow?
    private var controller: FixtureController?
    private var closing = false
    private var allowWindowClose = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let input = Bundle.main.url(forResource: "FixtureInput", withExtension: "plist")
            .flatMap { try? Data(contentsOf: $0) }.flatMap { try? FixtureInput(data: $0) }
        let controller = FixtureController(input: input)
        self.controller = controller
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Fusion Project Access Fixture"
        window.isReleasedWhenClosed = false; window.delegate = self
        window.contentView = NSHostingView(rootView: FixtureView(controller: controller) { [weak window] in
            controller.pick(in: window)
        })
        self.window = window
        let menu = NSMenu()
        let item = NSMenuItem(); menu.addItem(item)
        let appMenu = NSMenu(); item.submenu = appMenu
        appMenu.addItem(withTitle: "Quit Fixture", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        NSApplication.shared.mainMenu = menu
        window.center(); window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if allowWindowClose { return true }
        guard !closing, let controller else { NSSound.beep(); return false }
        closing = true
        let barrier = controller.beginClosing()
        Task {
            if await barrier.value { allowWindowClose = true; sender.close() }
            else { closing = false }
        }
        return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if allowWindowClose { return .terminateNow }
        guard !closing, let controller else { NSSound.beep(); return .terminateCancel }
        closing = true
        let barrier = controller.beginClosing()
        Task {
            let complete = await barrier.value
            allowWindowClose = complete
            if !complete { closing = false }
            sender.reply(toApplicationShouldTerminate: complete)
        }
        return .terminateLater
    }
}
