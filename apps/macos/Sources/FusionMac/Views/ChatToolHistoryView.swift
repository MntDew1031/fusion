import Foundation
import FusionCore
import SwiftUI

enum ChatToolDisplayText {
    static func activity(_ tool: String, path: String? = nil, destination: String? = nil, webHost: String? = nil) -> String {
        let target = path.flatMap { $0.isEmpty || $0 == "." ? nil : sanitized($0) }
        switch tool {
        case "browser_snapshot": return webHost.map { "Reading \($0)" } ?? "Reading a web page"
        case "browser_open", "browser_navigate": return webHost.map { "Opening \($0)" } ?? "Opening a web page"
        case "browser_download": return "Downloading a file"
        case "browser_upload": return "Uploading a file"
        case "readFile", "readFileRange", "read_file", "read_file_range":
            return target.map { "Reading \($0)" } ?? "Reading a file"
        case "listDirectory", "list_directory": return "Looking through files"
        case "searchFiles", "search_files": return "Searching files"
        case "editFile", "replaceFile", "edit_file", "replace_file":
            return target.map { "Editing \($0)" } ?? "Editing a file"
        case "createFile", "create_file": return target.map { "Creating \($0)" } ?? "Creating a file"
        case "trashPath": return target.map { "Moving \($0) to Trash" } ?? "Moving an item to Trash"
        case "deleteFile", "delete_file": return target.map { "Deleting \($0)" } ?? "Deleting a file"
        case "movePath":
            if let target, let destination, !destination.isEmpty,
               (target as NSString).deletingLastPathComponent != (sanitized(destination) as NSString).deletingLastPathComponent {
                return "Moving \(target)"
            }
            return target.map { "Renaming \($0)" } ?? "Renaming a file"
        case "moveFile", "move_file": return target.map { "Moving \($0)" } ?? "Moving a file"
        case "runCommand", "run_command": return target.map { "Running a command in \($0)" } ?? "Running a command"
        default: return tool.hasPrefix("browser_") ? "Using the browser" : "Using a tool"
        }
    }

    static func sanitized(_ source: String) -> String {
        var displayed = ""
        for scalar in source.unicodeScalars {
            if scalar == "\n" || scalar == "\t" ||
                (!CharacterSet.controlCharacters.contains(scalar) && scalar.properties.generalCategory != .format) {
                displayed.unicodeScalars.append(scalar)
            }
        }
        return displayed
    }
}

/// A display projection of one saved host observation. An unfinished parent
/// execution does not by itself prove that a requested tool began running.
struct ChatToolRowPresentation: Identifiable, Equatable, Sendable {
    let record: NativeChatToolRecord
    let executionStatus: NativeChatExecutionStatus

    var id: String { record.id }
    var toolLabel: String {
        if record.isBrowserRendererTermination {
            return record.outcome?.detail.map(ChatToolDisplayText.sanitized) ?? "The page stopped unexpectedly."
        }
        if let file = ChatToolMutationResultPresentation(row: self) { return file.expandedLabel }
        let browserSource = ChatAssistantExecutionPresentation.observedBrowserSources(executionID: record.executionID,
            records: [record]).first
        return ChatToolDisplayText.activity(record.toolName, path: record.relativePath, destination: record.review?.action.destination, webHost: browserSource?.destination.host)
    }

    /// The record validates local relative paths. Keep that data available even
    /// when the row title already names it; browser scopes are not file paths.
    var recordedRelativePath: String? {
        guard !record.toolName.hasPrefix("browser_"), let path = record.relativePath, path != "." else { return nil }
        return ChatToolDisplayText.sanitized(path)
    }

    var scopeLabel: String? {
        guard let label = recordedRelativePath else { return nil }
        return toolLabel.hasSuffix(" " + label) ? nil : label
    }
    var output: NativeChatToolOutput? { record.outcome?.output }
    var displayedOutput: String? {
        guard let output else { return nil }
        return ChatToolDisplayText.sanitized(output.excerpt)
    }
    func outputWasSanitized(_ displayed: String) -> Bool {
        guard let output else { return false }
        return !displayed.utf8.elementsEqual(output.excerpt.utf8)
    }
    var displayedDetail: String? {
        record.isBrowserRendererTermination ? nil : record.outcome?.detail.map(ChatToolDisplayText.sanitized)
    }

    var exitCodeLabel: String? {
        record.outcome?.exitCode.map { "Exit code: \($0)" }
    }

    // Only successful command diagnostics are secondary; refusal/failure explanations stay visible.
    var detailIsTechnical: Bool {
        record.outcome?.status == .completed && record.toolName == "runCommand"
    }

    var outputIsIncomplete: Bool {
        output.map { $0.isTruncated || $0.sourceTruncated } ?? false
    }

    var outcomeLabel: String {
        guard let outcome = record.outcome else {
            return executionStatus == .running ? "Requested · outcome unknown" : "Interrupted · outcome unknown"
        }
        switch outcome.status {
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .denied: return "Denied"
        case .cancelled: return "Cancelled"
        case .unknown: return "Outcome unknown"
        }
    }

    var outcomeSymbol: String {
        guard let outcome = record.outcome else {
            return executionStatus == .running ? "hourglass" : "pause.circle"
        }
        switch outcome.status {
        case .completed: return "checkmark.circle"
        case .failed: return "exclamationmark.triangle"
        case .denied: return "hand.raised"
        case .cancelled: return "xmark.circle"
        case .unknown: return "questionmark.circle"
        }
    }

    var outcomeColor: Color {
        guard let outcome = record.outcome else { return Spectrum.info }
        switch outcome.status {
        case .completed: return Spectrum.success
        case .failed: return Spectrum.danger
        case .denied, .cancelled: return Spectrum.secondary
        case .unknown: return Spectrum.info
        }
    }

    var deliveryLabel: String {
        switch record.delivery {
        case .pending: return "Runtime delivery unconfirmed"
        case .delivered: return "Result shared with the model"
        case .notDelivered: return "Not sent to runtime"
        case .uncertain: return "Runtime delivery uncertain"
        }
    }

    var reviewLabel: String? {
        guard let review = record.review else { return nil }
        let expired = review.expiresAtMilliseconds <= Int64(Date().timeIntervalSince1970 * 1_000)
        return ChatToolReviewPresentation.label(for: review.disposition, expired: expired)
    }

    var outputDescription: String? {
        guard let output else { return nil }
        let retained = output.excerpt.utf8.count
        let localDescription = output.isTruncated
            ? "Stored excerpt: \(retained) of \(output.totalByteCount) observed UTF-8 bytes. Remaining observed bytes are unavailable."
            : "Stored output: all \(output.totalByteCount) observed UTF-8 bytes."
        return output.sourceTruncated
            ? localDescription + " Native source output was already truncated before capture."
            : localDescription
    }

    var outputDigest: String? {
        output?.sha256.map { String(format: "%02x", $0) }.joined()
    }

    var accessibilityLabel: String {
        [toolLabel, scopeLabel, outcomeLabel, exitCodeLabel, deliveryLabel, reviewLabel, outputDescription]
            .compactMap { $0 }.joined(separator: ". ")
    }
}

/// Saved review state is an audit annotation, never an executable approval.
enum ChatToolReviewPresentation {
    static func label(for disposition: NativeChatToolReviewDisposition, expired: Bool) -> String {
        switch disposition {
        case .awaitingDecision:
            return expired ? "Review expired · no approval is active" :
                "Review requested · saved history cannot approve or resume it after interruption or restart"
        case .acceptedForThisAttempt: return "Approved once for this action"
        case .declined: return "Review declined"
        case .interrupted: return "Review interrupted · no approval retained"
        case .cancelled: return "Review cancelled · no approval retained"
        }
    }
}

/// A verified saved file change. This display value grants no file access; the
/// workspace rechecks the selected chat, project and receipt when it is opened.
struct ChatToolMutationResultPresentation: Identifiable {
    static let symbolName = "checkmark.circle"
    let record: NativeChatToolRecord
    let reference: ChatFileReference?
    let label: String
    let expandedLabel: String

    var id: String { record.id }

    init?(row: ChatToolRowPresentation) {
        guard let receipt = ChatToolMutationFileReference.receipt(for: row.record) else { return nil }
        record = row.record
        reference = receipt.fileReference
        switch receipt {
        case .created(let file):
            label = "\(Self.displayPath(file)) created"
            expandedLabel = "File created: \(Self.displayPath(file))"
        case .updated(let file):
            label = "\(Self.displayPath(file)) updated"
            expandedLabel = "File updated: \(Self.displayPath(file))"
        case .moved(let source, let destination):
            let sourceFolder = Data(source.relativeComponents.dropLast().joined(separator: "/").utf8)
            let destinationFolder = Data(destination.relativeComponents.dropLast().joined(separator: "/").utf8)
            let action = sourceFolder == destinationFolder ? "renamed" : "moved"
            let from = Self.displayPath(source)
            let to = Self.displayPath(destination)
            label = "\(from) \(action) to \(to)"
            expandedLabel = "File \(action): \(from) → \(to)"
        case .trashed(let file):
            label = "\(Self.displayPath(file)) moved to Trash"
            expandedLabel = "Moved to Trash: \(Self.displayPath(file))"
        }
    }

    private static func displayPath(_ reference: ChatFileReference) -> String {
        GitStatusPath.escaped(Data(reference.relativeComponents.joined(separator: "/").utf8))
    }

    static func results(for executionID: String, in items: [NativeChatTranscriptItem]) -> [Self] {
        items.flatMap { item -> [Self] in
            guard case .toolHistory(let id, let rows) = item, id == executionID else { return [] }
            return rows.filter { $0.record.executionID == executionID }.compactMap { Self(row: $0) }
        }
    }
}

struct ChatToolHistoryView: View {
    let rows: [ChatToolRowPresentation]
    var sourceLocations: (NativeChatToolRecord) -> [ChatToolSourceLocation] = { _ in [] }
    var openSource: ((NativeChatToolRecord, ChatToolSourceLocation) -> Void)? = nil
    var mutationFileReference: (NativeChatToolRecord) -> ChatFileReference? = { _ in nil }
    var openMutationFile: ((NativeChatToolRecord, ChatFileReference) -> Void)? = nil
    @State private var isExpanded = false

    static func summary(for rows: [ChatToolRowPresentation]) -> String {
        if rows.contains(where: { $0.executionStatus == .running }) { return "Working" }
        if rows.contains(where: { $0.record.outcome == nil }) {
            return "Work interrupted"
        }
        guard let first = rows.map(\.record.requestedAtMilliseconds).min(),
              let last = rows.compactMap(\.record.outcome?.observedAtMilliseconds).max() else {
            return "Work interrupted"
        }
        let milliseconds = last - first
        let seconds = max(1, milliseconds / 1_000 + (milliseconds % 1_000 == 0 ? 0 : 1))
        return "Worked for \(seconds)s"
    }

    static func accessibilityLabel(for rows: [ChatToolRowPresentation]) -> String {
        "\(summary(for: rows)), \(rows.count) tool steps"
    }

    var body: some View {
        let tools = rows.filter { !$0.record.isBrowserRendererTermination }
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows.filter { $0.record.isBrowserRendererTermination }) { row in
                Label(row.toolLabel, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(Spectrum.warning)
                    .padding(.vertical, Spectrum.Space.xs)
                    .accessibilityIdentifier("chat.browserRendererTermination")
            }
            if !tools.isEmpty {
                Button { isExpanded.toggle() } label: {
                    HStack(spacing: Spectrum.Space.xs) {
                        Text(Self.summary(for: tools))
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: Spectrum.TypeSize.caption, weight: .medium))
                            .accessibilityHidden(true)
                    }
                    .font(.system(size: Spectrum.TypeSize.body))
                    .foregroundStyle(Spectrum.workDisclosure)
                    .frame(minHeight: Spectrum.Metric.control, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable()
                .accessibilityLabel(Self.accessibilityLabel(for: tools))
                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("chat.savedToolHistory")
                if isExpanded {
                    VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                        ForEach(tools) { row in
                            ChatToolHistoryRowView(presentation: row, locations: sourceLocations(row.record), openSource: openSource,
                                                   mutationFileReference: mutationFileReference(row.record), openMutationFile: openMutationFile)
                        }
                    }
                    .padding(.top, Spectrum.Space.sm)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, Spectrum.Space.sm)
        .overlay(alignment: .bottom) {
            Spectrum.subtleSeparator.frame(height: 1)
        }
    }
}

/// Shared by saved receipts and the latest command output.
enum ChatOutputCardHeight {
    static func height(for output: String) -> CGFloat {
        let lines = output.prefix(16_384).split(separator: "\n", omittingEmptySubsequences: false).prefix(10).count
        // Include the native text's 24pt vertical insets and a non-overlay horizontal scrollbar.
        return min(180, max(60, CGFloat(lines) * 18 + 42))
    }
}

private struct ChatToolHistoryRowView: View {
    let presentation: ChatToolRowPresentation
    let locations: [ChatToolSourceLocation]
    let openSource: ((NativeChatToolRecord, ChatToolSourceLocation) -> Void)?
    let mutationFileReference: ChatFileReference?
    let openMutationFile: ((NativeChatToolRecord, ChatFileReference) -> Void)?
    @State private var isExpanded = false
    @State private var copySucceeded: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            receiptDetails
            sourceActions
        }
        .padding(.vertical, Spectrum.Space.sm)
        .padding(.horizontal, Spectrum.Space.md)
        .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.lg))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(presentation.accessibilityLabel)
        .accessibilityIdentifier("chat.savedToolRow")
        .onChange(of: presentation.output?.excerpt) { _, _ in copySucceeded = nil }
    }

    private var receiptDetails: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            // SwiftUI may evaluate disclosure content while the row is closed.
            if isExpanded {
                receiptOutput
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Label(presentation.toolLabel, systemImage: "terminal")
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Label(presentation.outcomeLabel, systemImage: presentation.outcomeSymbol)
                        .foregroundStyle(presentation.outcomeColor)
                        .lineLimit(1)
                }
                if let scope = presentation.scopeLabel {
                    Text(scope)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(Spectrum.secondary)
                }
                Text([presentation.exitCodeLabel, presentation.deliveryLabel].compactMap { $0 }.joined(separator: " · "))
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(Spectrum.secondary)
                if let reviewLabel = presentation.reviewLabel {
                    Text(reviewLabel)
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(Spectrum.warning)
                        .accessibilityIdentifier("chat.savedToolReview")
                }
            }
            .font(.caption)
        }
    }

    private var receiptOutput: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !presentation.detailIsTechnical, let detail = presentation.displayedDetail, !detail.isEmpty {
                Text(detail)
                    .textSelection(.enabled)
            }
            if let output = presentation.output, let displayed = presentation.displayedOutput {
                if presentation.outputIsIncomplete {
                    Text(presentation.outputDescription ?? "")
                        .foregroundStyle(Spectrum.warning)
                }
                if presentation.outputWasSanitized(displayed) {
                    Text("Control and direction-format characters are hidden. The digest describes the original observed bytes; copying uses the displayed text.")
                        .foregroundStyle(Spectrum.secondary)
                }
                if !displayed.isEmpty {
                    NativeAgentReviewText(
                        text: displayed,
                        accessibilityTitle: output.isTruncated ? "Stored tool output excerpt" : "Stored tool output"
                    )
                    .frame(height: ChatOutputCardHeight.height(for: displayed))
                    if openSource != nil, !locations.isEmpty {
                        Text("Open current source at the reported line. It may have changed since this command.")
                            .foregroundStyle(Spectrum.secondary)
                    }
                    HStack {
                        Spacer(minLength: 0)
                        Button {
                            copySucceeded = ChatUnfinishedResponseView.copy(displayed)
                        } label: {
                            Label(copySucceeded == true ? "Copied" :
                                  (output.isTruncated ? "Copy displayed excerpt" : "Copy displayed output"),
                                  systemImage: copySucceeded == true ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .accessibilityLabel(output.isTruncated ? "Copy displayed output excerpt" : "Copy displayed output")
                    }
                    if copySucceeded == false {
                        Text("Could not copy the stored output. Try again.")
                            .foregroundStyle(Spectrum.warning)
                    }
                } else {
                    Text("The stored output has no displayable text.")
                        .foregroundStyle(Spectrum.secondary)
                }
            } else {
                Text("No output was captured.")
                    .foregroundStyle(Spectrum.secondary)
            }
            if presentation.output != nil || (presentation.detailIsTechnical && presentation.displayedDetail?.isEmpty == false) {
                DisclosureGroup("Technical details") {
                    VStack(alignment: .leading, spacing: 6) {
                        if presentation.detailIsTechnical, let detail = presentation.displayedDetail, !detail.isEmpty {
                            Text(detail).textSelection(.enabled)
                        }
                        if let description = presentation.outputDescription {
                            Text(description)
                        }
                        if let digest = presentation.outputDigest {
                            Text("Observed output SHA-256: \(digest)")
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                    .foregroundStyle(Spectrum.secondary)
                }
                .accessibilityIdentifier("chat.savedToolTechnicalDetails")
            }
        }
        .font(.caption)
        .padding(.top, 4)
    }

    @ViewBuilder private var sourceActions: some View {
        if openSource != nil, let first = locations.first {
            if locations.count == 1 {
                sourceButton(first)
            } else {
                Menu {
                    ForEach(Array(locations.enumerated()), id: \.offset) { _, location in
                        sourceButton(location)
                    }
                } label: {
                    Label("Open source…", systemImage: "doc.text.magnifyingglass")
                }
                .menuStyle(.borderlessButton)
                .font(.caption)
                .controlSize(.small)
                .fixedSize()
                .accessibilityLabel("Open current source, \(locations.count) reported locations")
                .accessibilityIdentifier("chat.toolSourceLocations")
            }
        }
        if openMutationFile != nil, let reference = mutationFileReference {
            Button {
                openMutationFile?(presentation.record, reference)
            } label: {
                Label("Open current file", systemImage: "doc.text.magnifyingglass")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help("Open the current \(reference.relativeComponents.joined(separator: "/")) in Editor. It may have changed; unsaved edits are preserved.")
            .accessibilityLabel("Open current file \(reference.relativeComponents.joined(separator: "/"))")
            .accessibilityIdentifier("chat.toolMutationFile")
        }
    }

    private func sourceButton(_ location: ChatToolSourceLocation) -> some View {
        let path = location.reference.relativeComponents.joined(separator: "/")
        return Button {
            openSource?(presentation.record, location)
        } label: {
            Label("Open \(path):\(location.line)", systemImage: "doc.text.magnifyingglass")
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .help("Open current \(path) at line \(location.line). It may have changed; unsaved edits are preserved.")
        .accessibilityLabel("Open current source \(path), line \(location.line)")
        .accessibilityIdentifier("chat.toolSourceLocation")
    }
}

#if FUSION_VISUAL_QA_PROFILE
struct ChatToolHistoryVisualFixtureView: View {
    @State private var selectedLocation: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ChatToolHistoryView(rows: ChatToolHistoryVisualFixture.rows, sourceLocations: { record in
                ChatToolSourceLocation.parse(output: record.outcome?.output?.excerpt ?? "", isTruncated: false,
                    commandDirectory: ".", projectRootPath: "/synthetic-project")
            }, openSource: { record, location in
                selectedLocation = "Synthetic selection: \(record.callID) → \(location.reference.relativeComponents.joined(separator: "/")):\(location.line). No file opened."
            })
            if let selectedLocation {
                Text(selectedLocation).font(.caption).accessibilityIdentifier("chat.fixtureSourceSelection")
            }
        }
    }
}

/// Private presentation-only data. No runtime tool is invoked or persisted.
enum ChatToolHistoryVisualFixture {
    static let rows: [ChatToolRowPresentation] = {
        do {
            let executionID = "visual-tool-history-fixture"
            let completed = try NativeChatToolOutcome(
                status: .completed, observedAtMilliseconds: 3,
                exitCode: 0,
                output: NativeChatToolOutput(observedUTF8: "PASS: 2 total checks\nSynthetic receipt; no command was executed."),
                detail: "Synthetic host diagnostics. Command process settled. No credentials or project data. " +
                    String(repeating: "Fixture runtime inventory verified. ", count: 18)
            )
            let cancelled = try NativeChatToolOutcome(status: .cancelled, observedAtMilliseconds: 5)
            let unknown = try NativeChatToolOutcome(status: .unknown, observedAtMilliseconds: 7)
            var records = try [
                NativeChatToolRecord(
                    executionID: executionID, callID: "complete", sequence: 1,
                    toolName: "runCommand", relativePath: ".",
                    requestedAtMilliseconds: 2, outcome: completed, delivery: .delivered
                ),
                NativeChatToolRecord(
                    executionID: executionID, callID: "cancelled", sequence: 2,
                    toolName: "fixture.command", relativePath: ".",
                    requestedAtMilliseconds: 4, outcome: cancelled, delivery: .notDelivered
                ),
                NativeChatToolRecord(
                    executionID: executionID, callID: "unknown", sequence: 3,
                    toolName: "fixture.command", relativePath: ".",
                    requestedAtMilliseconds: 6, outcome: unknown, delivery: .uncertain
                ),
            ]
            for (index, output) in [
                "  File \"src/calculator.py\", line 14, in total\nAssertionError: expected 12, received 10",
                "  File \"tests/test calculator.py\", line 23, in test_total\n  File \"src/a deliberately long folder name/calculator.py\", line 14, in total\nAssertionError: expected 12, received 10",
            ].enumerated() {
                records.append(try NativeChatToolRecord(
                    executionID: executionID, callID: "source-\(index)", sequence: index + 4,
                    toolName: "runCommand", relativePath: ".", requestedAtMilliseconds: 8,
                    outcome: NativeChatToolOutcome(status: .failed, observedAtMilliseconds: 9,
                        exitCode: 1, output: NativeChatToolOutput(observedUTF8: output)), delivery: .delivered))
            }
            return records.map { ChatToolRowPresentation(record: $0, executionStatus: .complete) }
        } catch {
            return []
        }
    }()
}
#endif
