import FusionLanguageServiceProtocol
import SwiftUI

/// Read-only presentation for one exact diagnostics snapshot. Selection sends
/// only the report and row identities already supplied by the owning editor.
struct NativeEditorProblemsView: View {
    @Environment(\.workspacePaneRole) private var paneRole: WorkspacePaneRole
    let snapshot: NativeEditorProblemsSnapshot
    let fileName: String
    let onSelect: @MainActor (UUID, Int) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            if snapshot.state == .ready, snapshot.truncated {
                Divider()
                HStack(spacing: 6) {
                    Image(systemName: "ellipsis.circle")
                        .accessibilityHidden(true)
                    Text("This report was truncated. Some problems are not shown.")
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .font(.caption)
                .foregroundStyle(Spectrum.warning)
                .padding(.horizontal, 10)
                .frame(minHeight: 27)
                .help("This diagnostic report was truncated. Some problems are not shown.")
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Diagnostic report truncated. Some problems are not shown.")
            }
        }
        .foregroundStyle(Spectrum.text)
        .background(paneRole.background)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("Problems")
                .font(.subheadline.weight(.semibold))
            count(snapshot.errorCount, noun: "error", symbol: "xmark.octagon.fill", color: Spectrum.danger)
            count(snapshot.warningCount, noun: "warning", symbol: "exclamationmark.triangle.fill", color: Spectrum.warning)
            Divider().frame(height: 14)
            Text(verbatim: fileName)
                .font(.caption)
                .foregroundStyle(Spectrum.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(fileName)
                .accessibilityLabel("File: \(fileName)")
            Spacer(minLength: 4)
            Button("Close Problems", systemImage: "xmark", action: onClose)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Close Problems")
                .accessibilityLabel("Close Problems")
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(Spectrum.raised)
    }

    @ViewBuilder private var content: some View {
        switch snapshot.state {
        case .ready where !snapshot.rows.isEmpty:
            List(snapshot.rows) { row in
                if let reportID = snapshot.reportID {
                    Button { onSelect(reportID, row.id) } label: {
                        ProblemRow(row: row, canSelect: true)
                    }
                    .buttonStyle(.plain)
                } else {
                    ProblemRow(row: row, canSelect: false)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 34)
            .background(paneRole.background)
        case .ready:
            StateMessage(symbol: "checkmark.circle", message: "No problems in this file.", color: Spectrum.success)
        case .disabled:
            StateMessage(symbol: "slash.circle", message: "Problems are turned off for this project.")
        case .starting:
            PendingMessage(message: "Starting the Swift language service…")
        case .checking:
            PendingMessage(message: "Checking this file…")
        case .paused:
            StateMessage(symbol: "pause.circle", message: "Problems are paused while project access changes.")
        case .stopping:
            PendingMessage(message: "Stopping the Swift language service…")
        case .unavailable:
            StateMessage(symbol: "exclamationmark.triangle", message: "Problems are unavailable for this file.", color: Spectrum.warning)
        case .unsupported:
            StateMessage(symbol: "curlybraces", message: "Problems are available only for Swift source files.")
        case .detached:
            StateMessage(symbol: "doc", message: "This editor is detached from its source file. Reopen the file to check problems.")
        case .draft:
            StateMessage(symbol: "doc.badge.plus", message: "Save this draft as a Swift file to check problems.")
        }
    }

    private func count(_ value: Int, noun: String, symbol: String, color: Color) -> some View {
        let label = "\(value) \(noun)\(value == 1 ? "" : "s")"
        return Label("\(value)", systemImage: symbol)
            .font(.caption.monospacedDigit())
            .foregroundStyle(color)
            .help(label)
            .accessibilityLabel(label)
    }
}

private struct ProblemRow: View {
    let row: NativeEditorProblemsSnapshot.Row
    let canSelect: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: presentation.symbol)
                .font(.caption)
                .foregroundStyle(presentation.color)
                .frame(width: 14, alignment: .center)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(presentation.title)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(presentation.color)
                    Text("Ln \(row.line), Col \(row.column)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Spectrum.secondary)
                }
                Text(verbatim: row.message)
                    .font(.caption)
                    .foregroundStyle(Spectrum.body)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .help(row.message)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(presentation.title): \(row.message)")
        .accessibilityValue("Line \(row.line), column \(row.column)")
        .accessibilityHint(canSelect ? "Selects this problem in the editor" : "Navigation is unavailable for this report")
    }

    private var presentation: (title: String, symbol: String, color: Color) {
        switch row.severity {
        case .error: return ("Error", "xmark.octagon.fill", Spectrum.danger)
        case .warning: return ("Warning", "exclamationmark.triangle.fill", Spectrum.warning)
        case .note: return ("Note", "info.circle.fill", Spectrum.info)
        }
    }
}

private struct StateMessage: View {
    let symbol: String
    let message: String
    var color: Color = Spectrum.secondary

    var body: some View {
        VStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            Text(message)
                .font(.caption)
                .foregroundStyle(Spectrum.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(message)
    }
}

private struct PendingMessage: View {
    let message: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(message)
                .font(.caption)
                .foregroundStyle(Spectrum.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(message)
    }
}
