import SwiftUI

struct NativeLocalDataFailureView: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        // Centered while it fits; scrollable instead of clipped when a long
        // message or a large accessibility text size needs more height.
        ViewThatFits(in: .vertical) {
            failure
            ScrollView { failure }
        }
        .frame(minWidth: 760, minHeight: 540)
        .accessibilityIdentifier("fusion.localData.failure")
    }

    private var failure: some View {
        ContentUnavailableView {
            Label("Local data unavailable", systemImage: "externaldrive.badge.exclamationmark")
        } description: {
            VStack(spacing: 10) {
                Text(message)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: 440)
        } actions: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { actionButtons }
                VStack(spacing: 10) { actionButtons }
            }
        }
    }

    @ViewBuilder private var actionButtons: some View {
        Button("Try Again", action: retry)
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .accessibilityHint("Retries opening local Fusion data")
    }
}
