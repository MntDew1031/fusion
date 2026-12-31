#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import Foundation
#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import FusionCore
#endif

enum NativeMacPeerRecoveryFailure: Error, Equatable, LocalizedError {
    case unavailable, damaged, copied, olderState, differentAccount, revoked, interruptedSend, hostDeliveryUnconfirmed

    var errorDescription: String? {
        switch self {
        case .unavailable: "This Mac could not verify the saved link. Try again."
        case .damaged: "The saved Mac link is damaged. It was left disconnected."
        case .copied: "The saved Mac link belongs to another installation."
        case .olderState: "This is an older copy of the saved Mac link. It was left disconnected."
        case .differentAccount: "The saved Mac link belongs to a different account or sign-in."
        case .revoked: "The other Mac is no longer linked."
        case .interruptedSend: "The last delivery could not be confirmed. Review it before sending again."
        case .hostDeliveryUnconfirmed: "An earlier reply could not be confirmed."
        }
    }
}

/// Requires two independent stores. The protected witness must belong to this
/// installation and be outside the saved profile's backup/restore boundary.
/// Both stores must provide atomic, durable compare-and-swap. There is no
/// production factory or fallback to the phone vault.
@MainActor final class NativeMacPeerRecoveryStore {
    enum WebEnrollment: String, Codable { case pending, active }

    struct SendAttempt: Codable, Equatable {
        let digest: Data
        let from: NativeMacPeerSessionWire.Epoch
        let to: NativeMacPeerSessionWire.Epoch
        let firstAttemptAt: Date

        func isWithinReceiptWindow(at now: Date) -> Bool {
            NativeMacPeerRecoveryStore.isWithinReceiptWindow(firstAttemptAt, at: now)
        }
    }

    enum ReceiptState: String, Codable { case started, delivered }

    struct ReceivedDelivery: Codable {
        let digest: Data
        let receivedAt: Date
        var state: ReceiptState
    }

    struct Pending: Codable {
        var body: String
        var mayHaveBeenSent: Bool
        var attempt: SendAttempt?
        var requiresPeerReceipt: Bool?
        var hostDelivery: UInt64?
    }

    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    struct ControllerInbox: Codable {
        struct Event: Codable {
            let digest: Data
            let body: String
            let receivedAt: Date

            func decode() throws -> NativeDeviceLinkBody {
                let decoded = try NativeDeviceLinkBody.parse(NativeDeviceLinkWire.parseObject(Data(body.utf8)))
                guard decoded.isMacRunEvent else { throw NativeMacPeerRecoveryFailure.damaged }
                return decoded
            }
        }

        let owner: LocalProfileID
        var checkpoint = NativeMacLinkedChatClient.Checkpoint()
        var events: [Event] = []
    }
    #endif

    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    struct RetiredHostDelivery: Codable {
        let counter: UInt64
        let bodyDigest: Data
    }

    /// The newest local preference owns the only CAS continuation. The attempt
    /// revision is saved before contacting Web, including when its reply is lost.
    struct WebPauseIntent: Codable, Equatable {
        let generation: UUID
        let paused: Bool
        var attemptedRevision: UInt64?
    }
    #endif

    struct Record: Codable {
        static let schema = 1
        var schema = Self.schema
        let installation: UUID
        let session: UUID
        let paired: NativeDeviceLinkMaterial
        var revision: UInt64 = 1
        var generation: UInt64 = 0
        var peerEpoch: NativeMacPeerSessionWire.Epoch?
        var pending: Pending?
        var revoked: Bool?
        var pairRole: NativeMacPeerWebFallbackRole?
        var webEnrollment: WebEnrollment?
        var webRevocationPending: Bool?
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        var webVoteInvalidated: Bool?
        #endif
        var receivedDeliveries: [ReceivedDelivery]?
        var lastHostDelivery: UInt64?
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        var controller: ControllerInbox?
        var retiredHostDelivery: RetiredHostDelivery?
        // Absent for pairs made before the matching words also allow Direct.
        var homeNetworkAllowed: Bool?
        var homeNetworkConsentGeneration: UUID?
        var fusionWebAllowed: Bool?
        var settingsWebInstallation: UUID?
        var settingsSharingPaused: Bool?
        var webPauseIntent: WebPauseIntent?
        /// Nil on pre-contract pairs. A confirmed Off survives restart without polling.
        var webPauseConfirmedPaused: Bool?

        var canCheckWebEnrollment: Bool {
            webEnrollment == .active ||
                (webEnrollment == .pending && webVoteInvalidated == false && homeNetworkAllowed != false)
        }
        #endif
    }

    private enum SavedScope {
        case currentSession, pendingRevocation, priorToRevocation
    }

    private struct Fingerprint: Codable {
        let revision: UInt64
        let digest: Data

        func matches(_ bytes: Data) -> Bool { NativeDeviceLinkCrypto.hash(bytes) == digest }
    }

    private struct Prepared: Codable {
        let next: Fingerprint
        let profile: Data
    }

    private struct Witness: Codable {
        let installation: UUID
        // The existing closed witness encoding is unchanged. Revision zero is
        // used only during the first write, when there is no earlier profile.
        let revision: UInt64
        let digest: Data
        var prepared: Prepared?

        var current: Fingerprint { .init(revision: revision, digest: digest) }
    }

    private static let maximumRecordBytes = 131_072
    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    // A linked-chat checkpoint holds live turns and a bounded inbox. The
    // original limit continues to apply to every record without that state.
    private static let maximumControllerRecordBytes = 8 * 1_048_576
    #endif

    private static var maximumReadableRecordBytes: Int {
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        maximumControllerRecordBytes
        #else
        maximumRecordBytes
        #endif
    }

    private static func recordLimit(_ state: Record) -> Int {
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if state.controller != nil { return maximumControllerRecordBytes }
        #endif
        return maximumRecordBytes
    }
    private static let maximumReceipts = 64
    private nonisolated static let receiptWindow: TimeInterval = 24 * 60 * 60
    let installation: UUID
    private let profile: any NativeDeviceLinkSecretStorage
    private let witness: any NativeDeviceLinkSecretStorage
    private var profileBytes: Data?
    private var witnessBytes: Data?
    private var saved: Record?
    private var revocationOnly = false
    var record: Record? { revocationOnly ? nil : saved }

    init(installation: UUID, profile: any NativeDeviceLinkSecretStorage,
         witness: any NativeDeviceLinkSecretStorage) {
        self.installation = installation
        self.profile = profile
        self.witness = witness
    }

    func requireEmptyPairingStorage() throws {
        guard try profile.load() == nil, try witness.load() == nil else {
            throw NativeMacPeerRecoveryFailure.unavailable
        }
    }

    func create(material: NativeDeviceLinkMaterial, binding: NativeDeviceLinkBinding,
                role: NativeMacPeerWebFallbackRole? = nil, allowHomeNetworkAfterComparison: Bool = false,
                settingsWebInstallation: UUID? = nil) throws {
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        var initial = Record(installation: installation, session: binding.sessionID, paired: material, pairRole: role)
        if allowHomeNetworkAfterComparison {
            initial.homeNetworkAllowed = true
            initial.homeNetworkConsentGeneration = UUID()
            initial.fusionWebAllowed = binding.issuer.rawValue != NativeMacPeerFirstPair.nearbyOrigin
        }
        initial.settingsWebInstallation = settingsWebInstallation
        if binding.issuer.rawValue == NativeMacPeerFirstPair.nearbyOrigin || settingsWebInstallation != nil {
            _ = try localFirstPairBinding(initial)
            if let previous = try loadVerifiedLocalFirstPair() {
                guard previous.revoked == true, previous.webRevocationPending != true,
                      previous.paired.linkId != initial.paired.linkId, previous.revision < UInt64.max else {
                    throw NativeMacPeerRecoveryFailure.unavailable
                }
                initial.revision = previous.revision + 1
            }
        } else {
            try requireEmptyPairingStorage()
        }
        #else
        try requireEmptyPairingStorage()
        let initial = Record(installation: installation, session: binding.sessionID, paired: material, pairRole: role)
        #endif
        try verify(initial, binding: binding)
        try commit(initial)
    }

    func load(binding: NativeDeviceLinkBinding) throws -> Record {
        guard let state = try loadSaved(binding: binding, forWebRevocation: false) else {
            throw NativeMacPeerRecoveryFailure.unavailable
        }
        guard state.revoked != true else { throw NativeMacPeerRecoveryFailure.revoked }
        return state
    }

    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    func loadLocalFirstPair() throws -> Record? {
        guard let state = try loadVerifiedLocalFirstPair(), state.revoked != true else { return nil }
        return state
    }

    func requireLocalFirstPairingStorage() throws {
        guard try loadLocalFirstPair() == nil, record?.webRevocationPending != true else {
            throw NativeMacPeerRecoveryFailure.unavailable
        }
    }

    func revokeLocalFirstPair(linkID: String) throws {
        guard let state = try loadVerifiedLocalFirstPair(), state.paired.linkId == linkID else {
            throw NativeMacPeerRecoveryFailure.unavailable
        }
        try revokeSavedPair()
    }

    private func loadVerifiedLocalFirstPair() throws -> Record? {
        clearCachedState()
        let savedProfile = try profile.load()
        guard let savedWitness = try witness.load() else {
            if savedProfile != nil { throw NativeMacPeerRecoveryFailure.copied }
            return nil
        }
        let anchor = try decode(Witness.self, savedWitness, limit: 2 * Self.maximumReadableRecordBytes)
        guard let candidate = anchor.prepared?.profile ?? savedProfile else {
            throw NativeMacPeerRecoveryFailure.damaged
        }
        let stored = try decode(Record.self, candidate, limit: Self.maximumReadableRecordBytes)
        return try loadSaved(binding: localFirstPairBinding(stored), forWebRevocation: false)
    }

    func localFirstPairBinding(_ stored: Record) throws -> NativeDeviceLinkBinding {
        if stored.settingsWebInstallation != nil {
            let issuer = try NativeIssuer(stored.paired.origin)
            guard issuer.rawValue != NativeMacPeerFirstPair.nearbyOrigin,
                  !NativeMacPeerLocalBootstrap.isFixtureOrigin(issuer),
                  stored.homeNetworkAllowed != nil, stored.fusionWebAllowed != nil, stored.pairRole != nil else {
                throw NativeMacPeerRecoveryFailure.differentAccount
            }
            return .init(issuer: issuer, sessionID: stored.session, accountBinding: stored.paired.accountBinding)
        }
        let binding = try NativeMacPeerFirstPair.binding(for: stored.session)
        guard stored.paired.origin == binding.issuer.rawValue, stored.paired.accountBinding == binding.accountBinding,
              stored.webEnrollment == nil, stored.webRevocationPending != true, stored.fusionWebAllowed == false else {
            throw NativeMacPeerRecoveryFailure.differentAccount
        }
        return binding
    }
    #endif

    /// The same protected installation may retry its saved tombstone after
    /// signing in again. A replaced session cannot open saved traffic state.
    func loadWebRevocation(binding: NativeDeviceLinkBinding) throws -> String? {
        let state = try loadSaved(binding: binding, forWebRevocation: true)
        return state?.webRevocationPending == true ? state?.paired.linkId : nil
    }

    private func clearCachedState(forWebRevocation: Bool = false) {
        revocationOnly = forWebRevocation
        saved = nil
        profileBytes = nil
        witnessBytes = nil
    }

    private func loadSaved(binding: NativeDeviceLinkBinding, forWebRevocation: Bool) throws -> Record? {
        clearCachedState(forWebRevocation: forWebRevocation)
        let savedProfile = try profile.load()
        guard let savedWitness = try witness.load() else {
            if savedProfile != nil { throw NativeMacPeerRecoveryFailure.copied }
            throw NativeMacPeerRecoveryFailure.unavailable
        }
        let anchor = try decode(Witness.self, savedWitness, limit: 2 * Self.maximumReadableRecordBytes)
        guard anchor.installation == installation else { throw NativeMacPeerRecoveryFailure.copied }
        guard anchor.revision == 0 ? anchor.digest.isEmpty && anchor.prepared != nil : anchor.digest.count == 32 else {
            throw NativeMacPeerRecoveryFailure.damaged
        }
        let scope: SavedScope = forWebRevocation ? .pendingRevocation : .currentSession
        if let prepared = anchor.prepared {
            guard anchor.revision < UInt64.max, prepared.next.revision == anchor.revision + 1 else {
                throw NativeMacPeerRecoveryFailure.damaged
            }
            let target = try checkedRecord(prepared.profile, expected: prepared.next, binding: binding, scope: scope)
            if forWebRevocation, target.revoked != true { return nil }
            if let savedProfile, !prepared.next.matches(savedProfile) {
                guard anchor.revision > 0 else { throw NativeMacPeerRecoveryFailure.damaged }
                try checkPreparedPrior(savedProfile, expected: anchor.current, target: target,
                                       binding: binding, forWebRevocation: forWebRevocation)
            } else if savedProfile == nil, anchor.revision > 0 {
                throw NativeMacPeerRecoveryFailure.damaged
            }
            try finish(prepared, state: target, previousProfile: savedProfile, preparedWitness: savedWitness)
            return target
        }
        guard let savedProfile else { throw NativeMacPeerRecoveryFailure.damaged }
        let state = try checkedRecord(savedProfile, expected: anchor.current, binding: binding, scope: scope)
        if forWebRevocation, state.revoked != true { return nil }
        saved = state
        profileBytes = savedProfile
        witnessBytes = savedWitness
        return state
    }

    private func checkPreparedPrior(_ bytes: Data, expected: Fingerprint, target: Record,
                                    binding: NativeDeviceLinkBinding, forWebRevocation: Bool) throws {
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if !forWebRevocation,
           (binding.issuer.rawValue == NativeMacPeerFirstPair.nearbyOrigin || target.settingsWebInstallation != nil) {
            let prior = try decode(Record.self, bytes, limit: Self.maximumReadableRecordBytes)
            if prior.paired.linkId != target.paired.linkId {
                // This stage may replace only the exact, protected local revocation.
                _ = try localFirstPairBinding(target)
                let verified = try checkedRecord(bytes, expected: expected, binding: localFirstPairBinding(prior),
                                                 scope: .currentSession)
                guard verified.revoked == true, target.revoked != true,
                      verified.paired.linkId != target.paired.linkId else {
                    throw NativeMacPeerRecoveryFailure.damaged
                }
                return
            }
        }
        #endif
        let priorScope: SavedScope = forWebRevocation ? .priorToRevocation : .currentSession
        _ = try checkedRecord(bytes, expected: expected, binding: binding, scope: priorScope)
    }

    /// Settle an unpair against the same protected witness as ordinary state.
    /// Preserving the previous pending item avoids treating an interrupted write as delivered.
    func revokeSavedPair(web: Bool = false) throws {
        guard let record else { throw NativeMacPeerRecoveryFailure.unavailable }
        if record.revoked == true { return }
        try change {
            $0.revoked = true
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            $0.controller = nil
            #endif
            if web || $0.webEnrollment != nil { $0.webRevocationPending = true }
        }
    }

    func completeWebRevocation(linkID: String) throws {
        guard var state = saved, state.revoked == true, state.paired.linkId == linkID else {
            throw NativeMacPeerRecoveryFailure.unavailable
        }
        guard state.webRevocationPending == true else { return }
        guard state.revision < UInt64.max else { throw NativeMacPeerRecoveryFailure.unavailable }
        state.webRevocationPending = nil
        state.revision += 1
        try commit(state)
    }

    /// Fence the application callback before invoking it. A stop before the
    /// delivered mark leaves an uncertain receipt and must not dispatch again.
    func beginReceiving(digest: Data, now: Date) throws -> Bool {
        guard digest.count == 32, now.timeIntervalSinceReferenceDate.isFinite, let record else {
            throw NativeMacPeerRecoveryFailure.unavailable
        }
        guard record.revoked != true else { throw NativeMacPeerRecoveryFailure.revoked }
        let previous = record.receivedDeliveries ?? []
        guard !previous.contains(where: { $0.digest == digest }) else { return false }
        let recent = previous.filter { Self.isWithinReceiptWindow($0.receivedAt, at: now) }
        let started = ReceivedDelivery(digest: digest, receivedAt: now, state: .started)
        try change { $0.receivedDeliveries = Array(recent.suffix(Self.maximumReceipts - 1)) + [started] }
        return true
    }

    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    func controllerInbox(owner: LocalProfileID) throws -> ControllerInbox {
        guard let record, record.revoked != true else { throw NativeMacPeerRecoveryFailure.unavailable }
        guard let controller = record.controller else { return .init(owner: owner) }
        guard controller.owner == owner else { throw NativeMacPeerRecoveryFailure.differentAccount }
        return controller
    }

    /// Record the exact event and its receipt in one transaction. A duplicate
    /// wire frame is acknowledged again without applying any second effect.
    func retainControllerEvent(_ body: NativeDeviceLinkBody, digest: Data, owner: LocalProfileID, now: Date) throws -> Bool {
        guard body.isMacRunEvent, digest.count == 32, now.timeIntervalSinceReferenceDate.isFinite else {
            throw NativeMacPeerRecoveryFailure.damaged
        }
        var inbox = try controllerInbox(owner: owner)
        let receipts = record?.receivedDeliveries ?? []
        if inbox.events.contains(where: { $0.digest == digest }) ||
            receivedDelivery(digest: digest, now: now) == .delivered { return false }
        guard inbox.events.count < Self.maximumReceipts else { throw NativeMacPeerLink.Failure.busy }
        inbox.events.append(.init(digest: digest, body: try body.json(), receivedAt: now))
        let recent = receipts.filter { $0.digest != digest && Self.isWithinReceiptWindow($0.receivedAt, at: now) }
        try change { state in
            state.controller = inbox
            state.receivedDeliveries = Array(recent.suffix(Self.maximumReceipts - 1))
                + [.init(digest: digest, receivedAt: now, state: .delivered)]
        }
        return true
    }

    func saveControllerCheckpoint(_ checkpoint: NativeMacLinkedChatClient.Checkpoint,
                                  owner: LocalProfileID, consumed: Data? = nil) throws {
        var inbox = try controllerInbox(owner: owner)
        if let consumed {
            guard inbox.events.first?.digest == consumed else { throw NativeMacPeerRecoveryFailure.damaged }
            inbox.events.removeFirst()
        }
        let previousRun = inbox.checkpoint.activeRun
        inbox.checkpoint = checkpoint
        if let previousRun, let approval = previousRun.approval, approval.submitted,
           inbox.checkpoint.activeRun?.id == previousRun.id,
           inbox.checkpoint.activeRun?.approval?.id == approval.id {
            // Incoming events can save while the decision writer awaits the
            // peer. Do not undo the writer's durable reservation.
            inbox.checkpoint.activeRun?.approval?.submitted = true
        }
        try change { $0.controller = inbox }
    }
    #endif

    func confirmReceived(digest: Data) throws {
        guard let index = record?.receivedDeliveries?.firstIndex(where: { $0.digest == digest }) else {
            throw NativeMacPeerRecoveryFailure.unavailable
        }
        if record?.receivedDeliveries?[index].state == .delivered { return }
        try change { $0.receivedDeliveries?[index].state = .delivered }
    }

    func receivedDelivery(digest: Data, now: Date) -> ReceiptState? {
        guard let record, record.revoked != true else { return nil }
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if record.controller?.events.contains(where: {
            $0.digest == digest && Self.isWithinReceiptWindow($0.receivedAt, at: now)
        }) == true { return .delivered }
        #endif
        return record.receivedDeliveries?.first {
            $0.digest == digest && Self.isWithinReceiptWindow($0.receivedAt, at: now)
        }?.state
    }

    private nonisolated static func isWithinReceiptWindow(_ date: Date, at now: Date) -> Bool {
        let age = now.timeIntervalSince(date)
        return age >= 0 && age < receiptWindow
    }

    func change(_ update: (inout Record) throws -> Void) throws {
        guard var state = record, state.revision < UInt64.max else { throw NativeMacPeerRecoveryFailure.unavailable }
        guard state.revoked != true else { throw NativeMacPeerRecoveryFailure.revoked }
        try update(&state)
        state.revision += 1
        try commit(state)
    }

    private func verify(_ state: Record, binding: NativeDeviceLinkBinding, scope: SavedScope = .currentSession) throws {
        guard state.schema == Record.schema, state.revision > 0, state.generation < state.revision,
              state.peerEpoch?.isValid != false, state.paired.sendKey.count == 32,
              state.paired.receiveKey.count == 32,
              state.paired.localPublicKey != state.paired.peerPublicKey,
              state.webRevocationPending != true || state.revoked == true else {
            throw NativeMacPeerRecoveryFailure.damaged
        }
        let permitsReplacement: Bool
        switch scope {
        case .currentSession: permitsReplacement = false
        case .pendingRevocation: permitsReplacement = state.revoked == true
        case .priorToRevocation: permitsReplacement = true
        }
        guard (permitsReplacement || state.session == binding.sessionID), state.paired.origin == binding.issuer.rawValue,
              state.paired.accountBinding == binding.accountBinding else {
            throw NativeMacPeerRecoveryFailure.differentAccount
        }
        let receipts = state.receivedDeliveries ?? []
        guard receipts.count <= Self.maximumReceipts,
              Set(receipts.map(\.digest)).count == receipts.count,
              receipts.allSatisfy({ $0.digest.count == 32 && $0.receivedAt.timeIntervalSinceReferenceDate.isFinite }) else {
            throw NativeMacPeerRecoveryFailure.damaged
        }
        if let attempt = state.pending?.attempt {
            guard attempt.digest.count == 32, attempt.from.isValid, attempt.to.isValid,
                  attempt.firstAttemptAt.timeIntervalSinceReferenceDate.isFinite else {
                throw NativeMacPeerRecoveryFailure.damaged
            }
        }
        do {
            try NativeDeviceLinkCrypto.validate(origin: state.paired.origin, accountBinding: state.paired.accountBinding,
                                                offerId: state.paired.linkId)
            _ = try NativeDeviceLinkCrypto.decodeBase64url(state.paired.localPublicKey, expectedLength: 32)
            _ = try NativeDeviceLinkCrypto.decodeBase64url(state.paired.peerPublicKey, expectedLength: 32)
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            if let inbox = state.controller {
                guard inbox.events.count <= Self.maximumReceipts,
                      Set(inbox.events.map(\.digest)).count == inbox.events.count,
                      inbox.events.allSatisfy({ $0.digest.count == 32 && $0.receivedAt.timeIntervalSinceReferenceDate.isFinite }) else {
                    throw NativeMacPeerRecoveryFailure.damaged
                }
                for event in inbox.events { _ = try event.decode() }
            }
            if let intent = state.webPauseIntent {
                guard state.fusionWebAllowed != nil,
                      (state.fusionWebAllowed == false || state.settingsSharingPaused == true) == intent.paused,
                      intent.attemptedRevision.map({ $0 < 9_007_199_254_740_991 }) ?? true else {
                    throw NativeMacPeerRecoveryFailure.damaged
                }
            }
            #endif
            if let pending = state.pending {
                _ = try NativeDeviceLinkBody.parse(NativeDeviceLinkWire.parseObject(Data(pending.body.utf8)))
            }
        } catch {
            throw NativeMacPeerRecoveryFailure.damaged
        }
    }

    private func checkedRecord(_ bytes: Data, expected: Fingerprint,
                               binding: NativeDeviceLinkBinding, scope: SavedScope) throws -> Record {
        let saved = try decode(Record.self, bytes, limit: Self.maximumReadableRecordBytes)
        guard bytes.count <= Self.recordLimit(saved) else { throw NativeMacPeerRecoveryFailure.damaged }
        guard saved.installation == installation else { throw NativeMacPeerRecoveryFailure.copied }
        if saved.schema < Record.schema || saved.revision < expected.revision {
            throw NativeMacPeerRecoveryFailure.olderState
        }
        guard saved.revision == expected.revision, expected.matches(bytes) else {
            throw NativeMacPeerRecoveryFailure.damaged
        }
        try verify(saved, binding: binding, scope: scope)
        return saved
    }

    private func decode<Value: Decodable>(_ type: Value.Type, _ bytes: Data, limit: Int) throws -> Value {
        guard bytes.count <= limit else { throw NativeMacPeerRecoveryFailure.damaged }
        do { return try JSONDecoder().decode(type, from: bytes) }
        catch { throw NativeMacPeerRecoveryFailure.damaged }
    }

    private func commit(_ state: Record) throws {
        let bytes = try JSONEncoder().encode(state)
        guard bytes.count <= Self.recordLimit(state) else { throw NativeMacPeerRecoveryFailure.unavailable }
        let next = Fingerprint(revision: state.revision, digest: NativeDeviceLinkCrypto.hash(bytes))
        let prepared = Prepared(next: next, profile: bytes)
        let anchor = Witness(installation: installation, revision: saved?.revision ?? 0,
                             digest: profileBytes.map(NativeDeviceLinkCrypto.hash) ?? Data(), prepared: prepared)
        let staged = try JSONEncoder().encode(anchor)
        guard staged.count <= 2 * Self.recordLimit(state) else { throw NativeMacPeerRecoveryFailure.unavailable }
        do {
            try witness.replace(staged, expected: witnessBytes)
            try finish(prepared, state: state, previousProfile: profileBytes, preparedWitness: staged)
        } catch {
            saved = nil
            throw NativeMacPeerRecoveryFailure.unavailable
        }
    }

    /// A prepared witness authorizes only the prior snapshot and the exact
    /// replacement. Reopening finishes that replacement rather than starting
    /// a different transaction or discarding the in-progress protected record.
    private func finish(_ prepared: Prepared, state: Record, previousProfile: Data?,
                        preparedWitness: Data) throws {
        let closed = try JSONEncoder().encode(Witness(installation: installation,
            revision: prepared.next.revision, digest: prepared.next.digest))
        do {
            if previousProfile != prepared.profile {
                try profile.replace(prepared.profile, expected: previousProfile)
            }
            try witness.replace(closed, expected: preparedWitness)
        } catch {
            saved = nil
            throw NativeMacPeerRecoveryFailure.unavailable
        }
        witnessBytes = closed
        profileBytes = prepared.profile
        saved = state
    }
}
#endif
