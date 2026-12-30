import SwiftUI

/// Edits the route selected when Models settings opened. A changed chat or
/// model revision cannot redirect a draft into another chat or the default.
@MainActor
struct NativeChatModelLimitsSettingsSection: View {
    let selection: NativeChatModelSelectionStore?
    let scope: NativeSettingsModelLimitsScope
    var router: NativeSettingsWorkspaceRouter? = nil

    @State private var boundScope: NativeSettingsModelLimitsScope = .unavailable
    @State private var boundRevision: UUID?
    @State private var context = ""
    @State private var output = ""
    @State private var notice: String?

    private var choice: NativeChatModelChoice? {
        scope == .unavailable ? nil : selection?.choice(for: scope.key)
    }
    private var revision: UUID? {
        scope == .unavailable ? nil : selection?.choices(for: scope.key)?.revision
    }
    private var canApply: Bool {
        selection?.isLoaded == true && scope != .unavailable &&
            (router?.modelLimitsScope ?? scope) == scope && choice?.provider.isSubscription == false &&
            boundScope == scope && boundRevision != nil && boundRevision == revision
    }

    var body: some View {
        Section {
            switch scope {
            case .defaultForNewChats:
                Text("Default for new chats. Existing chats keep their own limits.")
            case .chat(let key):
                Text(key.isVolatile ? "This Side Chat for this session." : "This open chat only. Other chats keep their own limits.")
            case .unavailable:
                Text("This chat is no longer open. Open its model menu again to edit its limits.")
                    .foregroundStyle(Spectrum.warning)
            }
            if scope != .unavailable, let choice, !choice.provider.isSubscription {
                HStack {
                    TextField("Automatic context", text: $context)
                        .accessibilityLabel("Context limit for this \(scope == .defaultForNewChats ? "new-chat default" : "chat")")
                    Button("Apply context limit") { applyContext() }.disabled(!canApply)
                }
                Text("Blank uses automatic planning. This is not the output limit.")
                    .font(.caption).foregroundStyle(Spectrum.secondary)
                HStack {
                    TextField("32,768 default", text: $output)
                        .accessibilityLabel("Reply context reserve for this \(scope == .defaultForNewChats ? "new-chat default" : "chat")")
                    Button("Apply reply reserve") { applyOutput() }.disabled(!canApply)
                }
                Text("Blank uses 32,768. Enter 64–65,536 tokens. The server chooses how much to generate.")
                    .font(.caption).foregroundStyle(Spectrum.secondary)
                if !canApply {
                    Button("Reload current values", action: reload)
                }
            } else if scope != .unavailable, choice?.provider.isSubscription == true {
                Text("Context and reply limits are managed by this subscription.")
                    .font(.caption).foregroundStyle(Spectrum.secondary)
            } else if scope != .unavailable {
                Text("Choose a model before editing its limits.")
                    .font(.caption).foregroundStyle(Spectrum.secondary)
            }
            if let notice { Text(notice).font(.caption).foregroundStyle(Spectrum.secondary) }
        } header: {
            Text("Chat context & reply reserve").settingsAnchor(.chatLimits)
        }
        .onAppear(perform: reload)
        .onChange(of: scope) { _, _ in reload() }
        .onChange(of: revision) { _, next in
            if boundRevision != next { notice = "The model choice changed. Reload current values before applying." }
        }
    }

    private func reload() {
        boundScope = scope
        boundRevision = revision
        context = choice?.manualContextLimit.map(String.init) ?? ""
        output = choice?.maximumTurnOutputTokens.map(String.init) ?? ""
        notice = nil
    }

    private func applyContext() {
        guard canApply else { notice = "The model choice changed. Reload current values before applying."; return }
        do {
            try selection?.setContextLimit(context, for: scope.key)
            reload()
            notice = "Context limit saved for \(scope == .defaultForNewChats ? "new chats" : "this chat")."
        } catch { notice = error.localizedDescription }
    }

    private func applyOutput() {
        guard canApply else { notice = "The model choice changed. Reload current values before applying."; return }
        do {
            try selection?.setOutputAllowance(output, for: scope.key)
            reload()
            notice = "Reply reserve saved for \(scope == .defaultForNewChats ? "new chats" : "this chat")."
        } catch { notice = error.localizedDescription }
    }
}
