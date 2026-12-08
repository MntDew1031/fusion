import FusionCore
import SwiftUI

struct WorkspaceWorkPanelTabBar: View {
    static let addableKinds: [PaneKind] = [.code, .terminal, .chat, .browser]

    let workspace: WorkspaceStore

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
                    .padding(.horizontal, 7)
                    .frame(minHeight: 28)
            }
                .menuStyle(.borderlessButton)
                .disabled(!workspace.canAddPane)
                .accessibilityIdentifier("workspace.workPanelAddMenu")
                .help(workspace.layout.panes.count >= WorkspaceLayout.maximumPaneCount ? "Close a pane to add another (five-pane limit)" :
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
        HStack(spacing: 0) {
            Button { workspace.selectWorkTab(id: pane.id) } label: {
                Label(workspace.label(for: pane), systemImage: pane.kind.symbol)
                    .font(.system(size: Spectrum.TypeSize.control))
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(workspace.label(for: pane))
            .accessibilityValue(workspace.layout.workPanel.selectedTabID == pane.id ? "Selected work tab" : "Work tab")
            .accessibilityAddTraits(workspace.layout.workPanel.selectedTabID == pane.id ? .isSelected : [])
            .disabled(!workspace.canInteractWithWorkPanel)
            .help(workspace.canInteractWithWorkPanel ? "Show \(workspace.label(for: pane)) work tab" : workspace.workPanelInteractionMessage)
            close(pane)
                .frame(minWidth: 28, minHeight: 30)
        }
        .background(workspace.layout.workPanel.selectedTabID == pane.id ? Spectrum.selection : .clear,
                    in: RoundedRectangle(cornerRadius: Spectrum.Radius.md))
        .contextMenu {
            Button("Use as Main Pane") { workspace.usePaneAsPrimary(pane.id) }
            Button("Move Left") { workspace.move(pane.id, by: -1) }
                .disabled(!workspace.canMovePane(pane.id, by: -1))
            Button("Move Right") { workspace.move(pane.id, by: 1) }
                .disabled(!workspace.canMovePane(pane.id, by: 1))
        }
    }

    private var overflowSelection: some View {
        HStack(spacing: 5) {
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
                Label(selected.map { workspace.label(for: $0) } ?? "Work tabs", systemImage: selected?.kind.symbol ?? "square.stack")
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .disabled(!workspace.canInteractWithWorkPanel)
            .accessibilityLabel("Work tabs")
            .accessibilityValue(selected.map { workspace.label(for: $0) } ?? "None")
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
        Button { workspace.requestClose(pane.id) } label: { Image(systemName: "xmark").font(.caption) }
            .buttonStyle(.borderless)
            .accessibilityLabel("Close \(workspace.label(for: pane)) work tab")
            .help("Close \(workspace.label(for: pane))")
            .disabled(!workspace.canChangeWorkPanelPresentation)
    }
}

struct WorkspaceCompactPanelSwitcher: View {
    let workspace: WorkspaceStore
    var body: some View {
        HStack(spacing: 8) {
            Button("Main pane", systemImage: "rectangle") { workspace.focus(workspace.layout.workPanel.primaryPaneID) }
                .accessibilityValue(workspace.layout.focusedPaneID == workspace.layout.workPanel.primaryPaneID ? "Selected" : "Not selected")
            Button("Work panel", systemImage: "sidebar.right") {
                if let id = workspace.layout.workPanel.selectedTabID { workspace.selectWorkTab(id: id) }
            }
            .accessibilityValue(workspace.layout.focusedPaneID != workspace.layout.workPanel.primaryPaneID ? "Selected" : "Not selected")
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
