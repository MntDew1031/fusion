import SwiftUI
import FusionCore

struct NativeAgentMutationReviewView: View {
    let review: NativeAgentMutationReview
    let decide: (Bool) -> Void
    let stop: () -> Void
    var isSavingDecision = false
    var hunkPlan: NativeAgentMutationHunkPlan? = nil
    var onApplyHunks: (Set<Int>) -> Void = { _ in }
    var onRejectHunks: () -> Void = {}
    var isInline = false
    @State private var showCompleteFiles = false
    @State private var choosingParts = false
    @State private var selectedHunks: Set<Int> = []

    var body: some View {
        completeReview
    }

    private var completeReview: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title2.weight(.semibold))
            if review.operation == .trashPath {
                deleteContents
            } else if review.operation == .moveFile {
                pathRow("From", path: review.path)
                pathRow("To", path: review.destination ?? "")
                Text("Move this file to the new path. Its contents stay the same; an existing destination will not be replaced.")
                    .foregroundStyle(.secondary)
                contents("File contents", text: review.oldText ?? "")
            } else if review.operation == .createDirectory {
                pathRow("Folder", path: review.path)
                Text("Create an empty folder at this path in your project.").foregroundStyle(.secondary)
                Spacer(minLength: 16)
            } else {
                Text(review.path).font(.headline).textSelection(.enabled)
                if let diff = NativeAgentReviewDiff(original: review.oldText ?? "", proposed: review.newText) {
                    HStack {
                        Text("+\(diff.added) −\(diff.removed) lines")
                            .font(.subheadline.weight(.semibold))
                            .accessibilityIdentifier("agentReview.changeCounts")
                        Spacer()
                        Toggle("Show full file", isOn: $showCompleteFiles)
                            .help("Show the complete original and proposed files side by side.")
                            .toggleStyle(.checkbox)
                            .accessibilityIdentifier("agentReview.fullFiles")
                    }
                    Text("Review the proposed change before applying it to your project.")
                        .foregroundStyle(.secondary)
                    if showCompleteFiles {
                        HStack(alignment: .top, spacing: 16) {
                            contents("Original", text: review.oldText ?? "")
                            contents("Proposed", text: review.newText)
                        }
                    } else {
                        NativeAgentReviewText(text: diff.text, accessibilityTitle: "Changes to \(review.path)",
                            wrapsLines: true, initialScrollLocation: diff.firstChangeUTF16,
                            highlights: diff.highlights)
                            .frame(maxWidth: 620, maxHeight: isInline ? 210 : .infinity)
                            .background(.background)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
                            .accessibilityIdentifier("agentReview.unifiedDiff")
                    }
                } else {
                    HStack(alignment: .top, spacing: 16) {
                        if let original = review.oldText { contents("Original", text: original) }
                        contents("Proposed", text: review.newText)
                    }
                }
                if let hunkPlan, hunkPlan.hunks.count > 1 {
                    Button("Choose parts") {
                        choosingParts.toggle()
                        if choosingParts { selectedHunks = Set(hunkPlan.hunks.map(\.id)) }
                    }
                    .disabled(isSavingDecision)
                    .accessibilityIdentifier("agentReview.chooseParts")
                    if choosingParts {
                        Text("Choose the changes to apply. The exact selected bytes are checked before anything is written.")
                            .font(.caption).foregroundStyle(.secondary)
                        ScrollView {
                            NativeReviewedHunkChoices(plan: hunkPlan, selected: $selectedHunks,
                                disabled: isSavingDecision)
                        }
                        .frame(maxHeight: 220)
                    }
                }
            }
            Text("Stopping ends the turn.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if isInline, review.operation != .createDirectory, review.operation != .trashPath {
                Text("\(displayedByteCount.formatted()) bytes")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if !isInline, review.operation != .createDirectory, review.operation != .trashPath {
                    Text("\(displayedByteCount.formatted()) bytes").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if isSavingDecision {
                    ProgressView().controlSize(.small)
                    Text("Saving decision…").font(.caption).foregroundStyle(.secondary)
                }
                Button("Stop response", systemImage: "stop.fill", action: stop)
                    .help("Stop this response; the proposed change is not applied and the agent turn ends")
                    .accessibilityIdentifier("agentReview.stopResponse")
                Button(review.operation == .trashPath ? "Decline deletion" : "Decline change") {
                    if review.operation != .trashPath, hunkPlan?.hunks.count ?? 0 > 1 { onRejectHunks() }
                    else { decide(false) }
                }.keyboardShortcut(.cancelAction)
                    .disabled(isSavingDecision)
                    .help(review.operation == .trashPath
                        ? "Leave every reviewed file and folder in place and let the agent respond"
                        : "Decline this change and let the agent respond")
                    .accessibilityIdentifier(review.operation == .trashPath ? "agentReview.declineDeletion" : "agentReview.declineChange")
                Button(review.operation == .trashPath ? "Apply deletion" : "Apply change") {
                    if review.operation != .trashPath, let hunkPlan, hunkPlan.hunks.count > 1 {
                        onApplyHunks(choosingParts ? selectedHunks : Set(hunkPlan.hunks.map(\.id)))
                    } else { decide(true) }
                }
                    .buttonStyle(.fusionProminent)
                    .keyboardShortcut(.return, modifiers: [.command])
                    .disabled(isSavingDecision || (review.operation == .trashPath && !deleteReviewIsComplete) ||
                        (choosingParts && selectedHunks.isEmpty))
                    .accessibilityIdentifier(review.operation == .trashPath ? "agentReview.applyDeletion" : "agentReview.applyChange")
            }
            .controlSize(isInline ? .small : .regular)
        }
        .padding(24)
        .frame(minWidth: isInline ? 0 : 620,
               idealWidth: isInline ? 620 : (review.operation == .createDirectory ? 680 : 900),
               minHeight: isInline ? 260 : (review.operation == .createDirectory ? 250 : 420),
               idealHeight: isInline ? 420 : (review.operation == .createDirectory ? 300 : 620))
        .interactiveDismissDisabled()
    }

    private var title: String {
        switch review.operation {
        case .createFile: "Create file"
        case .replaceFile: "Review file changes"
        case .createDirectory: "Create folder"
        case .moveFile: "Move or rename file"
        case .trashPath: "Move to Trash"
        }
    }

    private var deleteReviewIsComplete: Bool {
        guard let deletion = review.deleteReview,
              (1...128).contains(deletion.entries.count),
              deletion.entries.count == deletion.fileCount + deletion.directoryCount,
              deletion.entries.contains(where: { Data($0.path.utf8) == Data(review.path.utf8) }),
              Set(deletion.entries.map { Data($0.path.utf8) }).count == deletion.entries.count else { return false }
        return deletion.entries.allSatisfy { entry in
            if entry.isDirectory { return entry.content == nil && entry.contentEncoding == nil }
            guard let content = entry.content, let encoding = entry.contentEncoding else { return false }
            switch encoding {
            case .utf8: return content.utf8.count == entry.byteCount
            case .base64: return Data(base64Encoded: content)?.count == entry.byteCount
            }
        }
    }

    private var deleteContents: some View {
        VStack(alignment: .leading, spacing: 12) {
            pathRow("Item", path: review.path)
            if let deletion = review.deleteReview, deleteReviewIsComplete {
                Text("\(deletion.fileCount) \(deletion.fileCount == 1 ? "file" : "files") and \(deletion.directoryCount) \(deletion.directoryCount == 1 ? "folder" : "folders") will move to Trash.")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("agentReview.deleteCounts")
                Text("Review every name and the complete contents below. Nothing moves until you apply. Fusion checks the same files again before moving them; a changed item needs a new review.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(deletion.entries.indices, id: \.self) { index in
                            deleteEntry(deletion.entries[index])
                        }
                    }
                }
                .frame(maxHeight: isInline ? 260 : 480)
            } else {
                Text("The complete file list is unavailable. Decline this deletion.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func deleteEntry(_ entry: NativeAgentDeleteReview.Entry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(entry.path).font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
            if entry.isDirectory {
                Text("Folder").foregroundStyle(.secondary)
            } else if let content = entry.content, let encoding = entry.contentEncoding {
                Text("\(entry.byteCount.formatted()) bytes · \(encoding == .base64 ? "complete Base64 bytes" : "complete UTF-8 contents")")
                    .font(.caption).foregroundStyle(.secondary)
                NativeAgentReviewText(text: content,
                    accessibilityTitle: "Complete \(encoding == .base64 ? "Base64 bytes" : "contents") of \(entry.path)")
                    .frame(height: isInline ? 150 : 220)
                    .background(.background)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("agentReview.deleteEntry.\(entry.path)")
    }

    private var displayedByteCount: Int {
        review.operation == .moveFile ? (review.oldText?.utf8.count ?? 0) : review.newText.utf8.count
    }

    private func pathRow(_ label: String, path: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
            Text(path).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private func contents(_ title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold))
            NativeAgentReviewText(text: text, accessibilityTitle: "\(title) file contents")
            .frame(maxHeight: isInline ? 210 : .infinity)
            .background(.background)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct NativeReviewedHunkChoices: View {
    let plan: NativeAgentMutationHunkPlan
    @Binding var selected: Set<Int>
    var disabled = false

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 20) {
            ForEach(plan.hunks) { hunk in
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Change \(hunk.id + 1)", isOn: Binding(
                        get: { selected.contains(hunk.id) },
                        set: { if $0 { selected.insert(hunk.id) } else { selected.remove(hunk.id) } }))
                        .toggleStyle(.checkbox)
                        .disabled(disabled)
                        .accessibilityIdentifier("agentReview.hunk.\(hunk.id)")
                    HStack(alignment: .top, spacing: 16) {
                        contents("Original", lines: hunk.originalLines, bytes: hunk.originalBytes, hunkID: hunk.id)
                        contents("Proposed", lines: hunk.proposedLines, bytes: hunk.proposedBytes, hunkID: hunk.id)
                    }
                }
            }
        }
    }

    private func contents(_ title: String, lines: Range<Int>, bytes: Data, hunkID: Int) -> some View {
        let range = lines.isEmpty ? "after line \(lines.lowerBound)"
            : lines.count == 1 ? "line \(lines.lowerBound + 1)" : "lines \(lines.lowerBound + 1)–\(lines.upperBound)"
        return VStack(alignment: .leading, spacing: 6) {
            Text("\(title): \(range) · \(bytes.count) bytes").font(.subheadline.weight(.semibold))
            if bytes.isEmpty {
                Text("No text").foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 100)
            } else {
                NativeAgentReviewText(text: String(decoding: bytes, as: UTF8.self),
                    accessibilityTitle: "Change \(hunkID + 1), \(title.lowercased()), \(range)")
                    .frame(height: 140)
                    .background(.background)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
            }
        }
        .frame(maxWidth: .infinity)
    }
}

#if FUSION_VISUAL_QA_PROFILE
/// Inert review scenes for screenshot acceptance. No grant, writer, or runtime is created.
struct NativeAgentMutationReviewQAFixture: View {
    private let showMultiFile = ProcessInfo.processInfo.environment["FUSION_QA_77M_REVIEW_FILE"] == "multi"
    @State private var selectedFile = ProcessInfo.processInfo.environment["FUSION_QA_77M_REVIEW_FILE"] == "late" ? 1 : 0
    @State private var largeText = ProcessInfo.processInfo.environment["FUSION_QA_77M_LARGE_TEXT"] == "1"
    @State private var lastDecision = ""

    private static let distanceLine = "    return (kilometers * kilometersPerUnit).formatted(.number.precision(.fractionLength(2)))"
    private static let examples: [(path: String, old: String, new: String)] = [
        ("flight-distance.swift", "func distanceLabel(_ kilometers: Double) -> String {\n\(distanceLine)\n}\n",
            "func distanceLabel(_ kilometers: Double) -> String {\n\(distanceLine) + \" km\"\n}\n"),
        ("Sources/LateChange.swift", String(repeating: "let stable = 1\n", count: 2_000) + "let value = 1\n",
            String(repeating: "let stable = 1\n", count: 2_000) + "let value = 2\n"),
        ("Documentation/Overview.md", "# Before\n", "# After\nAdded context.\n")
    ]
    private static let reviews: [NativeAgentMutationReview] = examples.enumerated().compactMap { index, example in
        let call = NativeWorkspaceToolCall(callID: "qa-review-\(index)", grantID: "qa-inert",
            toolName: "replaceFile", arguments: NativeWorkspaceToolArguments(path: example.path,
                text: example.new, expectedHash: "synthetic"))
        return try? NativeAgentMutationReview(call: call, oldText: example.old,
            sourceIdentity: nil, proposedText: example.new)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if showMultiFile {
                NativeReviewedCodeChangesView(syntheticQA: ())
            } else {
                HStack {
                    Picker("File", selection: $selectedFile) {
                        ForEach(Self.examples.indices, id: \.self) { index in
                            Text(Self.examples[index].path).tag(index)
                        }
                    }
                    .frame(maxWidth: 300)
                    Toggle("Larger text", isOn: $largeText)
                }
                if !lastDecision.isEmpty {
                    Text(lastDecision).font(.caption).foregroundStyle(.secondary)
                }
                if Self.reviews.indices.contains(selectedFile) {
                    NativeAgentMutationReviewView(review: Self.reviews[selectedFile], decide: { approved in
                        lastDecision = approved ? "Apply selected" : "Decline selected"
                    }, stop: { lastDecision = "Stop selected" })
                    .id(selectedFile)
                }
            }
        }
        .padding()
        .dynamicTypeSize(largeText ? .accessibility1 : .large)
        .frame(minWidth: 760, minHeight: 580)
    }

}
#endif
