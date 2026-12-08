import SwiftUI

/// The warning remains reachable even if focus moved away from its source tab.
/// Dismissal acknowledges presentation only; the draft and recovery data stay.
struct ProjectSourceSaveReviewBanner: View {
    let workspace: WorkspaceStore
    var body: some View {
        if let saves = workspace.projects?.sourceSaves, saves.state == .needsProjectAccess {
            VStack(alignment: .leading, spacing: 8) {
                NativeDismissibleNoticeStrip(identity: "sourceSaveReadOnly:\(saves.bufferID?.uuidString ?? "")") {
                Label("This project's older approval is read-only. Your current edits remain in a separate unsaved copy.",
                      systemImage: "folder.badge.plus")
                    .foregroundStyle(Spectrum.warning)
                }
                HStack(spacing: 10) {
                    Button("Enable Project Editing…") { workspace.openProject() }
                        .disabled(workspace.isInputFrozen || workspace.hasPendingConfirmation)
                        .help("This project's older approval is read-only. Your current edits remain in a separate unsaved copy. Choose the project folder once to enable Save for files opened afterward.")
                        .accessibilityHint("This project's older approval is read-only. Current edits remain in a separate unsaved copy.")
                    Spacer(minLength: 0)
                }
            }
            .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
            .padding(12).background(Spectrum.raised)
            .accessibilityElement(children: .contain)
        } else if let saves = workspace.projects?.sourceSaves, saves.needsReview {
            VStack(alignment: .leading, spacing: 8) {
                NativeDismissibleNoticeStrip(identity: "sourceSaveReview:\(saves.bufferID?.uuidString ?? "")") {
                Label("Save needs review for \(saves.displayName ?? "the source file"). The editor was not marked saved.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Spectrum.warning)
                }
                HStack(spacing: 10) {
                    Button("Show File") { workspace.showSourceSaveReview() }
                        .disabled(workspace.isInputFrozen || workspace.hasPendingConfirmation)
                        .help("Save needs review. The editor was not marked saved; show the affected file.")
                        .accessibilityHint("The editor was not marked saved. Show the affected file.")
                    Button("Keep Draft and Dismiss") { saves.acknowledgeReview() }
                        .help("Dismiss the review hold without changing the draft, saved baseline, or recovery data.")
                    Spacer(minLength: 0)
                }
            }
            .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
            .padding(12).background(Spectrum.raised)
            .accessibilityElement(children: .contain)
        }
    }
}
