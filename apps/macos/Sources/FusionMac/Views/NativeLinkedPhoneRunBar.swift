import SwiftUI

struct NativeLinkedPhoneRunBar: View {
    let phoneName: String
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: Spectrum.Space.sm) {
            Label("Running from \(phoneName)", systemImage: "iphone")
                .font(.callout.weight(.medium))
                .lineLimit(1)
            Spacer(minLength: Spectrum.Space.sm)
            Button("Stop", systemImage: "stop.fill", action: onStop)
                .accessibilityLabel("Stop phone run")
                .accessibilityIdentifier("chat.linkedPhoneRun.stop")
        }
        .padding(Spectrum.Space.sm)
        .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.md))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.linkedPhoneRun")
    }
}
