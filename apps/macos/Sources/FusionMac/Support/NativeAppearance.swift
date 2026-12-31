import AppKit
import Observation
import SwiftUI

/// One app-wide preference. System follows the current macOS appearance.
enum NativeAppearance: String, CaseIterable, Identifiable {
    static let storageKey = "fusion.native.appearance"

    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    @MainActor var colorScheme: ColorScheme {
        switch self {
        case .system: NativeSystemAppearance.scheme(for: NSApplication.shared.effectiveAppearance)
        case .light: .light
        case .dark: .dark
        }
    }
}


/// A scene preference needs a concrete scheme to clear a prior Light or Dark choice.
@MainActor
@Observable
final class NativeSystemAppearance {
    private(set) var colorScheme: ColorScheme
    @ObservationIgnored private var observation: NSKeyValueObservation?

    init() {
        let application = NSApplication.shared
        colorScheme = Self.scheme(for: application.effectiveAppearance)
        observation = application.observe(\.effectiveAppearance) { [weak self, weak application] _, _ in
            Task { @MainActor in
                guard let self, let application else { return }
                self.colorScheme = Self.scheme(for: application.effectiveAppearance)
            }
        }
    }

    static func scheme(for appearance: NSAppearance) -> ColorScheme {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }
}
