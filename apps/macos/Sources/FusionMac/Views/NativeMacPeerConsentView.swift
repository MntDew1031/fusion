#if DEBUG && !FUSION_RELEASE_BUILD
import SwiftUI

@MainActor
struct NativeMacPeerConsentView: View {
    let consent: NativeMacPeerDirectConsent
    var fixtureTransport = false

    @Environment(\.fusionReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.lg) {
            VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                Text("Direct connection with \(consent.peerName)")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Spectrum.text)
                    .accessibilityAddTraits(.isHeader)
                Text("On \(consent.localName)")
                    .font(.callout)
                    .foregroundStyle(Spectrum.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                HStack(spacing: Spectrum.Space.md) {
                    Text("Direct Mac connections")
                        .foregroundStyle(Spectrum.text)
                        .accessibilityHidden(true)
                    Spacer()
                    Toggle("Direct Mac connections", isOn: Binding(
                        get: { consent.isEnabled },
                        set: { consent.setEnabled($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("macPeerConsent.enabled")
                }

                Text(fixtureTransport
                    ? "This proof uses only its local pairing relay. No Web fallback is contacted."
                    : "Your Macs stay linked, and existing sharing settings still apply.")
                    .font(.caption)
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            status

            Spacer(minLength: 0)

            HStack(spacing: Spectrum.Space.sm) {
                Spacer(minLength: 0)
                actions
            }
        }
        .padding(Spectrum.Space.xl)
        .frame(minWidth: 440, idealWidth: 500, minHeight: 300, idealHeight: 312, alignment: .topLeading)
        .background(Spectrum.canvas)
    }

    private var status: some View {
        HStack(alignment: .top, spacing: Spectrum.Space.md) {
            Image(systemName: statusSymbol)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(statusColor)
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                Text(statusTitle)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Spectrum.text)
                    .contentTransition(.opacity)
                Text(statusDetail)
                    .font(.callout)
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(Spectrum.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous)
                .strokeBorder(Spectrum.subtleSeparator, lineWidth: 0.5)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("macPeerConsent.status")
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: statusTitle)
    }

    @ViewBuilder
    private var actions: some View {
        switch consent.state {
        case .ready:
            Button("Ask to connect directly") {
                consent.ask()
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("macPeerConsent.ask")
        case .declined, .fallback:
            Button("Ask again") { consent.ask() }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("macPeerConsent.ask")
        case .asking, .connecting:
            Button("Cancel") { consent.cancel() }
                .accessibilityIdentifier("macPeerConsent.cancel")
        case .request:
            Button("Decline") { consent.decline() }
                .accessibilityIdentifier("macPeerConsent.decline")
            Button("Allow") { consent.allow() }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("macPeerConsent.allow")
        case .connected:
            Button("Turn off direct connection") { consent.turnOff() }
                .accessibilityIdentifier("macPeerConsent.turnOff")
        case .off, .turnedOff:
            EmptyView()
        }
    }

    private var statusTitle: String {
        switch consent.state {
        case .off: "Direct connection is off"
        case .ready: "Ready to ask \(consent.peerName)"
        case .asking: "Waiting for \(consent.peerName)"
        case .request: "\(consent.peerName) wants to connect directly"
        case .connecting: "Connecting directly to \(consent.peerName)"
        case .declined: "Direct connection declined"
        case .connected: "Connected directly to \(consent.peerName)"
        case .fallback: "Back on the usual connection"
        case .turnedOff: "Direct connection turned off"
        }
    }

    private var statusDetail: String {
        switch consent.state {
        case .off:
            fixtureTransport
                ? "Turn on direct connection to ask \(consent.peerName). The local pairing relay remains available."
                : "Turn on direct connection to ask \(consent.peerName). The usual connection is still available."
        case .ready:
            "If \(consent.peerName) allows, Fusion shares the local addresses of both Macs."
        case .asking:
            fixtureTransport
                ? "The local pairing relay remains in use while \(consent.peerName) decides."
                : "Fusion is using the usual connection while \(consent.peerName) decides."
        case .request:
            "Allow shares this Mac’s local network address with \(consent.peerName). You can turn off direct connection later."
        case .connecting:
            "Waiting for the direct connection to finish."
        case .declined:
            fixtureTransport
                ? "The local pairing relay remains in use. Trying again needs permission from both Macs."
                : "Fusion is using the usual connection. Trying again needs permission from both Macs."
        case .connected:
            fixtureTransport
                ? "Your Macs are using a direct connection. Turning it off returns to the local pairing relay."
                : "Your Macs are using a direct connection. Turning it off returns to the usual connection."
        case .fallback:
            fixtureTransport
                ? "Your Macs are still linked through the local pairing relay. Trying again needs permission from both Macs."
                : "Your Macs are still linked. Trying again needs permission from both Macs."
        case .turnedOff:
            fixtureTransport
                ? "The local pairing relay remains in use. Your Macs are still linked."
                : "Fusion is using the usual connection. Your Macs are still linked."
        }
    }

    private var statusSymbol: String {
        switch consent.state {
        case .off, .turnedOff: "circle"
        case .ready, .fallback: "network"
        case .asking, .request, .connecting: "circle.dotted"
        case .declined: "minus.circle"
        case .connected: "checkmark.circle.fill"
        }
    }

    private var statusColor: Color {
        switch consent.state {
        case .connected: Spectrum.success
        case .request: Spectrum.warning
        case .off, .turnedOff, .declined: Spectrum.tertiary
        case .ready, .asking, .connecting, .fallback: Spectrum.accent
        }
    }
}
#endif
