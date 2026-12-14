import SwiftUI
import FusionCore

struct NativeAgentMutationReviewView: View {
    let review: NativeAgentMutationReview
    let decide: (Bool) -> Void
    let stop: () -> Void
    var isSavingDecision = false
    var hunkPlan: NativeAgentMutationHunkPlan? = nil
    var onChooseHunks: (Set<Int>) -> Void = { _ in }
    var onRejectHunks: () -> Void = {}
    @State private var showCompleteFiles = false

    var body: some View {
        if let hunkPlan, hunkPlan.hunks.count > 1 {
            NativeAgentMutationHunkChooser(path: review.path, plan: hunkPlan,
                isSavingDecision: isSavingDecision, choose: onChooseHunks,
                reject: onRejectHunks, stop: stop)
                .id(review.id)
        } else {
            completeReview
        }
    }

    private var completeReview: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title2.weight(.semibold))
            if review.operation == .moveFile {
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
                            .frame(maxWidth: 620, maxHeight: .infinity)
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
            }
            Text("Stopping ends the turn.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                if review.operation != .createDirectory {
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
                Button("Decline change") { decide(false) }.keyboardShortcut(.cancelAction)
                    .disabled(isSavingDecision)
                    .help("Decline this change and let the agent respond")
                Button("Apply change") { decide(true) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: [.command])
                    .disabled(isSavingDecision)
                    .accessibilityIdentifier("agentReview.applyChange")
            }
        }
        .padding(24)
        .frame(minWidth: 620, idealWidth: review.operation == .createDirectory ? 680 : 900,
               minHeight: review.operation == .createDirectory ? 250 : 420,
               idealHeight: review.operation == .createDirectory ? 300 : 620)
        .interactiveDismissDisabled()
    }

    private var title: String {
        switch review.operation {
        case .createFile: "Create file"
        case .replaceFile: "Review file changes"
        case .createDirectory: "Create folder"
        case .moveFile: "Move or rename file"
        }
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
            .background(.background)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct NativeAgentMutationHunkChooser: View {
    let path: String
    let plan: NativeAgentMutationHunkPlan
    let isSavingDecision: Bool
    let choose: (Set<Int>) -> Void
    let reject: () -> Void
    let stop: () -> Void
    @State private var selected: Set<Int>

    init(path: String, plan: NativeAgentMutationHunkPlan, isSavingDecision: Bool,
         choose: @escaping (Set<Int>) -> Void, reject: @escaping () -> Void, stop: @escaping () -> Void) {
        self.path = path; self.plan = plan; self.isSavingDecision = isSavingDecision
        self.choose = choose; self.reject = reject; self.stop = stop
        _selected = State(initialValue: Set(plan.hunks.map(\.id)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Choose file changes").font(.title2.weight(.semibold))
            Text(path).font(.headline).textSelection(.enabled)
            Text("Choose changes to include. The next review shows the complete file for approval before anything is written.")
                .foregroundStyle(.secondary)
            ScrollView {
                NativeReviewedHunkChoices(plan: plan, selected: $selected, disabled: isSavingDecision)
            }
            HStack {
                Text("\(selected.count) of \(plan.hunks.count) changes selected")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Stop response", systemImage: "stop.fill", action: stop)
                    .help("Stop this response; no change is applied and the agent turn ends")
                    .accessibilityIdentifier("agentReview.stopResponse")
                Button("Decline change", action: reject)
                    .keyboardShortcut(.cancelAction).disabled(isSavingDecision)
                    .help("Decline all changes in this file and let the agent respond")
                Button("Review All") { choose(Set(plan.hunks.map(\.id))) }
                    .disabled(isSavingDecision)
                    .accessibilityIdentifier("agentReview.reviewAll")
                Button("Review Selected Hunks") { choose(selected) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selected.isEmpty || isSavingDecision)
                    .accessibilityIdentifier("agentReview.reviewSelectedHunks")
            }
        }
        .padding(24)
        .frame(minWidth: 900, idealWidth: 1_040, minHeight: 420, idealHeight: 620)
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
