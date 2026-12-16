import AppKit
import SwiftUI

enum NativeAppIcon: String, CaseIterable, Identifiable {
    static let storageKey = "fusion.native.appIcon"

    case galaxy
    case drops

    @MainActor private static var aboutWindow: NSWindow?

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
    static func showAbout(bundle: Bundle = .main) {
        let defaults = UserDefaults.standard
        let icon = Self(rawValue: defaults.string(forKey: storageKey) ?? "") ?? .galaxy
        let appearance = NativeAppearance(rawValue: defaults.string(forKey: NativeAppearance.storageKey) ?? "") ?? .system
        let window: NSWindow
        if let aboutWindow {
            window = aboutWindow
            configureAboutWindow(window, icon: icon, appearance: appearance, bundle: bundle)
        } else {
            window = makeAboutWindow(icon: icon, appearance: appearance, bundle: bundle)
        }
        if aboutWindow == nil { window.center() }
        aboutWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @MainActor
    static func makeAboutWindow(icon: Self, appearance: NativeAppearance, bundle: Bundle) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 320),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        configureAboutWindow(window, icon: icon, appearance: appearance, bundle: bundle)
        return window
    }

    @MainActor
    private static func configureAboutWindow(_ window: NSWindow, icon: Self,
                                              appearance: NativeAppearance, bundle: Bundle) {
        window.title = "About Fusion"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: aboutView(icon: icon, bundle: bundle))
        switch appearance {
        case .system: window.appearance = nil
        case .light: window.appearance = NSAppearance(named: .aqua)
        case .dark: window.appearance = NSAppearance(named: .darkAqua)
        }
    }

    @MainActor
    static func aboutView(icon: Self, bundle: Bundle) -> NativeAboutView {
        NativeAboutView(icon: icon,
            version: bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            build: bundle.infoDictionary?["CFBundleVersion"] as? String ?? "",
            noticeURL: bundle.url(forResource: "THIRD-PARTY-NOTICES", withExtension: "md"))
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

struct NativeAboutView: View {
    let icon: NativeAppIcon
    let version: String
    let build: String
    let noticeURL: URL?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 12) {
            if let image = NativeAppIcon.loadImage(named: icon.assetName(isDark: colorScheme == .dark)) {
                Image(nsImage: image).resizable().interpolation(.high)
                    .frame(width: 112, height: 112).accessibilityHidden(true)
            }
            Text("Fusion").font(.system(size: 25, weight: .semibold))
            Text("Version \(version) (\(build))")
                .font(.callout).foregroundStyle(.secondary)
            Text("Copyright © 2026 Obsidian Raven.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Third-party notices") {
                if let noticeURL { NSWorkspace.shared.open(noticeURL) }
            }
            .buttonStyle(.link)
            .disabled(noticeURL == nil)
            .accessibilityIdentifier("about.thirdPartyNotices")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(28)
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
