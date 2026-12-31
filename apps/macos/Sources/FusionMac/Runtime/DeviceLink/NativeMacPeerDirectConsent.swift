#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import AppKit
import Foundation
import Network
import Observation

/// Owns one local decision for the exact saved peer. The peer link retains
/// pairing, application traffic, and recovery on either route.
@MainActor @Observable final class NativeMacPeerDirectConsent {
    enum State: Equatable {
        case off, ready, asking, request, connecting, declined, connected, fallback, turnedOff
    }

    private enum Role { case asker, approver }

    private struct Attempt {
        let id: UUID
        let role: Role
        var localAddress: NativeMacPeerDirectSignal.Address?
        var peerAddress: NativeMacPeerDirectSignal.Address?

        var context: Data? {
            guard let localAddress, let peerAddress else { return nil }
            let addresses = role == .asker ? [localAddress, peerAddress] : [peerAddress, localAddress]
            let parts = [id.uuidString] + addresses.flatMap(\.contextParts)
            return NativeDeviceLinkCrypto.framed(parts.map(NativeDeviceLinkCrypto.utf8))
        }
    }

    let localName: String
    let peerName: String
    let approvedByPairing: Bool
    private(set) var state: State = .off
    private(set) var lastLocalPort: UInt16?
    var isEnabled: Bool { state != .off && state != .turnedOff }

    private let owner: NativeMacPeerLink
    private let transport: NativeMacPeerDirectTransport
    @ObservationIgnored private var attempt: Attempt?
    @ObservationIgnored private var listener: NativeMacPeerListener?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    typealias NetworkChangeMonitor = @MainActor (@escaping @MainActor () -> Void) -> (() -> Void)

    @ObservationIgnored private var lastAutomaticAttempt: ContinuousClock.Instant?
    @ObservationIgnored private var automaticFailureCount = 0
    @ObservationIgnored private var nearbyLifecycle: NativeMacPeerNearbyLifecycle?
    @ObservationIgnored private let wakeNotificationCenter: NotificationCenter
    @ObservationIgnored private let startNetworkMonitor: NetworkChangeMonitor
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var stopNetworkMonitor: (() -> Void)?

    private var canConnect: Bool { nearbyLifecycle?.canConnect ?? true }

#if DEBUG && !FUSION_RELEASE_BUILD
    convenience init(owner: NativeMacPeerLink, localName: String, peerName: String, approvedByPairing: Bool = false,
                     wakeNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
                     startNetworkMonitor: @escaping NetworkChangeMonitor = NativeMacPeerDirectConsent.defaultNetworkMonitor) {
        self.init(owner: owner, localName: localName, peerName: peerName, approvedByPairing: approvedByPairing,
                  transport: .loopback, wakeNotificationCenter: wakeNotificationCenter,
                  startNetworkMonitor: startNetworkMonitor)
    }
#endif

    init(owner: NativeMacPeerLink, localName: String, peerName: String, approvedByPairing: Bool = false,
         transport: NativeMacPeerDirectTransport,
         wakeNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
         startNetworkMonitor: @escaping NetworkChangeMonitor = NativeMacPeerDirectConsent.defaultNetworkMonitor) {
        self.owner = owner
        self.transport = transport
        self.localName = localName
        self.peerName = peerName
        self.approvedByPairing = approvedByPairing
        self.wakeNotificationCenter = wakeNotificationCenter
        self.startNetworkMonitor = startNetworkMonitor
        owner.onDirectSignal = { [weak self] in self?.receive($0) }
        owner.onDirectEnd = { [weak self] in self?.routeEnded() }
    }

    deinit {
        if let wakeObserver { wakeNotificationCenter.removeObserver(wakeObserver) }
        stopNetworkMonitor?()
    }

    func resetAutomaticBackoff() {
        automaticFailureCount = 0
        lastAutomaticAttempt = nil
    }

    private static func defaultNetworkMonitor(_ onChange: @escaping @MainActor () -> Void) -> (() -> Void) {
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "fusion.mac.peer.direct.path", qos: .utility)
        var lastSignature: String?
        monitor.pathUpdateHandler = { path in
            let names = path.availableInterfaces.map { "\($0.name):\($0.type)" }.sorted().joined(separator: ",")
            let signature = "\(path.status)|\(names)"
            guard let previous = lastSignature else {
                lastSignature = signature
                return
            }
            guard signature != previous else { return }
            lastSignature = signature
            Task { @MainActor in onChange() }
        }
        monitor.start(queue: queue)
        return { monitor.cancel() }
    }

    private func stopBackoffObservers() {
        if let wakeObserver {
            wakeNotificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        stopNetworkMonitor?()
        stopNetworkMonitor = nil
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        if enabled {
            resetAutomaticBackoff()
            state = .ready
            if case .nearby(let interface) = transport.binding {
                nearbyLifecycle = NativeMacPeerNearbyLifecycle(interface: interface.name) { [weak self] in
                    self?.interrupt()
                }
            }
            wakeObserver = wakeNotificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.resetAutomaticBackoff() }
            }
            stopNetworkMonitor = startNetworkMonitor { [weak self] in
                self?.resetAutomaticBackoff()
            }
        } else { turnOff() }
    }

    func connectAutomaticallyIfReady() {
        guard approvedByPairing, canConnect, owner.initiatesAutomaticDirect, state == .ready || state == .fallback else { return }
        let now = ContinuousClock.now
        let backoff = min(8 * (1 << min(automaticFailureCount, 4)), 120)
        guard lastAutomaticAttempt.map({ $0.duration(to: now) >= .seconds(backoff) }) ?? true else { return }
        lastAutomaticAttempt = now
        automaticFailureCount = min(automaticFailureCount + 1, 4)
        ask()
    }

    func ask() {
        guard canConnect, state == .ready || state == .declined || state == .fallback else { return }
        let id = UUID()
        attempt = Attempt(id: id, role: .asker)
        state = .asking
        expire(id, after: approvedByPairing ? .seconds(8) : .seconds(30))
        perform(id) { model in
            let kind: NativeMacPeerDirectSignal.Kind = model.approvedByPairing ? .automaticAsk : .ask
            try await model.sendNegotiation(.init(kind, requestID: id), for: id)
        }
    }

    func allow() {
        guard canConnect, state == .request, let id = attempt?.id else { return }
        state = .connecting
        expire(id, after: .seconds(8))
        perform(id) { model in
            let address = try await model.startListener(for: id)
            model.attempt?.localAddress = address
            try await model.sendNegotiation(.init(.allow, requestID: id, address: address), for: id)
        }
    }

    func decline() {
        guard state == .request else { return }
        finishAndNotify(.declined, with: .decline)
    }

    func cancel() {
        guard state == .asking || state == .connecting else { return }
        finishAndNotify(.ready, with: .stop)
    }

    func turnOff() {
        guard isEnabled else { return }
        nearbyLifecycle?.stop()
        nearbyLifecycle = nil
        stopBackoffObservers()
        finishAndNotify(.turnedOff, with: .stop)
    }

    /// Sleep, an address change, or a lost local link retires this attempt.
    /// Only a saved automatic approval may start another attempt on its own.
    func interrupt() {
        guard isEnabled else { return }
        resetAutomaticBackoff()
        finishAndNotify(.fallback, with: .stop)
    }

    private func receive(_ signal: NativeMacPeerDirectSignal) {
        guard isEnabled else { return }
        if signal.kind == .ask || signal.kind == .automaticAsk {
            guard canConnect else { return }
            // Old pairs keep their explicit controls. A new automatic request
            // must meet the matching-word approval on this Mac as well.
            guard (signal.kind == .automaticAsk) == approvedByPairing else { return }
            receiveAsk(signal.requestID)
            if approvedByPairing, attempt?.id == signal.requestID { allow() }
            return
        }
        guard let attempt, attempt.id == signal.requestID else { return }
        switch signal.kind {
        case .allow:
            guard state == .asking, attempt.role == .asker, let address = signal.address, transport.accepts(address) else { return }
            dial(attempt.id, peerAddress: address)
        case .address:
            guard state == .connecting, attempt.role == .approver, attempt.peerAddress == nil,
                  let listener, let address = signal.address, transport.accepts(address) else { return }
            accept(attempt.id, peerAddress: address, listener: listener)
        case .decline:
            guard state == .asking else { return }
            finish(.declined)
        case .stop:
            finish(.fallback)
        case .ask, .automaticAsk, .fallbackTicket, .deliveryQuery, .deliveryReceipt, .applicationPing, .applicationPong:
            break
        }
    }

    private func receiveAsk(_ id: UUID) {
        switch state {
        case .ready, .declined, .fallback:
            break
        case .asking:
            // When both Macs ask, one request survives and still needs Allow.
            guard let attempt, id.uuidString < attempt.id.uuidString else { return }
            finish(.ready)
        default:
            return
        }
        attempt = Attempt(id: id, role: .approver)
        state = .request
        expire(id, after: .seconds(30))
    }

    private func dial(_ id: UUID, peerAddress: NativeMacPeerDirectSignal.Address) {
        state = .connecting
        attempt?.peerAddress = peerAddress
        expire(id, after: .seconds(8))
        perform(id) { model in
            let address = try await model.startListener(for: id)
            model.attempt?.localAddress = address
            try await model.sendNegotiation(.init(.address, requestID: id, address: address), for: id)
            try Task.checkCancellation()
            let socket = try await model.transport.connect(to: peerAddress)
            try await model.attach(socket, to: id)
        }
    }

    private func accept(_ id: UUID, peerAddress: NativeMacPeerDirectSignal.Address,
                        listener: NativeMacPeerListener) {
        attempt?.peerAddress = peerAddress
        perform(id) { model in
            let socket = try await listener.accept()
            try await model.attach(socket, to: id)
        }
    }

    private func startListener(for id: UUID) async throws -> NativeMacPeerDirectSignal.Address {
        let opened = try await transport.listen()
        guard attempt?.id == id, !Task.isCancelled else {
            opened.listener.close()
            throw CancellationError()
        }
        listener = opened.listener
        lastLocalPort = opened.address.port
        return opened.address
    }

    private func attach(_ socket: NativeMacPeerSocket, to id: UUID) async throws {
        guard let attempt, attempt.id == id, let context = attempt.context, !Task.isCancelled else {
            socket.close()
            throw CancellationError()
        }
        try await owner.approveDirect(socket, consentContext: context)
        guard self.attempt?.id == id, owner.isDirectConnected else {
            throw NativeMacPeerDirectRoute.Failure.unavailable
        }
        listener?.close()
        listener = nil
        self.attempt?.localAddress = nil
        self.attempt?.peerAddress = nil
        timeout?.cancel()
        timeout = nil
        automaticFailureCount = 0
        lastAutomaticAttempt = nil
        state = .connected
    }

    private func sendNegotiation(_ signal: NativeMacPeerDirectSignal, for id: UUID) async throws {
        // Cancel the attempt without closing the bootstrap transport shared
        // by the saved pair. A task that hasn't started must not send.
        let write = Task { [weak self] in
            guard let self, self.attempt?.id == id else { throw CancellationError() }
            try await self.owner.sendDirectSignal(signal)
        }
        try await write.value
        try Task.checkCancellation()
    }

    private func perform(_ id: UUID, action: @escaping @MainActor (NativeMacPeerDirectConsent) async throws -> Void) {
        work?.cancel()
        work = Task { [weak self] in
            guard let self, attempt?.id == id else { return }
            do { try await action(self) }
            catch {
                if attempt?.id == id, !Task.isCancelled {
                    finishAndNotify(.fallback, with: .stop)
                }
            }
        }
    }

    private func expire(_ id: UUID, after duration: Duration) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: duration) }
            catch { return }
            guard let self, attempt?.id == id else { return }
            finishAndNotify(.fallback, with: .stop)
        }
    }

    private func routeEnded() {
        if attempt != nil { finish(.fallback) }
    }

    private func finishAndNotify(_ state: State, with signal: NativeMacPeerDirectSignal.Kind) {
        let id = attempt?.id
        finish(state)
        if let id {
            Task { [owner] in try? await owner.sendDirectSignal(.init(signal, requestID: id)) }
        }
    }

    private func finish(_ state: State) {
        attempt = nil
        self.state = state
        work?.cancel()
        work = nil
        timeout?.cancel()
        timeout = nil
        listener?.close()
        listener = nil
        owner.disconnectDirect()
    }
}
#endif
