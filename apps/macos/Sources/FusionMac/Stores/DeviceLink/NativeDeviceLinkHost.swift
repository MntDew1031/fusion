import CryptoKit
import Foundation
import FusionCore
import Observation

@MainActor
struct NativePhoneRunRequest {
    let id: String
    let chatID: String
    let linkID: String
    let projectID: String
    let mode: NativeDeviceLinkMode
    let prompt: String
    let threadID: UUID?
    let legacyThreadID: UUID?
    let modelID: String?

    init(id: String, chatID: String, projectID: String, mode: NativeDeviceLinkMode,
         prompt: String, threadID: UUID?, legacyThreadID: UUID? = nil, linkID: String = "", modelID: String? = nil) {
        self.id = id
        self.chatID = chatID
        self.linkID = linkID
        self.projectID = projectID
        self.mode = mode
        self.prompt = prompt
        self.threadID = threadID
        self.legacyThreadID = legacyThreadID
        self.modelID = modelID
    }
}

enum NativePhoneRunEvent: Sendable {
    case reply(String)
    case approval(UUID, String)
    case approvalEnded(UUID, Bool)
    case finished(NativeDeviceLinkBody.FinishReason)
}

@MainActor
struct NativePhoneRunHandle {
    let threadID: UUID
    let events: AsyncStream<NativePhoneRunEvent>
    let decide: (UUID, Bool) -> Void
    let stop: () -> Void
    var begin: () throws -> Void = {}
    var modelName: String? = nil
}

enum NativePhoneChatAccessEnd {
    case all
    case link(String)
    case project(String)
}

@MainActor @Observable
final class NativeDeviceLinkHost {
    struct ProjectChoice: Identifiable, Equatable {
        let id: String
        let name: String
        let isAllowed: Bool
    }
    struct Phone: Identifiable, Equatable {
        let id: String
        let name: String
        let linkedAt: Date
        let status: String?
    }
    struct PairingPresentation: Identifiable, Equatable {
        let id: String
        var qrPayload: String?
        var code: String?
        var expiresAt: Date?
        var words: [String] = []
        var isLockedOut = false
        var wordsConfirmed = false
    }
    enum PairingFailure: Equatable {
        case limit, locked, expired, unreachable, phoneDidNotFinish, couldNotStart, verification

        var message: String {
            switch self {
            case .limit: "Too many pairing attempts in progress. Wait a few minutes or cancel the others."
            case .locked: "Too many failed attempts."
            case .expired: "That code expired. Start again."
            case .unreachable: "Couldn't reach Fusion. Try again."
            case .phoneDidNotFinish: "Your phone didn't finish linking. Start again."
            case .couldNotStart: "Couldn't start pairing. Try again."
            case .verification: "Pairing could not be verified."
            }
        }
    }

    enum PairingState: Equatable {
        case idle, preparing
        case offer(PairingPresentation)
        case comparing(PairingPresentation)
        case waitingForPhone, linked
        case failed(PairingFailure)
    }

    struct VisibleRun {
        let id: String
        let phoneName: String
        let threadID: UUID
        let modelName: String?
    }

    struct ModelCatalog {
        let models: [NativeDeviceLinkBody.Model]
        let defaultModelID: String?

        static let empty = Self(models: [], defaultModelID: nil)

        init(models: [NativeDeviceLinkBody.Model], defaultModelID: String?) {
            // Reserve space for the body keys, the longest request/default IDs and array punctuation.
            var remaining = NativeDeviceLinkWire.maximumModelsBodyBytes - 200
            var ids = Set<String>()
            var accepted: [NativeDeviceLinkBody.Model] = []
            let sorted = models.sorted {
                if ($0.id == defaultModelID) != ($1.id == defaultModelID) { return $0.id == defaultModelID }
                return $0.id < $1.id
            }
            for model in sorted {
                guard accepted.count < NativeDeviceLinkWire.maximumModels else { break }
                guard !ids.contains(model.id), let row = try? model.json() else { continue }
                let size = row.utf8.count + 1
                guard size <= remaining else { continue }
                remaining -= size
                ids.insert(model.id)
                accepted.append(model)
            }
            self.models = accepted
            self.defaultModelID = defaultModelID.flatMap { ids.contains($0) ? $0 : nil }
        }
    }

    typealias StartRun = @MainActor (NativePhoneRunRequest, @escaping @MainActor () -> Bool) async throws -> NativePhoneRunHandle

    private struct Link: Codable {
        let material: NativeDeviceLinkMaterial
        var session: UUID
        let date: Date
        var localOwner: LocalProfileID?
        var attachmentPinned: Bool?
        var quarantined: Bool?
        var name = "Phone"
        var confirmed = false
        var proof: String?
        var proofSent = false
        var sendCounter: UInt64 = 1
        var receiveCounter: UInt64 = 1
        var supportsModels: Bool?
        var receivedDigests: [Data] = []
        var outbox: [String] = []
        var admittedRuns: Set<String> = []
        var threads: [String: UUID] = [:]
    }
    private struct IssuedOffer: Codable {
        let account: String
        let origin: String
        let session: UUID
        let expiresAt: Int64
    }
    private struct Revocation: Codable {
        let account: String
        let origin: String
        let id: String
        var attachForUnlink: Bool?
        var pairingSession: UUID?
        var notBefore: Int64?
    }
    private struct Approval: Codable, Equatable {
        let id: UUID
        let nativeID: UUID
        let linkID: String
        let runID: String
        let deadline: Int64
        var choice: Bool?
    }
    private struct State: Codable {
        let identity: Data
        var signingIdentity: Data?
        var owner: LocalProfileID?
        var enabled = false
        var ceiling = NativeDeviceLinkMode.askForApproval
        var projects: Set<String> = []
        var links: [String: Link] = [:]
        var revocations: [Revocation] = []
        var approvals: [Approval] = []
        var issuedOffers: [String: IssuedOffer]?
    }
    private struct RunKey: Hashable {
        let linkID: String
        let id: String
    }

    private final class Run {
        let key: RunKey
        let project: String
        let chatID: String
        let mode: NativeDeviceLinkMode
        var handle: NativePhoneRunHandle?
        var task: Task<Void, Never>?
        var replyTask: Task<Void, Never>?
        var approvalTasks: [UUID: Task<Void, Never>] = [:]
        var pendingReply = ""

        init(key: RunKey, project: String, chatID: String, mode: NativeDeviceLinkMode) {
            self.key = key
            self.project = project
            self.chatID = chatID
            self.mode = mode
        }

        var linkID: String { key.linkID }
        var id: String { key.id }
    }
    private enum HostError: Error { case unavailable, wrongScope, counterExhausted, queueFull, attachmentMoved }

    private(set) var isEnabled = false
    private(set) var isEnabling = false
    var needsLinkConsent: Bool {
        isEnabled && connection?.hostedSession?.advertisesDeviceLink == true &&
            connection?.hostedSession?.canUseDeviceLinkRelay == false
    }
    private(set) var ceiling = NativeDeviceLinkMode.askForApproval
    private(set) var availableProjects: [ProjectChoice] = []
    private(set) var phones: [Phone] = []
    private(set) var pairingState = PairingState.idle
    var pairing: PairingPresentation? {
        switch pairingState {
        case .offer(let presentation), .comparing(let presentation): presentation
        case .failed(.locked): PairingPresentation(id: "locked", isLockedOut: true)
        default: nil
        }
    }
    private(set) var statusMessage: String?
    private(set) var runAdmissionNotice: String?
    private(set) var visibleRuns: [VisibleRun] = []

    @ObservationIgnored private let storage: any NativeDeviceLinkSecretStorage
    @ObservationIgnored private let localSuppression: UserDefaults?
    @ObservationIgnored private let now: () -> Int64
    @ObservationIgnored private let sleep: (Duration) async throws -> Void
    @ObservationIgnored private var state: State?
    @ObservationIgnored private var persisted: Data?
    @ObservationIgnored private var secureStateLost = false
    @ObservationIgnored private var ceremony: NativeDeviceLinkPairing?
    @ObservationIgnored private weak var connection: NativeConnectionStore?
    @ObservationIgnored private var isFixture = false
    @ObservationIgnored private var profileID: LocalProfileID?
    @ObservationIgnored private var grantID: UUID?
    @ObservationIgnored private var relay: (any NativeDeviceLinkRelaying)?
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var listenerID = UUID()
    @ObservationIgnored private var connected = false
    @ObservationIgnored private var verifiedLinks: Set<String> = []
    @ObservationIgnored private var attachingLinks: [String: UUID] = [:]
    @ObservationIgnored private var streamID = UUID()
    @ObservationIgnored private var offering: Task<Void, Never>?
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var ceremonyRequested = false
    @ObservationIgnored private var pairingRequest = UUID()
    @ObservationIgnored private var activePairingOffer: (id: String, expiresAt: Int64)?
    @ObservationIgnored private var retriedOfferAfterReconnect = false
    @ObservationIgnored private var timedOutPairingID: String?
    @ObservationIgnored private var pairingDigests: [Data] = []
    @ObservationIgnored private var projectNames: [String: String] = [:]
    @ObservationIgnored private var projectsRequest = UUID()
    @ObservationIgnored private var projectRefresh: Task<Void, Never>?
    @ObservationIgnored private var loadProjects: (@MainActor () async throws -> [ProjectChoice])?
    @ObservationIgnored private var loadModels: (@MainActor () -> ModelCatalog)?
    @ObservationIgnored private var startRun: StartRun?
    @ObservationIgnored private var stoppedDeliveryTimeout: Task<Void, Never>?
    @ObservationIgnored var endChatAccess: (@MainActor (NativePhoneChatAccessEnd) -> Void)?
    @ObservationIgnored var relayFactory: (@MainActor (NativeHostedSession) -> (any NativeDeviceLinkRelaying)?)?
    @ObservationIgnored private var runs: [RunKey: Run] = [:]
    @ObservationIgnored private var sendTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var revocationTask: Task<Void, Never>?
    @ObservationIgnored private var enableRequest = UUID()

    init(storage: any NativeDeviceLinkSecretStorage = KeychainNativeDeviceLinkSecretStorage(),
         localSuppression: UserDefaults? = nil,
         now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) },
         sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.storage = storage
        self.localSuppression = localSuppression
        self.now = now
        self.sleep = sleep
    }

    func bind(connection: NativeConnectionStore, profileID: LocalProfileID?,
              projects: @escaping @MainActor () async throws -> [ProjectChoice],
              models: @escaping @MainActor () -> ModelCatalog = { .empty },
              start: @escaping StartRun) {
        if self.profileID != profileID {
            suspendConnection()
            self.profileID = profileID
            enableRequest = UUID()
            isEnabling = false
            projectNames = [:]
            availableProjects = []
        }
        self.connection = connection
        loadProjects = projects
        loadModels = models
        startRun = start
        guard let profileID else { isEnabled = false; phones = []; return }
        guard connection.hostedSession?.advertisesDeviceLink == true else {
            if let session = connection.connected, connection.hostedSession?.credentialKey == session.credentialKey {
                do { try loadState(createIfMissing: false) }
                catch { statusMessage = "Secure storage is unavailable." }
            }
            refreshAuthorization()
            refreshPresentation()
            return
        }
        do {
            try loadState()
            if state?.owner != profileID {
                try change { state in
                    let previousOwner = state.owner
                    for (id, link) in state.links where link.localOwner == nil {
                        state.links[id]?.localOwner = previousOwner
                    }
                    state.owner = profileID
                    state.enabled = false
                    state.ceiling = .askForApproval
                    state.projects.removeAll()
                    state.approvals.removeAll()
                }
            }
        } catch {
            statusMessage = "Secure storage is unavailable."
            return
        }
        refreshPresentation()
        refreshAuthorization()
    }

    func refreshProjects() async {
        if let projectRefresh { await projectRefresh.value; return }
        guard let loadProjects else { return }
        let request = UUID()
        projectsRequest = request
        let refresh = Task { [weak self] in
            let choices = (try? await loadProjects()) ?? []
            guard let self, !Task.isCancelled, self.projectsRequest == request else { return }
            self.projectRefresh = nil
            let previouslyAvailable = Set(self.projectNames.keys)
            self.projectNames = Dictionary(choices.map { ($0.id, $0.name) },
                                           uniquingKeysWith: { first, _ in first })
            self.refreshPresentation()
            for id in previouslyAvailable where self.projectNames[id] == nil {
                self.endChatAccess?(.project(id))
            }
            // Pending admissions classify their own failed refresh without ever starting.
            for run in self.runs.values where run.handle != nil && !self.mayUse(project: run.project, mode: run.mode) {
                self.complete(run, reason: .stopped, cancel: true)
            }
        }
        projectRefresh = refresh
        await refresh.value
    }

    func refreshAuthorization() {
        guard isEnabled, let hosted = connection?.hostedSession,
              let next = relayFactory?(hosted) ?? hosted.deviceLinkRelay() else {
            if relay != nil { suspendConnection() }
            grantID = nil
            return
        }
        let refresh = grantID != hosted.deviceLinkGrantID
        grantID = hosted.deviceLinkGrantID
        connect(next, refresh: refresh)
    }

    func setEnabled(_ enabled: Bool) {
        enableRequest = UUID()
        runAdmissionNotice = nil
        let request = enableRequest
        if !enabled {
            isEnabling = false
            suppressResume()
            try? change { $0.enabled = false }
            isEnabled = false
            suspendConnection(deliveringStoppedRuns: true)
            return
        }
        guard profileID != nil, let connection else {
            statusMessage = "Connect your account to allow linked phones."; return
        }
        guard connection.hostedSession?.advertisesDeviceLink == true else { return }
        do {
            try loadState()
            guard try storage.load() == persisted else { throw HostError.unavailable }
        }
        catch {
            statusMessage = "Unlock secure storage to allow linked phones."
            return
        }
        isEnabling = true
        statusMessage = nil
        connection.authorizeDeviceLink { [weak self, weak connection] result in
            guard let self, self.enableRequest == request else { return }
            self.isEnabling = false
            guard case .success = result, connection?.hostedSession?.deviceLinkRelay() != nil else {
                self.statusMessage = "Linked phones need account approval."
                return
            }
            do { try self.change { $0.enabled = true } }
            catch { return }
            self.localSuppression?.removeObject(forKey: Self.suppressResumeKey)
            _ = self.localSuppression?.synchronize()
            self.refreshAuthorization()
        }
    }

    // The reference endpoint tests inject an already-authorized loopback session
    // and an in-memory vault. The app always goes through setEnabled.
    func useFixture(relay: any NativeDeviceLinkRelaying,
                    projects: @escaping @MainActor () async throws -> [ProjectChoice],
                    models: @escaping @MainActor () -> ModelCatalog = { .empty },
                    start: @escaping StartRun) throws {
        isFixture = true
        try loadState()
        loadProjects = projects
        loadModels = models
        startRun = start
        try change { $0.enabled = true }
        connect(relay)
    }

    func disconnectFixture() { suspendConnection() }

    func setCeiling(_ mode: NativeDeviceLinkMode) {
        if state == nil { try? loadState() }
        guard (try? change({ $0.ceiling = mode })) != nil else { return }
        for run in runs.values where run.mode.rank > mode.rank { complete(run, reason: .stopped, cancel: true) }
    }

    func setProjectAllowed(_ id: String, allowed: Bool) {
        guard projectNames[id] != nil else { return }
        try? change {
            if allowed, $0.projects.count < 48 { $0.projects.insert(id) }
            if !allowed { $0.projects.remove(id) }
        }
        if !allowed {
            for run in runs.values where run.project == id { complete(run, reason: .stopped, cancel: true) }
            endChatAccess?(.project(id))
        }
    }

    func renamePhone(_ id: String, name: String) {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.utf8.count <= 96,
              !cleaned.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let link = state?.links[id], link.confirmed, isPresented(link) else { return }
        try? change { $0.links[id]?.name = cleaned }
    }

    func unlink(_ id: String) {
        guard let link = state?.links[id], link.confirmed, isPresented(link) else { return }
        removeLink(id, notifyRelay: true)
    }

    func beginPairing() {
        guard isEnabled, ceremony != nil else { return }
        cancelPairing()
        ceremony?.resetFailures()
        retriedOfferAfterReconnect = false
        beginOfferPreparation()
    }

    private func beginOfferPreparation() {
        ceremonyRequested = true
        pairingState = .preparing
        let request = pairingRequest
        expiryTask?.cancel()
        expiryTask = Task { [weak self] in
            guard let self else { return }
            do { try await self.sleep(.seconds(15)) } catch { return }
            guard !Task.isCancelled, self.pairingRequest == request, self.pairingState == .preparing else { return }
            self.endPairing(as: .failed(.unreachable))
        }
        if connected { offer() }
    }

    func cancelPairing() { endPairing(as: .idle) }

    func cancelOtherPairingAttempts() {
        guard pairingState == .failed(.limit), let relay else { return }
        let owned = (state?.issuedOffers ?? [:]).filter { _, offer in
            offer.session == relay.binding.sessionID && offer.account == relay.binding.accountBinding
                && offer.origin == relay.binding.issuer.rawValue
        }.map(\.key)
        let provisional = (state?.links ?? [:]).filter { _, link in
            !link.confirmed && link.session == relay.binding.sessionID && hasScope(link, over: relay)
        }.map(\.key)
        for id in Set(owned + provisional) { retirePairingOffer(id) }
        if !owned.isEmpty || !provisional.isEmpty { beginPairing() }
    }

    private func endPairing(as next: PairingState) {
        pairingRequest = UUID()
        ceremonyRequested = false
        offering?.cancel()
        offering = nil
        expiryTask?.cancel()
        expiryTask = nil
        let id = activePairingOffer?.id ?? ceremony?.activeOfferID
        timedOutPairingID = next == .failed(.phoneDidNotFinish) ? id : nil
        activePairingOffer = nil
        ceremony?.cancel()
        pairingDigests.removeAll()
        pairingState = next
        if let id { retirePairingOffer(id) }
    }

    func confirmWords(_ match: Bool) {
        guard case .comparing = pairingState, let relay, let id = ceremony?.activeOfferID else { return }
        if match { waitForPhone(id) }
        Task { [weak self] in
            guard let self, self.ceremony?.activeOfferID == id else { return }
            do {
                if match {
                    if let step = try self.ceremony?.approveWords(now: self.now()) {
                        try await self.apply(step, id: id, relay: relay)
                    }
                } else {
                    try self.ceremony?.rejectWords(now: self.now())
                    self.endPairing(as: .failed(.verification))
                }
            } catch { self.failPairing(id) }
        }
    }

    func stopPhoneRun(threadID: UUID) {
        guard let current = runs.values.first(where: { $0.handle?.threadID == threadID }) else { return }
        complete(current, reason: .stopped, cancel: true)
    }

    // The native review uses this path for local clicks as well as phone decisions.
    // False keeps the app's existing durable review from attempting a second decision.
    func authorizeLocalApproval(threadID: UUID, approvalID: UUID, allow: Bool) -> Bool {
        guard let current = runs.values.first(where: { $0.handle?.threadID == threadID }),
              let pending = state?.approvals.first(where: {
                  $0.linkID == current.linkID && $0.runID == current.id && $0.nativeID == approvalID
              }) else { return false }
        return reserveDecision(key: current.key, approvalID: pending.id, requested: allow, fromPhone: false)
    }

    private static let suppressResumeKey = "deviceLink.suppressResume"
    private static let suppressedLinksKey = "deviceLink.unlinkTombstones"
    private static let revokedLinksKey = "deviceLink.revokedTombstones"
    private static let quarantinedLinksKey = "deviceLink.suppressedLinkDigests"

    // These ordinary local preferences only deny access. They contain no
    // keys, counters, routing identifiers or queued messages.
    private func suppressResume() {
        localSuppression?.set(true, forKey: Self.suppressResumeKey)
        _ = localSuppression?.synchronize()
    }

    private func suppressionDigest(_ link: String) -> String {
        Data(SHA256.hash(data: Data(link.utf8))).base64EncodedString()
    }

    private func retainLinkDigests(_ links: Set<String>, in key: String, removing removed: Set<String> = []) {
        guard let localSuppression else { return }
        let saved = Set(localSuppression.stringArray(forKey: key) ?? [])
        localSuppression.set(Array(saved.union(links).subtracting(removed)), forKey: key)
        _ = localSuppression.synchronize()
    }

    private func loadState(createIfMissing: Bool = true) throws {
        guard !secureStateLost else { throw HostError.unavailable }
        if state != nil { return }
        persisted = try storage.load()
        if let persisted {
            let loaded = try JSONDecoder().decode(State.self, from: persisted)
            let pairing = try NativeDeviceLinkPairing(identity: loaded.identity)
            if let key = loaded.signingIdentity {
                _ = try Curve25519.Signing.PrivateKey(rawRepresentation: key)
            }
            state = loaded
            ceremony = pairing
        } else {
            guard createIfMissing else { return }
            let initial = State(identity: NativeDeviceLinkPairing.newIdentity(),
                signingIdentity: Curve25519.Signing.PrivateKey().rawRepresentation)
            let pairing = try NativeDeviceLinkPairing(identity: initial.identity)
            try store(initial)
            ceremony = pairing
        }
        guard let state else { throw HostError.unavailable }
        let unlinked = Set(localSuppression?.stringArray(forKey: Self.suppressedLinksKey) ?? [])
        let revoked = Set(localSuppression?.stringArray(forKey: Self.revokedLinksKey) ?? [])
        // Older builds used this marker for both unlink and uncertain vault
        // writes. Without a reliable reason, preserve and quarantine the row.
        let quarantined = Set(localSuppression?.stringArray(forKey: Self.quarantinedLinksKey) ?? [])
        let disabled = localSuppression?.bool(forKey: Self.suppressResumeKey) == true
        if disabled || !unlinked.isEmpty || !revoked.isEmpty || !quarantined.isEmpty || !state.approvals.isEmpty {
            try change { record in
                if disabled { record.enabled = false }
                for (id, link) in state.links {
                    let digest = suppressionDigest(id)
                    if unlinked.contains(digest) || revoked.contains(digest) {
                        record.links.removeValue(forKey: id)
                        if unlinked.contains(digest), !revoked.contains(digest),
                           !record.revocations.contains(where: { $0.id == id }) {
                            record.revocations.append(.init(account: link.material.accountBinding,
                                origin: link.material.origin, id: id, attachForUnlink: link.confirmed))
                        }
                    } else if quarantined.contains(digest) {
                        record.links[id]?.quarantined = true
                    }
                }
                record.approvals.removeAll()
            }
            retainLinkDigests([], in: Self.suppressedLinksKey, removing: unlinked)
            retainLinkDigests([], in: Self.revokedLinksKey, removing: revoked)
            retainLinkDigests([], in: Self.quarantinedLinksKey, removing: quarantined)
            var stoppedRuns: Set<RunKey> = []
            for approval in state.approvals {
                enqueue(.approvalResult(runId: approval.runID, approvalId: approval.id.uuidString.lowercased(), allow: false),
                        linkID: approval.linkID)
                if stoppedRuns.insert(.init(linkID: approval.linkID, id: approval.runID)).inserted {
                    enqueue(.finished(runId: approval.runID, reason: .stopped), linkID: approval.linkID)
                }
            }
        }
        refreshPresentation()
    }

    private func store(_ newValue: State) throws {
        let data = try JSONEncoder().encode(newValue)
        try storage.replace(data, expected: persisted)
        persisted = data
        state = newValue
    }

    private func change(_ body: (inout State) throws -> Void) throws {
        guard var next = state, !secureStateLost else { throw HostError.unavailable }
        try body(&next)
        do { try store(next) }
        catch {
            // Never keep routing with a cached counter after durable ownership is lost.
            // A restart can display the record, but only deliberate unlink removes its keys.
            suppressResume()
            let known = state?.links.filter { $0.value.confirmed }.keys.map(suppressionDigest) ?? []
            retainLinkDigests(Set(known), in: Self.quarantinedLinksKey)
            secureStateLost = true
            isEnabled = false
            state = nil
            persisted = nil
            suspendConnection()
            statusMessage = "Secure storage could not be updated. Restart Fusion to reconnect."
            throw error
        }
        refreshPresentation()
    }

    private func refreshPresentation() {
        if let state, !secureStateLost { isEnabled = state.enabled; ceiling = state.ceiling }
        availableProjects = projectNames.map { ProjectChoice(
            id: $0.key, name: $0.value, isAllowed: state?.projects.contains($0.key) == true
        ) }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        phones = (state?.links ?? [:]).compactMap { id, link in
            guard link.confirmed, isPresented(link) else { return nil }
            let status: String?
            if link.quarantined == true { status = "Pairing needs repair" }
            else if !isEnabled { status = "Paused" }
            else { status = verifiedLinks.contains(id) ? nil : "Reconnecting…" }
            return Phone(id: id, name: link.name, linkedAt: link.date, status: status)
        }.sorted { $0.linkedAt < $1.linkedAt }
    }

    private func isPresented(_ link: Link) -> Bool {
        if isFixture { return relay.map { hasScope(link, over: $0) } ?? true }
        guard let profileID, (link.localOwner ?? state?.owner) == profileID,
              let session = connection?.connected,
              connection?.hostedSession?.credentialKey == session.credentialKey else { return false }
        return link.material.origin == session.issuer.rawValue &&
            link.material.accountBinding == NativeDeviceLinkRelay.accountBinding(for: session)
    }

    private func hasScope(_ link: Link, over relay: any NativeDeviceLinkRelaying) -> Bool {
        (isFixture || profileID != nil && (link.localOwner ?? state?.owner) == profileID) &&
            link.material.accountBinding == relay.binding.accountBinding &&
            link.material.origin == relay.binding.issuer.rawValue
    }

    private func ownsTransport(_ relay: any NativeDeviceLinkRelaying, listener: UUID, stream: UUID) -> Bool {
        !Task.isCancelled && isEnabled && listenerID == listener && streamID == stream &&
            self.relay?.binding == relay.binding && authorizationIsCurrent()
    }

    private func connect(_ next: any NativeDeviceLinkRelaying, refresh: Bool = false) {
        if stoppedDeliveryTimeout != nil { closeTransport() }
        if let relay, relay.binding == next.binding, listener != nil, !refresh { return }
        if let relay, relay.binding != next.binding { suspendConnection() }
        resetStream()
        relay = next
        refreshPresentation()

        let id = UUID()
        listenerID = id
        listener?.cancel()
        listener = Task { [weak self] in
            var backoff = 1
            while !Task.isCancelled, self?.listenerID == id, self?.isEnabled == true,
                  let stream = self?.streamID {
                do {
                    try await next.receive { [weak self] event in
                        try await self?.receive(event, from: next, listenerID: id, stream: stream)
                    }
                    backoff = 1
                } catch HostError.attachmentMoved {
                    guard !Task.isCancelled, let self, self.listenerID == id, self.streamID == stream else { return }
                    self.resetStream()
                    backoff = 1
                    continue
                } catch {
                    guard !Task.isCancelled, let self, self.listenerID == id, self.streamID == stream else { return }
                    if let failure = error as? NativeDeviceLinkRelayError,
                       case .http(let status, _) = failure, status == 401 || status == 403 || status == 404 {
                        self.suspendConnection()
                        self.statusMessage = "The account no longer allows linked phones."
                        return
                    }
                }
                guard !Task.isCancelled, let self, self.listenerID == id, self.streamID == stream else { return }
                self.resetStream()
                do { try await self.sleep(.seconds(backoff)) } catch { return }
                backoff = min(backoff * 2, 16)
            }
        }
    }

    private func resetStream() {
        streamID = UUID()
        connected = false
        verifiedLinks.removeAll()
        attachingLinks.removeAll()
        sendTasks.values.forEach { $0.cancel() }
        sendTasks.removeAll()
        refreshPresentation()
    }

    private func suspendConnection(deliveringStoppedRuns: Bool = false) {
        let stoppedLinks = Set(runs.values.map(\.linkID))
        for run in runs.values {
            if deliveringStoppedRuns {
                run.pendingReply = ""
                if run.handle == nil {
                    // The phone has no admitted reply to finish yet.
                    run.task?.cancel()
                    rejectRun(run, failure: .init(.deviceOff))
                    continue
                }
            }
            complete(run, reason: .stopped, cancel: true)
        }
        endChatAccess?(.all)
        runAdmissionNotice = nil
        projectsRequest = UUID()
        projectRefresh?.cancel()
        projectRefresh = nil
        switch pairingState {
        case .preparing, .offer, .comparing, .waitingForPhone: endPairing(as: .failed(.unreachable))
        case .failed, .idle, .linked: cancelPairing()
        }
        listener?.cancel()
        listener = nil

        if deliveringStoppedRuns, stoppedDeliveryTimeout != nil { return }
        guard deliveringStoppedRuns, connected,
              stoppedLinks.contains(where: { sendTasks[$0] != nil }) else {
            closeTransport()
            return
        }
        // The disabled listener cannot admit new work. Give the already sealed
        // stop results a bounded chance to leave in counter order.
        for (id, task) in sendTasks where !stoppedLinks.contains(id) {
            task.cancel()
            sendTasks[id] = nil
        }
        let generation = listenerID
        stoppedDeliveryTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, self.listenerID == generation else { return }
            self.closeTransport()
        }
    }

    private func closeTransport() {
        stoppedDeliveryTimeout?.cancel()
        stoppedDeliveryTimeout = nil
        listenerID = UUID()
        relay = nil
        resetStream()
    }

    private func receive(_ event: NativeDeviceLinkEvent, from relay: any NativeDeviceLinkRelaying,
                         listenerID: UUID, stream: UUID) async throws {
        guard ownsTransport(relay, listener: listenerID, stream: stream) else { return }
        switch event {
        case .ready:
            try await reconcile(relay, listener: listenerID, stream: stream)
        case .claimed(let delivery, let linkID):
            if ceremony?.activeOfferID == linkID ||
                state?.links[linkID].map({ !$0.confirmed && $0.session == relay.binding.sessionID && hasScope($0, over: relay) }) == true {
                try await relay.acknowledge(id: delivery)
            }
        case .linked(let delivery, let linkID):
            guard let link = state?.links[linkID], link.session == relay.binding.sessionID,
                  hasScope(link, over: relay), link.quarantined != true,
                  link.proofSent || link.confirmed else { return }
            if !link.confirmed {
                try markPairingLinked(linkID)
            }
            try await relay.acknowledge(id: delivery)
            guard ownsTransport(relay, listener: listenerID, stream: stream) else { return }
            try await reconcileLink(linkID, listed: verifiedLinks.contains(linkID), relay: relay,
                                    listener: listenerID, stream: stream)
        case .revoked(let delivery, let linkID):
            if activePairingOffer?.id == linkID {
                let failure: PairingFailure = pairingState == .waitingForPhone ? .phoneDidNotFinish : .expired
                endPairing(as: .failed(failure))
            }
            if let link = state?.links[linkID], hasScope(link, over: relay) {
                removeLink(linkID, notifyRelay: false)
            }
            try await relay.acknowledge(id: delivery)
        case .frame(let delivery, let linkID, let wire):
            if ceremony?.activeOfferID == linkID {
                let digest = Data(SHA256.hash(data: Data(wire.utf8)))
                do {
                    if !pairingDigests.contains(digest),
                       let step = try ceremony?.receive(wire, offerId: linkID, now: now()) {
                        pairingDigests.append(digest)
                        try await apply(step, id: linkID, relay: relay)
                    }
                } catch {
                    failPairing(linkID)
                    return
                }
                try await relay.acknowledge(id: delivery)
            } else if try await openFrame(wire, linkID: linkID) {
                try await relay.acknowledge(id: delivery)
            }
        }
    }

    private func reconcile(_ relay: any NativeDeviceLinkRelaying, listener: UUID, stream: UUID) async throws {
        let listed = Set(try await relay.links().map(\.linkID))
        guard ownsTransport(relay, listener: listener, stream: stream) else { return }
        var moved = false
        for id in (state?.links.keys.sorted() ?? []) {
            guard ownsTransport(relay, listener: listener, stream: stream) else { return }
            guard state?.links[id]?.confirmed == true else { continue }
            do {
                try await reconcileLink(id, listed: listed.contains(id), relay: relay, listener: listener, stream: stream)
            } catch HostError.attachmentMoved { moved = true }
        }
        if moved { throw HostError.attachmentMoved }
        guard ownsTransport(relay, listener: listener, stream: stream) else { return }
        connected = true
        refreshPresentation()
        for (id, link) in state?.links ?? [:] where !link.confirmed &&
            link.session == relay.binding.sessionID && hasScope(link, over: relay) {
            resumePairProof(id: id, over: relay)
        }
        for id in verifiedLinks { drain(id) }
        retryRevocations()
        if ceremonyRequested { offer() }
    }

    private func signingKey() throws -> Curve25519.Signing.PrivateKey {
        if let existing = state?.signingIdentity {
            return try Curve25519.Signing.PrivateKey(rawRepresentation: existing)
        }
        let identity = Curve25519.Signing.PrivateKey()
        try change { $0.signingIdentity = identity.rawRepresentation }
        return identity
    }

    private func reconcileLink(_ id: String, listed: Bool, relay: any NativeDeviceLinkRelaying,
                               listener: UUID, stream: UUID) async throws {
        guard ownsTransport(relay, listener: listener, stream: stream), attachingLinks[id] == nil,
              let link = state?.links[id], link.confirmed, link.quarantined != true,
              hasScope(link, over: relay) else { return }
        let currentSession = link.session == relay.binding.sessionID
        if currentSession, listed, link.attachmentPinned == true {
            verifiedLinks.insert(id)
            return
        }
        let attempt = UUID()
        attachingLinks[id] = attempt
        defer { if attachingLinks[id] == attempt { attachingLinks[id] = nil } }
        do {
            try await relay.attach(linkID: id, identity: signingKey())
        } catch {
            guard ownsTransport(relay, listener: listener, stream: stream) else { return }
            if Self.authoritativeRevocation(error) {
                removeLink(id, notifyRelay: false)
            } else if currentSession, listed, link.attachmentPinned != true,
                      link.quarantined != true, Self.legacyAttachmentUnavailable(error) {
                verifiedLinks.insert(id)
            } else {
                verifiedLinks.remove(id)
                if Self.isTransient(error) { throw error }
                if case .http(let status, _)? = error as? NativeDeviceLinkRelayError,
                   status == 401 || status == 403 { throw error }
            }
            refreshPresentation()
            return
        }
        guard ownsTransport(relay, listener: listener, stream: stream), let retained = state?.links[id],
              retained.confirmed, hasScope(retained, over: relay), retained.session == link.session else { return }
        try change {
            $0.links[id]?.session = relay.binding.sessionID
            $0.links[id]?.attachmentPinned = true
        }
        // A move changes the relay's stream cursor. Restart even if the old
        // stream still has bytes buffered locally.
        if !currentSession { throw HostError.attachmentMoved }
        if retained.quarantined != true { verifiedLinks.insert(id) }
        refreshPresentation()
        drain(id)
    }

    private static func legacyAttachmentUnavailable(_ error: Error) -> Bool {
        switch error as? NativeDeviceLinkRelayError {
        case .http(400, .invalidLink), .http(400, .invalidRequest), .http(400, nil), .http(404, .invalidLink),
             .http(404, nil), .http(426, .protocolUnsupported): true
        default: false
        }
    }

    private static func authoritativeRevocation(_ error: Error) -> Bool {
        if case .http(410, .revoked)? = error as? NativeDeviceLinkRelayError { return true }
        return false
    }

    private func offer() {
        guard ceremonyRequested, isEnabled, connected, offering == nil,
              activePairingOffer == nil, let relay else { return }
        if ceremony?.isLocked == true {
            endPairing(as: .failed(.locked))
            return
        }
        if pendingRevocations(over: relay).contains(where: { blocksOffer($0) }) {
            retryRevocations()
        } else {
            requestOffer(over: relay)
        }
    }

    private func requestOffer(over relay: any NativeDeviceLinkRelaying) {
        let generation = listenerID
        let request = pairingRequest
        offering = Task { [weak self] in
            guard let self else { return }
            defer { if self.pairingRequest == request { self.offering = nil } }
            do {
                let offer = try await relay.offer()
                guard offer.accountBinding == relay.binding.accountBinding else { throw HostError.wrongScope }
                guard self.relay?.binding == relay.binding, self.authorizationIsCurrent() else { return }
                let expiresAt = Int64(offer.expiresAt.timeIntervalSince1970 * 1_000)
                let recordedAt = self.now()
                do {
                    try self.change { state in
                        var owned = (state.issuedOffers ?? [:]).filter { id, record in
                            record.expiresAt > recordedAt || state.links[id]?.confirmed == false
                        }
                        owned[offer.linkID] = .init(account: offer.accountBinding,
                            origin: relay.binding.issuer.rawValue, session: relay.binding.sessionID, expiresAt: expiresAt)
                        state.issuedOffers = owned
                    }
                } catch {
                    try? await relay.revoke(linkID: offer.linkID)
                    throw error
                }
                guard self.connected, self.listenerID == generation, self.pairingRequest == request,
                      self.ceremonyRequested, !Task.isCancelled else {
                    self.retirePairingOffer(offer.linkID)
                    return
                }
                self.activePairingOffer = (offer.linkID, expiresAt)
                guard expiresAt > self.now() else { self.endPairing(as: .failed(.expired)); return }
                guard let display = try self.ceremony?.begin(origin: relay.binding.issuer.description,
                    accountBinding: offer.accountBinding, offerId: offer.linkID, expiresAt: expiresAt,
                    now: self.now()) else { throw HostError.unavailable }
                self.activePairingOffer = (display.offerId, display.expiresAt)
                self.pairingState = .offer(PairingPresentation(id: display.offerId, qrPayload: display.qrPayload,
                    code: display.code, expiresAt: Date(timeIntervalSince1970: Double(display.expiresAt) / 1_000)))
                self.schedulePairingDeadline(id: display.offerId, waitingForPhone: false)
            } catch {
                guard !Task.isCancelled, self.pairingRequest == request else { return }
                if case .http(409, .streamRequired)? = error as? NativeDeviceLinkRelayError,
                   !self.retriedOfferAfterReconnect {
                    self.retriedOfferAfterReconnect = true
                    self.connect(relay, refresh: true)
                } else {
                    let failure: PairingFailure
                    switch error as? NativeDeviceLinkRelayError {
                    case .http(429, .limit): failure = .limit
                    case .http(409, .streamRequired): failure = .unreachable
                    default: failure = self.retriedOfferAfterReconnect ? .unreachable : .couldNotStart
                    }
                    self.endPairing(as: .failed(failure))
                }
            }
        }
    }

    private func waitForPhone(_ id: String) {
        guard activePairingOffer?.id == id else { return }
        pairingState = .waitingForPhone
        schedulePairingDeadline(id: id, waitingForPhone: true)
    }

    private func schedulePairingDeadline(id: String, waitingForPhone: Bool) {
        guard let offer = activePairingOffer, offer.id == id else { return }
        expiryTask?.cancel()
        let deadline = offer.expiresAt + (waitingForPhone ? 10_000 : 0)
        expiryTask = Task { [weak self] in
            guard let self else { return }
            do { try await self.sleep(.milliseconds(max(0, deadline - self.now()))) } catch { return }
            guard !Task.isCancelled, self.activePairingOffer?.id == id else { return }
            self.endPairing(as: .failed(waitingForPhone ? .phoneDidNotFinish : .expired))
        }
    }

    private func apply(_ step: NativeDeviceLinkPairing.Step, id: String,
                       relay: any NativeDeviceLinkRelaying) async throws {
        guard let offer = activePairingOffer, offer.id == id else { return }
        switch step {
        case .waiting: break
        case .words(let words):
            pairingState = .comparing(PairingPresentation(id: id,
                expiresAt: Date(timeIntervalSince1970: Double(offer.expiresAt) / 1_000), words: words))
            schedulePairingDeadline(id: id, waitingForPhone: false)
        case .send(let frame):
            waitForPhone(id)
            try await relay.send(linkID: id, frame: frame)
        case .completed(let proof, let material):
            try change { $0.links[id] = Link(material: material, session: relay.binding.sessionID,
                                                date: Date(), localOwner: profileID, proof: proof, receivedDigests: pairingDigests) }
            pairingDigests.removeAll()
            ceremonyRequested = false
            waitForPhone(id)
            resumePairProof(id: id, over: relay)
        }
    }

    private func failPairing(_ id: String) {
        guard let offer = activePairingOffer, offer.id == id else { return }
        if now() >= offer.expiresAt {
            // A finished-proof exchange may still be awaiting its linked event.
            if pairingState != .waitingForPhone { endPairing(as: .failed(.expired)) }
            return
        }
        // Preserve the existing wrong-code rotation and lockout.
        endPairing(as: .idle)
        beginOfferPreparation()
    }

    private func markPairingLinked(_ id: String) throws {
        try change {
            $0.links[id]?.confirmed = true
            $0.links[id]?.proof = nil
            $0.issuedOffers?.removeValue(forKey: id)
            $0.revocations.removeAll { $0.id == id && $0.pairingSession != nil }
        }
        verifiedLinks.insert(id)
        if activePairingOffer?.id == id || timedOutPairingID == id {
            expiryTask?.cancel()
            expiryTask = nil
            activePairingOffer = nil
            timedOutPairingID = nil
            pairingState = .linked
        }
        refreshPresentation()
    }

    private func resumePairProof(id: String, over relay: any NativeDeviceLinkRelaying) {
        let generation = listenerID
        let stream = streamID
        guard sendTasks[id] == nil, let link = state?.links[id], !link.confirmed,
              link.session == relay.binding.sessionID, hasScope(link, over: relay), let proof = link.proof,
              state?.revocations.contains(where: { $0.id == id && $0.pairingSession != nil }) != true else { return }
        sendTasks[id] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.listenerID == generation, self.streamID == stream {
                    self.sendTasks[id] = nil
                    self.drain(id)
                }
            }
            var delay = 1
            while self.ownsTransport(relay, listener: generation, stream: stream), self.connected,
                  self.state?.links[id]?.proof == proof {
                do {
                    if self.state?.links[id]?.proofSent == false {
                        try await relay.send(linkID: id, frame: proof)
                        guard self.ownsTransport(relay, listener: generation, stream: stream),
                              self.state?.links[id]?.proof == proof else { return }
                        try self.change { $0.links[id]?.proofSent = true }
                    }
                    guard self.ownsTransport(relay, listener: generation, stream: stream),
                          self.state?.links[id]?.proof == proof else { return }
                    let linked = try await relay.confirm(linkID: id)
                    guard self.ownsTransport(relay, listener: generation, stream: stream),
                          self.state?.links[id]?.proof == proof else { return }
                    if linked {
                        try self.markPairingLinked(id)
                        try await self.reconcileLink(id, listed: true, relay: relay, listener: generation, stream: stream)
                    }
                    return
                } catch {
                    guard self.ownsTransport(relay, listener: generation, stream: stream),
                          self.state?.links[id]?.proof == proof else { return }
                    guard Self.isTransient(error) else {
                        if self.activePairingOffer?.id != id {
                            self.retirePairingOffer(id)
                        } else if case .http(404, .unavailable)? = error as? NativeDeviceLinkRelayError {
                            // The deadline and inventory check decide whether the phone finished.
                        } else {
                            self.endPairing(as: .failed(.verification))
                        }
                        return
                    }
                    do { try await self.sleep(.seconds(delay)) } catch { return }
                    delay = min(delay * 2, 16)
                }
            }
        }
    }

    private func openFrame(_ wire: String, linkID: String) async throws -> Bool {
        guard connected, verifiedLinks.contains(linkID), linkCanContinue(linkID),
              let link = state?.links[linkID] else { return false }
        let digest = Data(SHA256.hash(data: Data(wire.utf8)))
        if link.receivedDigests.contains(digest) { return true }
        guard link.receiveCounter < .max else { quarantine(linkID); return false }
        let opened: NativeDeviceLinkEnvelope.Opened
        do {
            opened = try NativeDeviceLinkEnvelope.open(wire, expectedCounter: link.receiveCounter,
                                                        now: now(), material: link.material)
        } catch {
            quarantine(linkID)
            return false
        }
        try change { state in
            guard var current = state.links[linkID] else { throw HostError.wrongScope }
            current.receiveCounter += 1
            current.receivedDigests.append(digest)
            current.receivedDigests = Array(current.receivedDigests.suffix(64))
            state.links[linkID] = current
        }
        switch opened {
        case .message(let body):
            await dispatch(body, linkID: linkID)
        case .startExpired(let runID):
            // A duplicate of an admitted run must not send a conflicting terminal error.
            if link.admittedRuns.contains(runID) == false {
                enqueueRunError(runID: runID, code: .startExpired, linkID: linkID)
            }
        case .stale:
            break
        }
        return true
    }

    private func dispatch(_ body: NativeDeviceLinkBody, linkID: String) async {
        guard connected, verifiedLinks.contains(linkID), linkCanContinue(linkID) else { return }
        switch body {
        case .listProjects(let requestID):
            let generation = listenerID
            let stream = streamID
            await refreshProjects()
            guard listenerID == generation, streamID == stream, connected,
                  verifiedLinks.contains(linkID), linkCanContinue(linkID) else { return }
            let projects = availableProjects.filter(\.isAllowed).prefix(48).map {
                NativeDeviceLinkBody.Project(id: $0.id, name: $0.name)
            }
            let advertisesModels = NativeDeviceLinkWire.isModelDiscoveryRequest(requestID)
            enqueue(.projects(requestId: requestID, projects: projects, supportsModels: advertisesModels),
                    linkID: linkID, advertisesModels: advertisesModels)
        case .listModels(let requestID):
            guard state?.links[linkID]?.supportsModels == true else { return }
            let catalog = loadModels?() ?? .empty
            enqueue(.models(requestId: requestID, models: catalog.models, defaultModelId: catalog.defaultModelID), linkID: linkID)
        case .start(let runID, let chatID, let projectID, let mode, let prompt, let modelID):
            guard modelID == nil || state?.links[linkID]?.supportsModels == true else { return }
            admit(runID: runID, chatID: chatID, project: projectID, mode: mode, prompt: prompt, linkID: linkID,
                  modelID: modelID)
        case .stop(let runID):
            if let run = runs[.init(linkID: linkID, id: runID)] { complete(run, reason: .stopped, cancel: true) }
        case .decision(let runID, let approvalID, let allow):
            if let id = UUID(uuidString: approvalID) {
                _ = reserveDecision(key: .init(linkID: linkID, id: runID), approvalID: id, requested: allow, fromPhone: true)
            }
        default: break
        }
    }

    private func enqueue(_ body: NativeDeviceLinkBody, linkID: String, advertisesModels: Bool = false) {
        guard let link = state?.links[linkID], link.confirmed, link.quarantined != true else { return }
        do {
            try change { state in
                guard var link = state.links[linkID], link.sendCounter < .max else { throw HostError.counterExhausted }
                guard link.outbox.count < 64, link.outbox.reduce(0, { $0 + $1.utf8.count }) < 400_000
                else { throw HostError.queueFull }
                let wire = try NativeDeviceLinkEnvelope.seal(body, counter: link.sendCounter, timestamp: now(),
                                                              material: link.material)
                link.sendCounter += 1
                link.outbox.append(wire)
                if advertisesModels { link.supportsModels = true }
                state.links[linkID] = link
            }
        } catch { quarantine(linkID); return }
        drain(linkID)
    }

    private func drain(_ id: String) {
        guard sendTasks[id] == nil, connected, verifiedLinks.contains(id), let relay, let link = state?.links[id],
              link.confirmed, link.quarantined != true, link.session == relay.binding.sessionID,
              hasScope(link, over: relay), !link.outbox.isEmpty else { return }
        let generation = listenerID
        let stream = streamID
        sendTasks[id] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.listenerID == generation, self.streamID == stream {
                    self.sendTasks[id] = nil
                    if self.stoppedDeliveryTimeout != nil, self.sendTasks.isEmpty { self.closeTransport() }
                }
            }
            var delay = 1
            while !Task.isCancelled, self.listenerID == generation, self.streamID == stream,
                  self.connected, self.verifiedLinks.contains(id), let wire = self.state?.links[id]?.outbox.first {
                do {
                    try await relay.send(linkID: id, frame: wire)
                    guard !Task.isCancelled, self.listenerID == generation, self.streamID == stream,
                          self.verifiedLinks.contains(id), self.state?.links[id]?.outbox.first == wire else { return }
                    try self.change { $0.links[id]?.outbox.removeFirst() }
                    delay = 1
                } catch {
                    guard !Task.isCancelled, self.listenerID == generation, self.streamID == stream,
                          self.state?.links[id]?.outbox.first == wire else { return }
                    if Self.authoritativeRevocation(error) {
                        self.removeLink(id, notifyRelay: false)
                        return
                    }
                    guard Self.isTransient(error) else {
                        if Self.isAmbiguousAuthorizationFailure(error) { self.pauseLink(id) }
                        else { self.quarantine(id) }
                        return
                    }
                    do { try await self.sleep(.seconds(delay)) } catch { return }
                    delay = min(delay * 2, 16)
                }
            }
        }
    }

    private static func isTransient(_ error: Error) -> Bool {
        switch error as? NativeDeviceLinkRelayError {
        case .http(409, .streamRequired), .http(409, .streamActive): true
        case .http(let status, _): status == 429 || status >= 500
        case .streamInterrupted, .transportUnavailable: true
        default: false
        }
    }

    private static func isAmbiguousAuthorizationFailure(_ error: Error) -> Bool {
        switch error as? NativeDeviceLinkRelayError {
        case .sessionUnavailable, .http(401, _), .http(403, _), .http(404, _),
             .http(410, _), .http(426, _): true
        default: false
        }
    }

    private func quarantine(_ id: String) {
        guard let link = state?.links[id], link.quarantined != true else { return }
        try? change { $0.links[id]?.quarantined = true }
        pauseLink(id)
    }

    private func pauseLink(_ id: String) {
        verifiedLinks.remove(id)
        sendTasks[id]?.cancel()
        sendTasks[id] = nil
        for run in runs.values where run.linkID == id { complete(run, reason: .stopped, cancel: true) }
        endChatAccess?(.link(id))
        refreshPresentation()
    }

    private func removeLink(_ id: String, notifyRelay: Bool) {
        guard let link = state?.links[id] else { return }
        verifiedLinks.remove(id)
        sendTasks[id]?.cancel()
        sendTasks[id] = nil
        let digest = suppressionDigest(id)
        let tombstone = notifyRelay ? Self.suppressedLinksKey : Self.revokedLinksKey
        retainLinkDigests([digest], in: tombstone)
        if (try? change({
            $0.links.removeValue(forKey: id)
            $0.approvals.removeAll(where: { $0.linkID == id })
            if notifyRelay, !$0.revocations.contains(where: { $0.id == id }) {
                $0.revocations.append(.init(account: link.material.accountBinding, origin: link.material.origin,
                                            id: id, attachForUnlink: link.confirmed))
            }
        })) != nil { retainLinkDigests([], in: tombstone, removing: [digest]) }
        for run in runs.values where run.linkID == id { complete(run, reason: .stopped, cancel: true) }
        endChatAccess?(.link(id))
        retryRevocations()
    }

    private func retirePairingOffer(_ id: String) {
        guard let relay else { return }
        let binding = relay.binding
        let offer = state?.issuedOffers?[id]
        let link = state?.links[id]
        if let link {
            guard !link.confirmed, link.session == binding.sessionID, hasScope(link, over: relay) else { return }
        } else {
            guard let offer, offer.session == binding.sessionID, offer.account == binding.accountBinding,
                  offer.origin == binding.issuer.rawValue else { return }
        }
        sendTasks[id]?.cancel()
        sendTasks[id] = nil
        // Once this Mac has prepared a proof, the phone might have already
        // confirmed. Wait out the server offer and check linked inventory.
        let cutoff = link.map { link in
            (offer?.expiresAt ?? Int64(link.date.timeIntervalSince1970 * 1_000) + 300_000) + 10_000
        }
        try? change {
            if !$0.revocations.contains(where: { $0.id == id }) {
                $0.revocations.append(.init(account: binding.accountBinding, origin: binding.issuer.rawValue,
                                            id: id, pairingSession: binding.sessionID, notBefore: cutoff))
            }
        }
        retryRevocations()
    }

    private func blocksOffer(_ revocation: Revocation) -> Bool {
        revocation.attachForUnlink != true && (revocation.notBefore ?? 0) <= now()
    }

    private func submitRevocation(_ revocation: Revocation, over relay: any NativeDeviceLinkRelaying) async -> Bool {
        guard self.relay?.binding == relay.binding, authorizationIsCurrent(),
              (revocation.notBefore ?? 0) <= now() else { return false }
        if let session = revocation.pairingSession {
            guard session == relay.binding.sessionID else { return false }
            if state?.links[revocation.id]?.confirmed == true { return true }
            if state?.links[revocation.id] != nil {
                guard let inventory = try? await relay.links(),
                      !Task.isCancelled, self.relay?.binding == relay.binding, authorizationIsCurrent() else { return false }
                if inventory.contains(where: { $0.linkID == revocation.id }) {
                    do { try markPairingLinked(revocation.id); return true } catch { return false }
                }
                guard state?.links[revocation.id]?.confirmed != true else { return true }
            }
        }
        do {
            try await relay.revoke(linkID: revocation.id)
        } catch {
            guard self.relay?.binding == relay.binding, authorizationIsCurrent() else { return false }
            if !Self.authoritativeRevocation(error) {
                guard case .http(404, _)? = error as? NativeDeviceLinkRelayError else { return false }
                if revocation.attachForUnlink == true {
                    do {
                        try await relay.attach(linkID: revocation.id, identity: signingKey())
                        guard self.relay?.binding == relay.binding, authorizationIsCurrent() else { return false }
                        try await relay.revoke(linkID: revocation.id)
                    } catch {
                        guard Self.authoritativeRevocation(error) else { return false }
                    }
                }
            }
        }
        guard !Task.isCancelled, self.relay?.binding == relay.binding, authorizationIsCurrent() else { return false }
        return (try? change {
            $0.revocations.removeAll { $0.id == revocation.id }
            if revocation.pairingSession != nil {
                $0.issuedOffers?.removeValue(forKey: revocation.id)
                if $0.links[revocation.id]?.confirmed == false { $0.links.removeValue(forKey: revocation.id) }
            }
        }) != nil
    }

    private func pendingRevocations(over relay: any NativeDeviceLinkRelaying) -> [Revocation] {
        (state?.revocations ?? []).filter {
            $0.account == relay.binding.accountBinding && $0.origin == relay.binding.issuer.rawValue
                && ($0.pairingSession == nil || $0.pairingSession == relay.binding.sessionID)
        }
    }

    private func retryRevocations() {
        guard let relay, revocationTask == nil, !pendingRevocations(over: relay).isEmpty else { return }
        revocationTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.revocationTask = nil
                if self.relay?.binding != relay.binding { self.retryRevocations() }
            }
            var delay = 1
            while !Task.isCancelled {
                guard self.relay?.binding == relay.binding, self.authorizationIsCurrent() else { return }
                for revocation in self.pendingRevocations(over: relay) {
                    _ = await self.submitRevocation(revocation, over: relay)
                }
                if self.ceremonyRequested,
                   !self.pendingRevocations(over: relay).contains(where: { self.blocksOffer($0) }) {
                    self.offer()
                }
                if self.pendingRevocations(over: relay).isEmpty {
                    self.offer()
                    return
                }
                guard self.relay?.binding == relay.binding else { return }
                do { try await self.sleep(.seconds(delay)) } catch { return }
                delay = min(delay * 2, 16)
            }
        }
    }
}

struct NativePhoneRunAdmissionError: Error {
    let reason: NativeDeviceLinkBody.ErrorCode
    let localNotice: String?

    init(_ reason: NativeDeviceLinkBody.ErrorCode, localNotice: String? = nil) {
        self.reason = reason
        self.localNotice = localNotice
    }
}

private extension NativeDeviceLinkHost {
    func authorizationIsCurrent() -> Bool {
        guard isEnabled, let relay else { return false }
        return isFixture || (profileID != nil && connection?.hostedSession?.deviceLinkRelay()?.binding == relay.binding)
    }

    func linkCanContinue(_ id: String) -> Bool {
        guard authorizationIsCurrent(), let relay, let link = state?.links[id], link.confirmed,
              link.quarantined != true, link.session == relay.binding.sessionID else { return false }
        return hasScope(link, over: relay)
    }

    func mayUse(project: String, mode: NativeDeviceLinkMode) -> Bool {
        authorizationIsCurrent() && state?.projects.contains(project) == true &&
            projectNames[project] != nil && mode.rank <= ceiling.rank
    }

    func admit(runID: String, chatID: String, project: String, mode: NativeDeviceLinkMode,
               prompt: String, linkID: String, modelID: String?) {
        guard verifiedLinks.contains(linkID), linkCanContinue(linkID), let link = state?.links[linkID],
              !link.admittedRuns.contains(runID) else { return }
        guard isEnabled else { enqueue(.error(runId: runID, code: .deviceOff), linkID: linkID); return }
        guard mode.rank <= ceiling.rank else {
            enqueue(.error(runId: runID, code: .approvalModeForbidden), linkID: linkID); return
        }
        guard state?.projects.contains(project) == true else {
            enqueue(.error(runId: runID, code: .projectUnavailable), linkID: linkID); return
        }
        guard let startRun else { enqueue(.error(runId: runID, code: .deviceOff), linkID: linkID); return }
        guard !runs.values.contains(where: {
            $0.linkID == linkID && $0.project == project && $0.chatID == chatID
        }) else {
            enqueue(.error(runId: runID, code: .runBusy), linkID: linkID); return
        }
        guard link.admittedRuns.count < 4096 else { quarantine(linkID); return }
        guard (try? change({ $0.links[linkID]?.admittedRuns.insert(runID) })) != nil else { return }
        // A colon cannot appear in a wire identifier, so this cannot collide with a legacy key.
        let mappingKey = project + ":" + chatID
        let mappedThread = link.threads[mappingKey]
        let request = NativePhoneRunRequest(id: runID, chatID: chatID, projectID: project, mode: mode,
                                            prompt: prompt, threadID: mappedThread,
                                            legacyThreadID: mappedThread == nil ? link.threads[chatID] : nil,
                                            linkID: linkID, modelID: modelID)
        let key = RunKey(linkID: linkID, id: runID)
        let current = Run(key: key, project: project, chatID: chatID, mode: mode)
        runs[key] = current
        current.task = Task { [weak self, weak current] in
            guard let self, let current else { return }
            await self.refreshProjects()
            guard self.runs[key] === current else { return }
            guard self.mayUse(project: project, mode: mode) else {
                self.rejectRun(current, failure: .init(.projectUnavailable))
                return
            }
            if let modelID, self.loadModels?().models.contains(where: { $0.id == modelID }) != true {
                self.rejectRun(current, failure: .init(.modelUnavailable))
                return
            }

            let valid: @MainActor () -> Bool = { [weak self, weak current] in
                guard let self, let current, !Task.isCancelled else { return false }
                return self.runs[key] === current &&
                    self.mayUse(project: project, mode: mode) && self.linkCanContinue(linkID)
            }
            do {
                let handle = try await startRun(request, valid)
                guard valid() else {
                    handle.stop()
                    self.complete(current, reason: .stopped, cancel: true)
                    return
                }
                guard !self.runs.values.contains(where: { $0.handle?.threadID == handle.threadID }) else {
                    handle.stop()
                    throw NativePhoneRunAdmissionError(.runBusy)
                }
                if let modelID, self.loadModels?().models.contains(where: { $0.id == modelID }) != true {
                    handle.stop()
                    throw NativePhoneRunAdmissionError(.modelUnavailable)
                }
                do {
                    try self.change { state in
                        state.links[linkID]?.threads[mappingKey] = handle.threadID
                        if state.links[linkID]?.threads[chatID] == handle.threadID {
                            state.links[linkID]?.threads.removeValue(forKey: chatID)
                        }
                    }
                }
                catch { handle.stop(); return }
                do { try handle.begin() }
                catch {
                    if modelID != nil, self.state?.links[linkID]?.threads[mappingKey] == handle.threadID {
                        // An explicit route can disappear during the final admission check.
                        // Keep the previous chat binding if the prepared handle never starts.
                        try? self.change { state in
                            state.links[linkID]?.threads[mappingKey] = mappedThread
                            if link.threads[chatID] == handle.threadID {
                                state.links[linkID]?.threads[chatID] = handle.threadID
                            }
                        }
                    }
                    handle.stop()
                    throw error
                }
                current.handle = handle
                self.runAdmissionNotice = nil
                self.visibleRuns.append(.init(id: runID, phoneName: self.state?.links[linkID]?.name ?? "Phone",
                                              threadID: handle.threadID, modelName: handle.modelName))
                self.enqueue(.started(runId: runID), linkID: linkID)
                for await event in handle.events {
                    guard valid() else { break }
                    self.receiveRunEvent(event, from: current)
                }
                self.complete(current, reason: valid() ? .failed : .stopped, cancel: true)
            } catch let failure as NativePhoneRunAdmissionError {
                self.rejectRun(current, failure: failure)
            } catch {
                self.rejectRun(current, failure: .init(.deviceOff))
            }
        }
    }

    private func rejectRun(_ current: Run, failure: NativePhoneRunAdmissionError) {
        guard runs[current.key] === current else { return }
        runs[current.key] = nil
        current.task = nil
        if let notice = failure.localNotice { runAdmissionNotice = notice }
        enqueueRunError(runID: current.id, code: failure.reason, linkID: current.linkID)
    }

    private func enqueueRunError(runID: String, code: NativeDeviceLinkBody.ErrorCode, linkID: String) {
        // Phones without model negotiation only understand the original error codes.
        let requiresNegotiation = code == .modelUnavailable || code == .startExpired
        let compatibleCode = requiresNegotiation && state?.links[linkID]?.supportsModels != true ? .deviceOff : code
        enqueue(.error(runId: runID, code: compatibleCode), linkID: linkID)
    }

    private func receiveRunEvent(_ event: NativePhoneRunEvent, from current: Run) {
        switch event {
        case .reply(let text):
            current.pendingReply += text
            if current.pendingReply.utf8.count > 256 * 1024 {
                current.pendingReply = ""
                complete(current, reason: .failed, cancel: true)
                return
            }
            if current.replyTask == nil {
                current.replyTask = Task { [weak self, weak current] in
                    guard let self else { return }
                    do { try await self.sleep(.milliseconds(1600)) } catch { return }
                    guard let current, self.runs[current.key] === current else { return }
                    self.flushReply(current)
                }
            }
        case .approval(let nativeID, let summary):
            guard state?.approvals.contains(where: {
                $0.nativeID == nativeID && $0.linkID == current.linkID && $0.runID == current.id
            }) != true else { return }
            let id = UUID()
            let deadline = now() + 600_000
            let approval = Approval(id: id, nativeID: nativeID, linkID: current.linkID, runID: current.id, deadline: deadline)
            guard (try? change({ $0.approvals.append(approval) })) != nil else { return }
            enqueue(.approval(runId: current.id, approvalId: id.uuidString.lowercased(),
                              summary: Self.wireText(summary, limit: 4_096), deadline: deadline),
                    linkID: current.linkID)
            guard runs[current.key] === current else { return }
            current.approvalTasks[id] = Task { [weak self, weak current] in
                guard let self else { return }
                do { try await self.sleep(.milliseconds(max(0, deadline - self.now()))) } catch { return }
                guard let current, self.runs[current.key] === current else { return }
                _ = self.reserveDecision(key: current.key, approvalID: id, requested: false, fromPhone: true)
            }
        case .approvalEnded(let nativeID, let allow):
            guard let pending = state?.approvals.first(where: {
                $0.nativeID == nativeID && $0.linkID == current.linkID && $0.runID == current.id
            }) else { return }
            current.approvalTasks.removeValue(forKey: pending.id)?.cancel()
            guard (try? change({ $0.approvals.removeAll(where: { $0 == pending }) })) != nil else { return }
            enqueue(.approvalResult(runId: current.id, approvalId: pending.id.uuidString.lowercased(), allow: allow),
                    linkID: current.linkID)
        case .finished(let reason):
            complete(current, reason: reason, cancel: false)
        }
    }

    private func reserveDecision(key: RunKey, approvalID: UUID, requested: Bool, fromPhone: Bool) -> Bool {
        guard let current = runs[key], let handle = current.handle,
              let index = state?.approvals.firstIndex(where: {
                  $0.id == approvalID && $0.linkID == key.linkID && $0.runID == key.id && $0.choice == nil
              }), let approval = state?.approvals[index] else { return false }
        let allow = requested && now() < approval.deadline && mayUse(project: current.project, mode: current.mode)
        guard (try? change({ $0.approvals[index].choice = allow })) != nil else { return false }
        current.approvalTasks.removeValue(forKey: approvalID)?.cancel()
        if fromPhone || requested != allow { handle.decide(approval.nativeID, allow) }
        return !fromPhone && requested == allow
    }

    private func complete(_ current: Run, reason: NativeDeviceLinkBody.FinishReason, cancel: Bool) {
        guard runs[current.key] === current else { return }
        runs[current.key] = nil
        if let handle = current.handle {
            visibleRuns.removeAll { $0.threadID == handle.threadID }
            if cancel { handle.stop() }
        }
        current.task?.cancel()
        current.task = nil
        current.approvalTasks.values.forEach { $0.cancel() }
        current.approvalTasks.removeAll()
        flushReply(current)
        let pending = state?.approvals.filter { $0.linkID == current.linkID && $0.runID == current.id } ?? []
        if !pending.isEmpty {
            try? change { $0.approvals.removeAll(where: { pending.contains($0) }) }
            for item in pending {
                enqueue(.approvalResult(runId: current.id, approvalId: item.id.uuidString.lowercased(), allow: false),
                        linkID: current.linkID)
            }
        }
        enqueue(.finished(runId: current.id, reason: reason), linkID: current.linkID)
    }

    private func flushReply(_ current: Run) {
        current.replyTask?.cancel()
        current.replyTask = nil
        var chunk = ""
        let pendingReply = current.pendingReply
        current.pendingReply = ""
        for scalar in pendingReply.unicodeScalars where Self.allowedText(scalar) {
            let next = String(scalar)
            if chunk.utf8.count + next.utf8.count > 4096 {
                enqueue(.reply(runId: current.id, text: chunk), linkID: current.linkID)
                chunk = ""
            }
            chunk += next
        }
        if !chunk.isEmpty { enqueue(.reply(runId: current.id, text: chunk), linkID: current.linkID) }
    }

    static func wireText(_ text: String, limit: Int) -> String {
        var result = ""
        for scalar in text.unicodeScalars where allowedText(scalar) {
            let next = String(scalar)
            guard result.utf8.count + next.utf8.count <= limit else { break }
            result += next
        }
        return result.isEmpty ? "Project tool review" : result
    }

    static func allowedText(_ scalar: UnicodeScalar) -> Bool {
        scalar.value >= 32 || [9, 10, 13].contains(scalar.value)
    }
}
