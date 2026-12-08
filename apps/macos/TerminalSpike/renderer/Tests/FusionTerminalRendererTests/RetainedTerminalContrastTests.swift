import AppKit
import XCTest
@testable import FusionTerminalRenderer
@testable import SwiftTerm

final class RetainedTerminalContrastTests: XCTestCase {
    @MainActor func testANSIForegroundAndFaintContrastInBothAppearances() throws {
        let renderer = RetainedTerminalRenderer(input: { _, _ in }, size: { _, _, _ in })
        let view = renderer.terminalView
        let codes = Array(30...37) + Array(90...97) + [39]
        let output = codes.map { "\u{1b}[0;\($0)mX\u{1b}[2mX" }.joined()
        try renderer.feed(Data(output.utf8), identity: renderer.identity, sequence: 0)
        let line = try XCTUnwrap(view.getTerminal().getLine(row: 0))
        var backgrounds: [CGFloat] = []

        for name in [NSAppearance.Name.darkAqua, .aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            view.appearance = appearance
            var failure: Error?
            appearance.performAsCurrentDrawingAppearance {
                do {
                    for (index, code) in codes.enumerated() {
                        let normal = try colors(view, line[index * 2].attribute)
                        let dim = try colors(view, line[index * 2 + 1].attribute)
                        let regularRatio = contrast(normal.foreground, normal.background)
                        let dimRatio = contrast(dim.foreground, dim.background)
                        let label = "\(name.rawValue) SGR \(code)"
                        XCTAssertEqual(normal.background, dim.background, label)
                        XCTAssertGreaterThanOrEqual(regularRatio, index == 0 ? 3 : 4.5, label)
                        XCTAssertGreaterThanOrEqual(dimRatio, 4.5, "Faint \(label)")
                        XCTAssertLessThan(dimRatio, regularRatio, "Faint \(label) must look dimmer")
                        if index == 0 { backgrounds.append(normal.background) }
                    }
                } catch {
                    failure = error
                }
            }
            if let failure { throw failure }
        }
        XCTAssertEqual(backgrounds[0], backgrounds[2])
        XCTAssertLessThan(backgrounds[0], backgrounds[1])
    }

    @MainActor func testExplicitProgramColorsSurviveAppearanceChanges() throws {
        let renderer = RetainedTerminalRenderer(input: { _, _ in }, size: { _, _, _ in })
        let view = renderer.terminalView
        let esc = "\u{1b}"
        let bel = "\u{7}"
        let first = "\(esc)]4;1;#10a030\(bel)\(esc)[31mA\(esc)[0;31;44mB"
        try renderer.feed(Data(first.utf8), identity: renderer.identity, sequence: 0)
        let row = try XCTUnwrap(view.getTerminal().getLine(row: 0))
        let indexed = try color(.foregroundColor, in: view, attribute: row[0].attribute)
        XCTAssertEqual(try color(.foregroundColor, in: view, attribute: row[1].attribute), indexed)

        let custom = RetainedTerminalRenderer(input: { _, _ in }, size: { _, _, _ in })
        let customView = custom.terminalView
        let overrides = "\(esc)]10;#c8c8c8\(bel)\(esc)]11;#101820\(bel)\(esc)[0mC"
        try custom.feed(Data(overrides.utf8), identity: custom.identity, sequence: 0)
        let changed = try XCTUnwrap(customView.getTerminal().getLine(row: 0))
        let foreground = try color(.foregroundColor, in: customView, attribute: changed[0].attribute)
        let background = try color(.backgroundColor, in: customView, attribute: changed[0].attribute)
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            view.appearance = NSAppearance(named: name)
            customView.appearance = NSAppearance(named: name)
            XCTAssertEqual(try color(.foregroundColor, in: view, attribute: row[0].attribute), indexed)
            XCTAssertEqual(try color(.foregroundColor, in: customView, attribute: changed[0].attribute), foreground)
            XCTAssertEqual(try color(.backgroundColor, in: customView, attribute: changed[0].attribute), background)
        }
    }

    @MainActor private func color(_ key: NSAttributedString.Key, in view: InputGatedTerminalView,
                                  attribute: Attribute) throws -> NSColor {
        let attributes = try XCTUnwrap(view.getAttributes(attribute, withUrl: false))
        return try XCTUnwrap((attributes[key] as? NSColor)?.usingColorSpace(.sRGB))
    }

    @MainActor private func colors(
        _ view: InputGatedTerminalView, _ attribute: Attribute
    ) throws -> (foreground: CGFloat, background: CGFloat) {
        func luminance(_ key: NSAttributedString.Key) throws -> CGFloat {
            let color = try color(key, in: view, attribute: attribute)
            func linear(_ value: CGFloat) -> CGFloat {
                value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(color.redComponent) +
                0.7152 * linear(color.greenComponent) +
                0.0722 * linear(color.blueComponent)
        }
        return (try luminance(.foregroundColor), try luminance(.backgroundColor))
    }

    private func contrast(_ first: CGFloat, _ second: CGFloat) -> CGFloat {
        (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }
}
