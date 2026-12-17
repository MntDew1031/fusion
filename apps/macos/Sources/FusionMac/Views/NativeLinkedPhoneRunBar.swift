import SwiftUI

struct NativeLinkedPhoneRunBar: View {
    let phoneName: String
    var modelName: String? = nil
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: Spectrum.Space.sm) {
            VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                Label("Running from \(phoneName)", systemImage: "iphone")
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                if let modelName {
                    Text(modelName)
                        .font(.caption)
                        .foregroundStyle(Spectrum.secondary)
                        .lineLimit(1)
                }
            }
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
