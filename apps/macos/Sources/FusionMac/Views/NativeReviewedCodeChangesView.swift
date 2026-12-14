import AppKit
import Foundation
import FusionCore
import SwiftUI

struct NativeReviewedCodeRequest: Identifiable {
    struct Selection {
        let source: EditorSourceBinding
        let expected: Data
        let replacement: String
    }
    let id = UUID()
    let threadID: UUID
    let messageID: UUID
    let blocks: [ChatReviewedCodeBlock]
    enum Destination {
        case local(ProjectWindowStore, ProjectSelectionContext, Selection?)
        case ssh(NativeSSHReviewedProject)

        var displayName: String {
            switch self {
            case .local(_, let project, _): project.displayName
            case .ssh(let project): "\(project.host.name) · \(project.root)"
            }
        }

        var editorSelection: Selection? {
            if case .local(_, _, let selection) = self { return selection }
            return nil
        }
    }
    let destination: Destination
    let isCurrent: () -> Bool
}

/// Uses the same hunk choices and checkpoint journal as project mutation review.
struct NativeReviewedCodeChangesView: View {
    @Environment(NativeProjectServices.self) private var projects
    @Environment(\.dismiss) private var dismiss
    let request: NativeReviewedCodeRequest?
    let store: NativeProjectCheckpointStore?
    private let isSyntheticQA: Bool
    @State private var transaction: NativeReviewedFileTransactionSession?
    @State private var root: URL?
    @State private var rows: [Row] = []
    @State private var useSelection = false
    @State private var chosenPath: ProjectRelativePath?
    @State private var issue: String?
    @State private var needsReviewAgain = false
    @State private var busy = false
    @State private var showCompleteFiles = false
    private enum Checkpoint {
        case local(UUID)
        case ssh(String)
    }

    @State private var applied: Checkpoint?
    @State private var appliedPaths: [ProjectRelativePath] = []
    @State private var undone = false

    private struct Row: Identifiable {
        var id: ProjectRelativePath { path }
        let path: ProjectRelativePath
        let before: Data?
        let proposed: String
        let plan: NativeAgentMutationHunkPlan
        let deletesFile: Bool
        var selected: Set<Int>
        var included = true
        var willApply: Bool { included && (deletesFile || !selected.isEmpty || (before == nil && plan.hunks.isEmpty)) }

        var label: String { (deletesFile ? "Delete " : before == nil ? "Create " : "Replace ") + path.checkpointDisplayPath }
        var previewText: String {
            let original = String(decoding: before ?? Data(), as: UTF8.self)
            if deletesFile { return "" }
            return selected.isEmpty ? original : (try? plan.selectedText(hunkIDs: selected)) ?? proposed
        }
        var preview: NativeAgentReviewDiff? {
            NativeAgentReviewDiff(original: String(decoding: before ?? Data(), as: UTF8.self), proposed: previewText)
        }
    }

    init(request: NativeReviewedCodeRequest, store: NativeProjectCheckpointStore) {
        self.request = request
        self.store = store
        isSyntheticQA = false
    }

#if FUSION_VISUAL_QA_PROFILE
    /// Uses the real chooser rendering with fixed in-memory rows. No request,
    /// checkpoint store, project selection, or transaction is constructed.
    init(syntheticQA: Void) {
        request = nil
        store = nil
        isSyntheticQA = true
        _rows = State(initialValue: Self.syntheticRows())
    }

    private static func syntheticRows() -> [Row] {
        let files = [
            ("Sources/FlightDistance.swift", "let distance = 4\n", "let distance = 5\n"),
            ("Documentation/Distance.md", "# Distance\nMeters.\n", "# Distance\nKilometers.\n")
        ]
        return files.compactMap { path, original, proposed in
            guard let path = try? ChatReviewedCodeBlock.relativePath(path),
                  let plan = try? NativeAgentMutationHunkPlan(originalText: original, proposedText: proposed) else {
                return nil
            }
            return Row(path: path, before: Data(original.utf8), proposed: proposed, plan: plan,
                deletesFile: false, selected: Set(plan.hunks.map(\.id)))
        }
    }
#endif

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Review file changes").font(.title2.weight(.semibold))
            Text(request?.destination.displayName ?? "Synthetic two-file review").foregroundStyle(.secondary)
            if let issue { Text(issue).foregroundStyle(.red).accessibilityIdentifier("chat.code.reviewIssue") }
            if applied != nil {
                Text(undone ? "Changes undone" : "Applied \(appliedPaths.count) files")
                    .accessibilityIdentifier("chat.code.reviewResult")
                ForEach(appliedPaths, id: \.self) { Text($0.checkpointDisplayPath) }
            } else {
                if request?.blocks.count == 1, request?.blocks.first?.deletesFile != true, root != nil {
                    HStack {
                        Button("Choose Project File…", action: chooseFile).disabled(busy)
                        if request?.destination.editorSelection != nil {
                            Button(useSelection ? "Use Entire File" : "Use Editor Selection") {
                                useSelection.toggle()
                                reload()
                            }.disabled(busy)
                        }
                    }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        ForEach($rows) { $row in
                            Toggle(row.label, isOn: $row.included)
                                .toggleStyle(.checkbox)
                                .disabled(busy || (!row.deletesFile && row.before != nil && row.plan.hunks.isEmpty))
                                .accessibilityIdentifier("chat.code.include.\(row.path.checkpointDisplayPath)")
                            if let preview = row.preview {
                                Text("+\(preview.added) −\(preview.removed) lines")
                                    .font(.caption.weight(.semibold))
                                    .accessibilityIdentifier("chat.code.counts.\(row.path.checkpointDisplayPath)")
                            }
                            DisclosureGroup("Inspect \(row.path.checkpointDisplayPath) diff") {
                                Toggle("Show full files side by side", isOn: $showCompleteFiles)
                                    .toggleStyle(.checkbox)
                                if showCompleteFiles {
                                    HStack(alignment: .top, spacing: 12) {
                                        NativeAgentReviewText(text: String(decoding: row.before ?? Data(), as: UTF8.self),
                                            accessibilityTitle: "Original \(row.path.checkpointDisplayPath)", wrapsLines: true)
                                        NativeAgentReviewText(text: row.previewText,
                                            accessibilityTitle: "Proposed \(row.path.checkpointDisplayPath)", wrapsLines: true)
                                    }
                                    .frame(height: 180)
                                } else if let preview = row.preview {
                                    NativeAgentReviewText(text: preview.text,
                                        accessibilityTitle: "Changes to \(row.path.checkpointDisplayPath)",
                                        wrapsLines: true, initialScrollLocation: preview.firstChangeUTF16,
                                        highlights: preview.highlights)
                                        .frame(maxWidth: 620, minHeight: 180)
                                }
                            }
                            .accessibilityIdentifier("chat.code.diff.\(row.path.checkpointDisplayPath)")
                            if row.included {
                                NativeReviewedHunkChoices(plan: row.plan, selected: $row.selected,
                                    disabled: busy || row.deletesFile)
                            }
                        }
                    }
                }
            }
            HStack {
                Button(applied == nil ? "Cancel" : "Done") { dismiss() }.disabled(busy)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                if let applied, !undone {
                    Button("Undo") { undo(applied) }.disabled(busy)
                        .accessibilityIdentifier("chat.code.undoBundle")
                } else if needsReviewAgain {
                    Button("Review again", action: reload).disabled(busy)
                } else if applied == nil {
                    let count = rows.filter(\.willApply).count
                    Button("Apply \(count) \(count == 1 ? "file" : "files")", action: apply)
                        .buttonStyle(.borderedProminent)
                        .disabled(count == 0 || busy || isSyntheticQA)
                        .accessibilityIdentifier("chat.code.applyFiles")
                }
            }
        }
        .padding(24)
        .frame(width: 710, height: 560)
        .interactiveDismissDisabled(busy)
        .task { if !isSyntheticQA { await prepare() } }
        .onDisappear { transaction?.fence.revoke() }
    }

    private func prepare() async {
        guard let request, let store else { return }
        busy = true
        defer { busy = false }
        do {
            switch request.destination {
            case .local(let owner, let project, _):
                let root = try await owner.reviewedFileWriteURL(for: project)
                guard request.isCurrent() else { throw ProjectAccessError.staleSelection }
                transaction = try NativeReviewedFileTransactionSession(url: root, selection: project, store: store)
                self.root = root
            case .ssh(let project):
                guard project.pin.supportsGroupedEdits else { throw NativeSSHHelperError.groupedUpdateRequired }
                guard request.blocks.allSatisfy({ block in
                    block.pathHint.flatMap { try? ChatReviewedCodeBlock.relativePath($0) } != nil
                }) else {
                    issue = "An SSH review needs a relative path for every file."
                    return
                }
            }
            try await loadRows()
        } catch { report(error) }
    }

    private func reload() {
        guard !busy, !isSyntheticQA else { return }
        busy = true
        rows = []
        Task {
            defer { busy = false }
            do { try await loadRows() }
            catch { report(error) }
        }
    }

    private func loadRows() async throws {
        guard let request else { throw ProjectAccessError.staleSelection }
        guard request.isCurrent() else { throw ProjectAccessError.staleSelection }
        var prepared: [Row] = []
        for block in request.blocks {
            let selected = useSelection ? request.destination.editorSelection : nil
            guard let path = selected?.source.relativePath ?? chosenPath ?? block.pathHint.flatMap({
                try? ChatReviewedCodeBlock.relativePath($0)
            }) else { continue }
            let before: Data?
            switch request.destination {
            case .local:
                guard let transaction else { throw ProjectAccessError.staleSelection }
                before = try await transaction.capture(path: path).data
            case .ssh(let project):
                do { before = try await project.client.read(pin: project.pin, root: project.root, path: path.checkpointDisplayPath).data }
                catch NativeSSHHelperError.pathMissing { before = nil }
            }
            if block.deletesFile, before == nil {
                throw NativeReviewedFileTransactionSession.Failure.stale([path])
            }
            if let selected, selected.expected != before {
                throw NativeReviewedFileTransactionSession.Failure.stale([path])
            }
            guard let original = String(data: before ?? Data(), encoding: .utf8) else {
                throw ProjectError.invalidEntry
            }
            let plan = try NativeAgentMutationHunkPlan(originalText: original, proposedText: selected?.replacement ?? block.text)
            prepared.append(.init(path: path, before: before, proposed: selected?.replacement ?? block.text,
                plan: plan, deletesFile: block.deletesFile,
                selected: Set(plan.hunks.map(\.id))))
        }
        guard request.isCurrent(), Set(prepared.map(\.path)).count == prepared.count else {
            throw NativeReviewedFileTransactionSession.Failure.invalidChanges
        }
        rows = prepared
        issue = nil
        needsReviewAgain = false
    }

    private func chooseFile() {
        guard let request, request.isCurrent(), let root else { return }
        let delegate = ProjectFilePickerBoundary(root: root)
        let panel = NSOpenPanel()
        panel.directoryURL = root
        panel.delegate = delegate
        panel.resolvesAliases = false
        panel.canChooseDirectories = false
        panel.canCreateDirectories = false
        panel.message = "Choose a file in \(request.destination.displayName)."
        panel.begin { result in
            withExtendedLifetime(delegate) {
                guard result == .OK, request.isCurrent(), let url = panel.url else { return }
                do {
                    chosenPath = try ChatReviewedCodeBlock.pickedPath(url, root: root)
                    useSelection = false
                    reload()
                } catch { report(error) }
            }
        }
    }

    private func apply() {
        guard let request, !isSyntheticQA, !busy, request.isCurrent() else { return }
        let selected = rows.filter(\.willApply)
        busy = true
        Task {
            defer { busy = false }
            do {
                let changes = try selected.map { row in
                    NativeReviewedFileTransactionSession.Change(path: row.path,
                        operation: row.deletesFile ? .delete : row.before == nil ? .create : .modify,
                        expected: row.before, replacement: row.deletesFile ? nil : row.selected.isEmpty ? Data() :
                            Data(try row.plan.selectedText(hunkIDs: row.selected).utf8))
                }
                let paths = selected.map(\.path)
                switch request.destination {
                case .local(_, let project, _):
                    guard let transaction else { throw ProjectAccessError.staleSelection }
                    let lease = try projects.acquireReviewedFileWrite(selection: project, paths: Set(paths))
                    defer { lease.release() }
                    guard request.isCurrent() else {
                        lease.settle(.noCommit)
                        throw ProjectAccessError.staleSelection
                    }
                    let result = try await transaction.apply(changes: changes, chatID: request.threadID.uuidString,
                        turnID: request.messageID.uuidString)
                    lease.settle(.mayHaveChanged)
                    NativeGitSession.workingTreeChanged(root: project.rootIdentity)
                    applied = .local(result)
                case .ssh(let project):
                    applied = .ssh(try await project.client.applyTransaction(pin: project.pin, root: project.root,
                        changes: changes, isCurrent: request.isCurrent))
                }
                appliedPaths = paths
                issue = nil
            } catch { report(error) }
        }
    }

    private func undo(_ checkpoint: Checkpoint) {
        guard let request, !isSyntheticQA, !busy, request.isCurrent() else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                switch (checkpoint, request.destination) {
                case (.local(let id), .local(_, let project, _)):
                    guard let transaction else { throw ProjectAccessError.staleSelection }
                    let lease = try projects.acquireReviewedFileWrite(selection: project, paths: Set(appliedPaths))
                    defer { lease.release() }
                    guard request.isCurrent() else {
                        lease.settle(.noCommit)
                        throw ProjectAccessError.staleSelection
                    }
                    try await transaction.undo(checkpointID: id)
                    lease.settle(.mayHaveChanged)
                    NativeGitSession.workingTreeChanged(root: project.rootIdentity)
                case (.ssh(let id), .ssh(let project)):
                    try await project.client.undoTransaction(pin: project.pin, root: project.root,
                        id: id, isCurrent: request.isCurrent)
                default: throw ProjectAccessError.staleSelection
                }
                undone = true
                issue = nil
            } catch { report(error) }
        }
    }

    private func report(_ error: Error) {
        if case ProjectAccessError.writeUpgradeRequired = error {
            issue = "Allow editing for this project before reviewing file changes."
        } else if case ProjectAccessError.staleSelection = error {
            issue = "The chat or approved project changed. Open the review again."
        } else {
            issue = error.localizedDescription
        }
        if applied == nil {
            if case NativeReviewedFileTransactionSession.Failure.stale = error { needsReviewAgain = true }
            if case NativeSSHHelperError.conflict = error { needsReviewAgain = true }
        }
    }
}

private final class ProjectFilePickerBoundary: NSObject, NSOpenSavePanelDelegate {
    let root: URL
    init(root: URL) { self.root = root }

    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        url == root || (try? ChatReviewedCodeBlock.pickedPath(url, root: root)) != nil
    }

    func panel(_ sender: Any, didChangeToDirectoryURL url: URL?) {
        guard let url, !panel(sender, shouldEnable: url) else { return }
        (sender as? NSOpenPanel)?.directoryURL = root
    }

    func panel(_ sender: Any, validate url: URL) throws {
        _ = try ChatReviewedCodeBlock.pickedPath(url, root: root)
    }
}
