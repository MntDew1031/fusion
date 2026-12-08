import AppKit

/// SwiftUI installs this through NSApplicationDelegateAdaptor. No global
/// delegate assignment or menu-only Quit override replaces its lifecycle.
@MainActor
final class NativeApplicationDelegate: NSObject, NSApplicationDelegate {
    private var systemAppearanceObserver: NSObjectProtocol?
    private var quitReviewAlert: NSAlert?
    private var quitReviewCompletion: ((NativeQuitDecision) -> Void)?
    var updateController = NativeUpdateController.shared
    private var updateQuitInProgress = false
    lazy var quitCoordinator = NativeQuitCoordinator { [weak self] _, completion in
        self?.presentQuitReview(completion: completion)
    }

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
            updateRefusalReason: { [weak library] in library?.updateRestartRefusalReason },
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
            updateRefusalReason: { [weak services] in services?.localWorker?.updateRestartRefusalReason },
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
