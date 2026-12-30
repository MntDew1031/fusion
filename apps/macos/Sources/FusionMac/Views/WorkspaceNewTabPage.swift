import FusionCore
import SwiftUI

/// Transient presentation over the retained work pane; it owns no document state.
struct WorkspaceNewTabPage: View {
    let workspace: WorkspaceStore
    let dismiss: () -> Void
    var openGalaxy: (() -> Void)? = nil

    private struct SuggestedFile: Identifiable {
        let pane: EditorPaneStore
        let buffer: EditorBufferStore
        var id: UUID { buffer.id }
    }

    private struct SuggestedPage: Identifiable {
        let paneID: UUID
        let session: LocalPreviewSession
        let url: URL
        var id: URL { url }
    }

    var body: some View {
        let files = suggestedFiles
        let pages = suggestedPages
        let sideChatSource = workspace.displayedSideChatSource
        let canOpenSideChat = sideChatSource.map { workspace.canOpenSideChat(from: $0) } == true
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    heading("Tools")
                    tool("Files", symbol: "doc.text.magnifyingglass", shortcut: "⌘P", enabled: workspace.canOpenFilesFromNewTab) {
                        dismiss()
                        workspace.openFilesFromNewTab()
                    }
                    tool("Terminal", symbol: "terminal", enabled: canOpen(.terminal)) { open(.terminal) }
                    tool("Browser", symbol: "globe", enabled: canOpen(.browser)) { open(.browser) }
                    tool("Memory", symbol: "circle.hexagongrid") {
                        if let openGalaxy { openGalaxy() }
                        else {
                            dismiss()
                            workspace.select(.memory)
                        }
                    }
                    tool("Git changes", symbol: "arrow.triangle.branch", enabled: workspace.canOpenGitChangesFromNewTab) {
                        dismiss()
                        workspace.openGitChangesFromNewTab()
                    }
                    tool("Side Chat", symbol: "rectangle.split.2x1", shortcut: sideChatSource == nil ? nil : WorkspaceShortcut.sideChat.hint,
                         hint: sideChatSource == nil ? "Open a chat first" : nil, enabled: canOpenSideChat) {
                        guard let sideChatSource, workspace.displayedSideChatSource == sideChatSource,
                              workspace.canOpenSideChat(from: sideChatSource) else { return }
                        dismiss()
                        workspace.openSideChat(from: sideChatSource)
                    }
                    .help(canOpenSideChat ? "Open a Side Chat from the displayed chat" : "Side Chat is unavailable")
                    if workspace.canReopenLastSideChat {
                        tool("Reopen Side Chat", symbol: "arrow.uturn.backward") {
                            dismiss()
                            workspace.reopenLastSideChat()
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    heading("Suggested")
                    if files.isEmpty && pages.isEmpty {
                        Text("Recent files and pages will appear here.")
                            .font(.system(size: Spectrum.TypeSize.body))
                            .foregroundStyle(Spectrum.secondary)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .overlay(RoundedRectangle(cornerRadius: Spectrum.Radius.lg).stroke(Spectrum.separator))
                    } else {
                        ScrollView(.horizontal) {
                            HStack(alignment: .top, spacing: 12) {
                                ForEach(files) { item in
                                    tile(item.buffer.displayName, symbol: "doc.text") { open(item) }
                                }
                                ForEach(pages) { item in
                                    tile(item.url.host ?? "Page", symbol: "globe") { open(item) }
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: Spectrum.Metric.newTabContentWidth, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .background(Spectrum.contextPanel)
        .accessibilityIdentifier("workspace.newTabPage")
    }

    private var suggestedFiles: [SuggestedFile] {
        guard let editors = workspace.projects?.editors else { return [] }
        return Array(workspace.layout.panes.compactMap { editors.pane(paneID: $0.id) }
            .flatMap { pane in pane.buffers.map { SuggestedFile(pane: pane, buffer: $0) } }
            .suffix(6).reversed())
    }

    private var suggestedPages: [SuggestedPage] {
        var seen = Set<URL>()
        let pages = workspace.layout.panes.flatMap { pane -> [SuggestedPage] in
            guard let session = workspace.browsers.session(for: pane.id) else { return [] }
            let history = session.webView.backForwardList
            let urls = (history.backList + history.forwardList).map(\.url) + [session.currentURL].compactMap { $0 }
            return urls.filter { $0.user == nil && $0.password == nil }
                .map { .init(paneID: pane.id, session: session, url: $0) }
        }
        return Array(pages.reversed().filter { seen.insert($0.url).inserted }.prefix(6))
    }

    private func open(_ item: SuggestedFile) {
        let paneID = item.pane.paneID
        guard workspace.canInteractWithWorkPanel, workspace.projects?.editors.pane(paneID: paneID) === item.pane,
              item.pane.buffers.contains(where: { $0 === item.buffer }) else { return }
        dismiss()
        workspace.focus(paneID)
        guard workspace.isPaneVisible(paneID), workspace.layout.focusedPaneID == paneID else { return }
        do { try item.pane.select(item.buffer.id) }
        catch { workspace.errorMessage = error.localizedDescription }
    }

    private func open(_ item: SuggestedPage) {
        guard workspace.canInteractWithWorkPanel, workspace.browsers.session(for: item.paneID) === item.session else { return }
        dismiss()
        workspace.focus(item.paneID)
        guard workspace.admitsBrowserInteraction(paneID: item.paneID, session: item.session) else { return }
        item.session.navigate(to: item.url.absoluteString)
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: Spectrum.TypeSize.body, weight: .medium))
            .padding(.leading, 10).padding(.bottom, 4)
    }

    private func tool(_ title: String, symbol: String, shortcut: String? = nil, hint: String? = nil,
                      enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol).frame(width: 18).foregroundStyle(Spectrum.secondary)
                Text(title).lineLimit(1)
                Spacer()
                if let shortcut { Text(shortcut).foregroundStyle(Spectrum.secondary) }
                if let hint { Text(hint).foregroundStyle(Spectrum.secondary) }
            }
            .font(.system(size: Spectrum.TypeSize.body))
            .padding(.horizontal, Spectrum.Space.md).frame(height: Spectrum.Metric.toolbar)
            .background(Spectrum.interactive, in: RoundedRectangle(cornerRadius: Spectrum.Radius.md))
        }
        .buttonStyle(.plain).disabled(!enabled)
        .accessibilityIdentifier("workspace.newTab.\(title)")
    }

    private func tile(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 26)).frame(height: 32)
                Text(title).font(.system(size: Spectrum.TypeSize.body)).lineLimit(1)
            }
            .frame(width: 108, height: 78)
        }
        .buttonStyle(.plain)
        .help(title)
    }

    private func canOpen(_ kind: PaneKind) -> Bool {
        workspace.canInteractWithWorkPanel &&
            (workspace.layout.panes.contains { $0.kind == kind } || workspace.canAddPane)
    }

    private func open(_ kind: PaneKind) {
        dismiss()
        if let pane = workspace.layout.panes.first(where: { $0.kind == kind }) { workspace.focus(pane.id) }
        else { workspace.add(kind) }
    }
}
