import Foundation
import SwiftUI

struct NativeSSHCheckpointPanel: View {
    let origin: ProjectFileOrigin
    let scopeLabel: String
    let root: String
    let helper: NativeSSHHelper
    let pin: NativeSSHHelperPin
    let referencedTrashIDs: Set<String>
    let isCurrent: () -> Bool
    let begin: (@escaping @MainActor () async throws -> Void) -> Void
    let blocked: (Error) -> Void
    let close: () -> Void

    private typealias Entry = NativeSSHHelperWire.CheckpointEntry
    private typealias Preview = NativeSSHHelperWire.CheckpointPreview

    private struct Review: Identifiable {
        enum Detail {
            case preview(Preview, NativeCheckpointComparison)
            case refused(String)
        }

        let entry: Entry
        let detail: Detail
        var id: String { entry.id }
        var candidate: Preview? {
            guard case let .preview(preview, _) = detail, preview.entry.canRollback, !preview.conflict else { return nil }
            return preview
        }

        var refusal: String {
            if case let .refused(message) = detail { return message }
            return "Refused: the remote version changed after this checkpoint."
        }
    }

    private struct RollbackResult: Identifiable {
        let entry: Entry
        let message: String
        let undoID: String?
        var id: String { entry.id }
    }

    @State private var list: NativeSSHHelperWire.CheckpointList?
    @State private var reviews: [Review] = []
    @State private var results: [RollbackResult] = []
    @State private var restoreSelection: [Review] = []
    @State private var confirmingRollback = false
    @State private var pendingPurge: Entry?
    @State private var confirmingPurge = false
    @State private var notice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Remote Checkpoints").font(.headline)
                    .accessibilityIdentifier("ssh.checkpoints.heading")
                Spacer()
                if !reviews.isEmpty && !results.isEmpty {
                    Button("Rollback Results") { reviews = [] }
                }
                Button("Refresh", action: refresh)
                Button("Back", action: close)
            }
            ProjectFileOriginLabel(origin, showsDetail: true)
            Text(verbatim: "\(scopeLabel)\n\(root)")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("ssh.checkpoints.scope")
            if list?.entries.contains(where: protectsTrash) == true {
                Text("Marked checkpoints protect items in Trash. To permanently delete those items, purge each marked checkpoint before retrying Empty Trash.")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            if let list {
                Text("\(list.entries.count) of \(list.limit) checkpoints")
                    .accessibilityIdentifier("ssh.checkpoints.count")
                if list.entries.count >= list.limit {
                    Text("Purge a checkpoint to make room for new changes or rollback.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if list.entries.isEmpty {
                    Text("No checkpoints for this folder.").foregroundStyle(.secondary)
                } else {
                    checkpointList(list.entries)
                    Button("Preview All") { preview(list.entries) }
                        .accessibilityIdentifier("ssh.checkpoints.previewAll")
                }
            }
            if !reviews.isEmpty { previewList }
            else if !results.isEmpty { resultList }
            if let notice { Text(notice).font(.caption).fixedSize(horizontal: false, vertical: true) }
        }
        .onAppear(perform: refresh)
        .alert(rollbackTitle, isPresented: $confirmingRollback) {
            Button(undoing ? "Undo Rollback" : "Roll Back", role: .destructive) { rollback(restoreSelection) }
                .accessibilityIdentifier("ssh.checkpoints.rollback.confirm")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The helper checks each reviewed remote version again before restoring it and saves an inverse checkpoint for Undo.")
        }
        .alert("Permanently purge this checkpoint?", isPresented: $confirmingPurge, presenting: pendingPurge) { entry in
            Button("Purge Checkpoint", role: .destructive) { purge(entry) }
                .accessibilityIdentifier("ssh.checkpoints.purge.confirm")
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            let warning = entry.state == .uncertain ? "\nThe operation outcome is still uncertain." : ""
            Text(verbatim: "\(pathLabel(entry))\n\(entry.id)\nThis removes the checkpoint's rollback history. Trash items are removed separately.\(warning)")
        }
    }

    private func checkpointList(_ entries: [Entry]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(entries) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: pathLabel(entry)).fontWeight(.medium)
                            Text("\(entry.action.rawValue.capitalized) · \(stateLabel(entry))")
                                .foregroundStyle(.secondary)
                            Text(verbatim: entry.id).font(.system(.caption2, design: .monospaced))
                            if protectsTrash(entry) {
                                Text("Protects this Trash item").foregroundStyle(.secondary)
                            }
                        }.font(.caption)
                        Spacer()
                        Button("Preview") { preview([entry]) }
                            .accessibilityLabel("Preview rollback for \(pathLabel(entry))")
                        Button("Purge…") {
                            pendingPurge = entry
                            confirmingPurge = true
                        }
                        .accessibilityLabel("Purge checkpoint \(entry.id) for \(pathLabel(entry))")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(height: 126)
        .accessibilityIdentifier("ssh.checkpoints.entries")
    }

    private var previewList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(reviews.count == 1 && reviews.first?.entry.action == .rollback ? "Undo Preview" : "Rollback Preview")
                .font(.subheadline)
                .accessibilityIdentifier("ssh.checkpoints.preview")
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(reviews) { review in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: pathLabel(review.entry)).fontWeight(.semibold)
                            switch review.detail {
                            case .refused(let reason):
                                Text(reason).font(.caption)
                            case .preview(let preview, let comparison):
                                comparison
                                if preview.conflict { Text(review.refusal).font(.caption) }
                            }
                            if review.candidate != nil {
                                Button(review.entry.action == .rollback ? "Undo…" : "Review Rollback…") {
                                    confirmRollback([review])
                                }
                                    .accessibilityLabel("Review rollback for \(pathLabel(review.entry))")
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }.frame(maxHeight: 156)
            if reviews.count > 1 {
                Button("Review Rollback for All Eligible…") { confirmRollback(reviews) }
                    .disabled(!reviews.contains { $0.candidate != nil })
                    .accessibilityIdentifier("ssh.checkpoints.rollbackAll")
            }
        }
    }

    private var resultList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Rollback Results").font(.subheadline)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(results) { result in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: pathLabel(result.entry)).fontWeight(.medium)
                                Text(result.message)
                            }.font(.caption)
                            Spacer()
                            if let undoID = result.undoID {
                                Button("Review Undo…") {
                                    if let inverse = list?.entries.first(where: { $0.id == undoID }) { preview([inverse]) }
                                }
                                .disabled(list?.entries.contains(where: { $0.id == undoID }) != true)
                                .accessibilityLabel("Review Undo for \(pathLabel(result.entry))")
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }.frame(maxHeight: 104)
        }
        .accessibilityIdentifier("ssh.checkpoints.results")
    }

    private func refresh() {
        operate {
            reviews = []
            try await reloadList()
        }
    }

    private func reloadList() async throws {
        list = nil
        let fresh = try await helper.checkpoints(pin: pin, root: root)
        try requireCurrent()
        list = fresh
    }

    private func preview(_ entries: [Entry]) {
        operate {
            reviews = []
            for entry in entries {
                try requireCurrent()
                guard entry.canRollback else {
                    reviews.append(Review(entry: entry, detail: .refused("Rollback unavailable. \(stateLabel(entry)).")))
                    continue
                }
                do {
                    let preview = try await helper.checkpointPreview(pin: pin, root: root, id: entry.id)
                    try requireCurrent()
                    reviews.append(Review(entry: preview.entry, detail: .preview(preview.withoutContent, comparison(preview))))
                } catch {
                    try requireCurrent()
                    guard itemRefusal(error) else { throw error }
                    reviews.append(Review(entry: entry, detail: .refused("Refused: \(error.localizedDescription)")))
                }
            }
        }
    }

    private var undoing: Bool {
        restoreSelection.count == 1 && restoreSelection.first?.entry.action == .rollback
    }

    private var rollbackTitle: String {
        if undoing { return "Undo this rollback?" }
        let count = restoreSelection.compactMap(\.candidate).count
        return count == 1 ? "Roll back this checkpoint?" : "Roll back \(count) checkpoints?"
    }

    private func confirmRollback(_ selection: [Review]) {
        guard isCurrent(), selection.contains(where: { $0.candidate != nil }) else { return }
        restoreSelection = selection
        confirmingRollback = true
    }

    private func rollback(_ selection: [Review]) {
        operate {
            reviews = []
            results = []
            list = nil
            for (index, review) in selection.enumerated() {
                try requireCurrent()
                guard let preview = review.candidate else {
                    results.append(RollbackResult(entry: review.entry, message: review.refusal, undoID: nil))
                    continue
                }
                do {
                    let undoID = try await helper.rollbackCheckpoint(pin: pin, root: root, preview: preview)
                    try requireCurrent()
                    results.append(RollbackResult(entry: preview.entry, message: "Restored. Undo checkpoint saved.", undoID: undoID))
                } catch {
                    try requireCurrent()
                    if itemRefusal(error) {
                        results.append(RollbackResult(entry: preview.entry, message: "Refused: \(error.localizedDescription)", undoID: nil))
                    } else {
                        results.append(RollbackResult(entry: preview.entry, message: error.localizedDescription, undoID: nil))
                        for remaining in selection.dropFirst(index + 1) {
                            results.append(RollbackResult(entry: remaining.entry,
                                                          message: remaining.candidate == nil ? remaining.refusal :
                                                            "Skipped after an unconfirmed rollback.", undoID: nil))
                        }
                        throw error
                    }
                }
            }
            try await reloadList()
        }
    }

    private func purge(_ entry: Entry) {
        operate {
            guard list?.entries.contains(where: { $0.id == entry.id }) == true else { return }
            pendingPurge = nil
            reviews = []
            list = nil
            try await helper.purgeCheckpoint(pin: pin, root: root, id: entry.id)
            try requireCurrent()
            notice = "Checkpoint \(entry.id) purged."
            try await reloadList()
        }
    }

    private func operate(_ work: @escaping @MainActor () async throws -> Void) {
        guard isCurrent() else { return }
        begin {
            try requireCurrent()
            notice = nil
            do { try await work() }
            catch {
                try requireCurrent()
                blocked(error)
                throw error
            }
        }
    }

    private func requireCurrent() throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
    }

    private func itemRefusal(_ error: Error) -> Bool {
        guard let failure = error as? NativeSSHHelperError else { return false }
        return [.conflict, .pathRefused, .pathMissing, .limit, .checkpointLimit].contains(failure)
    }

    private func pathLabel(_ entry: Entry) -> String {
        entry.destination.map { "\(entry.path) → \($0)" } ?? entry.path
    }

    private func protectsTrash(_ entry: Entry) -> Bool {
        entry.recoveryId.map(referencedTrashIDs.contains) ?? false
    }

    private func stateLabel(_ entry: Entry) -> String {
        switch entry.state {
        case .committed: "Committed"
        case .published: "Reconciled · Published"
        case .notPublished: "Reconciled · Not Published"
        case .uncertain: "Reconciled · Publication Uncertain"
        }
    }

    private func comparison(_ preview: Preview) -> NativeCheckpointComparison {
        let before = preview.beforeExists ? preview.before?.data : Data()
        let current = preview.currentExists ? preview.current?.data : Data()
        let diff = if let before, let current { NativeCheckpointComparison.textDiff(from: current, to: before) }
            else { Optional<String>.none }
        return NativeCheckpointComparison(
            current: describe(preview.current, exists: preview.currentExists, revision: preview.currentRevision),
            restore: describe(preview.before, exists: preview.beforeExists, revision: preview.beforeRevision),
            diff: diff
        )
    }

    private func describe(_ read: NativeSSHHelperWire.Read?, exists: Bool, revision: String) -> String {
        guard exists else { return "Absent" }
        guard let read else { return "Present · Revision \(revision)" }
        return "Mode \(String(read.entry.mode, radix: 8)), \(read.data.count) bytes, SHA256 \(read.sha256)"
    }
}
