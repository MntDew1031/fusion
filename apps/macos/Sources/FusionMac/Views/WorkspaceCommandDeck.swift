import AppKit
import SwiftUI

struct WorkspaceDeckAction: Identifiable {
    let title: String
    var shortcut: WorkspaceShortcut? = nil
    var isEnabled = true
    let run: @MainActor () -> Void
    var id: String { title }

    static func matches(_ actions: [Self], query: String) -> [Self] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return actions.filter { action in
            let description = [action.title, action.shortcut?.hint].compactMap { $0 }.joined(separator: " ")
            return terms.allSatisfy { description.localizedCaseInsensitiveContains(String($0)) }
        }
    }
}

@MainActor final class WorkspaceCommandDeck {
    private(set) var panel: NSPanel?
    private weak var parent: NSWindow?
    private weak var responder: NSResponder?
    private var queuedAction: (@MainActor () -> Void)?

    @discardableResult
    func present(in window: NSWindow, actions: [WorkspaceDeckAction]) -> Bool {
        guard panel == nil, window.attachedSheet == nil, !window.isMiniaturized,
              (window.firstResponder as? any NSTextInputClient)?.hasMarkedText() != true else { return false }
        let sheet = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 410),
                            styleMask: [.titled], backing: .buffered, defer: false)
        sheet.title = "Command Deck"
        sheet.isReleasedWhenClosed = false
        sheet.contentViewController = NSHostingController(rootView: WorkspaceCommandDeckView(
            actions: actions, select: { [weak self] in self?.dismiss(action: $0) },
            cancel: { [weak self] in self?.dismiss() }
        ))
        parent = window
        responder = window.firstResponder
        panel = sheet
        window.beginSheet(sheet) { [weak self, weak sheet] _ in
            MainActor.assumeIsolated {
                guard let self, let sheet, self.panel === sheet else { return }
                self.finish(sheet)
            }
        }
        return true
    }

    func dismiss(action: WorkspaceDeckAction? = nil) {
        guard let parent, let panel, parent.attachedSheet === panel, action?.isEnabled != false else { return }
        queuedAction = action?.run
        parent.endSheet(panel)
    }

    private func finish(_ sheet: NSPanel) {
        let window = parent
        let previous = responder
        let action = queuedAction
        panel = nil
        parent = nil
        responder = nil
        queuedAction = nil
        sheet.contentViewController = nil
        sheet.orderOut(nil)
        DispatchQueue.main.async { [weak window, weak previous] in
            guard let window, window.isVisible, window.attachedSheet == nil,
                  NSApp.keyWindow == nil || NSApp.keyWindow === window else { return }
            if let view = previous as? NSView,
               view.window === window, !view.isHiddenOrHasHiddenAncestor {
                window.makeFirstResponder(view)
            } else if previous === window {
                window.makeFirstResponder(window)
            }
            action?()
        }
    }
}

struct WorkspaceCommandDeckView: View {
    let actions: [WorkspaceDeckAction]
    let select: (WorkspaceDeckAction) -> Void
    let cancel: () -> Void
    @State private var query = ""
    @State private var selectedIndex = 0
    @FocusState private var searchFocused: Bool

    private var matches: [WorkspaceDeckAction] { WorkspaceDeckAction.matches(actions, query: query) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Search actions or shortcuts", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .accessibilityIdentifier("workbench.commandDeck.query")
                .onChange(of: query) { _, _ in selectedIndex = 0 }
                .onKeyPress(.downArrow) { move(by: 1); return .handled }
                .onKeyPress(.upArrow) { move(by: -1); return .handled }
                .onSubmit {
                    if matches.indices.contains(selectedIndex) { select(matches[selectedIndex]) }
                }
            if matches.isEmpty {
                ContentUnavailableView("No matching actions", systemImage: "magnifyingglass")
            } else {
                List {
                    ForEach(Array(matches.enumerated()), id: \.element.id) { index, action in
                        Button {
                            select(action)
                        } label: {
                            HStack {
                                Text(action.title)
                                Spacer()
                                if let shortcut = action.shortcut {
                                    Text(shortcut.hint).font(.callout.monospaced()).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(action.title)
                        .disabled(!action.isEnabled)
                        .listRowBackground(index == selectedIndex ? Color.accentColor.opacity(0.15) : nil)
                    }
                }
                .listStyle(.plain)
            }
            HStack { Spacer(); Button("Close", action: cancel).keyboardShortcut(.cancelAction) }
        }
        .padding(16)
        .frame(width: 460, height: 410)
        .task {
            searchFocused = true
#if FUSION_VISUAL_QA_PROFILE
            if ProcessInfo.processInfo.environment["FUSION_QA_78A_SCREEN"] == "shortcuts" {
                query = WorkspaceShortcut.chooseModel.hint
            }
#endif
        }
    }

    private func move(by direction: Int) {
        guard !matches.isEmpty else { return }
        selectedIndex = min(max(0, selectedIndex + direction), matches.count - 1)
    }
}
