import AppKit
import SwiftUI

/// A compact bar for viewing and managing agent access to the current browser site.
///
/// Designed for insertion into the browser toolbar or footer. Discloses that an
/// allowed agent may read page content and fill fields, click controls and navigate within this site, and that stopping access
/// prevents further actions without claiming already executed actions are undone.
struct BrowserAgentAccessBar: View {
    @Environment(\.workspacePaneRole) private var paneRole: WorkspacePaneRole
    let currentSite: String?
    let isAllowed: Bool
    let isWorking: Bool
    let isUserInControl: Bool
    let canAllow: Bool
    let onAllow: () -> Void
    let onStop: () -> Void
    let onTakeOver: () -> Void
    let onHandBack: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            barContent(showInlineExplanation: true)
            barContent(showInlineExplanation: false)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(paneRole.background)
        .overlay(alignment: .bottom) {
            Divider()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilitySummary)
    }

    private func barContent(showInlineExplanation: Bool) -> some View {
        HStack(spacing: 8) {
            statusIcon

            siteIdentityView

            if showInlineExplanation {
                inlineExplanationView
            }

            Spacer(minLength: 4)

            if isWorking && !isUserInControl {
                workingIndicator
            }

            actionButton
        }
    }

    // MARK: - Subviews

    private var statusIcon: some View {
        Image(systemName: isAllowed ? "checkmark.shield.fill" : "shield")
            .font(.caption)
            .foregroundStyle(isAllowed ? Spectrum.success : Spectrum.secondary)
            .accessibilityHidden(true)
    }

    private var siteIdentityView: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(isAllowed && !isUserInControl ? "Agent has control" : "You have control")
                .font(.caption.weight(.medium))
                .foregroundStyle(Spectrum.text)
            Text(displaySite)
                .font(.caption2)
                .foregroundStyle(Spectrum.secondary)
                .truncationMode(.middle)
        }
            .lineLimit(1)
            .frame(maxWidth: 180, alignment: .leading)
            .help(siteTooltip)
            .accessibilityLabel(isAllowed ? "Allowed site: \(displaySite)" : "Current site: \(displaySite)")
    }

    @ViewBuilder
    private var inlineExplanationView: some View {
        Text(isUserInControl ? "Agent access is paused" :
             isAllowed ? "Agent can read, fill and navigate" : "Share page content with your selected model")
            .font(.caption2)
            .foregroundStyle(Spectrum.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .help(explanationTooltip)
    }

    private var workingIndicator: some View {
        HStack(spacing: 4) {
            ProgressView()
                .controlSize(.small)
            Text("Working…")
                .font(.caption2)
                .foregroundStyle(Spectrum.secondary)
        }
        .help("The agent is currently executing an action or reading this page.")
        .accessibilityLabel("Agent is currently working")
    }

    private var actionButton: some View {
        Group {
            if isAllowed {
                HStack(spacing: 6) {
                    Button(isUserInControl ? "Hand back" : "Take over",
                           action: isUserInControl ? onHandBack : onTakeOver)
                        .help(isUserInControl ? "Resume agent access with a fresh page revision." :
                              "Pause agent actions and take control of this page.")
                    Button(role: .destructive, action: onStop) {
                        Label("Stop Agent Access", systemImage: "xmark.circle")
                    }
                    .tint(Spectrum.danger)
                    .accessibilityLabel("Stop agent access for \(displaySite)")
                    .accessibilityHint("Immediately stops further agent actions on this site.")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Button(action: onAllow) {
                    Label("Allow Agent Access", systemImage: "checkmark.shield")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(Spectrum.accent)
                .disabled(!canAllow || currentSite == nil || (currentSite?.isEmpty == true))
                .accessibilityLabel("Allow agent access for \(displaySite)")
                .accessibilityHint("Allows the model selected in chat to receive page content and fill fields, click controls and navigate within this site.")
                .help(allowHelpText)
            }
        }
    }

    // MARK: - Helpers

    private var displaySite: String {
        guard let currentSite, !currentSite.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "No site loaded"
        }
        return currentSite
    }

    private var siteTooltip: String {
        if let currentSite, !currentSite.isEmpty {
            return isAllowed ? "Agent access granted for: \(currentSite)" : "Current site: \(currentSite)"
        } else {
            return "No web site is currently loaded in this pane."
        }
    }

    private var allowHelpText: String {
        if let currentSite, !currentSite.isEmpty {
            if canAllow {
                return "Allow the agent to inspect elements, read page content, fill fields, click controls and navigate within \(currentSite)."
            } else {
                return "Agent access cannot be granted for this address or state."
            }
        } else {
            return "Load a website to allow agent access."
        }
    }

    private var explanationTooltip: String {
        if isUserInControl { return "You have control. Hand back to resume agent access on this site." }
        if isAllowed {
            return "The agent is allowed to read page content and fill fields, click controls and navigate within this site. Stopping access prevents further actions; actions already issued are not undone."
        } else {
            return "When allowed, supported model routes in this window can inspect and act on this site. You can stop access at any time."
        }
    }

    private var accessibilitySummary: String {
        if isUserInControl { return "You have control for \(displaySite). Agent access is paused." }
        if isAllowed {
            let working = isWorking ? ", agent is currently working" : ""
            return "Agent access allowed for \(displaySite)\(working)"
        } else {
            return "Agent access not allowed for \(displaySite)"
        }
    }
}
