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
                Text("The complete proposed file is shown below. Applying writes it to your project.")
                    .foregroundStyle(.secondary)
                HStack(alignment: .top, spacing: 16) {
                    if let original = review.oldText { contents("Original", text: original) }
                    contents("Proposed", text: review.newText)
                }
            }
            HStack {
                if review.operation != .createDirectory {
                    Text("\(displayedByteCount.formatted()) bytes").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if isSavingDecision {
                    ProgressView().controlSize(.small)
                    Text("Saving decision…").font(.caption).foregroundStyle(.secondary)
                }
                Button("Stop Response", systemImage: "stop.fill", action: stop)
                    .help("Cancel this response without applying the proposed change")
                    .accessibilityIdentifier("agentReview.stopResponse")
                Button("Deny") { decide(false) }.keyboardShortcut(.cancelAction)
                    .disabled(isSavingDecision)
                    .help("Deny this change and let the agent respond")
                Button("Allow") { decide(true) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isSavingDecision)
            }
        }
        .padding(24)
        .frame(minWidth: 620, idealWidth: review.operation == .createDirectory ? 680 : 900,
               minHeight: review.operation == .createDirectory ? 250 : 420,
               idealHeight: review.operation == .createDirectory ? 300 : 620)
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
                Button("Stop Response", systemImage: "stop.fill", action: stop)
                    .help("Cancel this response without applying the proposed change")
                    .accessibilityIdentifier("agentReview.stopResponse")
                Button("Reject", action: reject)
                    .keyboardShortcut(.cancelAction).disabled(isSavingDecision)
                    .help("Reject all changes in this file and let the agent respond")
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
