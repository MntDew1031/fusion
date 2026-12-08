import SwiftUI

struct NativeSubscriptionSettingsCard<Status: View, Action: View, Details: View>: View {
    let title: String
    let subtitle: String
    let symbol: String
    @ViewBuilder let status: Status
    @ViewBuilder let action: Action
    @ViewBuilder let details: Details

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: Spectrum.Space.md) {
                HStack(spacing: Spectrum.Space.md) {
                    Image(systemName: symbol)
                        .font(.title2)
                        .foregroundStyle(Spectrum.secondary)
                        .frame(width: Spectrum.Space.xl)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                        Text(title).font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        Text(subtitle).font(.subheadline)
                            .foregroundStyle(Spectrum.secondary)
                            .lineLimit(1)
                    }
                }
                HStack(spacing: Spectrum.Space.md) {
                    status
                    Spacer(minLength: 0)
                    action.fixedSize(horizontal: true, vertical: false)
                }
                details
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, Spectrum.Space.xs)
        }
    }
}

enum NativeSubscriptionSettingsSection {
    static func connectionStatus(for state: NativeCodexSubscriptionStore.State) -> String {
        switch state {
        case .disconnected: "Not connected"
        case .connecting: "Preparing a private Codex connection…"
        case .awaitingBrowser: "Complete sign-in in your browser. You can leave this window open while you sign in."
        case .verifyingAccount: "Verifying your Codex account…"
        case .connected(let plan): plan.map { "Connected · \($0)" } ?? "Connected"
        case .disconnecting: "Disconnecting…"
        case .failed(let message): message
        }
    }
}
