import SwiftUI

/// Shared presentation of the native approval preference. The caller remains
/// responsible for persisting a selection and computing Full access availability.
struct NativeAgentApprovalPicker: View {
    let mode: NativeAgentApprovalMode?
    let fullAccessAvailable: Bool
    var selectionEnabled = true
    var unavailableReason: String? = nil
    let onSelect: (NativeAgentApprovalMode) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.md) {
            HStack(alignment: .firstTextBaseline) {
                Text("How should Fusion actions be approved?")
                    .font(.headline)
                    .foregroundStyle(Spectrum.text)
                Spacer(minLength: Spectrum.Space.sm)
                if let url = Self.documentationURL(feed: NativeUpdateController.productionFeedURL()) {
                    Link("Learn more", destination: url).font(.caption)
                }
            }

            VStack(spacing: Spectrum.Space.sm) {
                ForEach(NativeAgentApprovalMode.allCases) { option in
                    optionRow(option)
                }
            }

            Text("Fusion still respects your folder permissions, macOS protections and tool limits.")
                .font(.caption)
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func optionRow(_ option: NativeAgentApprovalMode) -> some View {
        let available = option != .fullAccess || fullAccessAvailable
        let selected = mode == option
        let warning = option == .fullAccess

        return Button {
            onSelect(option)
        } label: {
            HStack(alignment: .top, spacing: Spectrum.Space.md) {
                Self.icon(for: option)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(warning ? Spectrum.warning : Spectrum.accent)
                    .frame(width: Spectrum.Space.xl, height: Spectrum.Space.xl)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                    Text(option.title)
                        .font(.system(size: Spectrum.TypeSize.body, weight: .semibold))
                        .foregroundStyle(warning ? Spectrum.warning : Spectrum.text)
                    Text(option.summary)
                        .font(.system(size: Spectrum.TypeSize.control))
                        .foregroundStyle(warning ? Spectrum.warning : Spectrum.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if warning && !available, let unavailableReason {
                        Text(unavailableReason)
                            .font(.caption)
                            .foregroundStyle(Spectrum.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: Spectrum.Space.sm)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: Spectrum.TypeSize.control, weight: .semibold))
                        .foregroundStyle(warning ? Spectrum.warning : Spectrum.accent)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spectrum.Space.md)
            .background(selected ? Spectrum.selection : Spectrum.raised,
                        in: RoundedRectangle(cornerRadius: Spectrum.Radius.lg))
            .overlay {
                RoundedRectangle(cornerRadius: Spectrum.Radius.lg)
                    .strokeBorder(selected ? (warning ? Spectrum.warning : Spectrum.accent) : Spectrum.subtleSeparator)
            }
            .contentShape(RoundedRectangle(cornerRadius: Spectrum.Radius.lg))
        }
        .buttonStyle(.plain)
        .disabled(!available || !selectionEnabled)
        .opacity(available ? 1 : 0.7)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(available ? "Select approval mode" : (unavailableReason ?? "Opt in per chat"))
    }

    static func symbol(for option: NativeAgentApprovalMode) -> String {
        switch option {
        case .askForApproval: "hand.raised"
        case .approveForMe: "shield"
        case .fullAccess: "exclamationmark.shield"
        }
    }

    static func icon(for option: NativeAgentApprovalMode) -> some View {
        Image(systemName: symbol(for: option))
            .overlay {
                if option == .approveForMe {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 5, weight: .bold))
                        .offset(y: -1)
                }
            }
    }

    static func documentationURL(feed: URL?) -> URL? {
        guard let feed, var parts = URLComponents(url: feed, resolvingAgainstBaseURL: false) else { return nil }
        let path = parts.path.split(separator: "/")
        let document = "/docs/macos/agent-approval-modes.md"
        if NativeUpdateFeed.GitHubRelease(feedURL: feed) != nil {
            parts.path = "/\(path[0])/fusion/blob/main" + document
        } else if path.count == 7, path.prefix(3).elementsEqual(["api", "v1", "repos"]),
                  path.suffix(2).elementsEqual(["releases", "latest"]) {
            parts.path = "/\(path[3])/\(path[4])/src/branch/main" + document
        } else {
            return nil
        }
        return parts.url
    }
}
