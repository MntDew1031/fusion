import AppKit
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeAppearanceTests: XCTestCase {
    func testWorkspaceSurfacesUseSpecifiedOpaqueSRGBRoles() throws {
        let roles: [(Color, UInt32, UInt32)] = [
            (Spectrum.sidebar, 0xf6f6f6, 0x1d1d1d),
            (Spectrum.rail, 0xfcfcfc, 0x242424),
            (Spectrum.canvas, 0xffffff, 0x181818),
            (Spectrum.contextPanel, 0xffffff, 0x282828),
            (Spectrum.composer, 0xffffff, 0x282828),
            (Spectrum.selection, 0xe0e0e0, 0x373737),
            (Spectrum.menu, 0xffffff, 0x303030),
            (Spectrum.text, 0x1a1c1f, 0xdfdfdf)
        ]
        for (role, light, dark) in roles {
            try assertColor(role, equals: light, appearance: .aqua)
            try assertColor(role, equals: dark, appearance: .darkAqua)
        }
        for (role, light, dark) in [(Spectrum.separator, 0.10, 0.12),
                                    (Spectrum.subtleSeparator, 0.05, 0.06),
                                    (Spectrum.strongSeparator, 0.15, 0.20)] {
            try assertColor(role, equals: 0x000000, alpha: light, appearance: .aqua)
            try assertColor(role, equals: 0xffffff, alpha: dark, appearance: .darkAqua)
        }
        for scheme: NSAppearance.Name in [.aqua, .darkAqua] {
            XCTAssertEqual(try resolve(NSColor(WorkspacePaneRole.primary.background), appearance: scheme),
                           try resolve(NSColor(Spectrum.canvas), appearance: scheme))
            XCTAssertEqual(try resolve(NSColor(WorkspacePaneRole.contextual.background), appearance: scheme),
                           try resolve(NSColor(Spectrum.contextPanel), appearance: scheme))
        }
    }

    func testSystemResolvesTheApplicationAppearanceAfterAnExplicitLightChoice() throws {
        let app = NSApplication.shared
        let prior = app.appearance
        defer { app.appearance = prior }
        app.appearance = try XCTUnwrap(NSAppearance(named: .darkAqua))
        XCTAssertEqual(NativeAppearance.light.colorScheme, .light)
        XCTAssertEqual(NativeAppearance.system.colorScheme, .dark)
        app.appearance = try XCTUnwrap(NSAppearance(named: .aqua))
        XCTAssertEqual(NativeAppearance.dark.colorScheme, .dark)
        XCTAssertEqual(NativeAppearance.system.colorScheme, .light)
    }


    func testSystemAppearanceTracksAChangeWithoutBeingRecreated() async throws {
        let app = NSApplication.shared
        let prior = app.appearance
        defer { app.appearance = prior }
        app.appearance = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let system = NativeSystemAppearance()
        XCTAssertEqual(system.colorScheme, .dark)

        app.appearance = try XCTUnwrap(NSAppearance(named: .aqua))
        let deadline = ContinuousClock.now + .seconds(2)
        while system.colorScheme != .light && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(system.colorScheme, .light)
    }

    func testPreferencePersistsAndSystemFollowsMacOS() throws {
        let suite = "fusion-appearance-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = AppStorage(wrappedValue: NativeAppearance.system, NativeAppearance.storageKey, store: defaults)
        let ambient = NativeAppearance.system.colorScheme
        XCTAssertEqual(preference.wrappedValue.colorScheme, ambient)
        preference.wrappedValue = .light
        XCTAssertEqual(defaults.string(forKey: NativeAppearance.storageKey), "light")
        let reopened = AppStorage(wrappedValue: NativeAppearance.system, NativeAppearance.storageKey, store: defaults)
        XCTAssertEqual(reopened.wrappedValue.colorScheme, .light)
        reopened.wrappedValue = .dark
        XCTAssertEqual(reopened.wrappedValue.colorScheme, .dark)
        reopened.wrappedValue = .system
        XCTAssertEqual(reopened.wrappedValue.colorScheme, ambient)
        defaults.set("unsupported-future-theme", forKey: NativeAppearance.storageKey)
        let invalid = AppStorage(wrappedValue: NativeAppearance.system, NativeAppearance.storageKey, store: defaults)
        XCTAssertEqual(invalid.wrappedValue.colorScheme, ambient)
    }

    func testPaletteAndRetainedNativeEditorAdaptAcrossAppearances() throws {
        let editor = NativeEditorTextView()
        editor.configurePlainText()
        let background = try XCTUnwrap(editor.backgroundColor as NSColor?)
        let foreground = try XCTUnwrap(editor.textColor)
        let light = try resolve(background, appearance: .aqua)
        let dark = try resolve(background, appearance: .darkAqua)
        XCTAssertGreaterThan(luminance(light), 0.8)
        XCTAssertLessThan(luminance(dark), 0.02)
        XCTAssertEqual(try resolve(background, appearance: .aqua), light)
        for name: NSAppearance.Name in [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua] {
            XCTAssertGreaterThanOrEqual(try contrast(foreground, background, appearance: name), 4.5)
            for text in [Spectrum.text, Spectrum.body, Spectrum.secondary, Spectrum.accent, Spectrum.info, Spectrum.success, Spectrum.warning, Spectrum.danger] {
                for surface in [Spectrum.field, Spectrum.surface, Spectrum.raised, Spectrum.interactive, Spectrum.sidebar, Spectrum.selection] {
                    XCTAssertGreaterThanOrEqual(try contrast(NSColor(text), NSColor(surface), appearance: name), 4.5)
                }
            }
            for surface in [Spectrum.field, Spectrum.surface, Spectrum.raised] {
                XCTAssertGreaterThanOrEqual(try contrast(NSColor(Spectrum.edge), NSColor(surface), appearance: name), 3)
            }
        }
    }

    func testWorkspaceChromeUsesNeutralAdaptiveRolesWithVisibleKeyboardAccent() throws {
        for name: NSAppearance.Name in [.aqua, .darkAqua] {
            for role in [Spectrum.field, Spectrum.surface, Spectrum.raised, Spectrum.interactive] {
                let color = try resolve(NSColor(role), appearance: name)
                let channels = [color.redComponent, color.greenComponent, color.blueComponent]
                XCTAssertLessThanOrEqual(try XCTUnwrap(channels.max()) - XCTUnwrap(channels.min()), 0.04,
                    "Workspace surfaces should remain neutral, not purple tinted")
            }
            try assertColor(Spectrum.focus, equals: name == .darkAqua ? 0x339cff : 0x0757aa, appearance: name)
            for background in [Spectrum.field, Spectrum.raised, Spectrum.surface] {
                XCTAssertGreaterThanOrEqual(try contrast(NSColor(Spectrum.accent), NSColor(background), appearance: name), 4.5)
            }
        }
    }

    func testLayoutScaleAndComposerElevationMatchDesktopTokens() throws {
        XCTAssertEqual([Spectrum.Space.xs, Spectrum.Space.sm, Spectrum.Space.md,
                        Spectrum.Space.lg, Spectrum.Space.xl, Spectrum.Space.xxl], [4, 8, 12, 16, 24, 32])
        XCTAssertEqual(Spectrum.Radius.composer, 30)
        XCTAssertEqual(Spectrum.Radius.panel, 20)
        XCTAssertEqual(Spectrum.Radius.menuItem, Spectrum.Radius.panel - Spectrum.Metric.menuGutter)
        XCTAssertEqual(Spectrum.Metric.sidebarWidth, 284)
        XCTAssertEqual(Spectrum.Metric.threadWidth, 640)
        XCTAssertEqual(Spectrum.TypeSize.body, 14)
        XCTAssertEqual([Spectrum.TypeSize.caption, Spectrum.TypeSize.small, Spectrum.TypeSize.control,
                        Spectrum.TypeSize.heading, Spectrum.TypeSize.largeHeading], [11, 12, 13, 20, 24])
        XCTAssertEqual(Spectrum.Metric.bodyLeading, 1.625)
        try assertColor(Spectrum.composerShadow, equals: 0, alpha: 0.04, appearance: .aqua)
        try assertColor(Spectrum.composerShadow, equals: 0, alpha: 0, appearance: .darkAqua)
        for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
            XCTAssertGreaterThanOrEqual(try contrast(NSColor(Spectrum.primaryButtonText),
                                                     NSColor(Spectrum.primaryButton), appearance: appearance), 4.5)
        }
    }

    func testLightSmallLabelsMeetContrastOnTheirSurfaces() throws {
        for appearance: NSAppearance.Name in [.aqua, .accessibilityHighContrastAqua] {
            for surface in [Spectrum.sidebar, Spectrum.raised, Spectrum.canvas, Spectrum.interactive] {
                XCTAssertGreaterThanOrEqual(try contrast(NSColor(Spectrum.subtleText), NSColor(surface),
                                                         appearance: appearance), 4.5)
            }
            XCTAssertGreaterThanOrEqual(try contrast(NSColor(Spectrum.text), NSColor(Spectrum.selection),
                                                     appearance: appearance), 4.5)
        }
        try assertColor(Spectrum.subtleText, equals: 0x8f8f8f, appearance: .darkAqua)
    }

    func testOpenFolderTitleUsesPrimaryTextWithSidebarContrast() throws {
        let title = NSColor(SidebarOpenFolderButtonStyle.titleColor)
        for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
            let resolved = try resolve(title, appearance: appearance)
            XCTAssertEqual(resolved, try resolve(NSColor(Spectrum.text), appearance: appearance))
            XCTAssertEqual(resolved.alphaComponent, 1, accuracy: 0.001)
            for background in [Spectrum.sidebar, Spectrum.interactive] {
                XCTAssertGreaterThanOrEqual(try contrast(title, NSColor(background), appearance: appearance), 4.5)
            }
        }
    }

    private func assertColor(_ role: Color, equals hex: UInt32, alpha: CGFloat = 1,
                             appearance: NSAppearance.Name, file: StaticString = #filePath,
                             line: UInt = #line) throws {
        let color = try resolve(NSColor(role), appearance: appearance)
        XCTAssertEqual(color.redComponent, CGFloat((hex >> 16) & 255) / 255, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(color.greenComponent, CGFloat((hex >> 8) & 255) / 255, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(color.blueComponent, CGFloat(hex & 255) / 255, accuracy: 0.001, file: file, line: line)
        XCTAssertEqual(color.alphaComponent, alpha, accuracy: 0.001, file: file, line: line)
    }

    private func resolve(_ color: NSColor, appearance: NSAppearance.Name) throws -> NSColor {
        var resolved: NSColor?
        try XCTUnwrap(NSAppearance(named: appearance)).performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB)
        }
        return try XCTUnwrap(resolved)
    }

    private func contrast(_ first: NSColor, _ second: NSColor, appearance: NSAppearance.Name) throws -> Double {
        let a = luminance(try resolve(first, appearance: appearance))
        let b = luminance(try resolve(second, appearance: appearance))
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    private func luminance(_ color: NSColor) -> Double {
        func linear(_ value: CGFloat) -> Double {
            let value = Double(value)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent) + 0.0722 * linear(color.blueComponent)
    }
}
