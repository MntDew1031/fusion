import AppKit
import Observation
import SwiftUI

/// The one color choice in Settings > General. Saved on this Mac.
enum NativeAccentColor: Equatable, Sendable {
    static let storageKey = "fusion.native.accentColor"

    /// Fusion's own colors, exactly as shipped.
    case standard
    case preset(Preset)
    case custom(UInt32)

    enum Preset: String, CaseIterable, Identifiable, Sendable {
        case violet, magenta, orange, green, teal, graphite

        var id: String { rawValue }
        var title: String { rawValue.capitalized }
        var hex: UInt32 {
            switch self {
            case .violet: 0x7c4ddb
            case .magenta: 0xc2338f
            case .orange: 0xc2560c
            case .green: 0x3c7d2e
            case .teal: 0x0e7c86
            case .graphite: 0x5f6875
            }
        }
    }

    init(stored: String?) {
        guard let stored else { self = .standard; return }
        if let preset = Preset(rawValue: stored) { self = .preset(preset) }
        else if stored.count == 7, stored.hasPrefix("#"), stored.dropFirst().allSatisfy(\.isHexDigit),
                let hex = UInt32(stored.dropFirst(), radix: 16) { self = .custom(hex) }
        else { self = .standard }
    }

    /// `nil` for the default, so an untouched Mac saves nothing.
    var stored: String? {
        switch self {
        case .standard: nil
        case let .preset(preset): preset.rawValue
        case let .custom(hex): String(format: "#%06x", hex & 0xffffff)
        }
    }

    var title: String {
        switch self {
        case .standard: "Fusion blue"
        case let .preset(preset): preset.title
        case .custom: "Custom color"
        }
    }

    /// The picked color, or `nil` for Fusion's own.
    var base: UInt32? {
        switch self {
        case .standard: nil
        case let .preset(preset): preset.hex
        case let .custom(hex): hex & 0xffffff
        }
    }

    // MARK: Readable shades

    /// WCAG AA for text.
    static let readable: CGFloat = 4.5
    /// The strongest neutral surface that accent text sits on: a selected row, and the lightest dark menu.
    private static let lightSurface = Shade(0xe0e0e0), darkSurface = Shade(0x373737)

    /// Links, icons and selected controls. Moves toward black or white only as far as needed.
    func text(dark: Bool) -> UInt32 {
        guard let base else { return dark ? 0x4caaff : 0x0757aa }
        let surface = dark ? Self.darkSurface : Self.lightSurface
        return Shade(base).adjusted(toward: dark ? 1 : 0) { $0.contrast(with: surface) >= Self.readable }.hex
    }

    /// Behind white labels, in light and dark alike.
    var fill: UInt32? {
        base.map { Shade($0).adjusted(toward: 0) { $0.contrast(with: Shade(0xffffff)) >= Self.readable }.hex }
    }

    /// A quiet tint of the neutral selected row. Its brightness stays near the neutral one, so labels stay readable.
    func selection(dark: Bool) -> UInt32 {
        let neutral = dark ? Self.darkSurface : Self.lightSurface
        guard let base else { return neutral.hex }
        let shade = Shade(base)
        return neutral.mixed(with: shade, amount: dark ? 0.30 : 0.16)
            .adjusted(toward: dark ? 0 : 1) { dark ? $0.luminance <= neutral.luminance : $0.luminance >= neutral.luminance }.hex
    }

    struct Shade: Equatable {
        var red, green, blue: CGFloat
        init(_ hex: UInt32) {
            red = CGFloat((hex >> 16) & 0xff) / 255; green = CGFloat((hex >> 8) & 0xff) / 255; blue = CGFloat(hex & 0xff) / 255
        }
        var hex: UInt32 {
            [red, green, blue].reduce(0) { $0 << 8 | UInt32(($1 * 255).rounded()) }
        }
        var luminance: CGFloat {
            func linear(_ value: CGFloat) -> CGFloat { value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        }
        func contrast(with other: Shade) -> CGFloat {
            (max(luminance, other.luminance) + 0.05) / (min(luminance, other.luminance) + 0.05)
        }
        func mixed(with other: Shade, amount: CGFloat) -> Shade {
            var result = self
            result.red += (other.red - red) * amount
            result.green += (other.green - green) * amount
            result.blue += (other.blue - blue) * amount
            return Shade(result.hex)
        }
        /// The first shade on the way to black (0) or white (1) that passes.
        func adjusted(toward end: CGFloat, until passes: (Shade) -> Bool) -> Shade {
            let limit = Shade(end == 0 ? 0x000000 : 0xffffff)
            for step in 0..<100 {
                let shade = mixed(with: limit, amount: CGFloat(step) / 100)
                if passes(shade) { return shade }
            }
            return limit
        }
    }
}

/// The current choice. Views that read a `Spectrum` accent role redraw when it changes.
@Observable
final class NativeAccentStore: @unchecked Sendable {
    static let shared = NativeAccentStore(defaults: .standard)

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let lock = NSLock()
    @ObservationIgnored private var value: NativeAccentColor

    init(defaults: UserDefaults) {
        self.defaults = defaults
        value = NativeAccentColor(stored: defaults.string(forKey: NativeAccentColor.storageKey))
    }

    var color: NativeAccentColor {
        access(keyPath: \.color)
        return lock.withLock { value }
    }

    @MainActor func choose(_ color: NativeAccentColor) {
        guard color != self.color else { return }
        withMutation(keyPath: \.color) { lock.withLock { value = color } }
        if let stored = color.stored { defaults.set(stored, forKey: NativeAccentColor.storageKey) }
        else { defaults.removeObject(forKey: NativeAccentColor.storageKey) }
    }
}

/// A primary button. Fusion's own blue looks as it always did; a chosen accent uses the shade that keeps white labels readable.
struct FusionProminentButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        if let fill = Spectrum.accentFill {
            Button(configuration).buttonStyle(.borderedProminent).tint(fill)
        } else {
            Button(configuration).buttonStyle(.borderedProminent)
        }
    }
}

extension PrimitiveButtonStyle where Self == FusionProminentButtonStyle {
    static var fusionProminent: Self { .init() }
}

/// Swatches in Settings > General.
struct NativeAccentColorPicker: View {
    var store = NativeAccentStore.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        LabeledContent("Accent color") {
            HStack(spacing: Spectrum.Space.sm) {
                swatch(.standard)
                ForEach(NativeAccentColor.Preset.allCases) { swatch(.preset($0)) }
                ColorPicker("Custom color", selection: custom, supportsOpacity: false)
                    .labelsHidden()
                    .help("Custom color")
                    .accessibilityLabel("Custom color")
                    .accessibilityIdentifier("settings.general.accent.custom")
            }
        }
        .settingsAnchor(.accentColor)
        Text(isCustom ? "Fusion lightens or darkens your color where text would be hard to read."
                      : "Used for folder icons, selected items, links and main buttons.")
            .foregroundStyle(.secondary)
    }

    private var isCustom: Bool { if case .custom = store.color { true } else { false } }

    private var custom: Binding<Color> {
        Binding {
            Color(nsColor: NSColor(accentHex: store.color.base ?? NativeAccentColor.standard.text(dark: false)))
        } set: { color in
            guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
            var shade = NativeAccentColor.Shade(0)
            shade.red = min(max(rgb.redComponent, 0), 1)
            shade.green = min(max(rgb.greenComponent, 0), 1)
            shade.blue = min(max(rgb.blueComponent, 0), 1)
            store.choose(.custom(shade.hex))
        }
    }

    private func swatch(_ color: NativeAccentColor) -> some View {
        let selected = store.color == color
        return Button { store.choose(color) } label: {
            Circle()
                .fill(Color(nsColor: NSColor(accentHex: color.text(dark: colorScheme == .dark))))
                .frame(width: 18, height: 18)
                .padding(3)
                .overlay { Circle().strokeBorder(selected ? Spectrum.text : .clear, lineWidth: 1.5) }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(color.title)
        .accessibilityLabel(color.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("settings.general.accent.\(color.stored ?? "standard")")
    }
}

extension NSColor {
    convenience init(accentHex hex: UInt32) {
        let shade = NativeAccentColor.Shade(hex)
        self.init(srgbRed: shade.red, green: shade.green, blue: shade.blue, alpha: 1)
    }
}
