import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeAppIconTests: XCTestCase {
    func testGalaxyIsDefaultAndPreferencePersists() throws {
        let suite = "fusion-app-icon-test-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = AppStorage(wrappedValue: NativeAppIcon.galaxy, NativeAppIcon.storageKey, store: defaults)
        XCTAssertEqual(preference.wrappedValue, .galaxy)
        preference.wrappedValue = .drops
        XCTAssertEqual(defaults.string(forKey: NativeAppIcon.storageKey), "drops")
        XCTAssertEqual(AppStorage(wrappedValue: NativeAppIcon.galaxy,
                                  NativeAppIcon.storageKey, store: defaults).wrappedValue, .drops)
        defaults.set("unknown-future-icon", forKey: NativeAppIcon.storageKey)
        XCTAssertEqual(AppStorage(wrappedValue: NativeAppIcon.galaxy,
                                  NativeAppIcon.storageKey, store: defaults).wrappedValue, .galaxy)
    }

    func testGalaxyResetsDockOverrideAndDropsTracksAppearance() {
        var applied: NSImage?
        var loadedName: String?
        let image = NSImage(size: NSSize(width: 8, height: 8))
        let load: (String) -> NSImage? = { name in loadedName = name; return image }

        NativeAppIcon.apply(.drops, appearance: .system, systemIsDark: false,
                            loadImage: load, setImage: { applied = $0 })
        XCTAssertEqual(loadedName, "FusionDropsLight")
        XCTAssertTrue(applied === image)

        NativeAppIcon.apply(.drops, appearance: .system, systemIsDark: true,
                            loadImage: load, setImage: { applied = $0 })
        XCTAssertEqual(loadedName, "FusionDropsDark")
        XCTAssertTrue(applied === image)

        NativeAppIcon.apply(.drops, appearance: .light, systemIsDark: true,
                            loadImage: load, setImage: { applied = $0 })
        XCTAssertEqual(loadedName, "FusionDropsLight")

        NativeAppIcon.apply(.galaxy, appearance: .dark, systemIsDark: true,
                            loadImage: load, setImage: { applied = $0 })
        XCTAssertNil(applied)
        XCTAssertEqual(NativeAppIcon.galaxy.accessibilityLabel, "Galaxy app icon")
        XCTAssertEqual(NativeAppIcon.drops.accessibilityLabel, "Drops app icon")
    }

    func testAllFourThemeImagesLoadFromResources() {
        for icon in NativeAppIcon.allCases {
            for isDark in [false, true] {
                XCTAssertNotNil(NativeAppIcon.loadImage(named: icon.assetName(isDark: isDark)))
            }
        }
    }

    func testAboutPanelUsesSelectedThemedMark() {
        let image = NSImage(size: NSSize(width: 8, height: 8))
        var loadedName: String?
        let load: (String) -> NSImage? = { name in loadedName = name; return image }

        for (icon, appearance, systemIsDark, expectedName) in [
            (NativeAppIcon.galaxy, NativeAppearance.system, false, "FusionGalaxyLight"),
            (.galaxy, .system, true, "FusionGalaxyDark"),
            (.drops, .system, false, "FusionDropsLight"),
            (.drops, .system, true, "FusionDropsDark"),
            (.drops, .light, true, "FusionDropsLight"),
            (.drops, .dark, false, "FusionDropsDark")
        ] {
            let options = NativeAppIcon.aboutPanelOptions(icon,
                appearance: appearance, systemIsDark: systemIsDark, loadImage: load)
            XCTAssertEqual(loadedName, expectedName)
            XCTAssertTrue(options[.applicationIcon] as? NSImage === image)
        }
    }

    func testAboutPanelIncludesBundledAcknowledgementsWithoutAnIcon() throws {
        let files = FileManager.default
        let fixture = files.temporaryDirectory.appendingPathComponent("FusionNotices-\(UUID()).bundle")
        let contents = fixture.appendingPathComponent("Contents")
        let resources = contents.appendingPathComponent("Resources")
        try files.createDirectory(at: resources, withIntermediateDirectories: true)
        defer { try? files.trashItem(at: fixture, resultingItemURL: nil) }
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.fusion.test.notices"],
                                                      format: .xml, options: 0)
        try info.write(to: contents.appendingPathComponent("Info.plist"))
        let notice = "Fixture component — MIT\nCopyright (c) Fixture Author\n"
        try notice.write(to: resources.appendingPathComponent("THIRD-PARTY-NOTICES.md"), atomically: true, encoding: .utf8)

        let options = NativeAppIcon.aboutPanelOptions(.galaxy, appearance: .light, systemIsDark: false,
            loadImage: { _ in nil }, bundle: try XCTUnwrap(Bundle(url: fixture)))

        XCTAssertEqual((options[.credits] as? NSAttributedString)?.string, "Acknowledgements\n\n" + notice)
        XCTAssertNil(options[.applicationIcon])
    }
}

@MainActor
final class NativeAppIconPickerAXTests: XCTestCase {
    func testBothIconChoicesExposeRadioButtonLabels() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let host = NSHostingView(rootView: NativeAppIconPicker(selection: .constant(.galaxy)))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 500, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Fusion app icon picker \(UUID())"
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        // The hosted child's window and SwiftUI AX subtree publish asynchronously.
        let deadline = ContinuousClock.now + .seconds(5)
        var firstRadio: AXUIElement?
        repeat {
            firstRadio = try sidebarCleanupFindAX(windowTitle: window.title, label: nil,
                                                role: kAXRadioButtonRole)
            if firstRadio == nil { try await Task.sleep(for: .milliseconds(20)) }
        } while firstRadio == nil && ContinuousClock.now < deadline
        if firstRadio == nil {
            let publishedWindow = try sidebarCleanupFindAX(windowTitle: window.title,
                label: window.title, role: kAXWindowRole)
            XCTFail(publishedWindow == nil ? "Hosted icon window was absent from AXWindows"
                : "Hosted icon window was visible in AX without a radio control")
            return
        }
        for label in ["Galaxy app icon", "Drops app icon"] {
            XCTAssertNotNil(try sidebarCleanupFindAX(windowTitle: window.title,
                label: label, role: kAXRadioButtonRole), "Missing radio button: \(label)")
        }
    }
}
