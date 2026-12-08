import AppKit
import SwiftUI

struct NativeVendorStatusPresentation {
    let vendor: NativeVendorExec.Vendor
    let status: NativeVendorProgramStatus

    private var policy: NativeVendorCompatibility.Policy { NativeVendorCompatibility.policy(for: vendor) }

    var installedVersionText: String {
        "Installed version: \(status.installedVersion ?? "Not found")"
    }

    var statusText: String {
        switch status.state {
        case .supported: "Supported"
        case .newerThanTested: "Newer than tested — should work"
        case .incompatible: "Not compatible"
        case .updateRequired: "Update needed: \(policy.updateCommand)"
        case .unavailable: "Unavailable"
        }
    }

    var reasonText: String? { status.reason }

    var testedVersionHelp: String? {
        switch status.state {
        case .incompatible:
            "Use a tested version: \(policy.name) \(policy.newestTested). Then Check again."
        case .supported, .newerThanTested, .updateRequired, .unavailable:
            nil
        }
    }

    var commandToCopy: String? {
        switch status.state {
        case .updateRequired: policy.updateCommand
        case .incompatible: policy.testedVersionCommand
        case .supported, .newerThanTested, .unavailable: nil
        }
    }

    var chatBannerText: String? {
        switch status.state {
        case .supported, .newerThanTested:
            nil
        case .updateRequired:
            "\(policy.name) needs an update. Run \(policy.updateCommand), then Check again in Settings → Models."
        case .incompatible:
            "\(policy.name) cannot run: \(status.reason ?? "This version failed Fusion's compatibility check.") \(testedVersionHelp ?? "Use a tested version.")"
        case .unavailable:
            "\(policy.name) cannot run: \(status.reason ?? "No trusted installation was found.") Check again in Settings → Models."
        }
    }

    static func vendor(for provider: NativeLocalProviderKind) -> NativeVendorExec.Vendor? {
        switch provider {
        case .codex: .codex
        case .claude: .claude
        default: nil
        }
    }
}

struct NativeVendorProgramStatusView: View {
    let vendor: NativeVendorExec.Vendor
    let status: NativeVendorProgramStatus?
    let isChecking: Bool
    let checkAgain: () -> Void

    private var prefix: String { vendor == .codex ? "chatGPT.codex" : "subscription.claude" }

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            if let status {
                let presentation = NativeVendorStatusPresentation(vendor: vendor, status: status)
                Text(presentation.installedVersionText)
                    .accessibilityIdentifier(prefix + ".installedVersion")
                Text(presentation.statusText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(status.state == .supported ? Spectrum.success :
                                     status.state == .newerThanTested ? Spectrum.secondary : Spectrum.warning)
                    .accessibilityIdentifier(prefix + ".compatibilityStatus")
                if let reason = presentation.reasonText {
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(prefix + ".compatibilityReason")
                }
                if let help = presentation.testedVersionHelp {
                    Text(help).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(prefix + ".testedVersionHelp")
                }
                if let command = presentation.commandToCopy {
                    HStack(spacing: Spectrum.Space.sm) {
                        Text(command).font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .accessibilityIdentifier(prefix + ".command")
                        Button("Copy command") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(command, forType: .string)
                        }
                        .accessibilityIdentifier(prefix + ".copyCommand")
                    }
                }
            } else {
                Text("Checking installed version…")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: Spectrum.Space.xs) {
                Button("Check again", action: checkAgain)
                    .disabled(isChecking)
                    .accessibilityIdentifier(prefix + ".checkAgain")
                if isChecking { ProgressView().controlSize(.small) }
            }
        }
        .font(.caption)
    }
}
