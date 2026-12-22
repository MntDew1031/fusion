import Foundation

enum NativeUpdateProfile: String, CaseIterable, Sendable {
    case stable, beta
    case developer

    var title: String {
        switch self {
        case .stable: "Stable"
        case .beta: "Beta"
        case .developer: "Developer"
        }
    }

    var summary: String {
        switch self {
        case .stable: "Finished releases. Recommended."
        case .beta: "New features while they are being tested."
        case .developer: "Early builds from your private network."
        }
    }

    var bundledFeedKey: String? {
        switch self {
        case .stable: "FusionUpdateFeedURL"
        case .beta: "FusionBetaUpdateFeedURL"
        case .developer: nil
        }
    }

    func preferenceKey(_ key: String) -> String {
        // Keep the previous Stable schedule and retry state for existing installs.
        self == .stable ? key : "\(key).\(rawValue)"
    }
}
