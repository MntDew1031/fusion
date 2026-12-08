import AppKit
import XCTest
@testable import FusionMac

@MainActor
final class NativeBrowserAuthenticationTests: XCTestCase {
    func testCreatedSessionReusesNormalBrowserSessions() {
        let session = NativeBrowserAuthentication.makeSession(url: URL(string: "https://fusion.example/native/auth/authorize")!,
            callbackScheme: "com.obsidian-raven.fusion.mac.dev", completion: { _, _ in })
        XCTAssertFalse(session.prefersEphemeralWebBrowserSession, "Sign-in must reuse the browser session instead of forcing private browsing.")
    }

    func testInactiveApplicationUsesVisibleEligibleOwnedWindow() {
        _ = NSApplication.shared
        let hidden = BrowserAnchorFixtureWindow(visible: false)
        let minimized = BrowserAnchorFixtureWindow(minimized: true)
        let auxiliary = BrowserAnchorFixtureWindow(keyCapable: false)
        let sheet = BrowserAnchorFixtureWindow(sheet: true)
        let account = BrowserAnchorFixtureWindow()
        let windows = [hidden, minimized, auxiliary, sheet, account]
        XCTAssertTrue(NativeBrowserAuthentication.presentationWindow(key: nil, main: nil, windows: windows) === account)
    }

    func testExistingKeyAndMainWindowPriorityIsPreserved() {
        _ = NSApplication.shared
        let key = BrowserAnchorFixtureWindow()
        let main = BrowserAnchorFixtureWindow()
        let other = BrowserAnchorFixtureWindow()
        XCTAssertTrue(NativeBrowserAuthentication.presentationWindow(key: key, main: main, windows: [other]) === key)
        XCTAssertTrue(NativeBrowserAuthentication.presentationWindow(key: nil, main: main, windows: [other]) === main)
    }

    func testFallbackCannotChooseUnavailableWindows() {
        _ = NSApplication.shared
        let windows = [BrowserAnchorFixtureWindow(visible: false), BrowserAnchorFixtureWindow(minimized: true),
                       BrowserAnchorFixtureWindow(keyCapable: false), BrowserAnchorFixtureWindow(sheet: true)]
        XCTAssertNil(NativeBrowserAuthentication.presentationWindow(key: nil, main: nil, windows: windows))
        XCTAssertNil(NativeBrowserAuthentication.presentationWindow(key: nil, main: nil, windows: []))
    }
}

// Unshown fixtures: no window activation, ordering, or browser session is involved.
@MainActor
private final class BrowserAnchorFixtureWindow: NSWindow {
    private let fixtureVisible: Bool
    private let fixtureMinimized: Bool
    private let fixtureKeyCapable: Bool
    private let fixtureSheet: Bool

    init(visible: Bool = true, minimized: Bool = false, keyCapable: Bool = true, sheet: Bool = false) {
        fixtureVisible = visible
        fixtureMinimized = minimized
        fixtureKeyCapable = keyCapable
        fixtureSheet = sheet
        super.init(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
    }

    override var isVisible: Bool { fixtureVisible }
    override var isMiniaturized: Bool { fixtureMinimized }
    override var canBecomeKey: Bool { fixtureKeyCapable }
    override var isSheet: Bool { fixtureSheet }
}
