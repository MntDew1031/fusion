import SwiftUI

struct SidebarAccountStatusView: View {
    let presentation: SidebarAccountStatusPresentation
    var compact = false
    @State private var showsDetails = false
    @AppStorage(NativeSettingsTab.storageKey) private var settingsTab = NativeSettingsTab.models
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 8) {
            if !compact {
                Button { openWindow(id: FusionSettingsView.windowID) } label: {
                    Label("Settings", systemImage: "gearshape").font(.system(size: 13))
                }
                .buttonStyle(.plain)
                Spacer(minLength: 4)
            }
            Button { showsDetails.toggle() } label: {
                Group {
                    if presentation.needsAttention {
                        if compact {
                            Image(systemName: "exclamationmark.circle").foregroundStyle(Spectrum.warning)
                        } else {
                            Label("Attention", systemImage: "exclamationmark.circle")
                                .font(.caption).foregroundStyle(Spectrum.warning)
                        }
                    } else if presentation.isConnecting {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: presentation.accountSymbol).foregroundStyle(Spectrum.secondary)
                    }
                }
                .frame(width: compact ? Spectrum.Metric.railControl : nil,
                       height: compact ? Spectrum.Metric.railControl : nil)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .frame(minWidth: 28, minHeight: 28)
            .accessibilityLabel("Account status")
            .accessibilityValue("\(presentation.accountAccessibilityLabel); \(presentation.subscriptionAccessibilityLabel)" +
                (presentation.fusionNeedsAttention ? "; Fusion account needs attention" : ""))
            .help("Account and subscription status. Model connection status is shown in chat.")
            .popover(isPresented: $showsDetails, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Account status").font(.headline)
                    Label(presentation.accountText, systemImage: presentation.accountSymbol)
                    if presentation.fusionNeedsAttention {
                        Label("Fusion account needs attention", systemImage: "exclamationmark.circle")
                            .foregroundStyle(Spectrum.warning)
                    }
                    Text(presentation.subscriptionText)
                        .foregroundStyle(presentation.needsAttention ? Spectrum.warning : Spectrum.secondary)
                    Text("Model connections are shown in each chat.")
                        .font(.caption).foregroundStyle(Spectrum.secondary)
                    HStack {
                        Button("Account settings…") { showSettings(.account) }
                        Button("Model connections…") { showSettings(.models) }
                    }
                    .buttonStyle(.borderless)
                }
                .padding(16).frame(width: 280, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(minHeight: 28)
        .padding(.horizontal, compact ? 0 : 12)
        .padding(.vertical, compact ? 0 : 8)
        .frame(minHeight: compact ? Spectrum.Metric.railControl : 40)
        .accessibilityElement(children: .contain)
    }

    private func showSettings(_ tab: NativeSettingsTab) {
        showsDetails = false
        settingsTab = tab
        openWindow(id: FusionSettingsView.windowID)
    }
}
