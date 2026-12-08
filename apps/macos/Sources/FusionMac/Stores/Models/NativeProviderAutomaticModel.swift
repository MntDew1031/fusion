import Foundation

enum NativeProviderAutomaticModel {
    // A real model ID from the selected provider's catalogue. The normal
    // selection and request paths keep the connection and wire ID unchanged.
    static func isSelected(provider: NativeLocalProviderKind, modelID: String) -> Bool {
        provider == .openrouter && modelID.utf8.elementsEqual("openrouter/auto".utf8)
    }

    static func title(provider: NativeLocalProviderKind, modelID: String, fallback: String) -> String {
        isSelected(provider: provider, modelID: modelID) ? "Automatic" : fallback
    }

    static func validReportedID(_ value: String) -> Bool {
        value != "openrouter/auto" && (1...200).contains(value.utf8.count) &&
            value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
                (97...122).contains($0) || [45, 46, 47, 58, 95].contains($0) }
    }
}
