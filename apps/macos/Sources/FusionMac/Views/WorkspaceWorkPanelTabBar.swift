import FusionCore
import SwiftUI

struct WorkspaceWorkPanelTabBar: View {
    static let addableKinds: [PaneKind] = [.code, .terminal, .chat, .browser]

    let workspace: WorkspaceStore
    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var hoveredTabID: UUID?

    var body: some View {
        HStack(spacing: Spectrum.Space.xs) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    ForEach(workspace.layout.workTabs) { pane in tab(pane) }
                }.fixedSize(horizontal: true, vertical: false)
                overflowSelection
            }
            Spacer(minLength: 0)
            Menu {
                ForEach(Self.addableKinds, id: \.self) { kind in
                    Button(Self.addMenuTitle(for: kind), systemImage: kind.symbol) { workspace.add(kind) }
                }
            } label: {
                Label("New", systemImage: "plus")
                    .font(.system(size: Spectrum.TypeSize.control, weight: .medium))
                    .padding(.horizontal, Spectrum.Space.sm)
                    .frame(minHeight: Spectrum.Metric.control)
            }
                .menuStyle(.borderlessButton)
                .disabled(!workspace.canAddPane)
                .accessibilityIdentifier("workspace.workPanelAddMenu")
                .help(workspace.layout.userPaneCount >= WorkspaceLayout.maximumPaneCount ? "Close a pane to add another (five-pane limit)" :
                    (workspace.canAddPane ? "Add Code workspace, Terminal, Chat, or Browser" : workspace.workPanelInteractionMessage))
            Button("Collapse work panel", systemImage: "sidebar.right") { workspace.setPanelCollapsed(true) }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
                .disabled(!workspace.canInteractWithWorkPanel)
                .help(workspace.canInteractWithWorkPanel ? "Hide the work panel and keep its tabs" : workspace.workPanelInteractionMessage)
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: Spectrum.Metric.header, maxHeight: Spectrum.Metric.header)
        .background(Spectrum.surface)
        .overlay(alignment: .bottom) { Spectrum.subtleSeparator.frame(height: 1) }
        .foregroundStyle(Spectrum.text).tint(Spectrum.accent)
        .focusedSceneValue(\.workspaceStore, workspace)
    }

    private func tab(_ pane: PaneInstance) -> some View {
        let title = workspace.label(for: pane)
        let isSelected = workspace.layout.workPanel.selectedTabID == pane.id
        return HStack(spacing: 0) {
            Button { workspace.selectWorkTab(id: pane.id) } label: {
                Label(title, systemImage: pane.kind.symbol)
                    .font(.system(size: Spectrum.TypeSize.control))
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityValue(isSelected ? "Selected work tab" : "Work tab")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .disabled(!workspace.canInteractWithWorkPanel)
            .help(workspace.canInteractWithWorkPanel ? "Show \(title) work tab" : workspace.workPanelInteractionMessage)
            close(pane)
                .frame(minWidth: 28, minHeight: 30)
        }
        .background(isSelected ? Spectrum.selection : (hoveredTabID == pane.id ? Spectrum.interactive : .clear),
                    in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
        .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: isSelected)
        .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: hoveredTabID == pane.id)
        .onHover { hovering in
            if hovering { hoveredTabID = pane.id }
            else if hoveredTabID == pane.id { hoveredTabID = nil }
        }
        .contextMenu {
            Button("Use as Main Pane") { workspace.usePaneAsPrimary(pane.id) }
            Button("Move Left") { workspace.move(pane.id, by: -1) }
                .disabled(!workspace.canMovePane(pane.id, by: -1))
            Button("Move Right") { workspace.move(pane.id, by: 1) }
                .disabled(!workspace.canMovePane(pane.id, by: 1))
        }
    }

    private var overflowSelection: some View {
        let selected = self.selected
        let title = selected.map { workspace.label(for: $0) }
        return HStack(spacing: 5) {
            Menu {
                ForEach(workspace.layout.workTabs) { pane in
                    Button { workspace.selectWorkTab(id: pane.id) } label: {
                        Label(workspace.label(for: pane), systemImage: workspace.layout.workPanel.selectedTabID == pane.id ? "checkmark" : pane.kind.symbol)
                    }
                }
                if let selected {
                    Divider()
                    Button("Use as Main Pane") { workspace.usePaneAsPrimary(selected.id) }
                }
            } label: {
                Label(title ?? "Work tabs", systemImage: selected?.kind.symbol ?? "square.stack")
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .disabled(!workspace.canInteractWithWorkPanel)
            .accessibilityLabel("Work tabs")
            .accessibilityValue(Text(verbatim: title ?? "None"))
            if let selected { close(selected) }
        }
    }
    private var selected: PaneInstance? { workspace.layout.workTabs.first { $0.id == workspace.layout.workPanel.selectedTabID } }
    static func addMenuTitle(for kind: PaneKind) -> String {
        switch kind {
        case .code: "Code Workspace"
        case .terminal: "Terminal"
        case .chat: "Chat Pane"
        case .browser: "Browser"
        case .localWorker: "Local Tasks"
        }
    }

    private func close(_ pane: PaneInstance) -> some View {
        let title = workspace.label(for: pane)
        return Button { workspace.requestClose(pane.id) } label: { Image(systemName: "xmark").font(.caption) }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text(verbatim: "Close \(title) work tab"))
            .help("Close \(title)")
            .disabled(!workspace.canChangeWorkPanelPresentation)
    }
}

struct WorkspaceCompactPanelSwitcher: View {
    let workspace: WorkspaceStore
    var body: some View {
        let isMainSelected = workspace.layout.focusedPaneID == workspace.layout.workPanel.primaryPaneID
        HStack(spacing: 8) {
            Button("Main pane", systemImage: "rectangle") { workspace.focus(workspace.layout.workPanel.primaryPaneID) }
                .accessibilityValue(isMainSelected ? "Selected" : "Not selected")
            Button("Work panel", systemImage: "sidebar.right") {
                if let id = workspace.layout.workPanel.selectedTabID { workspace.selectWorkTab(id: id) }
            }
            .accessibilityValue(isMainSelected ? "Not selected" : "Selected")
            Spacer(minLength: 0)
        }
        .buttonStyle(.borderless)
        .disabled(!workspace.canInteractWithWorkPanel)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32)
        .background(Spectrum.surface)
        .overlay(alignment: .bottom) { Divider() }
        .foregroundStyle(Spectrum.text).tint(Spectrum.accent)
    }
}
