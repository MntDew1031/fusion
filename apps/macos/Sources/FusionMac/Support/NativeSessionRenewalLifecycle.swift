import AppKit
import Network

/// Native lifecycle signals only request a check; the store owns deadlines and serialization.
@MainActor
final class NativeSessionRenewalLifecycle {
    private weak var connection: NativeConnectionStore?
    private let applicationNotifications: NotificationCenter
    private let workspaceNotifications: NotificationCenter
    private var activationObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private let monitor: NWPathMonitor?

    init(connection: NativeConnectionStore,
         applicationNotifications: NotificationCenter = .default,
         workspaceNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
         monitorNetwork: Bool = true) {
        self.connection = connection
        self.applicationNotifications = applicationNotifications
        self.workspaceNotifications = workspaceNotifications
        monitor = monitorNetwork ? NWPathMonitor() : nil
        activationObserver = applicationNotifications.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak connection] _ in
            Task { @MainActor in connection?.refreshIfNeeded() }
        }
        wakeObserver = workspaceNotifications.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak connection] _ in
            Task { @MainActor in connection?.refreshIfNeeded() }
        }
        monitor?.pathUpdateHandler = { [weak self] path in
            let isSatisfied = path.status == .satisfied
            Task { @MainActor [weak self] in self?.networkPathChanged(isSatisfied: isSatisfied) }
        }
        monitor?.start(queue: DispatchQueue(label: "com.obsidian-raven.fusion.session-network"))
    }

    func networkPathChanged(isSatisfied: Bool) {
        if isSatisfied { connection?.refreshIfNeeded() }
    }

    deinit {
        if let activationObserver { applicationNotifications.removeObserver(activationObserver) }
        if let wakeObserver { workspaceNotifications.removeObserver(wakeObserver) }
        monitor?.cancel()
    }
}
