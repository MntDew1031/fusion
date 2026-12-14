import FusionCore
import SwiftUI

/// The separator owns a layout row; it never overlays the pane title or the
/// editor's tabs. Keyboard focus is an inset outline around the entire title
/// control rather than a system text-sized highlight plus an active-pane line.
struct WorkspacePaneHeader: View {
    @Environment(\.workspacePaneRole) private var paneRole: WorkspacePaneRole
    static let height: CGFloat = Spectrum.Metric.header
    let workspace: WorkspaceStore
    let pane: PaneInstance
    var keyboardFocus: FocusState<PaneKeyboardTarget?>.Binding

    private var isFocused: Bool { workspace.layout.focusedPaneID == pane.id }
    private var hasKeyboardFocus: Bool { keyboardFocus.wrappedValue == .header(pane.id) }

    var body: some View {
        let title = workspace.label(for: pane)
        let isFocused = self.isFocused
        VStack(spacing: 0) {
            HStack(spacing: Spectrum.Space.sm) {
                Button { workspace.focus(pane.id) } label: {
                    Label(title, systemImage: pane.kind.symbol)
                        .font(.system(size: Spectrum.TypeSize.control, weight: .medium))
                        .foregroundStyle(isFocused ? Spectrum.text : Spectrum.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28, alignment: .leading)
                        .contentShape(RoundedRectangle(cornerRadius: Spectrum.Radius.lg))
                }
                .buttonStyle(.plain)
                .focusable()
                .focused(keyboardFocus, equals: .header(pane.id))
                .focusEffectDisabled()
                .overlay {
                    RoundedRectangle(cornerRadius: Spectrum.Radius.lg)
                        .strokeBorder(hasKeyboardFocus ? Spectrum.accent : .clear, lineWidth: 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .accessibilityLabel(Text(verbatim: "Focus \(title) pane"))
                .accessibilityValue(isFocused ? "Focused" : "Not focused")
                .help("Focus this pane")

                actions
            }
            .padding(.horizontal, Spectrum.Space.sm)
            .frame(height: Self.height - 1)
            .background(paneRole.background)
            Spectrum.separator.frame(height: 1)
        }
        .frame(height: Self.height)
    }
    var actions: some View {
        HStack(spacing: 4) {
            Menu {
                Self.arrangementActions(workspace: workspace, pane: pane)
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Pane actions")
            .help("Arrange \(workspace.label(for: pane)) pane")

            Button { workspace.requestClose(pane.id) } label: {
                Image(systemName: "xmark")
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Close pane")
            .disabled(workspace.layout.panes.count == 1)
            .help("Close \(workspace.label(for: pane)) pane")
        }
    }

    @ViewBuilder static func arrangementActions(workspace: WorkspaceStore, pane: PaneInstance) -> some View {
        Button("Move Left", systemImage: "arrow.left") { workspace.move(pane.id, by: -1) }
            .disabled(!workspace.canMovePane(pane.id, by: -1))
        Button("Move Right", systemImage: "arrow.right") { workspace.move(pane.id, by: 1) }
            .disabled(!workspace.canMovePane(pane.id, by: 1))
        Divider()
        Button("Snap Left") { workspace.usePaneAsPrimary(pane.id) }
            .disabled(workspace.layout.workPanel.primaryPaneID == pane.id)
        Button("Snap Right") { workspace.snapPaneRight(pane.id) }
            .disabled(workspace.layout.workTabs.isEmpty)
        Button(workspace.layout.splitPaneID == pane.id ? "Dock as Tab" : "Split Below") {
            workspace.toggleWorkbenchSplit(pane.id)
        }
        .disabled(workspace.layout.workTabs.count < 2 || workspace.layout.workPanel.primaryPaneID == pane.id)
        Button(workspace.maximizedPaneID == pane.id ? "Restore Pane" : "Maximize Pane") {
            workspace.togglePaneMaximized(pane.id)
        }
        .disabled(workspace.layout.poppedPanes[pane.id] != nil)
        Button(workspace.layout.poppedPanes[pane.id] == nil ? "Pop Out Pane" : "Redock Pane") {
            workspace.togglePanePopOut(pane.id)
        }
        .disabled(!workspace.canInteractWithWorkPanel)
        if pane.kind != .localWorker {
            Button("Add Another \(pane.kind.title)", systemImage: "plus") { workspace.add(pane.kind) }
                .disabled(!workspace.canAddPane)
        }
    }
}
