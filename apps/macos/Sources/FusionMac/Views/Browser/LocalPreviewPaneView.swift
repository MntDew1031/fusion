import AppKit
import SwiftUI
import WebKit

/// Retained public/local browser for the current workspace.
struct LocalPreviewPaneView: View {
    @Environment(\.workspacePaneRole) private var paneRole: WorkspacePaneRole
    let workspace: WorkspaceStore
    let paneID: UUID

    var body: some View {
        if let session = workspace.browsers.session(for: paneID) {
            LocalPreviewActiveSessionView(workspace: workspace, paneID: paneID, session: session,
                                          onStopAgent: { workspace.browsers.stopAgentAccess() })
                .id(session.browserAuthority.sessionID)
        } else {
            VStack {
                Spacer()
                Text("Browser unavailable")
                    .font(.callout)
                    .foregroundStyle(Spectrum.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(paneRole.background)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Browser pane")
        }
    }
}

struct LocalPreviewActiveSessionView: View {
    @Environment(\.workspacePaneRole) private var paneRole: WorkspacePaneRole
    let workspace: WorkspaceStore
    let paneID: UUID
    @Bindable var session: LocalPreviewSession
    var onStopAgent: () -> Void = {}
    @State private var previewScripts: [NativePreviewScriptCatalog.Script] = []
    @State private var previewReview: PreparedShellSnippet?
    @State private var previewIssue: String?

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                if workspace.canReturnToChat(fromAgentBrowser: paneID) {
                    HStack {
                        Button("Back to Chat", systemImage: "arrow.left") {
                            workspace.returnToChat(fromAgentBrowser: paneID)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("browser.backToChat")
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    Divider()
                }
                toolbar(width: geometry.size.width)
                Divider()
                if session.isFindPresented {
                    findBar(width: geometry.size.width)
                    Divider()
                }
                if session.browserAuthority.run != nil && session.browserAuthority.hasStartedUsingBrowser {
                    BrowserAgentAccessBar(
                        isWorking: !session.browserAuthority.isUserInControl,
                        isUserInControl: session.browserAuthority.isUserInControl,
                        onStop: onStopAgent,
                        onTakeOver: { session.takeOverBrowser() },
                        onHandBack: { session.handBackBrowser() })
                }
                if session.currentURL?.scheme?.lowercased() == "http" {
                    Label("Not encrypted", systemImage: "lock.slash")
                        .font(.caption2)
                        .foregroundStyle(Spectrum.secondary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.horizontal, 10)
                        .help("This page uses HTTP. Information sent to the site is not encrypted.")
                }
                if let issue = session.navigationIssue {
                    issueBanner(issue) { session.navigationIssue = nil }
                    Divider()
                }
                if let notice = session.downloadNotice {
                    issueBanner(notice) { session.downloadNotice = nil }
                    Divider()
                }
                if let notice = session.browserNeedsUserNotice {
                    issueBanner(notice) { session.browserNeedsUserNotice = nil }
                    Divider()
                }
                if let previewIssue {
                    issueBanner(previewIssue) { self.previewIssue = nil }
                    Divider()
                }
                if session.isLoading && session.estimatedProgress < 1.0 {
                    ProgressView(value: session.estimatedProgress, total: 1.0)
                        .progressViewStyle(.linear)
                        .frame(height: 2)
                }
                ZStack {
                    LocalPreviewWebViewHost(webView: session.webView,
                                            admitsFocus: {
                                                workspace.admitsBrowserFocus(paneID: paneID, session: session)
                                            },
                                            onFocus: {
                                                workspace.recordKeyboardFocus(paneID)
                                            })
                        .frame(width: geometry.size.width)
                    if session.currentURL == nil && !session.isLoading {
                        emptyStateView
                    }
                }
                .frame(width: geometry.size.width)
                .frame(maxHeight: .infinity)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .background(paneRole.background)
        .foregroundStyle(Spectrum.text)
        .tint(Spectrum.accent)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Browser pane")
        .task(id: workspace.previewScriptSelection) {
            previewReview = nil
            previewIssue = nil
            refreshPreviewScripts()
        }
    }

    private func findBar(width: CGFloat) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Spectrum.secondary)
                .font(.callout)

            NativeBrowserFindBarField(
                workspace: workspace,
                paneID: paneID,
                session: session,
                text: Binding(
                    get: { session.findQuery },
                    set: { session.updateFindQuery($0) }
                ),
                placeholder: "Find in page",
                focusRequestID: workspace.browserFindFocusRequest?.paneID == paneID ? workspace.browserFindFocusRequest?.requestID : nil,
                isFocusRequestCurrent: { requestID in
                    workspace.browserFindFocusRequest?.paneID == paneID &&
                    workspace.browserFindFocusRequest?.requestID == requestID &&
                    workspace.admitsBrowserInteraction(paneID: paneID, session: session)
                },
                admitsInteraction: {
                    workspace.admitsBrowserInteraction(paneID: paneID, session: session)
                },
                onSubmit: {
                    guard workspace.admitsBrowserInteraction(paneID: paneID, session: session) else { return }
                    session.findNext()
                },
                onPrevious: {
                    guard workspace.admitsBrowserInteraction(paneID: paneID, session: session) else { return }
                    session.findPrevious()
                },
                onEscape: {
                    handleFindEscape()
                },
                onFocus: {
                    workspace.recordKeyboardFocus(paneID)
                },
                onRetired: { requestID in
                    workspace.retireBrowserFindFocusRequest(requestID)
                }
            )
            .frame(minWidth: width < 360 ? 60 : 120)

            if width >= 360, let matchFound = session.findMatchFound {
                Text(matchFound ? "Match found" : "No matches")
                    .font(.caption)
                    .foregroundStyle(matchFound ? Spectrum.secondary : Spectrum.warning)
                    .accessibilityLabel(matchFound ? "Match found" : "No matches")
            }

            Button {
                navigateFind(backwards: true)
            } label: {
                Image(systemName: "chevron.up")
            }
            .buttonStyle(.borderless)
            .disabled(!canNavigateFindMatches)
            .accessibilityLabel("Previous match")
            .help("Previous Match (⇧↩)")

            Button {
                navigateFind(backwards: false)
            } label: {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(.borderless)
            .disabled(!canNavigateFindMatches)
            .accessibilityLabel("Next match")
            .help("Next Match (↩)")

            Button {
                handleFindEscape()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Close find")
            .help("Close Find (⎋)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Spectrum.surface)
    }

    private func handleFindEscape() {
        guard let window = session.webView.window,
              window.isKeyWindow,
              workspace.admitsBrowserInteraction(paneID: paneID, session: session)
        else { return }
        workspace.clearBrowserFindFocusRequest()
        session.hideFind()
        window.makeFirstResponder(session.webView)
    }

    private var canNavigateFindMatches: Bool {
        session.canFindNextOrPrevious &&
        workspace.admitsBrowserInteraction(paneID: paneID, session: session)
    }

    private func navigateFind(backwards: Bool) {
        guard workspace.admitsBrowserInteraction(paneID: paneID, session: session) else { return }
        if backwards { session.findPrevious() }
        else { session.findNext() }
    }

    private func handleAddressEscape() {
        guard let window = session.webView.window,
              window.isKeyWindow,
              workspace.admitsBrowserInteraction(paneID: paneID, session: session)
        else { return }
        workspace.clearBrowserAddressFocusRequest()
        window.makeFirstResponder(session.webView)
    }

    private func navigateFromAddress() {
        guard workspace.admitsBrowserInteraction(paneID: paneID, session: session) else { return }
        session.navigate(to: session.addressInput)
    }

    private func toolbar(width: CGFloat) -> some View {
        let compact = width < 390
        return HStack(spacing: 6) {
            Button {
                session.goBack()
            } label: {
                Image(systemName: "chevron.backward")
            }
            .buttonStyle(.borderless)
            .frame(width: 32, height: 32).background(Spectrum.interactive, in: Circle())
            .disabled(!session.canGoBack)
            .accessibilityLabel("Go back")
            .help("Go Back (⌘[)")

            Button {
                session.goForward()
            } label: {
                Image(systemName: "chevron.forward")
            }
            .buttonStyle(.borderless)
            .frame(width: 32, height: 32).background(Spectrum.interactive, in: Circle())
            .disabled(!session.canGoForward)
            .accessibilityLabel("Go forward")
            .help("Go Forward (⌘])")

            if !compact {
                let isLoading = session.isLoading
                Button {
                    if session.isLoading { session.stopLoading() }
                    else { session.reload() }
                } label: {
                    Image(systemName: isLoading ? "xmark" : "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .frame(width: 32, height: 32).background(Spectrum.interactive, in: Circle())
                .accessibilityLabel(isLoading ? "Stop loading" : "Reload")
                .help(isLoading ? "Stop Loading" : "Reload")
            }

            NativeBrowserAddressBarField(
                workspace: workspace,
                paneID: paneID,
                session: session,
                text: $session.addressInput,
                placeholder: "Search or enter address",
                focusRequestID: workspace.browserAddressFocusRequest?.paneID == paneID ? workspace.browserAddressFocusRequest?.requestID : nil,
                isFocusRequestCurrent: { requestID in
                    workspace.browserAddressFocusRequest?.paneID == paneID &&
                    workspace.browserAddressFocusRequest?.requestID == requestID &&
                    workspace.admitsBrowserInteraction(paneID: paneID, session: session)
                },
                admitsInteraction: {
                    workspace.admitsBrowserInteraction(paneID: paneID, session: session)
                },
                onSubmit: navigateFromAddress,
                onEscape: {
                    handleAddressEscape()
                },
                onFocus: {
                    workspace.recordKeyboardFocus(paneID)
                },
                onRetired: { requestID in
                    workspace.retireBrowserAddressFocusRequest(requestID)
                }
            )
            .frame(minWidth: compact ? 64 : 120, maxWidth: .infinity, minHeight: 32)
            .layoutPriority(1)
            .padding(.horizontal, 10)
            .background(Spectrum.interactive, in: Capsule())

            if !compact {
                Button {
                    workspace.browsers.onCreateNewTab?(paneID)
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .frame(width: 32, height: 32)
                .disabled(workspace.browsers.onCreateNewTab == nil)
                .accessibilityLabel("New browser tab")
                .help("New Browser Tab")
            }

            moreActionsMenu(compact: compact)
        }
        .padding(.horizontal, 8)
        .frame(height: Spectrum.Metric.toolbar)
        .background(Spectrum.surface)
        .popover(item: $previewReview) { review in
            ReviewedShellSnippetView(review: review, confirmIdentifier: "browser.previewScripts.run",
                cancel: { previewReview = nil }, run: {
                    previewReview = nil
                    Task {
                        if !(await workspace.runPreparedShellSnippet(review)) {
                            previewIssue = "The preview command could not be sent. Refresh the scripts and review it again."
                        }
                    }
                })
        }
    }

    private func moreActionsMenu(compact: Bool) -> some View {
        Menu {
            if compact {
                Button(session.isLoading ? "Stop loading" : "Reload") {
                    if session.isLoading { session.stopLoading() }
                    else { session.reload() }
                }
                Button("New browser tab") { workspace.browsers.onCreateNewTab?(paneID) }
                    .disabled(workspace.browsers.onCreateNewTab == nil)
                Divider()
            }
            Menu("Browser history") {
                if session.historyItems.count < 2 {
                    Text("No browser history")
                } else {
                    ForEach(Array(session.historyItems.enumerated()), id: \.offset) { _, item in
                        Button(item.title ?? item.url.absoluteString) { session.goToHistory(item) }
                    }
                }
            }
            if workspace.previewScriptSelection != nil { previewScriptMenu }
            Button("Import Page Snapshot as Copy", systemImage: "doc.on.doc") {
                workspace.recordKeyboardFocus(paneID)
                Task { await workspace.importBrowserSnapshot(from: session, paneID: paneID) }
            }
            .disabled(!workspace.admitsBrowserFocus(paneID: paneID, session: session) ||
                      !session.canImportPageSnapshot || !workspace.canCreateNewFile)
            .accessibilityIdentifier("browser.importPageSnapshot")
            Menu("Downloads") {
                if session.downloadRecords.isEmpty {
                    Text("No downloads this session")
                } else {
                    ForEach(session.downloadRecords) { record in
                        Text("\(record.filename) — \(record.status)")
                        if record.canCancel {
                            Button("Cancel") { session.cancelBrowserDownload(record.id) }
                                .accessibilityLabel("Cancel download \(record.filename)")
                        }
                    }
                }
            }
        } label: {
            if let icon = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "More browser actions") {
                Image(nsImage: icon)
            } else {
                Image(systemName: "ellipsis.circle")
            }
        }
        .menuStyle(.borderlessButton)
        .frame(width: 32)
        .accessibilityLabel("More browser actions")
        .help("Browser history, project preview, page copy, and downloads")
    }

    private var previewScriptMenu: some View {
        Menu("Project preview scripts") {
            ForEach(previewScripts) { script in
                Button(script.command) {
                    workspace.recordKeyboardFocus(paneID)
                    previewReview = workspace.preparePreviewScript(script, paneID: paneID)
                    if previewReview == nil {
                        previewIssue = "The project changed or a terminal is unavailable. Refresh the scripts and try again."
                    }
                }
            }
            if previewScripts.isEmpty { Text("No dev, start, preview, or serve script found.") }
            Button("Refresh Scripts", action: refreshPreviewScripts)
        }
        .accessibilityIdentifier("browser.previewScripts")
    }

    private func refreshPreviewScripts() {
        previewScripts = (try? workspace.discoverPreviewScripts(paneID: paneID)) ?? []
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Image(systemName: "globe")
                .font(.system(size: 32))
                .foregroundStyle(Spectrum.secondary)
            Text("Browse the web or preview your app")
                .font(.headline)
                .foregroundStyle(Spectrum.text)
                .multilineTextAlignment(.center)
            Text("Enter a website address or local development server URL (e.g. localhost:3000) above.")
                .font(.callout)
                .foregroundStyle(Spectrum.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(paneRole.background)
    }

    private func issueBanner(_ issue: String, dismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Spectrum.warning)
            Text(issue)
                .font(.caption)
                .foregroundStyle(Spectrum.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Spectrum.warning.opacity(0.15))
    }
}

/// A native rounded NSTextField for browser location entry that strictly binds
/// focus, selection, and Escape to its exact field and window hierarchy.
struct NativeBrowserAddressBarField: NSViewRepresentable {
    let workspace: WorkspaceStore
    let paneID: UUID
    let session: LocalPreviewSession
    @Binding var text: String
    let placeholder: String
    let focusRequestID: UUID?
    let isFocusRequestCurrent: (UUID) -> Bool
    let admitsInteraction: () -> Bool
    let onSubmit: () -> Void
    let onEscape: () -> Void
    let onFocus: () -> Void
    let onRetired: (UUID) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NativeBrowserAddressTextField {
        let field = NativeBrowserAddressTextField()
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.onAction(_:))
        field.isBordered = false
        field.drawsBackground = false
        field.font = .preferredFont(forTextStyle: .callout)
        field.placeholderString = placeholder
        field.stringValue = text
        field.lineBreakMode = .byTruncatingTail
        field.maximumNumberOfLines = 1
        field.usesSingleLineMode = true
        field.isEditable = true
        field.isSelectable = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.focusRingType = .default
        field.setAccessibilityLabel("Address field")
        return field
    }

    func updateNSView(_ field: NativeBrowserAddressTextField, context: Context) {
        context.coordinator.parent = self
        field.update(
            text: text,
            placeholder: placeholder,
            focusRequestID: focusRequestID,
            isFocusRequestCurrent: isFocusRequestCurrent,
            admitsInteraction: admitsInteraction,
            onEscape: onEscape,
            onFocus: onFocus,
            onRetired: onRetired
        )
    }

    static func dismantleNSView(_ field: NativeBrowserAddressTextField, coordinator: Coordinator) {
        field.dismantle()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: NativeBrowserAddressBarField

        init(_ parent: NativeBrowserAddressBarField) {
            self.parent = parent
        }

        /// Validates exact current field, window, active pane/session, and nonfrozen/nonmodal/nonQuickOpen state.
        private func field(from control: NSControl?) -> NativeBrowserAddressTextField? {
            guard let field = control as? NativeBrowserAddressTextField,
                  let window = field.window,
                  window.isKeyWindow,
                  field.ownsInputFocus
            else { return nil }
            return field
        }

        private func admitsFocusEvent(for control: NSControl?) -> Bool {
            guard field(from: control) != nil else { return false }
            return parent.workspace.admitsBrowserFocus(paneID: parent.paneID, session: parent.session)
        }

        private func admitsEvent(for control: NSControl?) -> Bool {
            guard field(from: control) != nil, parent.admitsInteraction() else { return false }
            return parent.workspace.admitsBrowserInteraction(paneID: parent.paneID, session: parent.session)
        }

        func controlTextDidChange(_ obj: Notification) {
            guard admitsEvent(for: obj.object as? NSControl),
                  let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            guard admitsFocusEvent(for: obj.object as? NSControl) else { return }
            parent.onFocus()
        }

        @objc func onAction(_ sender: Any?) {
            guard admitsEvent(for: sender as? NSControl) else { return }
            parent.onSubmit()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard let field = field(from: control), field.currentEditor() === textView,
                  admitsEvent(for: control) else { return false }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onEscape()
                return true
            }
            return false
        }
    }
}

@MainActor
final class NativeBrowserAddressTextField: NSTextField {
    private var pendingFocusRequestID: UUID?
    private var appliedFocusRequestID: UUID?
    private var scheduledFocusRequestID: UUID?
    private var focusScheduleToken: UUID?
    private var isFocusRequestCurrent: (UUID) -> Bool = { _ in false }
    private var admitsInteraction: () -> Bool = { false }
    private var onEscapeAction: () -> Void = {}
    private var onFocusAction: () -> Void = {}
    private var onRetiredAction: (UUID) -> Void = { _ in }

    func update(
        text: String,
        placeholder: String,
        focusRequestID: UUID?,
        isFocusRequestCurrent: @escaping (UUID) -> Bool,
        admitsInteraction: @escaping () -> Bool,
        onEscape: @escaping () -> Void,
        onFocus: @escaping () -> Void,
        onRetired: @escaping (UUID) -> Void
    ) {
        self.isFocusRequestCurrent = isFocusRequestCurrent
        self.admitsInteraction = admitsInteraction
        self.onEscapeAction = onEscape
        self.onFocusAction = onFocus
        self.onRetiredAction = onRetired

        if placeholderString != placeholder {
            placeholderString = placeholder
        }

        if stringValue != text && currentEditor() == nil {
            stringValue = text
        }

        if pendingFocusRequestID != focusRequestID {
            pendingFocusRequestID = focusRequestID
            scheduledFocusRequestID = nil
            focusScheduleToken = nil
            if focusRequestID == nil {
                appliedFocusRequestID = nil
            }
        }

        applyFocusIfAttached()
    }

    func dismantle() {
        let ownedRequestID = pendingFocusRequestID
        let retireOwnedRequest = onRetiredAction
        pendingFocusRequestID = nil
        appliedFocusRequestID = nil
        scheduledFocusRequestID = nil
        focusScheduleToken = nil
        isFocusRequestCurrent = { _ in false }
        admitsInteraction = { false }
        onEscapeAction = {}
        onFocusAction = {}
        onRetiredAction = { _ in }
        if let ownedRequestID { retireOwnedRequest(ownedRequestID) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyFocusIfAttached()
    }

    override func cancelOperation(_ sender: Any?) {
        guard ownsInputFocus, admitsInteraction() else { return }
        onEscapeAction()
    }

    var ownsInputFocus: Bool {
        guard let window, window.isKeyWindow else { return false }
        if window.firstResponder === self { return true }
        guard let editor = window.firstResponder as? NSTextView else { return false }
        return currentEditor() === editor
    }

    private func applyFocusIfAttached() {
        guard let requestID = pendingFocusRequestID,
              appliedFocusRequestID != requestID,
              scheduledFocusRequestID != requestID,
              let window = self.window,
              !isHiddenOrHasHiddenAncestor else { return }

        let token = UUID()
        focusScheduleToken = token
        scheduledFocusRequestID = requestID

        DispatchQueue.main.async { [weak self, weak window] in
            guard let self,
                  self.focusScheduleToken == token,
                  self.scheduledFocusRequestID == requestID
            else { return }

            // Clear the queued scheduler token immediately so it cannot fire again
            self.focusScheduleToken = nil
            self.scheduledFocusRequestID = nil

            guard let window,
                  self.window === window,
                  window.isKeyWindow,
                  self.pendingFocusRequestID == requestID,
                  !self.isHiddenOrHasHiddenAncestor,
                  self.admitsInteraction(),
                  self.isFocusRequestCurrent(requestID)
            else {
                self.pendingFocusRequestID = nil
                self.onRetiredAction(requestID)
                return
            }

            self.pendingFocusRequestID = nil

            // Select ONLY this exact field in its exact attached key window
            self.selectText(nil)

            if let fieldEditor = window.firstResponder as? NSTextView, self.currentEditor() === fieldEditor {
                fieldEditor.selectAll(nil)
                self.appliedFocusRequestID = requestID
                self.onFocusAction()
            } else if window.firstResponder === self {
                self.appliedFocusRequestID = requestID
                self.onFocusAction()
            }
            // A Command-L request is one-shot even if AppKit refuses first responder.
            self.onRetiredAction(requestID)
        }
    }
}

struct NativeBrowserFindBarField: NSViewRepresentable {
    let workspace: WorkspaceStore
    let paneID: UUID
    let session: LocalPreviewSession
    @Binding var text: String
    let placeholder: String
    let focusRequestID: UUID?
    let isFocusRequestCurrent: (UUID) -> Bool
    let admitsInteraction: () -> Bool
    let onSubmit: () -> Void
    let onPrevious: () -> Void
    let onEscape: () -> Void
    let onFocus: () -> Void
    let onRetired: (UUID) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NativeBrowserFindTextField {
        let field = NativeBrowserFindTextField()
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.onAction(_:))
        field.bezelStyle = .roundedBezel
        field.font = .preferredFont(forTextStyle: .callout)
        field.placeholderString = placeholder
        field.stringValue = text
        field.lineBreakMode = .byTruncatingTail
        field.maximumNumberOfLines = 1
        field.usesSingleLineMode = true
        field.isEditable = true
        field.isSelectable = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.focusRingType = .default
        field.setAccessibilityLabel("Find in page")
        return field
    }

    func updateNSView(_ field: NativeBrowserFindTextField, context: Context) {
        context.coordinator.parent = self
        field.update(
            text: text,
            placeholder: placeholder,
            focusRequestID: focusRequestID,
            isFocusRequestCurrent: isFocusRequestCurrent,
            admitsInteraction: admitsInteraction,
            onEscape: onEscape,
            onFocus: onFocus,
            onRetired: onRetired
        )
    }

    static func dismantleNSView(_ field: NativeBrowserFindTextField, coordinator: Coordinator) {
        field.dismantle()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: NativeBrowserFindBarField

        init(_ parent: NativeBrowserFindBarField) {
            self.parent = parent
        }

        private func field(from control: NSControl?) -> NativeBrowserFindTextField? {
            guard let field = control as? NativeBrowserFindTextField,
                  let window = field.window,
                  window.isKeyWindow,
                  field.ownsInputFocus
            else { return nil }
            return field
        }

        private func admitsFocusEvent(for control: NSControl?) -> Bool {
            guard field(from: control) != nil else { return false }
            return parent.workspace.admitsBrowserFocus(paneID: parent.paneID, session: parent.session)
        }

        private func admitsEvent(for control: NSControl?) -> Bool {
            guard field(from: control) != nil, parent.admitsInteraction() else { return false }
            return parent.workspace.admitsBrowserInteraction(paneID: parent.paneID, session: parent.session)
        }

        func controlTextDidChange(_ obj: Notification) {
            guard admitsEvent(for: obj.object as? NSControl),
                  let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            guard admitsFocusEvent(for: obj.object as? NSControl) else { return }
            parent.onFocus()
        }

        @objc func onAction(_ sender: Any?) {
            guard admitsEvent(for: sender as? NSControl) else { return }
            parent.onSubmit()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard let field = field(from: control), field.currentEditor() === textView,
                  admitsEvent(for: control) else { return false }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onEscape()
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                    parent.onPrevious()
                } else {
                    parent.onSubmit()
                }
                return true
            }
            if commandSelector == #selector(NSResponder.insertLineBreak(_:)) {
                parent.onPrevious()
                return true
            }
            return false
        }
    }
}

@MainActor
final class NativeBrowserFindTextField: NSTextField {
    private var pendingFocusRequestID: UUID?
    private var appliedFocusRequestID: UUID?
    private var scheduledFocusRequestID: UUID?
    private var focusScheduleToken: UUID?
    private var isFocusRequestCurrent: (UUID) -> Bool = { _ in false }
    private var admitsInteraction: () -> Bool = { false }
    private var onEscapeAction: () -> Void = {}
    private var onFocusAction: () -> Void = {}
    private var onRetiredAction: (UUID) -> Void = { _ in }

    func update(
        text: String,
        placeholder: String,
        focusRequestID: UUID?,
        isFocusRequestCurrent: @escaping (UUID) -> Bool,
        admitsInteraction: @escaping () -> Bool,
        onEscape: @escaping () -> Void,
        onFocus: @escaping () -> Void,
        onRetired: @escaping (UUID) -> Void
    ) {
        self.isFocusRequestCurrent = isFocusRequestCurrent
        self.admitsInteraction = admitsInteraction
        self.onEscapeAction = onEscape
        self.onFocusAction = onFocus
        self.onRetiredAction = onRetired

        if placeholderString != placeholder {
            placeholderString = placeholder
        }

        if stringValue != text && currentEditor() == nil {
            stringValue = text
        }

        if pendingFocusRequestID != focusRequestID {
            pendingFocusRequestID = focusRequestID
            scheduledFocusRequestID = nil
            focusScheduleToken = nil
            if focusRequestID == nil {
                appliedFocusRequestID = nil
            }
        }

        applyFocusIfAttached()
    }

    func dismantle() {
        let ownedRequestID = pendingFocusRequestID
        let retireOwnedRequest = onRetiredAction
        pendingFocusRequestID = nil
        appliedFocusRequestID = nil
        scheduledFocusRequestID = nil
        focusScheduleToken = nil
        isFocusRequestCurrent = { _ in false }
        admitsInteraction = { false }
        onEscapeAction = {}
        onFocusAction = {}
        onRetiredAction = { _ in }
        if let ownedRequestID { retireOwnedRequest(ownedRequestID) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyFocusIfAttached()
    }

    override func cancelOperation(_ sender: Any?) {
        guard ownsInputFocus, admitsInteraction() else { return }
        onEscapeAction()
    }

    var ownsInputFocus: Bool {
        guard let window, window.isKeyWindow else { return false }
        if window.firstResponder === self { return true }
        guard let editor = window.firstResponder as? NSTextView else { return false }
        return currentEditor() === editor
    }

    private func applyFocusIfAttached() {
        guard let requestID = pendingFocusRequestID,
              appliedFocusRequestID != requestID,
              scheduledFocusRequestID != requestID,
              let window = self.window,
              !isHiddenOrHasHiddenAncestor else { return }

        let token = UUID()
        focusScheduleToken = token
        scheduledFocusRequestID = requestID

        DispatchQueue.main.async { [weak self, weak window] in
            guard let self,
                  self.focusScheduleToken == token,
                  self.scheduledFocusRequestID == requestID
            else { return }

            // Clear the queued scheduler token immediately so it cannot fire again
            self.focusScheduleToken = nil
            self.scheduledFocusRequestID = nil

            guard let window,
                  self.window === window,
                  window.isKeyWindow,
                  self.pendingFocusRequestID == requestID,
                  !self.isHiddenOrHasHiddenAncestor,
                  self.admitsInteraction(),
                  self.isFocusRequestCurrent(requestID)
            else {
                self.pendingFocusRequestID = nil
                self.onRetiredAction(requestID)
                return
            }

            self.pendingFocusRequestID = nil

            // Select ONLY this exact field in its exact attached key window
            self.selectText(nil)

            if let fieldEditor = window.firstResponder as? NSTextView, self.currentEditor() === fieldEditor {
                fieldEditor.selectAll(nil)
                self.appliedFocusRequestID = requestID
                self.onFocusAction()
            } else if window.firstResponder === self {
                self.appliedFocusRequestID = requestID
                self.onFocusAction()
            }
            self.onRetiredAction(requestID)
        }
    }
}

/// Hosts the retained AppKit WKWebView inside SwiftUI without re-creation,
/// observing window responder changes deliberately without hitTest side effects.
struct LocalPreviewWebViewHost: NSViewRepresentable {
    let webView: WKWebView
    var admitsFocus: () -> Bool = { false }
    var onFocus: () -> Void = {}

    func makeNSView(context: Context) -> LocalPreviewWebContainerView {
        let container = LocalPreviewWebContainerView(webView: webView)
        container.admitsFocus = admitsFocus
        container.onFocus = onFocus
        return container
    }

    func updateNSView(_ container: LocalPreviewWebContainerView, context: Context) {
        container.admitsFocus = admitsFocus
        container.onFocus = onFocus
    }

    static func dismantleNSView(_ container: LocalPreviewWebContainerView, coordinator: ()) {
        container.dismantle()
    }
}

@MainActor
final class LocalPreviewWebContainerView: NSView {
    private weak var webView: WKWebView?
    private weak var observedWindow: NSWindow?
    private weak var lastObservedResponder: NSResponder?
    var admitsFocus: () -> Bool = { false }
    var onFocus: () -> Void = {}

    init(webView: WKWebView) {
        self.webView = webView
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        webView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func dismantle() {
        NotificationCenter.default.removeObserver(self)
        observedWindow = nil
        lastObservedResponder = nil
        admitsFocus = { false }
        onFocus = {}
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeAttachedWindow()
    }

    private func observeAttachedWindow() {
        guard observedWindow !== window else { return }
        if let observedWindow {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didUpdateNotification, object: observedWindow)
        }
        observedWindow = window
        lastObservedResponder = nil
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowDidUpdate(_:)),
                                                   name: NSWindow.didUpdateNotification, object: window)
        }
    }

    @objc private func windowDidUpdate(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window,
              observedWindow === window, let webView, webView.window === window else { return }
        let responder = window.firstResponder
        guard responder !== lastObservedResponder else { return }
        lastObservedResponder = responder
        guard let responderView = responder as? NSView,
              (responderView === webView || responderView.isDescendant(of: webView)),
              !isHiddenOrHasHiddenAncestor,
              window.isKeyWindow,
              admitsFocus() else { return }
        onFocus()
    }
}
