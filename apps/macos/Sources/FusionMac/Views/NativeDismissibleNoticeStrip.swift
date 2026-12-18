import SwiftUI

struct NativeDismissibleNoticeState {
    private var currentIdentity: String?
    private var dismissedIdentity: String?

    func isVisible(for identity: String) -> Bool { dismissedIdentity != identity }

    mutating func dismiss(_ identity: String) {
        currentIdentity = identity
        dismissedIdentity = identity
    }

    mutating func conditionChanged(to identity: String) {
        guard currentIdentity != identity else { return }
        currentIdentity = identity
        dismissedIdentity = nil
    }
}

/// Hides presentation only. The caller keeps the condition and admission state intact.
struct NativeDismissibleNoticeStrip<Content: View>: View {
    let identity: String
    let onDismiss: (() -> Void)?
    let content: Content
    @State private var state = NativeDismissibleNoticeState()

    init(identity: String, onDismiss: (() -> Void)? = nil, @ViewBuilder content: () -> Content) {
        self.identity = identity
        self.onDismiss = onDismiss
        self.content = content()
    }

    var body: some View {
        FusionMotionPresence(isPresented: state.isVisible(for: identity), style: .toast) {
            HStack(alignment: .top, spacing: 8) {
                content
                Spacer(minLength: 4)
                Button {
                    state.dismiss(identity)
                    onDismiss?()
                } label: {
                    Image(systemName: "xmark")
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(FusionInteractiveSurfaceButtonStyle(cornerRadius: Spectrum.Radius.sm, pressedScale: 0.94))
                .focusEffectDisabled()
                .foregroundStyle(Spectrum.secondary)
                .accessibilityLabel("Dismiss")
                .help("Dismiss")
            }
            .accessibilityElement(children: .contain)
        }
        .onChange(of: identity) { _, next in state.conditionChanged(to: next) }
    }
}
