import SwiftUI

struct UnavailableFeatureView: View {
    let title: String
    let symbol: String
    let detail: String
    let phase: String
    var projectPath: String? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Image(systemName: symbol)
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(Spectrum.accent)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.title2.weight(.semibold))
                    .textSelection(.enabled)
                Text(detail)
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let projectPath {
                    Text(projectPath)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(Spectrum.body)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Label("Not implemented in this build", systemImage: "hammer")
                    .font(.caption)
                    .foregroundStyle(Spectrum.warning)
                Text(phase)
                    .font(.caption)
                    .foregroundStyle(Spectrum.info)
                if let actionTitle, let action {
                    Button(actionTitle, action: action)
                        .controlSize(.large)
                        .padding(.top, 4)
                }
            }
            .frame(maxWidth: 520, alignment: .leading)
            .padding(32)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Spectrum.field)
        .foregroundStyle(Spectrum.text)
    }
}
