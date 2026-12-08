import SwiftUI

/// One app-wide preference; System leaves each window under macOS appearance control.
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

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}
