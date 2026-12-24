import SwiftUI

/// Inert copy only; the workspace remains the authority for granting and using tools.
struct ChatProjectAccessPresentation: Equatable {
    let title: String
    let symbol: String
    let detail: String
    let notice: String?
    let fullAccessRecoveryReason: String?

    init(projectName: String?, matches: Bool, enabled: Bool, preparing: Bool,
         hasFileContext: Bool, effectiveAccessLabel: String, fullAccessUnavailable: Bool = false,
         folderUnavailable: Bool = false) {
        fullAccessRecoveryReason = fullAccessUnavailable && !folderUnavailable && !preparing && !hasFileContext
            ? "Full access is not active because this chat’s folder permission could not be verified."
            : nil
        let detail: String
        let disconnected = "\(projectName ?? "This chat’s project") is disconnected. Choose its folder to reconnect."
        let unavailable = "\(projectName ?? "This chat’s project") is unavailable. Reconnect its folder to continue."
        notice = folderUnavailable ? unavailable : !matches ? disconnected
            : preparing ? "Preparing project tools…" : nil
        if folderUnavailable {
            title = "Folder unavailable"
            symbol = "folder.badge.questionmark"
            detail = unavailable
        } else if hasFileContext {
            title = "Attached file only"
            symbol = "doc.text"
            detail = "Only the captured file text is shared. Project tools are paused until the file context is removed."
        } else if !matches {
            title = "Project disconnected"
            symbol = "folder.badge.questionmark"
            detail = disconnected
        } else if preparing {
            title = "Preparing access…"
            symbol = "hourglass"
            detail = "Preparing project tools…"
        } else if enabled {
            title = effectiveAccessLabel
            symbol = "folder.badge.checkmark"
            detail = "\(effectiveAccessLabel) · \(projectName ?? "Project")"
        } else if projectName != nil {
            title = "No project access"
            symbol = "lock.shield"
            detail = "This chat does not currently have project tools."
        } else {
            title = "No project access"
            symbol = "lock.shield"
            detail = "Open a project to enable agent file access. Chat does not grant access to your files."
        }
        self.detail = [detail, fullAccessRecoveryReason].compactMap { $0 }.joined(separator: " ")
    }
}

/// Composer chrome shared with visual fixtures. Only the folder name can shrink.
struct ChatComposerAccessButtonLabel: View {
    let mode: NativeAgentApprovalMode
    let connectedProjectName: String?
    let warnsAboutAutomaticEdits: Bool
    var effectiveAccessTitle: String? = nil

    static func displayedTitle(mode: NativeAgentApprovalMode, effectiveAccessTitle: String?) -> String {
        effectiveAccessTitle ?? mode.title
    }

    var body: some View {
        // In a narrow pane the words go and the icon stays, so Send keeps its place.
        // The button's help and accessibility value always say the full state.
        ViewThatFits(in: .horizontal) {
            row(showsTitle: true)
            row(showsTitle: false)
        }
    }

    private func row(showsTitle: Bool) -> some View {
        HStack(spacing: Spectrum.Space.xs) {
            Group {
                if effectiveAccessTitle != nil {
                    Image(systemName: "folder")
                } else {
                    NativeAgentApprovalPicker.icon(for: mode)
                }
            }
            .font(.system(size: 14))
            .accessibilityHidden(true)
            if showsTitle {
                Text(Self.displayedTitle(mode: mode, effectiveAccessTitle: effectiveAccessTitle))
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityIdentifier("chat.approvalMode")
            }
            if showsTitle, let connectedProjectName {
                Text("·").fixedSize(horizontal: true, vertical: false)
                    .accessibilityHidden(true)
                Text(connectedProjectName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    // A long name shortens before the title gives way.
                    .frame(idealWidth: 0)
                    .layoutPriority(-1)
            }
            Image(systemName: "chevron.down")
                .font(.system(size: 12))
                .accessibilityHidden(true)
        }
        .font(.system(size: Spectrum.TypeSize.control))
        .foregroundStyle(effectiveAccessTitle == nil && (mode == .fullAccess || warnsAboutAutomaticEdits) ? Spectrum.warning : Spectrum.secondary)
        .padding(.horizontal, Spectrum.Space.sm)
        .frame(minHeight: Spectrum.Metric.control, alignment: .leading)
        .background(Spectrum.field, in: RoundedRectangle(cornerRadius: Spectrum.Radius.md))
        .contentShape(RoundedRectangle(cornerRadius: Spectrum.Radius.md))
    }
}

/// The project section names the folder once; capability details remain in
/// the composer's accessibility value and help, outside the menu.
struct ChatComposerAccessPopoverPresentation {
    let folderName: String

    init(projectName: String?) {
        folderName = projectName ?? "No Project"
    }

    var visibleLines: [String] { [folderName] }
}

/// The mode picker keeps its original heading, rows, and footer before this
/// optional project section. The caller retains ownership of each folder action.
struct ChatComposerAccessPopover<Actions: View>: View {
    let mode: NativeAgentApprovalMode?
    let modesEnabled: Bool
    let projectName: String?
    let onSelect: (NativeAgentApprovalMode) -> Void
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        let presentation = ChatComposerAccessPopoverPresentation(projectName: projectName)
        VStack(alignment: .leading, spacing: Spectrum.Space.md) {
            NativeAgentApprovalPicker(mode: mode, fullAccessAvailable: true,
                                      selectionEnabled: modesEnabled, onSelect: onSelect)
            Divider()
            VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                Text("Project folder")
                    .font(.headline)
                    .foregroundStyle(Spectrum.text)
                Text(presentation.folderName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Spectrum.text)
                actions()
            }
        }
        .padding(Spectrum.Space.lg)
        .frame(width: 400)
    }
}
