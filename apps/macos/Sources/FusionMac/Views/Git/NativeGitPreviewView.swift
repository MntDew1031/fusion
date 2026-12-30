import AppKit
import FusionCore
import SwiftUI

/// Read-only presentation of an already settled receipt. No file, lease,
/// process, or navigation authority crosses into the text view.
struct NativeGitPreviewView: View {
    let session: NativeGitSession
    let canRetry: Bool
    let canOpenCurrentFile: Bool
    let onFocus: () -> Void
    let onRetry: () -> Void
    let onOpenCurrentFile: () -> Void
    var canMutateHunk: (UUID, Int) -> Bool = { _, _ in false }
    var onMutateHunk: (UUID, Int) -> Void = { _, _ in }
    @State private var hunk: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let anchor = session.previewSelection {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: anchor.entry.path.displayName).font(.headline)
                        .lineLimit(1).truncationMode(.middle).help(anchor.entry.path.displayName)
                    HStack {
                        Text(scopeLabel(anchor.scope)).font(.caption).foregroundStyle(Spectrum.secondary)
                        Spacer(minLength: 0)
                        if canOpenCurrentFile {
                            Button("Open current file", systemImage: "doc.text") { onOpenCurrentFile() }
                                .controlSize(.small)
                                .help("Open the current file in Editor. It may differ from this Git preview; unsaved edits are preserved.")
                        }
                        if !session.isBusy, session.previewPhase != .ready || anchor.entry.kind == .unmerged {
                            Button(anchor.entry.kind == .unmerged ? "Refresh Preview" : "Retry Preview", action: onRetry)
                                .disabled(!canRetry)
                        }
                    }
                }.padding(12)
                Divider()
                preview.frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                Text("Preview shows saved files. Edits still open in the editor are not included.")
                    .font(.caption).foregroundStyle(Spectrum.secondary).padding(10)
            } else {
                notice("Select a changed file", "Choose a conflict, staged, working-tree or untracked row to preview it.", icon: "doc.text.magnifyingglass")
            }
        }
        .onChange(of: session.generation) { _, _ in hunk = nil }
        .accessibilityIdentifier("fusion.git.preview")
    }

    @ViewBuilder private var preview: some View {
        switch session.previewPhase {
        case .reading, .cancelling:
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(session.previewPhase == .reading ? "Reading preview…" : "Closing previous read…")
                    .foregroundStyle(Spectrum.secondary)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready:
            if let receipt = session.preview {
                switch receipt.payload {
                case .text(let text):
                    if text.rawBytes.isEmpty {
                        notice(session.previewSelection?.scope == .untracked ? "Empty file" : "No textual changes",
                               "The complete read returned no text.", icon: "doc")
                    } else {
                        VStack(spacing: 0) {
                            if !text.hunkLineIndices.isEmpty {
                                HStack(spacing: 8) {
                                    Text(hunk.map { "Change \($0 + 1) of \(text.hunkLineIndices.count)" }
                                         ?? "\(text.hunkLineIndices.count) \(text.hunkLineIndices.count == 1 ? "change" : "changes")")
                                        .font(.caption).foregroundStyle(Spectrum.secondary)
                                    Spacer(minLength: 0)
                                    Button("Previous Hunk", systemImage: "chevron.up") {
                                        onFocus()
                                        hunk = max(0, (hunk ?? 1) - 1)
                                    }.labelStyle(.iconOnly).help("Previous hunk").disabled(hunk == 0)
                                    Button("Next Hunk", systemImage: "chevron.down") {
                                        onFocus()
                                        hunk = min(text.hunkLineIndices.count - 1, (hunk ?? -1) + 1)
                                    }.labelStyle(.iconOnly).help("Next hunk")
                                        .disabled(hunk == text.hunkLineIndices.count - 1)
                                }.padding(8)
                                Divider()
                                hunkActions(text, receiptID: receipt.operationID)
                            }
                            NativeGitPreviewText(text: text, receiptID: receipt.operationID,
                                isPatch: session.previewSelection?.scope != .untracked,
                                selectedHunk: hunk, onFocus: onFocus)
                        }
                    }
                case .binary: notice("Binary file", "Git reports binary changes. A text preview is not available.", icon: "doc")
                case .nonText: notice("Text preview unavailable", "The file contains binary data or is not valid UTF-8.", icon: "doc")
                case .tooLarge: notice("Preview exceeds the limit", "This preview is larger than Fusion can display. No partial content is shown.", icon: "doc")
                case .metadataOnly: notice("No textual changes", metadataDetail, icon: "doc.badge.gearshape")
                }
            } else { notice("Preview unavailable", "Select the file again to retry.", icon: "exclamationmark.triangle") }
        case .failed:
            if let entry = session.previewSelection?.entry, entry.kind == .renamed || entry.kind == .copied {
                notice("Renamed or copied file", entry.originalPath.map { "\($0.displayName) → \(entry.path.displayName)" }
                       ?? "This file is represented by two paths.", icon: "arrow.left.arrow.right")
            } else {
                notice("Preview unavailable", failureMessage, icon: "exclamationmark.triangle")
            }
        case .cancelled: notice("Preview cancelled", "Select a file to read its preview again.", icon: "doc")
        case .cleanupIncomplete: notice("Cleanup needs attention", "Finish cleanup before starting another read.", icon: "exclamationmark.triangle")
        case .stale: notice("Project access changed", "Read changes again for the current project.", icon: "folder")
        case .idle: notice("Select a changed file", "Choose a row to read a preview.", icon: "doc")
        }
    }

    private func hunkActions(_ text: GitSelectedDiffText, receiptID: UUID) -> some View {
        let lines = text.displayText.split(separator: "\n", omittingEmptySubsequences: false)
        let title = session.previewSelection?.scope == .staged ? "Unstage Hunk" : "Stage Hunk"
        return ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(text.hunkLineIndices.enumerated()), id: \.offset) { offset, line in
                    HStack(spacing: 8) {
                        Button {
                            onFocus()
                            hunk = offset
                        } label: {
                            Text("Change \(offset + 1) · \(lines[line])").lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .font(.system(.caption, design: .monospaced))
                        Spacer(minLength: 0)
                        if canMutateHunk(receiptID, offset) {
                            Button(title) { onFocus(); onMutateHunk(receiptID, offset) }
                                .controlSize(.small)
                                .accessibilityLabel("\(title) \(offset + 1)")
                                .accessibilityIdentifier("fusion.git.hunk.\(offset + 1)")
                        }
                    }
                    .frame(minHeight: 27)
                    .padding(.horizontal, 8)
                    Divider()
                }
            }
        }
        .frame(height: CGFloat(min(4, text.hunkLineIndices.count) * 28))
        .accessibilityIdentifier("fusion.git.hunks")
    }

    private var metadataDetail: String {
        guard let anchor = session.previewSelection else { return "File metadata changed." }
        let modes = anchor.entry.modes
        let first = anchor.scope == .staged ? 0 : 1
        guard modes.indices.contains(first + 1) else { return "File metadata changed." }
        return "File metadata changed. Mode \(modes[first]) → \(modes[first + 1])."
    }

    private var failureMessage: String {
        switch session.previewFailure {
        case .repositoryChanged: "Changes changed since selection. Refresh the list and select the file again."
        case .linkedWorktreeGitfile, .unsupportedRepository: "This file or repository is not supported for previews yet. Conflicts, symbolic links and non-UTF-8 paths are not supported."
        case .tooLarge: "The file or preview exceeds the current size limit. No partial content is shown."
        case .accessRevoked, .leaseNotOwned: "Project access changed. Open the Project again."
        case .timedOut: "The preview did not finish within the time limit. Select the file to retry."
        case .cancelled: "The preview was cancelled."
        case .ownershipUnknown, .cleanupFailed: "The previous read has not finished closing. Finish cleanup to continue."
        case .notRepository: "The selected folder is no longer a supported Git repository."
        case .unavailable, .unsupportedTool: "A supported Apple Git toolchain could not be started."
        case .commandFailed, .malformedResponse, .none: "Git could not return a complete preview. Refresh and try again."
        }
    }

    private func scopeLabel(_ scope: NativeGitPreviewScope) -> String {
        switch scope {
        case .staged: "Staged changes"
        case .workingTree: "Changes on disk"
        case .untracked: "New file on disk"
        }
    }

    private func notice(_ title: String, _ detail: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: icon).font(.title2).foregroundStyle(Spectrum.secondary).accessibilityHidden(true)
            Text(verbatim: title).font(.headline)
            Text(verbatim: detail).foregroundStyle(Spectrum.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// A display-only projection. The receipt's raw bytes and hunk ordinals stay
/// untouched for protected patch parsing and explicit index actions.
struct NativeGitPreviewPresentation {
    let attributedText: NSAttributedString
    let hunkRanges: [NSRange]

    init(text: GitSelectedDiffText, isPatch: Bool) {
        let result = NSMutableAttributedString(string: "")
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let hunkLines = Set(text.hunkLineIndices)
        var ranges: [NSRange] = []
        var changeNumber = 0
        let lines = text.displayText.split(separator: "\n", omittingEmptySubsequences: false)
        let firstHunk = text.hunkLineIndices.first ?? Int.max
        for (index, fragment) in lines.enumerated() {
            let line = String(fragment)
            if isPatch && index < firstHunk &&
               (line.hasPrefix("diff --git ") || line.hasPrefix("index ") ||
                line.hasPrefix("--- a/") || line == "--- /dev/null" ||
                line.hasPrefix("+++ b/") || line == "+++ /dev/null") { continue }
            let isHunk = isPatch && hunkLines.contains(index)
            if isHunk { changeNumber += 1 }
            let shown = isHunk ? "Change \(changeNumber)" : line
            let newline = index < lines.count - 1 ? "\n" : ""
            let color: NSColor = isPatch && line.hasPrefix("+") ? .systemGreen
                : isPatch && line.hasPrefix("-") ? .systemRed : .labelColor
            let start = result.length
            result.append(NSAttributedString(string: shown + newline,
                attributes: [.font: font, .foregroundColor: color]))
            if isHunk { ranges.append(NSRange(location: start, length: (shown + newline).utf16.count)) }
        }
        attributedText = result
        hunkRanges = ranges
    }
}

/// Native text layout keeps a bounded large preview out of a SwiftUI node per
/// line. The coordinator caches display offsets only, keyed to this receipt.
struct NativeGitPreviewText: NSViewRepresentable {
    let text: GitSelectedDiffText
    let receiptID: UUID
    var isPatch = false
    let selectedHunk: Int?
    let onFocus: () -> Void

    final class Coordinator {
        var receiptID: UUID?
        var selectedHunk: Int?
        var hunkRanges: [NSRange] = []
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true; scroll.borderType = .noBorder
        let view = NativeGitPreviewTextView(frame: .zero)
        view.didAcquireFocus = onFocus
        view.isEditable = false; view.isSelectable = true; view.isRichText = false
        view.importsGraphics = false; view.usesFindBar = true; view.allowsUndo = false
        view.isAutomaticLinkDetectionEnabled = false; view.isAutomaticDataDetectionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.textColor = .labelColor; view.backgroundColor = .textBackgroundColor
        view.textContainerInset = NSSize(width: 12, height: 10)
        view.isVerticallyResizable = true; view.isHorizontallyResizable = true
        view.minSize = .zero; view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.containerSize = view.maxSize
        view.textContainer?.widthTracksTextView = false
        view.setAccessibilityLabel("Read-only Git preview")
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NativeGitPreviewTextView else { return }
        view.didAcquireFocus = onFocus
        let coordinator = context.coordinator
        if coordinator.receiptID != receiptID {
            coordinator.receiptID = receiptID; coordinator.selectedHunk = nil
            let display = NativeGitPreviewPresentation(text: text, isPatch: isPatch)
            view.textStorage?.setAttributedString(display.attributedText)
            coordinator.hunkRanges = display.hunkRanges
            view.setSelectedRange(NSRange(location: 0, length: 0))
            view.scrollRangeToVisible(NSRange(location: 0, length: 0))
        }
        if coordinator.selectedHunk != selectedHunk {
            coordinator.selectedHunk = selectedHunk
            if let selectedHunk, coordinator.hunkRanges.indices.contains(selectedHunk) {
                let range = coordinator.hunkRanges[selectedHunk]
                view.setSelectedRange(range); view.scrollRangeToVisible(range)
            }
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        (scroll.documentView as? NativeGitPreviewTextView)?.didAcquireFocus = nil
    }
}

final class NativeGitPreviewTextView: NSTextView {
    var didAcquireFocus: (() -> Void)?
    override func becomeFirstResponder() -> Bool {
        guard window != nil, !isHiddenOrHasHiddenAncestor else { return false }
        let accepted = super.becomeFirstResponder()
        if accepted { didAcquireFocus?() }
        return accepted
    }
}
