import Foundation
import Observation
import WebKit

enum BrowserDataMode: String, Codable, CaseIterable, Identifiable {
    case `private`, persistent

    var id: Self { self }
    var title: String { self == .private ? "Private" : "Keep website data" }
}

enum BrowserPermissionKind: String, Codable, CaseIterable, Identifiable {
    case camera, microphone, location, notifications, popUps

    var id: Self { self }
    var title: String {
        switch self {
        case .camera: "Camera"
        case .microphone: "Microphone"
        case .location: "Location"
        case .notifications: "Notifications"
        case .popUps: "Pop-ups"
        }
    }
}

enum BrowserSiteDecision: String, Codable {
    case allow, deny
}

@MainActor @Observable
final class BrowserSitePreferences {
    static let shared = BrowserSitePreferences()

    private struct Permission: Codable, Equatable {
        let profileID: String
        let origin: String
        let kind: BrowserPermissionKind
        var decision: BrowserSiteDecision
    }

    private struct Saved: Codable {
        var modes: [String: BrowserDataMode] = [:]
        var storeIDs: [String: UUID] = [:]
        var permissions: [Permission] = []
    }

    private static let storageKey = "fusion.browser.sitePreferences.v1"
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var privateStores: [String: WKWebsiteDataStore] = [:]
    private var saved: Saved

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        saved = defaults.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
    }

    func dataMode(for profileID: String) -> BrowserDataMode {
        saved.modes[profileID] ?? .private
    }

    func setDataMode(_ mode: BrowserDataMode, for profileID: String) {
        saved.modes[profileID] = mode
        persist()
    }

    func websiteDataStore(for profileID: String) -> WKWebsiteDataStore {
        guard dataMode(for: profileID) == .persistent else {
            if let store = privateStores[profileID] { return store }
            let store = WKWebsiteDataStore.nonPersistent()
            privateStores[profileID] = store
            return store
        }
        let identifier: UUID
        if let existing = saved.storeIDs[profileID] { identifier = existing }
        else {
            identifier = UUID()
            saved.storeIDs[profileID] = identifier
            persist()
        }
        return WKWebsiteDataStore(forIdentifier: identifier)
    }

    func decision(for origin: String, kind: BrowserPermissionKind, profileID: String) -> BrowserSiteDecision? {
        saved.permissions.first { $0.profileID == profileID && $0.origin == origin && $0.kind == kind }?.decision
    }

    func setDecision(_ decision: BrowserSiteDecision, for origin: String, kind: BrowserPermissionKind, profileID: String) {
        guard let url = URL(string: origin), NativeBrowserAuthority.origin(of: url) == origin else { return }
        if let index = saved.permissions.firstIndex(where: { $0.profileID == profileID && $0.origin == origin && $0.kind == kind }) {
            saved.permissions[index].decision = decision
        } else {
            saved.permissions.append(Permission(profileID: profileID, origin: origin, kind: kind, decision: decision))
        }
        persist()
    }

    func savedOrigins(for profileID: String) -> [String] {
        Array(Set(saved.permissions.filter { $0.profileID == profileID }.map(\.origin))).sorted()
    }

    func decisions(for origin: String, profileID: String) -> [(BrowserPermissionKind, BrowserSiteDecision)] {
        saved.permissions.filter { $0.profileID == profileID && $0.origin == origin }
            .sorted { $0.kind.title < $1.kind.title }.map { ($0.kind, $0.decision) }
    }

    func reset(origin: String, profileID: String) {
        saved.permissions.removeAll { $0.profileID == profileID && $0.origin == origin }
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(saved) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}
