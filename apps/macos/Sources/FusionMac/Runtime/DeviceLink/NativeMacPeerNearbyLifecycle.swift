#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import AppKit
import Foundation

/// Watch only the chosen interface. Reading its numeric addresses is local
/// and catches address changes even when the path stays on the same interface.
@MainActor
final class NativeMacPeerNearbyLifecycle {
    private let notificationCenter: NotificationCenter
    private var observers: [NSObjectProtocol] = []
    private var watcher: Task<Void, Never>?
    private var addresses: Set<String>
    private var sleeping = false
    private var stopped = false

    var canConnect: Bool { !sleeping && !stopped && !addresses.isEmpty }

    init(interface: String, onInvalidated: @escaping @MainActor () -> Void) {
        notificationCenter = NSWorkspace.shared.notificationCenter
        addresses = NativeMacPeerSocketBinding.addresses(on: interface)
        observers = [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification].map { name in
            let willSleep = name == NSWorkspace.willSleepNotification
            return notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.stopped else { return }
                    self.sleeping = willSleep
                    self.addresses = willSleep ? [] : NativeMacPeerSocketBinding.addresses(on: interface)
                    onInvalidated()
                }
            }
        }
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
                guard let self, !stopped else { return }
                guard !sleeping else { continue }
                let current = NativeMacPeerSocketBinding.addresses(on: interface)
                guard current != addresses else { continue }
                addresses = current
                onInvalidated()
            }
        }
    }

    func stop() {
        stopped = true
        watcher?.cancel()
        watcher = nil
        for observer in observers { notificationCenter.removeObserver(observer) }
        observers.removeAll()
    }

    deinit {
        watcher?.cancel()
        for observer in observers { notificationCenter.removeObserver(observer) }
    }
}
#endif
