import SwiftUI

/// Fusion's neutral desktop palette and shared layout scale.
enum Spectrum {
    enum Space {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 24
        static let xxl: CGFloat = 32
    }

    enum Radius {
        static let xs: CGFloat = 5
        static let sm: CGFloat = 7.5
        static let md: CGFloat = 10
        static let lg: CGFloat = 12.5
        static let xl: CGFloat = 15
        static let xxl: CGFloat = 20
        static let panel = xxl
        static let menuItem: CGFloat = 14
        static let composer: CGFloat = 30
        static let compactComposer: CGFloat = 22
    }

    enum TypeSize {
        static let caption: CGFloat = 11
        static let small: CGFloat = 12
        static let control: CGFloat = 13
        static let body: CGFloat = 14
        static let heading: CGFloat = 20
        static let largeHeading: CGFloat = 24
    }

    enum Metric {
        static let threadWidth: CGFloat = 640
        static let bodyLeading: CGFloat = 1.625
        static let composerShadowBlur: CGFloat = 8
        static let composerAmbientBlur: CGFloat = 80
        static let composerShadowOffset: CGFloat = 2
        static let control: CGFloat = 28
        static let actionIcon: CGFloat = 16
        static let header: CGFloat = 40
        static let titlebar: CGFloat = 44
        static let toolbar: CGFloat = 46
        static let newTabContentWidth: CGFloat = 576
        static let iconRailWidth: CGFloat = 52
        static let railControl: CGFloat = 36
        static let sidebarWidth: CGFloat = 284
        static let sidebarMinimum: CGFloat = 240
        static let sidebarMaximum: CGFloat = 520
        static let sidebarRow: CGFloat = 30
        static let sidebarHeaderHeight: CGFloat = 52
        static let sidebarSectionHeight: CGFloat = 46
        static let menuGutter: CGFloat = 6
        static let menuRow: CGFloat = 36
    }

    static let canvas = adaptive(light: 0xffffff, dark: 0x181818)
    static let sidebar = adaptive(light: 0xf6f6f6, dark: 0x1d1d1d)
    static let nativeRail = NSColor(name: nil) { appearance in
        NSColor(hex: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 0x242424 : 0xfcfcfc, alpha: 1)
    }
    static let rail = Color(nsColor: nativeRail)
    static let railSidebarSeparator = overlay(light: 0.06, dark: 0.06)
    static let contextPanel = adaptive(light: 0xffffff, dark: 0x282828)
    static let composer = contextPanel
    static let field = adaptive(light: 0xf4f4f4, dark: 0x212121)
    static let separator = overlay(light: 0.10, dark: 0.12)
    static let subtleSeparator = overlay(light: 0.05, dark: 0.06)
    static let strongSeparator = overlay(light: 0.15, dark: 0.20)
    static let surface = contextPanel
    static let raised = adaptive(light: 0xf4f4f4, dark: 0x282828)
    static let menu = adaptive(light: 0xffffff, dark: 0x303030)
    static let interactive = adaptive(light: 0xebebeb, dark: 0x343434)
    static var selection: Color {
        let accent = NativeAccentStore.shared.color
        return adaptive(light: accent.selection(dark: false), dark: accent.selection(dark: true))
    }
    static let text = adaptive(light: 0x1a1c1f, dark: 0xdfdfdf)
    static let body = text
    static let secondary = adaptive(light: 0x5d5d5d, dark: 0xafafaf)
    static let tertiary = adaptive(light: 0x8f8f8f, dark: 0x8f8f8f)
    static let subtleText = adaptive(light: 0x686868, dark: 0x8f8f8f)
    static let workDisclosure = adaptive(light: 0x737373, dark: 0x8f8f8f)
    static let edge = adaptive(light: 0x686868, dark: 0x8f8f8f)
    static var focus: Color {
        NativeAccentStore.shared.color == .standard ? adaptive(light: 0x0757aa, dark: 0x339cff) : accent
    }
    /// Follows Settings > General > Accent color. The roles below that do not read it stay fixed.
    static var accent: Color {
        let accent = NativeAccentStore.shared.color
        return adaptive(light: accent.text(dark: false), dark: accent.text(dark: true))
    }
    /// A Project that is not open. Grey in Fusion's own colors, as it always was.
    static var closedProject: Color { NativeAccentStore.shared.color == .standard ? secondary : accent }
    /// Behind white labels. `nil` while Fusion's own colors are in use.
    static var accentFill: Color? {
        NativeAccentStore.shared.color.fill.map { adaptive(light: $0, dark: $0) }
    }
    static var updateButton: Color { accentFill ?? wordmarkAccent }
    static let wordmarkAccent = adaptive(light: 0x6844b0, dark: 0xa78bfa)
    static let info = adaptive(light: 0x0757aa, dark: 0x4caaff)
    static let success = adaptive(light: 0x166944, dark: 0x65d6a6)
    static let warning = adaptive(light: 0x8a4c09, dark: 0xf4b46b)
    static let danger = adaptive(light: 0xb32537, dark: 0xff8891)
    static var primaryButton: Color { accentFill ?? adaptive(light: 0x1a1c1f, dark: 0xededed) }
    static var primaryButtonText: Color {
        accentFill == nil ? adaptive(light: 0xffffff, dark: 0x181818) : adaptive(light: 0xffffff, dark: 0xffffff)
    }
    static let shadow = adaptive(light: 0x000000, dark: 0x000000, lightAlpha: 0.12, darkAlpha: 0.24)
    static let composerBorder = overlay(light: 0.04, dark: 0.20)
    static let composerControlHover = overlay(light: 0.08, dark: 0.12)
    static let composerShadow = adaptive(light: 0x000000, dark: 0x000000, lightAlpha: 0.04, darkAlpha: 0)
    static let composerAmbientShadow = adaptive(light: 0x000000, dark: 0x000000, lightAlpha: 0.024, darkAlpha: 0)

    private static func overlay(light: CGFloat, dark: CGFloat) -> Color {
        adaptive(light: 0x000000, dark: 0xffffff, lightAlpha: light, darkAlpha: dark)
    }

    private static func adaptive(
        light: UInt32,
        dark: UInt32,
        lightAlpha: CGFloat = 1,
        darkAlpha: CGFloat = 1
    ) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(hex: isDark ? dark : light, alpha: isDark ? darkAlpha : lightAlpha)
        })
    }
}

/// Presentation follows the retained pane's role, not its content kind.
enum WorkspacePaneRole {
    case primary, contextual
    var background: Color { self == .primary ? Spectrum.canvas : Spectrum.contextPanel }
}

private struct WorkspacePaneRoleKey: EnvironmentKey {
    static let defaultValue = WorkspacePaneRole.primary
}

extension EnvironmentValues {
    var workspacePaneRole: WorkspacePaneRole {
        get { self[WorkspacePaneRoleKey.self] }
        set { self[WorkspacePaneRoleKey.self] = newValue }
    }
}

private extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
            green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255,
            alpha: alpha
        )
    }
}
