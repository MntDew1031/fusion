import CryptoKit
import Foundation

/// Shares a single relay SSE stream between the Mac computer-role host and the
/// Raven controller-role store on the same hosted session.
///
/// The relay enforces `UNIQUE(issuer, owner_id, session_id)` on active streams
/// and returns `409 device_link_stream_active` for a second concurrent stream.
/// Events are dispatched sequentially to every active subscriber; delivery
/// acknowledgements issued while an event is being dispatched are coalesced and
/// forwarded once after all subscribers have seen that event.
actor NativeDeviceLinkStreamMultiplexer {
    nonisolated let binding: NativeDeviceLinkBinding
    private let upstream: any NativeDeviceLinkRelaying

    private struct ReopenStream: Error {}

    private struct Subscriber {
        let handler: @Sendable (NativeDeviceLinkEvent) async throws -> Void
        var continuation: CheckedContinuation<Void, any Error>?
    }

    private var subscribers: [UUID: Subscriber] = [:]
    private var streamTask: Task<Void, Never>?
    private var streamReady = false
    private var reportedPresence = false
    private var reopenStream = false
    private var dispatchingEvent = false
    private var inFlightDeliveryID: String?
    private var inFlightShouldAck = false

    init(upstream: any NativeDeviceLinkRelaying) {
        self.upstream = upstream
        self.binding = upstream.binding
    }

    nonisolated func makeClient() -> any NativeDeviceLinkRelaying {
        Proxy(multiplexer: self, upstream: upstream)
    }

    func receive(_ handler: @escaping @Sendable (NativeDeviceLinkEvent) async throws -> Void) async throws {
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                subscribers[id] = Subscriber(handler: handler, continuation: continuation)
                if streamReady {
                    // A late subscriber needs the relay's unacknowledged queue
                    // from the beginning. The current cursor may have passed a
                    // delivery before that subscriber could handle it.
                    requestReopen()
                }
                ensureStreamStarted()
            }
        } onCancel: {
            Task { await self.cancelSubscriber(id) }
        }
    }

    func acknowledge(id: String) async throws {
        if id == inFlightDeliveryID {
            inFlightShouldAck = true
            return
        }
        try await upstream.acknowledge(id: id)
    }

    private func ensureStreamStarted(resetPresence: Bool = false) {
        guard streamTask == nil, !subscribers.isEmpty else { return }
        let upstream = self.upstream
        streamReady = false
        streamTask = Task {
            // A late subscriber can reopen the relay without ending the host's subscription.
            if resetPresence { await self.notifySubscribers(.presenceReset) }
            let outcome: Result<Void, any Error>
            do {
                try await upstream.receive { [weak self] event in
                    guard let self else { throw CancellationError() }
                    try await self.dispatch(event)
                }
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            self.finishStream(outcome, cancelled: Task.isCancelled)
        }
    }

    private func dispatch(_ event: NativeDeviceLinkEvent) async throws {
        guard !reopenStream else { throw ReopenStream() }
        dispatchingEvent = true
        if case .ready = event {
            streamReady = true
        }
        if case .presence = event { reportedPresence = true }
        let deliveryID = Self.deliveryID(for: event)
        inFlightDeliveryID = deliveryID
        inFlightShouldAck = false
        defer {
            dispatchingEvent = false
            inFlightDeliveryID = nil
            inFlightShouldAck = false
        }

        await notifySubscribers(event)
        if let deliveryID, inFlightShouldAck {
            inFlightShouldAck = false
            try await upstream.acknowledge(id: deliveryID)
        }
        if reopenStream { throw ReopenStream() }
    }

    private func notifySubscribers(_ event: NativeDeviceLinkEvent) async {
        let ids = Array(subscribers.keys)
        for id in ids {
            guard let handler = subscribers[id]?.handler else { continue }
            do {
                try await handler(event)
            } catch {
                failSubscriber(id, error: error)
            }
        }
    }

    private func requestReopen() {
        reopenStream = true
        // A consumer can commit receipt before it finishes handling the frame.
        // Let that callback and its acknowledgement finish before rewinding.
        if !dispatchingEvent { streamTask?.cancel() }
    }

    private func failSubscriber(_ id: UUID, error: any Error) {
        guard var subscriber = subscribers.removeValue(forKey: id) else { return }
        let continuation = subscriber.continuation
        subscriber.continuation = nil
        continuation?.resume(throwing: error)
        if subscribers.isEmpty {
            // Keep ownership until upstream actually returns. A replacement
            // subscriber must never start a second stream during cancellation.
            requestReopen()
        }
    }

    private func cancelSubscriber(_ id: UUID) {
        failSubscriber(id, error: CancellationError())
    }

    private func finishStream(_ outcome: Result<Void, any Error>, cancelled: Bool) {
        streamTask = nil
        streamReady = false
        let requested = reopenStream
        let resetPresence = reportedPresence
        reopenStream = false
        reportedPresence = false
        switch outcome {
        case .failure(let error) where requested && (cancelled || error is ReopenStream):
            ensureStreamStarted(resetPresence: resetPresence)
            return
        case .success where requested:
            ensureStreamStarted(resetPresence: resetPresence)
            return
        default:
            break
        }
        let remaining = subscribers
        subscribers.removeAll()
        for (_, subscriber) in remaining {
            guard let continuation = subscriber.continuation else { continue }
            switch outcome {
            case .success:
                continuation.resume()
            case .failure(let error):
                continuation.resume(throwing: error)
            }
        }
    }

    private static func deliveryID(for event: NativeDeviceLinkEvent) -> String? {
        switch event {
        case .ready, .presence, .presenceReset: nil
        case .claimed(let id, _), .linked(let id, _), .revoked(let id, _), .frame(let id, _, _): id
        }
    }

    private struct Proxy: NativeDeviceLinkRelaying {
        let multiplexer: NativeDeviceLinkStreamMultiplexer
        let upstream: any NativeDeviceLinkRelaying

        var binding: NativeDeviceLinkBinding { multiplexer.binding }
        var supportsMacPeers: Bool { upstream.supportsMacPeers }

        func receive(_ event: @escaping @Sendable (NativeDeviceLinkEvent) async throws -> Void) async throws {
            try await multiplexer.receive(event)
        }

        func offer() async throws -> NativeDeviceLinkOffer { try await upstream.offer() }
        func offers() async throws -> [NativeDeviceLinkOffer] { try await upstream.offers() }
#if DEBUG && !FUSION_RELEASE_BUILD
        func offerMacPeer() async throws -> NativeDeviceLinkOffer { try await upstream.offerMacPeer() }
        func macPeerOffers() async throws -> [NativeDeviceLinkOffer] { try await upstream.macPeerOffers() }
#endif
        func claim(linkID: String) async throws -> NativeDeviceLinkOffer { try await upstream.claim(linkID: linkID) }
        func links() async throws -> [NativeDeviceLinkRelayLink] { try await upstream.links() }
        func accountLinks() async throws -> [NativeDeviceLinkRelayLink] { try await upstream.accountLinks() }
        func send(linkID: String, frame: String) async throws { try await upstream.send(linkID: linkID, frame: frame) }
        func confirm(linkID: String) async throws -> Bool { try await upstream.confirm(linkID: linkID) }
        func attach(linkID: String, identity: Curve25519.Signing.PrivateKey) async throws {
            try await upstream.attach(linkID: linkID, identity: identity)
        }
        func attach(linkID: String, identity: Curve25519.Signing.PrivateKey, role: String) async throws {
            try await upstream.attach(linkID: linkID, identity: identity, role: role)
        }
        func acknowledge(id: String) async throws { try await multiplexer.acknowledge(id: id) }
        func revoke(linkID: String) async throws { try await upstream.revoke(linkID: linkID) }
    }
}
