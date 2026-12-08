import Foundation

/// Inert sidebar copy derived only from account and subscription connection
/// state. It deliberately does not infer local provider readiness or tools.
struct SidebarAccountStatusPresentation: Equatable, Sendable {
    private enum Subscription: Equatable, Sendable {
        case codex, claude

        var title: String {
            switch self {
            case .codex: "Codex"
            case .claude: "Claude"
            }
        }
    }

    private enum State: Equatable, Sendable {
        case disconnected, connecting, connected, failed
    }

    private struct Provider: Equatable, Sendable {
        let subscription: Subscription
        let state: State
    }

    private let fusionAccountName: String?
    private let providers: [Provider]
    let fusionNeedsAttention: Bool

    init(fusionAccountName: String?, codexIsConnected: Bool, codexIsConnecting: Bool,
         claudeIsConnected: Bool, claudeIsConnecting: Bool,
         fusionNeedsAttention: Bool = false, codexHasFailed: Bool = false, claudeHasFailed: Bool = false) {
        self.fusionAccountName = fusionAccountName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.fusionNeedsAttention = fusionNeedsAttention
        providers = [
            .init(subscription: .codex, state: codexHasFailed ? .failed : Self.state(connected: codexIsConnected, connecting: codexIsConnecting)),
            .init(subscription: .claude, state: claudeHasFailed ? .failed : Self.state(connected: claudeIsConnected, connecting: claudeIsConnecting))
        ]
    }

    var needsAttention: Bool { fusionNeedsAttention || providers.contains { $0.state == .failed } }
    var isConnecting: Bool { providers.contains { $0.state == .connecting } }

    var accountText: String {
        guard let fusionAccountName, !fusionAccountName.isEmpty else { return "Local workspace" }
        return "Fusion account · \(fusionAccountName)"
    }

    var accountSymbol: String {
        fusionAccountName?.isEmpty == false ? "person.crop.circle" : "desktopcomputer"
    }

    var accountAccessibilityLabel: String {
        guard let fusionAccountName, !fusionAccountName.isEmpty else { return "Local workspace" }
        return "Fusion account: \(fusionAccountName)"
    }

    var subscriptionText: String {
        let values = providers.compactMap { provider -> String? in
            switch provider.state {
            case .disconnected: nil
            case .connecting: "\(provider.subscription.title) connecting…"
            case .connected: "\(provider.subscription.title) connected"
            case .failed: "\(provider.subscription.title) needs attention"
            }
        }
        return values.isEmpty ? "No subscriptions connected" : values.joined(separator: " · ")
    }

    var subscriptionAccessibilityLabel: String {
        let values = providers.compactMap { provider -> String? in
            switch provider.state {
            case .disconnected: nil
            case .connecting: "\(provider.subscription.title) subscription connecting"
            case .connected: "\(provider.subscription.title) subscription connected"
            case .failed: "\(provider.subscription.title) subscription needs attention"
            }
        }
        return values.isEmpty ? "No subscriptions connected" : values.joined(separator: "; ")
    }

    private static func state(connected: Bool, connecting: Bool) -> State {
        if connected { return .connected }
        return connecting ? .connecting : .disconnected
    }
}
