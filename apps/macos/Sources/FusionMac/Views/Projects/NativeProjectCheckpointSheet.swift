import CryptoKit
import FusionCore
import SwiftUI
import UniformTypeIdentifiers

struct NativeProjectCheckpointSheet: View {
    @Environment(NativeProjectServices.self) private var projectServices
    @Environment(\.dismiss) private var dismiss
    let workspace: WorkspaceStore
    let selection: ProjectSelectionContext
    @State private var session: NativeProjectCheckpointSession?
    @State private var verification: NativeProjectVerification?
    @State private var verificationHold: NativeAgentEditorMutationLease?
    @State private var choosingFolder = false
    @State private var checkpoints: [NativeProjectCheckpointStore.Summary] = []
    @State private var preview: [NativeProjectCheckpointSession.Preview] = []
    @State private var previewBundleID: UUID?
    @State private var selectedConflicts: Set<ProjectRelativePath> = []
    @State private var confirming = false
    @State private var confirmingPrune = false
    @State private var paths = ""
    @State private var command = ""
    @State private var running = false
    @State private var busy = false
    @State private var status = ""
    @State private var output = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Project Checkpoints").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.disabled(busy || verificationHold != nil)
            }
            ProjectFileOriginLabel(.thisMac, showsDetail: true)
            if session == nil {
                Text("Confirm the selected project folder to use checkpoints and verification.")
                Button("Confirm Project Folder…") { choosingFolder = true }
            } else {
                Text("Checkpoint files").font(.subheadline)
                TextField("Relative paths, one per line", text: $paths, axis: .vertical)
                    .accessibilityLabel("Checkpoint file paths")
                HStack {
                    Button("Create Checkpoint", action: create).disabled(busy || verificationHold != nil || paths.isEmpty)
                    Button("Prune Old Checkpoints…") { confirmingPrune = true }.disabled(busy || verificationHold != nil || checkpoints.count < 2)
                }
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(checkpoints) { entry in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(entry.createdAt.formatted() + (entry.isVerified ? "" : " · Unverified"))
                                    Text(entry.paths.map(\.checkpointDisplayPath).joined(separator: ", "))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(entry.isReviewedBundle ? "Preview Bundle Undo" : "Preview Rollback") { showPreview(entry) }
                                    .disabled(entry.isReviewedBundle && !entry.isVerified)
                                    .accessibilityLabel("Preview rollback for " + entry.paths.map(\.checkpointDisplayPath).joined(separator: ", "))
                                if let id = entry.chatID.flatMap(UUID.init(uuidString:)) {
                                    Button("Open Chat") {
                                        guard verificationHold == nil else { return }
                                        dismiss()
                                        workspace.selectChat(threadID: id)
                                    }.help(entry.turnID.map { "Turn \($0)" } ?? "Open the linked chat")
                                }
                            }.disabled(busy || verificationHold != nil)
                        }
                    }
                }.frame(height: 110)
                if !preview.isEmpty { previewView }
                Divider()
                Text("Project Verification").font(.subheadline)
                TextField("Command to run in this project", text: $command)
                    .accessibilityLabel("Verification command")
                    .disabled(busy)
                HStack {
                    Button("Run Verification", action: runVerification)
                        .disabled(busy || verificationHold != nil || command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Stop") { Task { await verification?.stop() } }.disabled(!running)
                    if !running, verificationHold != nil {
                        Button("Check Cleanup", action: checkCleanup)
                    }
                }
                if !output.isEmpty {
                    ScrollView { Text(output).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
                        .frame(maxHeight: 100)
                }
            }
            if !status.isEmpty { Text(status).accessibilityIdentifier("project-checkpoint-status") }
        }
        .padding(20).frame(width: 620)
        .interactiveDismissDisabled(busy || verificationHold != nil)
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            guard current else { return }
            operate {
                let newSession = try NativeProjectCheckpointSession(url: result.get(), selection: selection,
                                                                    store: workspace.projectCheckpoints)
                let entries = try await newSession.list()
                guard current else { newSession.fence.revoke(); throw ProjectAccessError.staleSelection }
                session = newSession
                checkpoints = entries
                command = UserDefaults.standard.string(forKey: commandKey) ?? ""
            }
        }
        .confirmationDialog(previewBundleID == nil ? "Restore selected files from this checkpoint?" : "Undo all files in this apply?",
                            isPresented: $confirming, titleVisibility: .visible) {
            Button(previewBundleID == nil ? "Restore Selected Files" : "Undo Apply") { restore() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Fusion saves the current files as an undo checkpoint before restoring.")
        }
        .confirmationDialog("Prune this project's older verified checkpoints?", isPresented: $confirmingPrune,
                            titleVisibility: .visible) {
            Button("Prune Old Checkpoints", role: .destructive) { prune() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Fusion keeps the newest checkpoint and any unverified recovery evidence.")
        }
        .onChange(of: workspace.projects?.selection) { _, newValue in
            guard newValue != selection else { return }
            session?.fence.revoke()
            session = nil
            checkpoints = []
            preview = []
            previewBundleID = nil
            output = ""
            status = "The selected project changed."
            let worker = verification
            Task { await worker?.stop() }
        }
        .onDisappear { session?.fence.revoke() }
    }

    private var current: Bool { workspace.projects?.selection == selection }
    private var commandKey: String {
        let digest = SHA256.hash(data: selection.rootIdentity.bytes)
        return "fusion.verification.\(selection.profileID.rawValue.uuidString).\(digest.map { String(format: "%02x", $0) }.joined())"
    }
    private var selectedPreview: [NativeProjectCheckpointSession.Preview] {
        preview.filter { $0.before != $0.current && (!$0.conflict || selectedConflicts.contains($0.id)) }
    }

    private var previewView: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Rollback Preview").font(.subheadline)
            ScrollView {
                ForEach(preview) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.id.checkpointDisplayPath).fontWeight(.semibold)
                        if item.conflict && previewBundleID != nil {
                            Text("Changed since apply").foregroundStyle(.secondary)
                        } else if item.conflict {
                            Toggle("Restore despite the later change", isOn: Binding(
                                get: { selectedConflicts.contains(item.id) },
                                set: { if $0 { selectedConflicts.insert(item.id) } else { selectedConflicts.remove(item.id) } }))
                                .disabled(busy)
                        }
                        NativeCheckpointComparison(
                            current: describe(item.current), restore: describe(item.before),
                            diff: item.current.isDirectory || item.before.isDirectory ? nil : NativeCheckpointComparison.textDiff(
                                from: item.current.data ?? Data(), to: item.before.data ?? Data()
                            )
                        )
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }.frame(maxHeight: 150)
            Button(previewBundleID == nil ? "Review Restore…" : "Undo Entire Apply…") { confirming = true }
                .disabled(busy || verificationHold != nil ||
                    (previewBundleID == nil ? selectedPreview.isEmpty : preview.contains(where: \.conflict)))
        }
    }

    private func describe(_ image: NativeProjectCheckpointFile) -> String {
        guard let bytes = image.data, let mode = image.mode else { return "Absent" }
        if image.isDirectory, let metrics = try? NativeProjectCheckpointTree.metrics(bytes) {
            return "Folder, \(metrics.entries) items, \(metrics.bytes) bytes"
        }
        let modeText = String(mode, radix: 8)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return "Mode \(modeText), \(bytes.count) bytes, SHA256 \(digest)"
    }

    private func operate(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy, current else { return }
        busy = true
        status = ""
        Task {
            defer { busy = false }
            do { try await work() }
            catch NativeProjectCheckpointFiles.Failure.changed { status = "A file changed. Refresh the rollback preview before trying again." }
            catch NativeProjectCheckpointFiles.Failure.tooLarge {
                status = "One of the selected files exceeds the 4 MiB checkpoint limit."
            } catch NativeProjectCheckpointStore.Failure.tooLarge {
                status = "This checkpoint exceeds the 16 MiB limit. Choose fewer files."
            } catch NativeProjectCheckpointStore.Failure.storageFull {
                status = "The checkpoint storage limit was reached. Prune older verified checkpoints to make room."
            } catch let error as NativeReviewedFileTransactionSession.Failure {
                status = error.localizedDescription
            } catch NativeAgentEditorMutationError.openCommandFiles {
                status = "Close open source editor tabs before restoring files or running verification."
            } catch NativeProjectCheckpointFiles.Failure.publicationUnknown(let path) {
                status = "Restore could not be verified. Fusion kept the undo checkpoint and recovery evidence at \(path.checkpointDisplayPath)."
            } catch NativeProjectCheckpointFiles.Failure.stagingPreserved(let path, let reason) {
                status = "\(reason) Fusion kept the staged folder at \(path.checkpointDisplayPath)."
            } catch {
                status = "The operation could not finish. Confirm the project folder and check file paths and checkpoint limits."
            }
        }
    }

    private func create() {
        guard let session else { return }
        let input = paths
        operate {
            let selected = try input.split(whereSeparator: \.isNewline).map { try ProjectRelativePath.checkpointPath(String($0)) }
            guard !selected.isEmpty, selected.count <= NativeProjectCheckpointStore.maximumFileCount else {
                throw NativeProjectCheckpointStore.Failure.invalidInput
            }
            try await session.capture(paths: selected)
            let entries = try await session.list()
            guard current else { throw ProjectAccessError.staleSelection }
            checkpoints = entries
            status = "Checkpoint saved."
        }
    }

    private func prune() {
        guard let session else { return }
        operate {
            try await workspace.projectCheckpoints.prune(project: session.key, keepingAtMost: 1)
            let entries = try await session.list()
            guard current else { throw ProjectAccessError.staleSelection }
            checkpoints = entries
            status = "Old verified checkpoints pruned."
        }
    }

    private func showPreview(_ checkpoint: NativeProjectCheckpointStore.Summary) {
        guard let session else { return }
        preview = []
        previewBundleID = nil
        selectedConflicts = []
        operate {
            let entries = try await session.preview(id: checkpoint.id)
            guard current else { throw ProjectAccessError.staleSelection }
            preview = entries
            previewBundleID = checkpoint.isReviewedBundle ? checkpoint.id : nil
        }
    }

    private func restore() {
        guard let session else { return }
        let entries = selectedPreview
        let bundle = previewBundleID
        let bundlePaths = Set(preview.map(\.id))
        operate {
            let hold = try bundle == nil
                ? projectServices.acquireAgentCommand(selection: selection)
                : projectServices.acquireReviewedFileWrite(selection: selection, paths: bundlePaths)
            defer {
                hold.release()
                NativeGitSession.workingTreeChanged(root: selection.rootIdentity)
            }
            let recovery: [ProjectRelativePath]
            if let bundle {
                try await session.undoReviewedBundle(id: bundle)
                recovery = []
            } else {
                recovery = try await session.restore(entries)
            }
            preview = []
            previewBundleID = nil
            let updated = try await session.list()
            guard current else { throw ProjectAccessError.staleSelection }
            checkpoints = updated
            status = bundle == nil ? "Selected items restored. Undo checkpoint saved." : "Apply undone. Undo checkpoint saved."
            if !recovery.isEmpty {
                status += " Earlier folder contents were retained at \(recovery.map(\.checkpointDisplayPath).joined(separator: ", "))."
            }
        }
    }

    private func runVerification() {
        guard let session else { return }
        let configuredCommand = command
        operate {
            let worker = try await session.makeVerification()
            guard current else { throw ProjectAccessError.staleSelection }
            let hold = try projectServices.acquireAgentCommand(selection: selection)
            verificationHold = hold
            verification = worker
            UserDefaults.standard.set(configuredCommand, forKey: commandKey)
            output = ""
            running = true
            defer { running = false }
            do {
                let result = try await worker.run(command: configuredCommand)
                if current {
                    output = result.output
                    status = result.displayStatus
                }
                if result.settlementConfirmed { releaseVerificationHold() }
            } catch {
                if await worker.waitForSettlement() { releaseVerificationHold() }
                throw error
            }
        }
    }

    private func checkCleanup() {
        guard let verification else { return }
        operate {
            if await verification.waitForSettlement() {
                releaseVerificationHold()
                status = "Verification cleanup complete."
            } else {
                status = "Verification cleanup is still pending."
            }
        }
    }

    private func releaseVerificationHold() {
        verificationHold?.release()
        verificationHold = nil
        verification = nil
        NativeGitSession.workingTreeChanged(root: selection.rootIdentity)
    }
}
