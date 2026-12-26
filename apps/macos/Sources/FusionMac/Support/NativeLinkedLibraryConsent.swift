import Foundation
import FusionCore

/// Whether this Mac may show chat titles on linked devices. A person must first have seen that this
/// happens, in the note after an update or while pairing. Saved for each local profile.
@MainActor
enum NativeLinkedLibraryConsent {
    private static func key(_ profile: LocalProfileID) -> String {
        "linkedLibrary.explained.\(profile.rawValue.uuidString.lowercased())"
    }

    static func wasExplained(to profile: LocalProfileID, defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key(profile))
    }

    static func markExplained(to profile: LocalProfileID, defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: key(profile))
    }
}
