import AppKit
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class NativeAccentColorTests: XCTestCase {
    private typealias Shade = NativeAccentColor.Shade
    private let hard: [UInt32] = [0x000000, 0xffffff, 0xffff00, 0x00ff00, 0x00ffff, 0xff0000, 0x0000ff, 0xff00ff, 0x808080, 0xfff4c2, 0x120018]
    private var choices: [NativeAccentColor] {
        NativeAccentColor.Preset.allCases.map(NativeAccentColor.preset) + hard.map(NativeAccentColor.custom)
    }

    override func tearDown() async throws { NativeAccentStore.shared.choose(.standard) }

    func testTheDefaultIsExactlyTodaysLook() throws {
        NativeAccentStore.shared.choose(.standard)
        for (role, light, dark) in [(Spectrum.accent, 0x0757aa, 0x4caaff), (Spectrum.focus, 0x0757aa, 0x339cff),
                                    (Spectrum.selection, 0xe0e0e0, 0x373737), (Spectrum.primaryButton, 0x1a1c1f, 0xededed),
                                    (Spectrum.primaryButtonText, 0xffffff, 0x181818), (Spectrum.updateButton, 0x6844b0, 0xa78bfa),
                                    (Spectrum.closedProject, 0x5d5d5d, 0xafafaf)] as [(Color, UInt32, UInt32)] {
            XCTAssertEqual(try hex(role, .aqua), light)
            XCTAssertEqual(try hex(role, .darkAqua), dark)
        }
        XCTAssertNil(Spectrum.accentFill)
    }

    func testEveryProjectFolderFollowsAChosenColor() throws {
        NativeAccentStore.shared.choose(.preset(.orange))
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            XCTAssertEqual(try hex(Spectrum.closedProject, name), try hex(Spectrum.accent, name))
        }
    }

    func testEveryChoiceStaysReadableInLightAndDark() {
        let white = Shade(0xffffff)
        for choice in choices {
            for dark in [false, true] {
                let accent = Shade(choice.text(dark: dark)), selection = Shade(choice.selection(dark: dark))
                // Links and icons on the page, the sidebar, menus and a selected row.
                for surface in dark ? [0x181818, 0x1d1d1d, 0x282828, 0x303030, 0x343434] : [0xffffff, 0xf6f6f6, 0xf4f4f4, 0xebebeb] as [UInt32] {
                    XCTAssertGreaterThanOrEqual(accent.contrast(with: Shade(surface)), 4.5, "\(choice) dark \(dark)")
                }
                XCTAssertGreaterThanOrEqual(accent.contrast(with: selection), 4.5, "\(choice) dark \(dark)")
                XCTAssertGreaterThanOrEqual(Shade(dark ? 0xdfdfdf : 0x1a1c1f).contrast(with: selection), 7, "\(choice) dark \(dark)")
            }
            XCTAssertGreaterThanOrEqual(Shade(choice.fill ?? 0).contrast(with: white), 4.5, "\(choice)")
        }
    }

    func testAReadableColorIsUsedAsPicked() {
        XCTAssertEqual(NativeAccentColor.custom(0x7a1f5c).text(dark: false), 0x7a1f5c)
        XCTAssertEqual(NativeAccentColor.custom(0x7a1f5c).fill, 0x7a1f5c)
        XCTAssertEqual(NativeAccentColor.custom(0xffd0e8).text(dark: true), 0xffd0e8)
    }

    func testStatusColorsAndTheLogoDoNotFollowTheAccent() throws {
        let fixed = { [Spectrum.success, Spectrum.warning, Spectrum.danger, Spectrum.info, Spectrum.wordmarkAccent, Spectrum.text] }
        let before = try fixed().flatMap { [try hex($0, .aqua), try hex($0, .darkAqua)] }
        NativeAccentStore.shared.choose(.custom(0xff0000))
        XCTAssertEqual(try fixed().flatMap { [try hex($0, .aqua), try hex($0, .darkAqua)] }, before)
        XCTAssertNotEqual(try hex(Spectrum.accent, .aqua), 0x0757aa)
        XCTAssertEqual(try hex(Spectrum.updateButton, .aqua), NativeAccentColor.custom(0xff0000).fill)
    }

    func testTheChoiceIsSavedAndBadValuesFallBack() throws {
        let suite = "fusion-accent-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = NativeAccentStore(defaults: defaults)
        XCTAssertEqual(store.color, .standard)
        for color in choices {
            store.choose(color)
            XCTAssertEqual(NativeAccentStore(defaults: defaults).color, color)
        }
        store.choose(.standard)
        XCTAssertNil(defaults.object(forKey: NativeAccentColor.storageKey), "The default saves nothing")
        for bad in ["", "rainbow", "#12", "#gggggg", "#1234567", "123456", "#+12345"] {
            defaults.set(bad, forKey: NativeAccentColor.storageKey)
            XCTAssertEqual(NativeAccentStore(defaults: defaults).color, .standard, bad)
        }
    }

    func testAnOpenViewRedrawsWhenTheColorChanges() throws {
        let host = NSHostingView(rootView: Swatch())
        host.appearance = NSAppearance(named: .aqua)
        host.frame = NSRect(x: 0, y: 0, width: 20, height: 20)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        func drawn() throws -> NSColor {
            RunLoop.main.run(until: Date() + 0.05); host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        }
        let before = try drawn()
        XCTAssertGreaterThan(before.blueComponent, before.redComponent)
        NativeAccentStore.shared.choose(.preset(.orange))
        let after = try drawn()
        XCTAssertGreaterThan(after.redComponent, after.blueComponent + 0.3)
    }

    private struct Swatch: View { var body: some View { Rectangle().fill(Spectrum.accent) } }

    private func hex(_ color: Color, _ name: NSAppearance.Name) throws -> UInt32 {
        var value: UInt32 = 0
        try XCTUnwrap(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
            guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
            var shade = Shade(0)
            shade.red = rgb.redComponent; shade.green = rgb.greenComponent; shade.blue = rgb.blueComponent
            value = shade.hex
        }
        return value
    }
}
