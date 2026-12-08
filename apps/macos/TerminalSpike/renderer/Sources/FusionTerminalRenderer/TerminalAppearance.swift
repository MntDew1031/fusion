import AppKit

enum TerminalAppearance {
    // ANSI foregrounds for Fusion's native text surface, in SGR order.
    static func ansiForegrounds(dark: Bool) -> [NSColor] {
        let colors: [UInt32] = dark ? [
            0xa2a2a2, 0xf37983, 0x65d6a6, 0xe8b369, 0x75a9ee, 0xc9a0ec, 0x69c7d3, 0xc9caca,
            0xafafaf, 0xffa0a7, 0x99e5bb, 0xffce90, 0x9cc8ff, 0xe0bbfd, 0x9be4ed, 0xf1f1f1
        ] : [
            0x52555a, 0x99203a, 0x14633e, 0x785009, 0x174b87, 0x6d3688, 0x12616a, 0x555a60,
            0x5d5d5d, 0xa02b4d, 0x196847, 0x82530b, 0x155e9a, 0x7d3d99, 0x166774, 0x42484f
        ]
        return colors.map {
            NSColor(srgbRed: CGFloat(($0 >> 16) & 255) / 255,
                    green: CGFloat(($0 >> 8) & 255) / 255,
                    blue: CGFloat($0 & 255) / 255, alpha: 1)
        }
    }

    static func faint(_ foreground: NSColor, on background: NSColor, fallback: NSColor) -> NSColor {
        guard let color = foreground.usingColorSpace(.sRGB),
              let surface = background.usingColorSpace(.sRGB) else { return foreground }
        let dimmed = color.blended(withFraction: 0.13, of: surface) ?? color
        let surfaceLuminance = luminance(surface)
        func contrast(_ color: NSColor) -> CGFloat {
            let value = luminance(color)
            return (max(value, surfaceLuminance) + 0.05) / (min(value, surfaceLuminance) + 0.05)
        }
        // Leave a small margin for 8-bit display quantization.
        if contrast(dimmed) >= 4.65 { return dimmed }
        if contrast(color) > 4.65 {
            var near = color
            var far = dimmed
            for _ in 0..<8 {
                guard let middle = near.blended(withFraction: 0.5, of: far) else { break }
                if contrast(middle) >= 4.65 { near = middle } else { far = middle }
            }
            return near
        }
        // Arbitrary custom colors can start below the floor. Use neutral faint text.
        return fallback.blended(withFraction: 0.13, of: surface) ?? fallback
    }

    private static func luminance(_ color: NSColor) -> CGFloat {
        func linear(_ channel: CGFloat) -> CGFloat {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.redComponent) +
            0.7152 * linear(color.greenComponent) +
            0.0722 * linear(color.blueComponent)
    }
}
