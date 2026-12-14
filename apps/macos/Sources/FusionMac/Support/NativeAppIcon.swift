import AppKit
import SwiftUI

enum NativeAppIcon: String, CaseIterable, Identifiable {
    static let storageKey = "fusion.native.appIcon"

    case galaxy
    case drops

    var id: String { rawValue }
    var accessibilityLabel: String { "\(rawValue.capitalized) app icon" }

    func assetName(isDark: Bool) -> String {
        "Fusion\(rawValue.capitalized)\(isDark ? "Dark" : "Light")"
    }

    @MainActor
    static func loadImage(named name: String) -> NSImage? {
        let packaged = Bundle.main.url(forResource: name, withExtension: "png")
        #if FUSION_RELEASE_BUILD
        let url = packaged
        #else
        let url = packaged ?? Bundle.module.url(forResource: name, withExtension: "png")
        #endif
        return url.flatMap(NSImage.init(contentsOf:))
    }

    @MainActor
    static func applyCurrent() {
        let defaults = UserDefaults.standard
        let icon = Self(rawValue: defaults.string(forKey: storageKey) ?? "") ?? .galaxy
        let appearance = NativeAppearance(rawValue: defaults.string(forKey: NativeAppearance.storageKey) ?? "") ?? .system
        let systemIsDark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        apply(icon, appearance: appearance, systemIsDark: systemIsDark,
              loadImage: loadImage(named:), setImage: { NSApp.applicationIconImage = $0 })
    }

    @MainActor
    static func currentAboutPanelOptions() -> [NSApplication.AboutPanelOptionKey: Any] {
        let defaults = UserDefaults.standard
        let icon = Self(rawValue: defaults.string(forKey: storageKey) ?? "") ?? .galaxy
        let appearance = NativeAppearance(rawValue: defaults.string(forKey: NativeAppearance.storageKey) ?? "") ?? .system
        let systemIsDark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return aboutPanelOptions(icon, appearance: appearance, systemIsDark: systemIsDark,
                                 loadImage: loadImage(named:))
    }

    @MainActor
    static func aboutPanelOptions(_ icon: Self, appearance: NativeAppearance, systemIsDark: Bool,
                                  loadImage: (String) -> NSImage?, bundle: Bundle = .main) -> [NSApplication.AboutPanelOptionKey: Any] {
        var options: [NSApplication.AboutPanelOptionKey: Any] = [:]
        if let image = loadImage(icon.assetName(isDark: isDark(appearance, systemIsDark: systemIsDark))) {
            options[.applicationIcon] = image
        }
        if let noticeURL = bundle.url(forResource: "THIRD-PARTY-NOTICES", withExtension: "md"),
           let notices = try? String(contentsOf: noticeURL, encoding: .utf8), !notices.isEmpty {
            let credits = NSMutableAttributedString(string: "Acknowledgements\n\n",
                attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.smallSystemFontSize)])
            credits.append(NSAttributedString(string: notices,
                attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)]))
            options[.credits] = credits
        }
        return options
    }

    @MainActor
    static func apply(_ icon: Self, appearance: NativeAppearance, systemIsDark: Bool,
                      loadImage: (String) -> NSImage?, setImage: (NSImage?) -> Void) {
        guard icon == .drops else { setImage(nil); return }
        setImage(loadImage(icon.assetName(isDark: isDark(appearance, systemIsDark: systemIsDark))))
    }

    private static func isDark(_ appearance: NativeAppearance, systemIsDark: Bool) -> Bool {
        switch appearance {
        case .system: systemIsDark
        case .light: false
        case .dark: true
        }
    }
}

struct NativeAppIconPicker: View {
    @Binding var selection: NativeAppIcon
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Picker("App icon", selection: $selection) {
            ForEach(NativeAppIcon.allCases) { icon in
                HStack(spacing: 10) {
                    if let image = NativeAppIcon.loadImage(named: icon.assetName(isDark: colorScheme == .dark)) {
                        Image(nsImage: image)
                            .resizable()
                            .frame(width: 42, height: 42)
                            .accessibilityHidden(true)
                    }
                    Text(icon.accessibilityLabel)
                }
                .tag(icon)
                .accessibilityLabel(icon.accessibilityLabel)
            }
        }
        .pickerStyle(.radioGroup)
    }
}
