import SwiftUI
import FusionCore

/// Display-only recovery surface. Its owner supplies immutable snapshots and
/// performs all admission, confirmation and retained maintenance work. Closing
/// or removing this view never releases a filesystem worker.
struct NativeGitRecoveryView: View {
    let snapshot: NativeGitIndexRecoverySnapshot?
    let isWorking: Bool
    let canRunActions: Bool
    let unavailableMessage: String?
    let errorMessage: String?
    let refusedActionMessage: String?
    let canRetryRefusedAction: Bool
    let canClose: Bool
    let onRefresh: () -> Void
    let onReadChanges: () -> Void
    let onRetryRefusedAction: () -> Void
    let onCancel: () -> Void
    let onInspectFolder: () -> Void
    let onReviewRemoval: (NativeGitIndexRecoverySnapshot, NativeGitIndexRecoverySnapshot.Entry) -> Void
    let onReviewResume: (NativeGitIndexRecoverySnapshot, NativeGitIndexRecoverySnapshot.Cleanup) -> Void
    let onReviewPreparation: (NativeGitIndexRecoverySnapshot, NativeGitIndexRecoverySnapshot.Preparation) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Git Recovery").font(.title2.weight(.semibold))
                    Text("Review backups from Git operations.").foregroundStyle(.secondary)
                }
                Spacer()
                if isWorking { ProgressView().controlSize(.small).accessibilityLabel("Updating Git recovery") }
                if isWorking { Button("Cancel", action: onCancel) }
                Button("Refresh", systemImage: "arrow.clockwise", action: onRefresh)
                    .labelStyle(.iconOnly).help("Refresh recovery backups").disabled(!canRunActions)
            }.padding(20)
            Divider()
            if let unavailableMessage, !isWorking {
                Text(verbatim: unavailableMessage).font(.callout).foregroundStyle(.secondary)
                    .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                Divider()
            }
            if let errorMessage {
                Label { Text(verbatim: errorMessage).textSelection(.enabled) }
                    icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(Spectrum.warning) }
                    .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                Divider()
            }
            content
            Divider()
            HStack(spacing: 12) {
                Button("Show Recovery Folder", systemImage: "folder", action: onInspectFolder)
                    .disabled(snapshot == nil || !canRunActions)
                Spacer()
                Button("Done", action: onClose).keyboardShortcut(.cancelAction).disabled(!canClose)
            }.padding(16)
        }
        .frame(minWidth: 520, idealWidth: 640, minHeight: 360, idealHeight: 460)
        .accessibilityIdentifier("fusion.git.recovery")
    }

    @ViewBuilder private var content: some View {
        if let snapshot, !snapshot.entries.isEmpty || !snapshot.cleanups.isEmpty || !snapshot.preparations.isEmpty {
            List {
                let eligible = snapshot.entries.filter(\.canRemove)
                let attention = snapshot.entries.filter { !$0.canRemove }
                if !snapshot.cleanups.isEmpty {
                    Section("Interrupted cleanup") {
                        ForEach(snapshot.cleanups) { cleanup in
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: "arrow.clockwise").foregroundStyle(.secondary).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(verbatim: GitStatusPath.escaped(cleanup.path)).font(.body.weight(.medium))
                                    Text("The backup cleanup stopped before finishing. Its remaining files have been verified.")
                                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(cleanup.retainedBytes), countStyle: .file))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Button("Resume Cleanup…") { onReviewResume(snapshot, cleanup) }
                                    .controlSize(.small).disabled(!canRunActions)
                            }.padding(.vertical, 6)
                        }
                    }
                }
                if !attention.isEmpty {
                    Section("Needs inspection") {
                        ForEach(attention) { row($0, snapshot: snapshot) }
                    }
                }
                if !snapshot.preparations.isEmpty {
                    Section("Unpublished preparations") {
                        ForEach(snapshot.preparations) { preparation in
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: "doc.badge.clock").foregroundStyle(.secondary).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(verbatim: preparation.name).font(.body.weight(.medium)).lineLimit(2).help(preparation.name)
                                    Text("Clearing this temporary preparation leaves the recovery backup intact.")
                                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(preparation.file.metadata.byteCount), countStyle: .file))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Button("Clear Preparation…") { onReviewPreparation(snapshot, preparation) }
                                    .controlSize(.small).disabled(!canRunActions)
                            }.padding(.vertical, 6)
                        }
                    }
                }
                if !eligible.isEmpty {
                    Section("Completed backups") {
                        ForEach(eligible) { row($0, snapshot: snapshot) }
                    }
                }
                Text("Removing a completed backup does not change your project files or Git history.")
                    .font(.caption).foregroundStyle(.secondary)
            }.listStyle(.inset)
        } else if snapshot != nil {
            VStack(spacing: 10) {
                Image(systemName: refusedActionMessage == nil ? "checkmark.circle" : "exclamationmark.triangle")
                    .font(.largeTitle).foregroundStyle(.secondary).accessibilityHidden(true)
                Text("No recovery backups").font(.headline)
                if let refusedActionMessage {
                    Text("No recovery backup is available here for the last refused Git action.")
                        .multilineTextAlignment(.center)
                    Text(verbatim: refusedActionMessage).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).textSelection(.enabled)
                    HStack(spacing: 12) {
                        Button("Read Git Changes Again", action: onReadChanges)
                        if canRetryRefusedAction {
                            Button("Try Stage Again", action: onRetryRefusedAction)
                        }
                    }.padding(.top, 6)
                } else {
                    Text("Backups will appear here after Git operations.").foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(24)
        } else {
            VStack(spacing: 10) {
                Text(isWorking ? "Reading recovery backups…" : "Recovery backups are not loaded")
                    .font(.headline)
                if !isWorking { Button("Read Backups", action: onRefresh).disabled(!canRunActions) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(24)
        }
    }

    private func row(_ entry: NativeGitIndexRecoverySnapshot.Entry,
                     snapshot: NativeGitIndexRecoverySnapshot) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: entry.canRemove ? "doc" : "exclamationmark.triangle")
                .foregroundStyle(entry.canRemove ? Spectrum.secondary : Spectrum.warning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: title(entry)).font(.body.weight(.medium)).lineLimit(2).help(title(entry))
                Text(verbatim: explanation(entry)).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if entry.retainedBytes > 0 {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(entry.retainedBytes), countStyle: .file))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if entry.canRemove {
                // Capture the rendered entry AND snapshot. A UUID-only action
                // must not silently acquire the authority of a later inventory.
                Button("Remove Backup…", role: .destructive) { onReviewRemoval(snapshot, entry) }
                    .controlSize(.small).disabled(!canRunActions)
                    .help("Review removal of this completed recovery backup")
            }
        }.padding(.vertical, 6).accessibilityElement(children: .contain)
    }

    private func title(_ entry: NativeGitIndexRecoverySnapshot.Entry) -> String {
        if let path = entry.graph?.intent.rawPath {
            return GitStatusPath.escaped(path)
        }
        return "Recovery item · " + GitStatusPath.escaped(entry.name)
    }
    private func explanation(_ entry: NativeGitIndexRecoverySnapshot.Entry) -> String {
        switch entry.state {
        case .completed: "Git recorded a completed update. This backup can be removed."
        case .aborted: "Git recorded an update that stopped before commit. This backup can be removed."
        case .unresolved: "The operation needs inspection. Keep this backup until its outcome is understood."
        case .unrecognized: "Fusion could not verify this recovery item. It will be kept for inspection."
        }
    }
}
