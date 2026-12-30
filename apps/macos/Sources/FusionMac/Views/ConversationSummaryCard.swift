import FusionCore
import SwiftUI

struct ConversationSummaryPresentation {
    let outputs: [String]
    let commands: [ChatToolRowPresentation]
    let sources: [String]
    let changes: WorkspaceGitStore.ChangeSummary?

    var hasContent: Bool {
        !outputs.isEmpty || !commands.isEmpty || !sources.isEmpty || changes != nil
    }

    init(items: [NativeChatTranscriptItem], attachment: String?, changes: WorkspaceGitStore.ChangeSummary?) {
        let rows = items.flatMap { item -> [ChatToolRowPresentation] in
            guard case let .toolHistory(_, rows) = item else { return [] }
            return rows
        }
        outputs = Self.unique(rows.compactMap { row in
            guard row.record.outcome?.status == .completed else { return nil }
            switch row.record.toolName {
            case "createFile", "editFile", "replaceFile": return row.recordedRelativePath
            case "movePath": return row.record.review?.action.destination
            default: return nil
            }
        })
        commands = rows.filter { $0.record.toolName == "runCommand" && $0.record.review != nil }
        let reads = rows.compactMap { row -> String? in
            guard row.record.outcome?.status == .completed,
                  row.record.toolName == "readFile" || row.record.toolName == "readFileRange" else { return nil }
            return row.recordedRelativePath
        }
        sources = Self.unique(reads + [attachment].compactMap { $0 })
        self.changes = changes
    }

    private static func unique(_ paths: [String]) -> [String] {
        var seen = Set<Data>()
        return paths.filter { seen.insert(Data($0.utf8)).inserted }
    }
}

struct ConversationSummaryCard: View {
    let workspace: WorkspaceStore

    private static func presentation(workspace: WorkspaceStore) -> ConversationSummaryPresentation {
        let chat = workspace.chatStore(for: workspace.layout.workPanel.primaryPaneID)
        let file = chat?.fileAssistance
        let attachment = file?.contextPresentation.flatMap { $0.mode == .replace ? $0.displayName : nil }
            ?? file?.reviewPresentation.flatMap { $0.mode == .replace ? $0.displayName : nil }
        let changes = workspace.git.changeSummary(for: workspace.projects?.selection)
        return .init(items: chat?.transcriptItems ?? [], attachment: attachment, changes: changes)
    }

    static func canShowInWorkPanel(workspace: WorkspaceStore) -> Bool {
        workspace.layout.workTabs.isEmpty && workspace.layout.panes.first?.kind == .chat &&
            hasContent(workspace: workspace)
    }

    static func hasContent(workspace: WorkspaceStore) -> Bool {
        presentation(workspace: workspace).hasContent
    }

    var body: some View {
        let summary = Self.presentation(workspace: workspace)
        ScrollView {
            VStack(alignment: .leading, spacing: Spectrum.Space.md) {
                if !summary.outputs.isEmpty {
                    section("Outputs") { paths(summary.outputs, icon: "doc.badge.checkmark") }
                }
                if !summary.commands.isEmpty {
                    section("Commands") {
                        LazyVStack(alignment: .leading, spacing: Spectrum.Space.xs) {
                            ForEach(summary.commands) { command in
                                commandRow(command)
                            }
                        }
                    }
                }
                if !summary.sources.isEmpty {
                    section("Sources") { paths(summary.sources, icon: "doc.text") }
                }
                if let changes = summary.changes {
                    section("Changes") {
                        Label(changes.branch, systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                        Text(changes.status)
                    }
                }
            }
            .padding(Spectrum.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.panel))
        .padding(Spectrum.Space.sm)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Conversation summary")
        .accessibilityIdentifier("workspace.conversationSummary")
    }

    private func commandRow(_ command: ChatToolRowPresentation) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            Label("Reviewed command", systemImage: "terminal")
            if let path = command.recordedRelativePath {
                Text(ChatToolDisplayText.sanitized(path))
            }
            Label([command.outcomeLabel, command.exitCodeLabel].compactMap { $0 }.joined(separator: " · "),
                  systemImage: command.outcomeSymbol)
                .foregroundStyle(command.outcomeColor)
            if let output = command.displayedOutput, !output.isEmpty {
                Text(output)
                    .font(.system(size: Spectrum.TypeSize.small, design: .monospaced))
                    .lineLimit(5)
                    .textSelection(.enabled)
                    .accessibilityLabel("Stored command output")
                    .accessibilityValue(output)
                if command.outputIsIncomplete, let description = command.outputDescription {
                    Text(description).foregroundStyle(Spectrum.subtleText)
                }
            }
        }
        .padding(.vertical, Spectrum.Space.xs)
    }

    private func section<Content: View>(_ name: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            Spectrum.subtleSeparator.frame(height: 1)
                .accessibilityHidden(true)
            Text(name)
                .font(.system(size: Spectrum.TypeSize.control, weight: .medium))
                .foregroundStyle(Spectrum.text)
                .accessibilityAddTraits(.isHeader)
            content()
                .font(.system(size: Spectrum.TypeSize.control))
                .foregroundStyle(Spectrum.secondary)
        }
    }

    private func paths(_ paths: [String], icon: String) -> some View {
        ForEach(paths, id: \.utf8Bytes) { path in
            Label(ChatToolDisplayText.sanitized(path), systemImage: icon)
                .lineLimit(2)
        }
    }
}

private extension String {
    var utf8Bytes: Data { Data(utf8) }
}
