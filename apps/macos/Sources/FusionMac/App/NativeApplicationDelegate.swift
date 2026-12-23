import AppKit
import SwiftUI

/// SwiftUI installs this through NSApplicationDelegateAdaptor. No global
/// delegate assignment or menu-only Quit override replaces its lifecycle.
@MainActor
final class NativeApplicationDelegate: NSObject, NSApplicationDelegate {
#if !FUSION_QA_PROFILE
    func applicationWillFinishLaunching(_ notification: Notification) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        NativeSystemNotificationDelegate.installIfNeeded()
    }
#endif
    private var systemAppearanceObserver: NSObjectProtocol?
    private var quitReviewAlert: NSAlert?
    private var quitReviewCompletion: ((NativeQuitDecision) -> Void)?
    private var updateReviewAlert: NSAlert?
    private var updateReviewAttemptID: UUID?
    private var updateReviewCompletion: ((NativeUpdateRestartDecision) -> Void)?
    private var updateReviewHost: NSHostingView<NativeUpdateRestartList>?
    var updateController = NativeUpdateController.shared
    private var updateQuitInProgress = false
    lazy var quitCoordinator = NativeQuitCoordinator(present: { [weak self] _, completion in
        self?.presentQuitReview(completion: completion)
    }, presentUpdate: { [weak self] id, items, completion in
        self?.presentUpdateReview(id: id, items: items, completion: completion)
    }, dismissUpdate: { [weak self] id in
        self?.dismissUpdateReview(id: id)
    })

    static func quitReviewParent(for keyWindow: NSWindow?, mainWindow: NSWindow?) -> NSWindow? {
        let window = keyWindow?.sheetParent ?? keyWindow ?? mainWindow
        return (window as? NativeWorkbenchPaneWindow)?.owningWorkspaceWindow ?? window
    }

    private func presentQuitReview(completion: @escaping (NativeQuitDecision) -> Void) {
        let alert = Self.makeQuitConfirmationAlert()
        quitReviewAlert = alert
        let parent = Self.quitReviewParent(for: NSApp.keyWindow, mainWindow: NSApp.mainWindow)
            ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain && $0 !== alert.window })
        if let parent, parent.attachedSheet == nil {
            // A nested runModal loop repeatedly lays out selectable SwiftUI transcripts.
            alert.beginSheetModal(for: parent) { [weak self] response in
                self?.quitReviewAlert = nil
                // A completion may arrive while AppKit is still restoring the parent responder.
                DispatchQueue.main.async { completion(Self.quitDecision(response)) }
            }
        } else {
            // Unsaved service work can outlive its last workspace window.
            quitReviewCompletion = completion
            for (index, button) in alert.buttons.enumerated() {
                button.tag = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index
                button.target = self
                button.action = #selector(resolveWindowedQuitReview(_:))
            }
            alert.layout()
            alert.window.center()
            alert.window.makeKeyAndOrderFront(nil)
        }
    }

    private func presentUpdateReview(id: UUID, items: [NativeUpdateRestartItem],
                                     completion: @escaping (NativeUpdateRestartDecision) -> Void) {
        updateReviewCompletion = completion
        let inlineError = quitCoordinator.updateReviewError
        let height = CGFloat(min(300, max(96, items.count * 76 + (inlineError == nil ? 0 : 48))))
        let list = NativeUpdateRestartList(items: items, error: inlineError) { [weak self] itemID in
            self?.updateReviewAlert?.buttons.forEach { $0.isEnabled = false }
            self?.updateReviewCompletion?(.perform(itemID))
        }
        if updateReviewAttemptID == id, let alert = updateReviewAlert, let host = updateReviewHost {
            host.rootView = list
            host.frame.size.height = height
            alert.buttons.forEach { $0.isEnabled = true }
            alert.layout()
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Restart Fusion to update?"
        alert.informativeText = "Restart Anyway loses unsaved file changes and stops running terminals. Save or stop individual items first, or choose Save All and Restart."
        let host = NSHostingView(rootView: list)
        host.frame = NSRect(x: 0, y: 0, width: 440, height: height)
        alert.accessoryView = host
        alert.addButton(withTitle: "Save All and Restart")
        alert.addButton(withTitle: "Restart Anyway")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = ""
        alert.buttons[2].keyEquivalent = "\r"
        alert.buttons[2].keyEquivalentModifierMask = []
        alert.window.defaultButtonCell = alert.buttons[2].cell as? NSButtonCell
        updateReviewAlert = alert
        updateReviewHost = host
        updateReviewAttemptID = id
        let parent = Self.quitReviewParent(for: NSApp.keyWindow, mainWindow: NSApp.mainWindow)
            ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain && $0 !== alert.window })
        if let parent, parent.attachedSheet == nil {
            alert.beginSheetModal(for: parent) { [weak self] response in
                self?.clearUpdateReview(id: id)
                DispatchQueue.main.async { completion(Self.updateDecision(response)) }
            }
        } else {
            for (index, button) in alert.buttons.enumerated() {
                button.tag = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index
                button.target = self
                button.action = #selector(resolveWindowedUpdateReview(_:))
            }
            alert.layout()
            alert.window.center()
            alert.window.makeKeyAndOrderFront(nil)
        }
    }

    private func clearUpdateReview(id: UUID) {
        guard updateReviewAttemptID == id else { return }
        updateReviewAlert = nil
        updateReviewHost = nil
        updateReviewCompletion = nil
        updateReviewAttemptID = nil
    }

    private func dismissUpdateReview(id: UUID) {
        guard updateReviewAttemptID == id, let alert = updateReviewAlert else { return }
        clearUpdateReview(id: id)
        if let parent = alert.window.sheetParent { parent.endSheet(alert.window, returnCode: .alertThirdButtonReturn) }
        else { alert.window.orderOut(nil) }
    }

    @objc private func resolveWindowedUpdateReview(_ sender: NSButton) {
        guard let id = updateReviewAttemptID, let alert = updateReviewAlert,
              alert.buttons.contains(where: { $0 === sender }),
              let completion = updateReviewCompletion else { return }
        clearUpdateReview(id: id)
        alert.window.orderOut(nil)
        completion(Self.updateDecision(.init(rawValue: sender.tag)))
    }

    private static func updateDecision(_ response: NSApplication.ModalResponse) -> NativeUpdateRestartDecision {
        switch response {
        case .alertFirstButtonReturn: .saveAllAndRestart
        case .alertSecondButtonReturn: .restartAnyway
        default: .cancel
        }
    }

    @objc private func resolveWindowedQuitReview(_ sender: NSButton) {
        guard let alert = quitReviewAlert, alert.buttons.contains(where: { $0 === sender }),
              let completion = quitReviewCompletion else { return }
        quitReviewCompletion = nil
        alert.window.orderOut(nil)
        quitReviewAlert = nil
        completion(Self.quitDecision(.init(rawValue: sender.tag)))
    }

    private static func quitDecision(_ response: NSApplication.ModalResponse) -> NativeQuitDecision {
        switch response {
        case .alertSecondButtonReturn: .dontSave
        case .alertThirdButtonReturn: .save
        case .init(rawValue: NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1): .keep
        default: .cancel
        }
    }

    static func makeQuitConfirmationAlert() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Save changes before quitting Fusion?"
        alert.informativeText = "This stops open terminal sessions and their attached jobs and closes all Fusion windows. Keep offers unsaved editor drafts the next time you open Fusion. Save writes edited files first. Discard drops unsaved editor changes. Composer drafts are kept with any of these options. Press Return to cancel, Command-S to save, or Command-Option-Q to quit without saving editor changes."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Keep")
        // Cancel remains the default; discarding editor changes is deliberate.
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[0].keyEquivalentModifierMask = []
        alert.window.defaultButtonCell = alert.buttons[0].cell as? NSButtonCell
        alert.buttons[1].keyEquivalent = "q"
        alert.buttons[1].keyEquivalentModifierMask = [.command, .option]
        alert.buttons[1].setAccessibilityHelp("Press Command-Option-Q to quit without saving editor changes.")
        alert.buttons[2].keyEquivalent = "s"
        alert.buttons[2].keyEquivalentModifierMask = [.command]
        alert.buttons[2].setAccessibilityHelp("Press Command-S to save edited files before quitting.")
        return alert
    }
    private let chatQuitParticipantID = UUID()
    private weak var chatLibrary: NativeChatLibraryService?
    private var chatQuitRegistrationID: UUID?
    private let deviceQuitParticipantID = UUID()
    private weak var deviceServices: NativeDeviceServices?
    private var deviceQuitRegistrationID: UUID?
    private let subscriptionQuitParticipantID = UUID()
    private weak var subscriptions: NativeCodexSubscriptionStore?
    private var subscriptionQuitRegistrationID: UUID?
    private let claudeQuitParticipantID = UUID()
    private weak var claudeSubscription: NativeClaudeSubscriptionStore?
    private var claudeQuitRegistrationID: UUID?

    private let chatGPTQuitParticipantID = UUID()
    private weak var chatGPTConnections: NativeChatGPTConnectionStore?
    private var chatGPTQuitRegistrationID: UUID?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NativeSwiftFormatAvailability.shared.startIfNeeded()
        Task.detached(priority: .utility) { NativeRavenAttachmentFolder.removeLeftovers() }
        NativeAppIcon.applyCurrent()
        systemAppearanceObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil, queue: .main
        ) { _ in
            Task { @MainActor in NativeAppIcon.applyCurrent() }
        }
    }

    func bindChatGPTConnections(_ store: NativeChatGPTConnectionStore) {
        guard chatGPTConnections !== store else { return }
        if let chatGPTQuitRegistrationID {
            quitCoordinator.unregister(id: chatGPTQuitParticipantID, registrationID: chatGPTQuitRegistrationID)
        }
        chatGPTConnections = store
        chatGPTQuitRegistrationID = quitCoordinator.register(id: chatGPTQuitParticipantID, owner: store,
            refusalReason: { [weak store] in store?.nativeQuitRefusalReason },
            prepare: { [weak store] in store?.prepareForNativeQuit() })
    }

    func bindClaudeSubscription(_ store: NativeClaudeSubscriptionStore) {
        guard claudeSubscription !== store else { return }
        if let claudeQuitRegistrationID {
            quitCoordinator.unregister(id: claudeQuitParticipantID,
                                       registrationID: claudeQuitRegistrationID)
        }
        claudeSubscription = store
        claudeQuitRegistrationID = quitCoordinator.register(
            id: claudeQuitParticipantID,
            owner: store,
            refusalReason: { [weak store] in store?.nativeQuitRefusalReason },
            prepare: { [weak store] in store?.prepareForNativeQuit() }
        )
    }

    func bindSubscriptions(_ store: NativeCodexSubscriptionStore) {
        guard subscriptions !== store else { return }
        if let subscriptionQuitRegistrationID {
            quitCoordinator.unregister(id: subscriptionQuitParticipantID,
                                       registrationID: subscriptionQuitRegistrationID)
        }
        subscriptions = store
        subscriptionQuitRegistrationID = quitCoordinator.register(
            id: subscriptionQuitParticipantID,
            owner: store,
            refusalReason: { [weak store] in store?.nativeQuitRefusalReason },
            prepare: { [weak store] in store?.prepareForNativeQuit() }
        )
    }

    func bindChatLibrary(_ library: NativeChatLibraryService) {
        guard chatLibrary !== library else { return }
        if let chatQuitRegistrationID {
            quitCoordinator.unregister(id: chatQuitParticipantID, registrationID: chatQuitRegistrationID)
        }
        chatLibrary = library
        chatQuitRegistrationID = quitCoordinator.register(
            id: chatQuitParticipantID,
            owner: library,
            refusalReason: { [weak library] in library?.nativeQuitRefusalReason },
            prepare: { [weak library] in library?.prepareForNativeQuit() }
        )
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        requestNativeTermination(hasBlockingDialog: {
            sender.modalWindow != nil || sender.windows.contains { $0.attachedSheet != nil }
        }, reply: { [weak sender] accepted in
            sender?.reply(toApplicationShouldTerminate: accepted)
        })
    }

    func requestNativeTermination(hasBlockingDialog: () -> Bool,
                                  reply: @escaping @MainActor (Bool) -> Void) -> NSApplication.TerminateReply {
        let forUpdate = updateController.isRestartPending
        if forUpdate && !updateQuitInProgress {
            if quitCoordinator.isQuitting {
                updateController.terminationWasRejected(reason: "Finish the current Quit request before restarting to update.")
                return .terminateCancel
            }
            if hasBlockingDialog() {
                updateController.terminationWasRejected(reason: "Close the open dialog before restarting to update.")
                return .terminateCancel
            }
        }
        let decision = quitCoordinator.requestTermination(forUpdate: forUpdate, prepareToAccept: { [weak self] in
            self?.updateController.prepareAcceptedRestart() ?? false
        }) { [weak self] accepted in
            if !accepted, let self {
                updateQuitInProgress = false
                updateController.terminationWasRejected(reason: quitCoordinator.errorMessage)
            }
            reply(accepted)
        }
        if decision == .terminateCancel {
            updateController.terminationWasRejected(reason: quitCoordinator.errorMessage)
        } else if forUpdate && decision == .terminateLater {
            updateQuitInProgress = true
        }
        return decision
    }

    func bindDeviceServices(_ services: NativeDeviceServices) {
        guard deviceServices !== services else { return }
        if let deviceQuitRegistrationID {
            quitCoordinator.unregister(id: deviceQuitParticipantID, registrationID: deviceQuitRegistrationID)
        }
        deviceServices = services
        deviceQuitRegistrationID = quitCoordinator.register(id: deviceQuitParticipantID, owner: services,
            refusalReason: { [weak services] in services?.nativeQuitRefusalReason },
            prepare: { [weak services] in services?.prepareForNativeQuit() })
    }
    func applicationWillTerminate(_ notification: Notification) {
        if let systemAppearanceObserver {
            DistributedNotificationCenter.default().removeObserver(systemAppearanceObserver)
        }
        quitCoordinator.applicationWillTerminate()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@MainActor
private struct NativeUpdateRestartList: View {
    let items: [NativeUpdateRestartItem]
    let error: String?
    let perform: (UUID) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
                if items.isEmpty {
                    Text("All listed items are saved or stopped.")
                        .foregroundStyle(.secondary)
                }
                ForEach(items) { item in
                    NativeUpdateRestartRow(item: item, perform: perform)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
        .frame(width: 440)
    }
}

@MainActor
private struct NativeUpdateRestartRow: View {
    let item: NativeUpdateRestartItem
    let perform: (UUID) -> Void
    @State private var resolvedDetail: String?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name).font(.body.weight(.medium)).lineLimit(1)
                Text(resolvedDetail ?? item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 8)
            Button(item.kind == .file ? "Save" : "Stop") { perform(item.id) }
        }
        .padding(.vertical, 5)
        .task(id: item.id) {
            if let detail = await item.readDetail?(), !detail.isEmpty { resolvedDetail = detail }
        }
    }
}
