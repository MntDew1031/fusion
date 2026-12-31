#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import Foundation
import FusionCore

struct NativeMacRemoteActions: OptionSet, Sendable {
    let rawValue: UInt8

    static let send = Self(rawValue: 1 << 0)
    static let stop = Self(rawValue: 1 << 1)
    static let approve = Self(rawValue: 1 << 2)
    static let newChat = Self(rawValue: 1 << 3)
    static let all: Self = [.send, .stop, .approve, .newChat]
}

/// One paired Mac's application traffic. Host and controller share the
/// transport's single protected writer, while the native host owns admission.
@MainActor final class NativeMacApplicationSession {
    let host: NativeDeviceLinkHost
    let client: NativeMacLinkedChatClient
    private let peer: NativeMacPeerLink
    private let scope: NativeDeviceLinkHost.MacApplicationScope
    private struct Incoming {
        let body: NativeDeviceLinkBody
        var digest: Data?
    }

    private let owner: LocalProfileID
    private var incoming: [Incoming]
    private var inboundTask: Task<Void, Never>?
    private var discoveryTask: Task<Void, Never>?
    private var discoveryID = UUID()
    private var discoveryRequested = false
    private var checkingSince: Date?
    private var lastReachable: Date?
    private var everConnected = false
    private var isOnline = false
    private var didClose = false
    private let writer: NativeMacApplicationWriter
    private let accountIsCurrent: @MainActor () -> Bool
    private let scopeIsCurrent: @MainActor () -> Bool
    private let report: @MainActor (Error) -> Void

    init?(peer: NativeMacPeerLink, host: NativeDeviceLinkHost, owner: LocalProfileID, peerName: String,
          projects: @escaping @MainActor () -> [NativeDeviceLinkHost.ProjectChoice],
          loadProjects: (@MainActor () async throws -> [NativeDeviceLinkHost.ProjectChoice])? = nil,
          models: @escaping @MainActor () -> NativeDeviceLinkHost.ModelCatalog,
          library: NativeDeviceLinkHost.Library, start: @escaping NativeDeviceLinkHost.StartRun,
          accountIsCurrent: @escaping @MainActor () -> Bool = { true },
          restoreSavedShares: Bool = false, sharedProjectIDs: Set<String>? = nil,
          actions: NativeMacRemoteActions = .all,
          writer suppliedWriter: NativeMacApplicationWriter? = nil,
          report: @escaping @MainActor (Error) -> Void) throws {
        guard accountIsCurrent(), let scope = peer.applicationScope else { return nil }
        let inbox = try peer.controllerInbox(owner: owner)
        incoming = try inbox.events.map { Incoming(body: try $0.decode(), digest: $0.digest) }
        self.owner = owner
        self.peer = peer
        self.host = host
        self.scope = scope
        self.accountIsCurrent = accountIsCurrent
        self.report = report
        let scopeIsCurrent: @MainActor () -> Bool = { [weak peer] in
            accountIsCurrent() && peer?.applicationScope == scope
        }
        self.scopeIsCurrent = scopeIsCurrent
        let writer = suppliedWriter ?? NativeMacApplicationWriter(peer: peer, isCurrent: scopeIsCurrent)
        self.writer = writer
        client = NativeMacLinkedChatClient(now: { Int64(Date().timeIntervalSince1970 * 1_000) },
            isAuthorized: scopeIsCurrent, actions: actions, checkpoint: inbox.checkpoint,
            save: { [weak peer] state in
                guard scopeIsCurrent(), let peer else { throw NativeMacPeerLink.Failure.notPaired }
                try peer.saveControllerCheckpoint(state, owner: owner)
            },
            startIsStaged: { [weak peer] body in
                guard scopeIsCurrent(), let peer, peer.canCarryApplication else { return false }
                return peer.hasUnsubmittedControllerWrite(body)
            },
            stopIsStaged: { [weak peer] runID in
                guard scopeIsCurrent(), let peer, peer.canCarryApplication else { return false }
                return peer.hasStagedControllerStop(runID: runID)
            },
            sendStaged: { body in try await writer.submit(body, hostDelivery: nil, stagedOnly: true) },
            send: { body in try await writer.submit(body, hostDelivery: nil) })
        let shared = sharedProjectIDs ?? Set(projects().filter(\.isAllowed).map(\.id))
        try host.bindMacApplication(scope: scope, owner: owner, peerName: peerName,
            sharedProjects: restoreSavedShares ? nil : shared, actions: actions,
            isCurrent: scopeIsCurrent,
            write: { body, delivery, isAuthorized in
                try await writer.submit(body, hostDelivery: delivery, ephemeralPage: delivery == nil, isAuthorized: isAuthorized)
            },
            projects: loadProjects ?? { projects() }, models: models, library: library, start: start)
        peer.setApplicationHandlers(host: { [weak host] body, digest in
            guard scopeIsCurrent(), let host else { throw NativeMacPeerLink.Failure.notPaired }
            try host.receiveMacApplication(body, digest: digest)
        }, controller: { [weak self] body in
            guard scopeIsCurrent(), let self, !self.didClose else { throw NativeMacPeerLink.Failure.notPaired }
            guard self.incoming.count < 64 else { throw NativeMacPeerLink.Failure.busy }
            self.incoming.append(.init(body: body))
            self.drainIncoming()
        }, runController: { [weak self, weak peer] body, digest in
            guard scopeIsCurrent(), let self, !self.didClose, let peer else { throw NativeMacPeerLink.Failure.notPaired }
            if try peer.retainControllerEvent(body, digest: digest, owner: owner) {
                self.incoming.append(.init(body: body, digest: digest))
                self.drainIncoming()
            }
        })
    }

    var canResolveInterruptedDelivery: Bool { scopeIsCurrent() && peer.canDiscardInterruptedDelivery }

    func resolveInterruptedDelivery() throws {
        guard canResolveInterruptedDelivery else { throw NativeMacPeerLink.Failure.notPaired }
        try peer.discardInterruptedDelivery()
        discoveryID = UUID()
        discoveryTask?.cancel()
        discoveryTask = nil
        client.disconnected()
        client.restore(try peer.controllerInbox(owner: owner).checkpoint)
        discover()
    }

    func discover() {
        discoveryRequested = true
        refresh()
    }

    func refresh() {
        guard !didClose else { return }
        guard accountIsCurrent() else { close(); return }
        if !peer.hasSavedApplicationPair { close(revoked: true); return }
        client.expireHistoryRead()
        peer.pollApplicationPresence()
        if let presence = peer.lastApplicationPresence { lastReachable = presence }
        if client.connection == .online { everConnected = true }
        if client.connection == .checking,
           let checkingSince, Date().timeIntervalSince(checkingSince) >= 30 {
            client.disconnected()
        }
        let carrierAvailable = peer.applicationScope == scope && peer.canCarryApplication
        let presenceTimeout: TimeInterval = peer.isDirectConnected ? 30 : 90
        let peerRecentlyPresent = lastReachable.map { Date().timeIntervalSince($0) < presenceTimeout } ?? false
        let available = carrierAvailable && (!everConnected || peerRecentlyPresent)
        if available != isOnline {
            isOnline = available
            if !available {
                discoveryID = UUID()
                discoveryTask?.cancel()
                discoveryTask = nil
                host.setMacApplicationOnline(false)
                client.disconnected()
            }
        }
        drainIncoming()
        guard available, discoveryRequested, discoveryTask == nil, client.connection == .offline,
              !peer.hasStagedMessage else { return }
        let id = UUID()
        discoveryID = id
        checkingSince = Date()
        discoveryTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.discoveryID == id { self.discoveryTask = nil } }
            do { try await self.client.reconnected() }
            catch {
                guard self.discoveryID == id else { return }
                self.client.disconnected()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func drainIncoming() {
        guard inboundTask == nil, !incoming.isEmpty, client.connection != .offline, !didClose else { return }
        inboundTask = Task { [weak self] in
            guard let self else { return }
            defer { self.inboundTask = nil }
            while !Task.isCancelled, !self.didClose, self.client.connection != .offline, self.scopeIsCurrent(),
                  let next = self.incoming.first {
                if let digest = next.digest {
                    await self.applyDurableEvent(next.body, digest: digest)
                } else {
                    do { try await self.client.receive(next.body) }
                    catch is CancellationError { return }
                    catch {
                        if self.client.connection == .offline { return }
                        self.report(error)
                    }
                    guard !self.didClose, self.scopeIsCurrent() else { return }
                    self.incoming.removeFirst()
                }
            }
        }
    }

    private func applyDurableEvent(_ body: NativeDeviceLinkBody, digest: Data) async {
        guard !didClose, client.connection != .offline, scopeIsCurrent() else { return }
        let refreshCatalog: Bool
        do {
            refreshCatalog = try client.applyRunEvent(body)
            try peer.saveControllerCheckpoint(client.checkpoint, owner: owner, consumed: digest)
        } catch {
            // Reopening recovers either this event or the committed projection.
            report(error)
            close()
            return
        }
        incoming.removeFirst()
        guard refreshCatalog, scopeIsCurrent() else { return }
        do { try await client.refreshCatalogAfterNewChat() }
        catch is CancellationError { }
        catch NativeMacPeerRecoveryFailure.interruptedSend, NativeMacLinkedChatClient.WriteFailure.notSubmitted {
            if !didClose, scopeIsCurrent() { client.disconnected() }
        }
        catch {
            if !didClose, scopeIsCurrent() { report(error) }
        }
    }

    func close(revoked: Bool = false) {
        guard !didClose else { return }
        didClose = true
        writer.close()
        discoveryID = UUID()
        discoveryTask?.cancel()
        inboundTask?.cancel()
        incoming.removeAll()
        peer.setApplicationHandlers(host: { _, _ in throw NativeMacPeerLink.Failure.notPaired },
                                    controller: { _ in throw NativeMacPeerLink.Failure.notPaired }, enabled: false)
        host.closeMacApplication(revoked: revoked)
        client.revoked()
    }
}

@MainActor final class NativeMacApplicationWriter {
    typealias Write = @MainActor (NativeDeviceLinkBody, UInt64?, Bool, Bool, @MainActor () -> Bool) async throws -> Void

    private let write: Write
    private let isCurrent: @MainActor () -> Bool
    private var tail: Task<Void, Never>?
    private var writes: [UUID: Task<Void, Error>] = [:]
    private var closed = false
    var queued: Int { writes.count }

    init(isCurrent: @escaping @MainActor () -> Bool = { true }, write: @escaping Write) {
        self.isCurrent = isCurrent
        self.write = write
    }

    convenience init(peer: NativeMacPeerLink, isCurrent: @escaping @MainActor () -> Bool) {
        self.init(isCurrent: isCurrent) { [weak peer] body, hostDelivery, ephemeralPage, stagedOnly, isAuthorized in
            guard let peer, peer.canCarryApplication else {
                if hostDelivery != nil || ephemeralPage { throw NativeDeviceLinkRelayError.streamInterrupted }
                throw NativeMacLinkedChatClient.WriteFailure.notSubmitted
            }
            if ephemeralPage {
                try await peer.sendEphemeralHostPage(body, isAuthorized: isAuthorized)
            } else if let hostDelivery {
                do { try await peer.sendHostApplication(body, delivery: hostDelivery, isAuthorized: isAuthorized) }
                catch NativeMacPeerRecoveryFailure.interruptedSend { throw NativeDeviceLinkRelayError.streamInterrupted }
                catch NativeMacPeerLink.Failure.busy { throw NativeDeviceLinkRelayError.streamInterrupted }
                catch NativeMacPeerLink.Failure.notPaired { throw NativeDeviceLinkRelayError.streamInterrupted }
            } else {
                try await peer.waitForApplicationWrite()
                guard isCurrent(), peer.canCarryApplication, !stagedOnly || peer.hasStagedMessage else {
                    throw NativeMacLinkedChatClient.WriteFailure.notSubmitted
                }
                let encoded = try body.json()
                do {
                    if peer.hasStagedMessage, case .stop(let runID) = body {
                        try await peer.retryStagedControllerStop(runID: runID)
                    } else if peer.hasStagedMessage {
                        guard body.startsMacRun, peer.hasUnsubmittedControllerWrite(encoded) else {
                            throw NativeMacLinkedChatClient.WriteFailure.notSubmitted
                        }
                        try await peer.sendPending()
                    } else {
                        try await peer.send(body, requiringPeerReceipt: true)
                    }
                } catch NativeDeviceLinkRelayError.http(429, _) where body.startsMacRun && peer.hasUnsubmittedControllerWrite(encoded) {
                    throw NativeMacLinkedChatClient.WriteFailure.retryableStart
                }
            }
        }
    }

    func close() {
        closed = true
        for write in writes.values { write.cancel() }
    }

    func submit(_ body: NativeDeviceLinkBody, hostDelivery: UInt64?, ephemeralPage: Bool = false,
                stagedOnly: Bool = false, isAuthorized: @escaping @MainActor () -> Bool = { true }) async throws {
        let refusal: any Error = if hostDelivery != nil || ephemeralPage {
            NativeDeviceLinkRelayError.streamInterrupted
        } else {
            NativeMacLinkedChatClient.WriteFailure.notSubmitted
        }
        guard !closed, isCurrent(), hostDelivery != nil || isAuthorized(), queued < 32 else {
            throw refusal
        }
        let id = UUID()
        let prior = tail
        let task = Task {
            await prior?.value
            try Task.checkCancellation()
            guard !closed, isCurrent(), hostDelivery != nil || isAuthorized() else { throw refusal }
            try await write(body, hostDelivery, ephemeralPage, stagedOnly, isAuthorized)
        }
        writes[id] = task
        defer { writes.removeValue(forKey: id) }
        tail = Task { _ = await task.result }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}
#endif
