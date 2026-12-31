import CryptoKit
import Foundation
import FusionCore
import Observation

@MainActor
struct NativePhoneRunRequest {
    let id: String
    let chatID: String
    let linkID: String
    let projectID: String?
    let mode: NativeDeviceLinkMode
    let prompt: String
    let threadID: UUID?
    let legacyThreadID: UUID?
    let modelID: String?
    /// The device chose `threadID` from the library list. Without that chat, nothing starts.
    let namesChat: Bool
    let historyOriginScope: NativeLinkedPhoneOrigin.Scope?
    let allowsReviewedDelete: Bool
    let createsProjectlessChat: Bool

    init(id: String, chatID: String, projectID: String?, mode: NativeDeviceLinkMode,
         prompt: String, threadID: UUID?, legacyThreadID: UUID? = nil, linkID: String = "", modelID: String? = nil,
         namesChat: Bool = false, historyOriginScope: NativeLinkedPhoneOrigin.Scope? = nil,
         allowsReviewedDelete: Bool = false, createsProjectlessChat: Bool = false) {
        self.namesChat = namesChat
        self.historyOriginScope = historyOriginScope
        self.allowsReviewedDelete = allowsReviewedDelete
        self.createsProjectlessChat = createsProjectlessChat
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
    var detachFromMac: (@MainActor () -> Void)? = nil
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
        let isEligible: Bool

        init(id: String, name: String, isAllowed: Bool, isEligible: Bool = true) {
            self.id = id
            self.name = name
            self.isAllowed = isAllowed
            self.isEligible = isEligible
        }
    }

    static let maximumSharedProjects = 48

    struct ProjectSharingSnapshot: Equatable {
        let profileID: LocalProfileID
        let savedIDs: Set<String>
        let canAddProject: Bool
        fileprivate let bindingID: UUID
        fileprivate let credential: NativeCredentialKey?
        fileprivate let account: NativeAccountKey?
    }
    struct PairingPresentation: Identifiable, Equatable {
        let id: String
        var qrPayload: String?
        var identityQRPayload: String? = nil
        var code: String?
        var expiresAt: Date?
        var words: [String] = []
        var isLockedOut = false
        var wordsConfirmed = false
    }
    enum PairingFailure: Equatable {
        case limit, locked, expired, unreachable, phoneDidNotFinish, couldNotStart, verification, permissionRequired

        var message: String {
            switch self {
            case .limit: "Too many pairing attempts in progress. Wait a few minutes or cancel the others."
            case .locked: "Too many failed attempts."
            case .expired: "That code expired. Start again."
            case .unreachable: "Couldn't reach Fusion. Try again."
            case .phoneDidNotFinish: "Your phone didn't finish linking. Start again."
            case .couldNotStart: "Couldn't start pairing. Try again."
            case .verification: "Pairing could not be verified."
            case .permissionRequired: "Linking needs your permission. Try again to approve linked phones in your browser."
            }
        }
    }

    enum PeerPresence: Equatable {
        case unknown, offline, online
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

    /// Reads the chats and folders for the library list of linked devices.
    struct Library {
        /// False until this Mac may show its chat titles on linked devices.
        let isReady: @MainActor () -> Bool
        /// Resolves only the given shared folders. Nil when the chats cannot be read now.
        let load: @MainActor (Set<String>) async -> NativeLinkedLibraryCatalog.Sources?
        /// Whether a person has seen on this Mac that linked devices show chats.
        var wasExplained: @MainActor () -> Bool = { true }
        var explain: @MainActor () -> Void = {}
        var historyVersion: (@MainActor (UUID) -> NativeLinkedHistoryMessage.Version?)? = nil
        var readHistory: (@MainActor (UUID, NativeLinkedHistoryMessage.Version, NativeChatLogicalHistoryPageCursor?) async throws
            -> NativeChatLogicalHistoryPage)? = nil

        static let none = Self(isReady: { false }, load: { _ in nil })
    }

    typealias StartRun = @MainActor (NativePhoneRunRequest, @escaping @MainActor () -> Bool) async throws -> NativePhoneRunHandle

    private struct DeviceIdentityKey: Hashable {
        let origin: String
        let accountBinding: String
        let identity: String
        let owner: LocalProfileID?
    }

    private struct Replacement: Codable {
        let id: String
        let origin: String
        let account: String
        let owner: LocalProfileID?
        let peerKey: String
        var cancelled = false
    }

    private enum LinkQuarantineReason: String, Codable {
        case storageUncertain, outboundFailure
    }

    private struct Link: Codable {
        let material: NativeDeviceLinkMaterial
        var session: UUID
        var date: Date
        var lastSeen: Date?
        var replacement: Replacement?
        var localOwner: LocalProfileID?
        var attachmentPinned: Bool?
        var quarantined: Bool?
        var quarantineReason: LinkQuarantineReason?
        var receiveIssue: NativeDeviceLinkReceiveIssue?
        var receiveRecovery: NativeDeviceLinkReceiveRecovery?
        var name = "Phone"
        var confirmed = false
        var proof: String?
        var proofSent = false
        var sendCounter: UInt64 = 1
        var receiveCounter: UInt64 = 1
        var supportsModels: Bool?
        var lastComputerNameDigest: Data?
        var receivedDigests: [Data] = []
        var outbox: [String] = []
        /// Numbers used up by pages that did not arrive, since the last message that did.
        var lostPages: Int?
        var admittedRuns: Set<String> = []
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        /// A confirmed terminal can leave the outbox before a repeated Stop arrives.
        var macTerminalRuns: Set<String>?
        var macWithdrawnRuns: Set<String>?
        #endif
        var threads: [String: UUID] = [:]

        var canVerifyForReceive: Bool {
            quarantined != true || (quarantineReason == nil && sendCounter < .max)
        }

        var outboxHasCapacity: Bool {
            outbox.count < 64 && outbox.reduce(0, { $0 + $1.utf8.count }) < 400_000
        }
        /// Reply text leaves places free. A start, an approval and an error still fit behind it.
        func hasRoom(for body: NativeDeviceLinkBody) -> Bool {
            switch body {
            case .reply: outbox.count < 48 && outboxHasCapacity
            case .started, .finished, .approval, .approvalResult, .error: outbox.count < 256
            default: outboxHasCapacity
            }
        }

        init(material: NativeDeviceLinkMaterial, session: UUID, date: Date, lastSeen: Date? = nil,
             localOwner: LocalProfileID? = nil, attachmentPinned: Bool? = nil, quarantined: Bool? = nil,
             name: String = "Phone", confirmed: Bool = false, proof: String? = nil, proofSent: Bool = false,
             sendCounter: UInt64 = 1, receiveCounter: UInt64 = 1, supportsModels: Bool? = nil,
             receivedDigests: [Data] = [], outbox: [String] = [], admittedRuns: Set<String> = [],
             threads: [String: UUID] = [:]) {
            self.material = material
            self.session = session
            self.date = date
            self.lastSeen = lastSeen
            self.localOwner = localOwner
            self.attachmentPinned = attachmentPinned
            self.quarantined = quarantined
            self.name = name
            self.confirmed = confirmed
            self.proof = proof
            self.proofSent = proofSent
            self.sendCounter = sendCounter
            self.receiveCounter = receiveCounter
            self.supportsModels = supportsModels
            self.receivedDigests = receivedDigests
            self.outbox = outbox
            self.admittedRuns = admittedRuns
            self.threads = threads
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            material = try c.decode(NativeDeviceLinkMaterial.self, forKey: .material)
            session = try c.decode(UUID.self, forKey: .session)
            date = try c.decode(Date.self, forKey: .date)
            lastSeen = try c.decodeIfPresent(Date.self, forKey: .lastSeen)
            replacement = try c.decodeIfPresent(Replacement.self, forKey: .replacement)
            localOwner = try c.decodeIfPresent(LocalProfileID.self, forKey: .localOwner)
            attachmentPinned = try c.decodeIfPresent(Bool.self, forKey: .attachmentPinned)
            quarantined = try c.decodeIfPresent(Bool.self, forKey: .quarantined)
            quarantineReason = try c.decodeIfPresent(LinkQuarantineReason.self, forKey: .quarantineReason)
            receiveIssue = try c.decodeIfPresent(NativeDeviceLinkReceiveIssue.self, forKey: .receiveIssue)
            receiveRecovery = try c.decodeIfPresent(NativeDeviceLinkReceiveRecovery.self, forKey: .receiveRecovery)
            name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Phone"
            confirmed = try c.decodeIfPresent(Bool.self, forKey: .confirmed) ?? false
            proof = try c.decodeIfPresent(String.self, forKey: .proof)
            proofSent = try c.decodeIfPresent(Bool.self, forKey: .proofSent) ?? false
            sendCounter = try c.decodeIfPresent(UInt64.self, forKey: .sendCounter) ?? 1
            receiveCounter = try c.decodeIfPresent(UInt64.self, forKey: .receiveCounter) ?? 1
            supportsModels = try c.decodeIfPresent(Bool.self, forKey: .supportsModels)
            lastComputerNameDigest = try c.decodeIfPresent(Data.self, forKey: .lastComputerNameDigest)
            receivedDigests = try c.decodeIfPresent([Data].self, forKey: .receivedDigests) ?? []
            outbox = try c.decodeIfPresent([String].self, forKey: .outbox) ?? []
            lostPages = try c.decodeIfPresent(Int.self, forKey: .lostPages)
            admittedRuns = try c.decodeIfPresent(Set<String>.self, forKey: .admittedRuns) ?? []
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            macTerminalRuns = try c.decodeIfPresent(Set<String>.self, forKey: .macTerminalRuns)
            macWithdrawnRuns = try c.decodeIfPresent(Set<String>.self, forKey: .macWithdrawnRuns)
            #endif
            threads = try c.decodeIfPresent([String: UUID].self, forKey: .threads) ?? [:]
        }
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
    private struct MacInboxItem: Codable {
        let digest: Data
        var body: String?
        var expiredRunID: String?
    }

    private struct State: Codable {
        let identity: Data
        var signingIdentity: Data?
        var owner: LocalProfileID?
        var enabled = false
        var enabledAccount: NativeAccountKey?
        var ceiling = NativeDeviceLinkMode.askForApproval
        var projects: Set<String> = []
        var links: [String: Link] = [:]
        var revocations: [Revocation] = []
        var approvals: [Approval] = []
        var issuedOffers: [String: IssuedOffer]?
        var macInbox: [MacInboxItem]?
        var macAdmissions: [Data]?

        init(identity: Data, signingIdentity: Data? = nil, owner: LocalProfileID? = nil,
             enabled: Bool = false, ceiling: NativeDeviceLinkMode = .askForApproval,
             projects: Set<String> = [], links: [String: Link] = [:],
             revocations: [Revocation] = [], approvals: [Approval] = [],
             issuedOffers: [String: IssuedOffer]? = nil) {
            self.identity = identity
            self.signingIdentity = signingIdentity
            self.owner = owner
            self.enabled = enabled
            self.ceiling = ceiling
            self.projects = projects
            self.links = links
            self.revocations = revocations
            self.approvals = approvals
            self.issuedOffers = issuedOffers
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            identity = try c.decode(Data.self, forKey: .identity)
            signingIdentity = try c.decodeIfPresent(Data.self, forKey: .signingIdentity)
            owner = try c.decodeIfPresent(LocalProfileID.self, forKey: .owner)
            enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
            enabledAccount = try c.decodeIfPresent(NativeAccountKey.self, forKey: .enabledAccount)
            ceiling = try c.decodeIfPresent(NativeDeviceLinkMode.self, forKey: .ceiling) ?? .askForApproval
            projects = try c.decodeIfPresent(Set<String>.self, forKey: .projects) ?? []
            links = try c.decodeIfPresent([String: Link].self, forKey: .links) ?? [:]
            revocations = try c.decodeIfPresent([Revocation].self, forKey: .revocations) ?? []
            approvals = try c.decodeIfPresent([Approval].self, forKey: .approvals) ?? []
            issuedOffers = try c.decodeIfPresent([String: IssuedOffer].self, forKey: .issuedOffers)
            macInbox = try c.decodeIfPresent([MacInboxItem].self, forKey: .macInbox)
            macAdmissions = try c.decodeIfPresent([Data].self, forKey: .macAdmissions)
        }
    }
    private struct RunKey: Hashable {
        let linkID: String
        let id: String
    }

    private final class Run {
        let key: RunKey
        let project: String?
        let chatID: String
        let mode: NativeDeviceLinkMode
        var handle: NativePhoneRunHandle?
        var task: Task<Void, Never>?
        var approvalTasks: [UUID: Task<Void, Never>] = [:]
        /// Text that is not sealed yet. It leaves here only once the outbox has it.
        var pendingReply = ""
        /// Set when the run ended. These follow its last text.
        var closing: [NativeDeviceLinkBody]?
        var lastTurn = 0

        init(key: RunKey, project: String?, chatID: String, mode: NativeDeviceLinkMode) {
            self.key = key
            self.project = project
            self.chatID = chatID
            self.mode = mode
        }

        var linkID: String { key.linkID }
        var id: String { key.id }
        var wasStopped: Bool { closing?.contains(.finished(runId: id, reason: .stopped)) == true }
    }
    private enum HostError: Error { case unavailable, wrongScope, counterExhausted, queueFull, attachmentMoved }

    private struct ReceiveReplay {
        struct Delivery {
            let id: String
            let wire: String
        }

        static let limit = 64
        static let wait: Duration = .seconds(30)
        let deadline: ContinuousClock.Instant
        var expiry: Task<Void, Never>?
        var waiting: [UInt64: Delivery] = [:]
    }

    private struct ReceiveStorageRecovery {
        let record: Data
        let linkID: String
        let relay: any NativeDeviceLinkRelaying
        let owner: LocalProfileID
        let grant: UUID?
        let sharingBinding: UUID
        let quarantinedDigests: Set<String>
        let supportsProjectless: Bool
        let supportsProjectlessCatalog: Bool
    }

    private(set) var isEnabled = false
    private(set) var isEnabling = false
    private(set) var isRequestingPairingConsent = false
    private(set) var pendingUnlinkCount = 0
    var needsLinkConsent: Bool {
        isEnabled && connection?.hostedSession?.advertisesDeviceLink == true &&
            connection?.hostedSession?.canUseDeviceLinkRelay == false
    }
    private(set) var ceiling = NativeDeviceLinkMode.askForApproval
    private(set) var availableProjects: [ProjectChoice] = []
    private(set) var unavailableSharedProjects: [ProjectChoice] = []
    private(set) var presentedProjectSharing: ProjectSharingSnapshot?
    private(set) var phones: [Phone] = []
    private(set) var pairingState = PairingState.idle
    private(set) var relinkNotice: String?
    /// Stays until it is closed, also after it was seen. It does not come back after a restart.
    private(set) var showsLibraryNote = false
    /// The pairing attempts whose sheet showed what the new device will see.
    @ObservationIgnored private var explainedOffers: Set<String> = []
    @ObservationIgnored private var relinkNoticeTask: Task<Void, Never>?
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
    @ObservationIgnored private let names: NativeDeviceLinkNames?
    @ObservationIgnored private let now: () -> Int64
    @ObservationIgnored private let sleep: (Duration) async throws -> Void
    @ObservationIgnored private let unitRandom: @Sendable () -> Double
    @ObservationIgnored private var streamBackoff: NativeDeviceLinkReconnectBackoff
    @ObservationIgnored private var state: State?
    @ObservationIgnored private var persisted: Data?
    @ObservationIgnored private var secureStateLost = false
    @ObservationIgnored private var receiveStorageRecovery: Task<Void, Never>?
    @ObservationIgnored private var ceremony: NativeDeviceLinkPairing?
    @ObservationIgnored private weak var connection: NativeConnectionStore?
    #if !FUSION_RELEASE_BUILD && (FUSION_VISUAL_QA_PROFILE || DEBUG)
    @ObservationIgnored private var isPreview = false
    #endif
    @ObservationIgnored private var isFixture = false
    @ObservationIgnored private var profileID: LocalProfileID?
    @ObservationIgnored private var grantID: UUID?
    @ObservationIgnored private var relay: (any NativeDeviceLinkRelaying)?
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var listenerID = UUID()
    @ObservationIgnored private var connected = false
    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    struct MacApplicationScope: Equatable {
        let linkID: String
        let binding: NativeDeviceLinkBinding
        let localKey: String
        let peerKey: String
    }

    private struct MacApplication {
        let scope: MacApplicationScope
        let actions: NativeMacRemoteActions
        let isCurrent: @MainActor () -> Bool
        let write: @MainActor (NativeDeviceLinkBody, UInt64?, @escaping @MainActor () -> Bool) async throws -> Void
    }

    @ObservationIgnored private var macApplication: MacApplication?
    @ObservationIgnored private var macInboxTask: Task<Void, Never>?
    @ObservationIgnored private var unsentMacCatalog: [UInt64: NativeDeviceLinkBody] = [:]
    @ObservationIgnored private var macCatalogEpoch = UUID()
    #endif
    @ObservationIgnored private var verifiedLinks: Set<String> = []
    private var peerPresenceByLink: [String: PeerPresence] = [:]
    /// Links whose device was reported away. Unlike the presence above, this outlives this Mac's own
    /// stream, which the server ends every minute.
    @ObservationIgnored private var awayLinks: Set<String> = []
    @ObservationIgnored private var awayTimeout: Task<Void, Never>?
    @ObservationIgnored private var attachingLinks: [String: UUID] = [:]
    @ObservationIgnored private var receiveFailures: [String: NativeDeviceLinkReceiveFailures] = [:]
    @ObservationIgnored private var receiveReplayCandidates: Set<String> = []
    @ObservationIgnored private var receiveReplays: [String: ReceiveReplay] = [:]
    @ObservationIgnored private var phoneReceiveWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    @ObservationIgnored private var streamID = UUID()
    @ObservationIgnored private var offering: Task<Void, Never>?
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var replacement: Replacement?
    @ObservationIgnored private var ceremonyRequested = false
    @ObservationIgnored private var pairingRequest = UUID()
    @ObservationIgnored private var activePairingOffer: (id: String, expiresAt: Int64)?
    @ObservationIgnored private var retriedOfferAfterReconnect = false
    @ObservationIgnored private var timedOutPairingID: String?
    @ObservationIgnored private var pairingDigests: [Data] = []
    @ObservationIgnored private var projectNames: [String: String] = [:]
    @ObservationIgnored private var unavailableProjectNames: [String: String] = [:]
    /// Every folder that is still remembered. Nil when the last read failed.
    @ObservationIgnored private var rememberedProjectIDs: Set<String>?
    /// Projects of the runs since the app started. A saved queue does not name them.
    @ObservationIgnored private var runProjects: [RunKey: String] = [:]
    @ObservationIgnored private var projectSharingBindingID = UUID()
    @ObservationIgnored private var projectSharingBoundCredential: NativeCredentialKey?
    @ObservationIgnored private var projectsRequest = UUID()
    @ObservationIgnored private var projectRefresh: Task<Void, Never>?
    @ObservationIgnored private var loadProjects: (@MainActor () async throws -> [ProjectChoice])?
    @ObservationIgnored private var loadModels: (@MainActor () -> ModelCatalog)?
    @ObservationIgnored private var startRun: StartRun?
    @ObservationIgnored private var library = Library.none
    /// Only links whose device asked for the library list. Any other device would not understand its messages.
    @ObservationIgnored private var libraryFeeds: [String: NativeLinkedLibraryFeed] = [:]
    @ObservationIgnored private var changedLibraryFeeds: Set<String> = []
    @ObservationIgnored private var libraryTimers: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var stoppedDeliveryTimeout: Task<Void, Never>?
    @ObservationIgnored var endChatAccess: (@MainActor (NativePhoneChatAccessEnd) -> Void)?
    @ObservationIgnored var relayFactory: (@MainActor (NativeHostedSession) -> (any NativeDeviceLinkRelaying)?)?
    @ObservationIgnored private var runs: [RunKey: Run] = [:]
    @ObservationIgnored private var sendTasks: [String: Task<Void, Never>] = [:]
    /// Ended runs whose last text still waits for room in the outbox.
    @ObservationIgnored private var finishingRuns: [Run] = []
    @ObservationIgnored private var replyTimers: [String: Task<Void, Never>] = [:]
    // Phone capability belongs to the authorized link, independent of this Mac’s stream.
    @ObservationIgnored private var projectlessPeers: Set<String> = []
    @ObservationIgnored private var projectlessCatalogPeers: Set<String> = []
    /// A confirmed link must explicitly negotiate history before any read.
    @ObservationIgnored private var historyPeers: [String: HistoryProbe] = [:]
    @ObservationIgnored private var historyCursors: [String: HistoryCursor] = [:]

    private struct HistoryProbe: Equatable {
        let identity = UUID()
        let time: Int64
        let includesOrigin: Bool
    }

    private enum HistoryScope: Equatable {
        case project(String)
        case projectless
    }

    private struct HistoryCursor {
        let token: String
        let scope: HistoryScope
        let query: NativeLinkedHistoryMessage.Query
        let version: NativeLinkedHistoryMessage.Version
        let position: NativeLinkedHistoryMessage.Position
    }

    @ObservationIgnored var sendsEarlierMessages = true
    @ObservationIgnored private var pages: [String: Page] = [:]
    /// The other device looks at most 64 numbers ahead.
    private static let maximumLostPages = 32

    private struct Page {
        let id = UUID()
        let scope: HistoryScope
        let read: @MainActor () async throws -> NativeDeviceLinkBody?
        var isCurrent: @MainActor () -> Bool = { true }
        var completed: @MainActor (Bool) -> Void = { _ in }
        var offeredToken: String?
        var followUp: NativeLinkedHistoryMessage.Query?
        var task: Task<Void, Never>?
    }
    /// Links whose wait is over. Their next piece is sealed as soon as the previous frame left.
    @ObservationIgnored private var replyIsDue: Set<String> = []
    @ObservationIgnored private var replyTurn = 0
    /// Doubles when the relay is over its limit. Other Macs of the account share that limit.
    @ObservationIgnored private var replySlowdown = 1
    @ObservationIgnored private var replySlowdownChanged: Int64 = 0
    @ObservationIgnored private var traffic: [String: NativeDeviceLinkTraffic] = [:]
    /// The waits after a refusal. A short message ends the wait of its link.
    @ObservationIgnored private var refusalWaits: [String: Task<Void, any Error>] = [:]
    @ObservationIgnored private var revocationTask: Task<Void, Never>?
    @ObservationIgnored private var enableRequest = UUID()

    init(storage: any NativeDeviceLinkSecretStorage = KeychainNativeDeviceLinkSecretStorage(),
         localSuppression: UserDefaults? = nil, names: NativeDeviceLinkNames? = nil,
         now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) },
         sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         unitRandom: @escaping @Sendable () -> Double = { Double.random(in: 0...1) }) {
        self.storage = storage
        self.localSuppression = localSuppression
        self.names = names
        self.now = now
        self.sleep = sleep
        self.unitRandom = unitRandom
        self.streamBackoff = NativeDeviceLinkReconnectBackoff(unitRandom: unitRandom)
        names?.onChange = { [weak self] in self?.verifiedLinks.forEach { self?.publishComputerName($0) } }
    }

    func bind(connection: NativeConnectionStore, profileID: LocalProfileID?,
              projects: @escaping @MainActor () async throws -> [ProjectChoice],
              models: @escaping @MainActor () -> ModelCatalog = { .empty },
              library: Library = .none,
              start: @escaping StartRun) {
        self.library = library
        let credential = connection.connected?.credentialKey
        if self.profileID != profileID || self.connection !== connection || projectSharingBoundCredential != credential {
            stopReceiveStorageRecovery()
            projectSharingBindingID = UUID()
            projectSharingBoundCredential = credential
        }
        if self.profileID != profileID {
            suspendConnection()
            endLibraryFeeds()
            self.profileID = profileID
            enableRequest = UUID()
            isEnabling = false
            projectNames = [:]
            unavailableProjectNames = [:]
            rememberedProjectIDs = nil
            showsLibraryNote = false
            explainedOffers = []
            availableProjects = []
            unavailableSharedProjects = []
            presentedProjectSharing = nil
        }
        self.connection = connection
        loadProjects = projects
        loadModels = models
        startRun = start
        guard let profileID else { isEnabled = false; phones = []; pendingUnlinkCount = 0; return }
        guard connection.hostedSession?.advertisesDeviceLink == true else {
            if presentedAccount != nil {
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
                    state.enabledAccount = nil
                    state.ceiling = .askForApproval
                    state.projects.removeAll()
                    state.approvals.removeAll()
                }
            }
        } catch {
            statusMessage = "Secure storage is unavailable."
            return
        }
        if state?.enabledAccount == nil, let account = presentedAccount, hasEnabledIntent(for: account) {
            try? change { $0.enabledAccount = account }
        }
        refreshPresentation()
        refreshAuthorization()
    }

    func wantsDeviceLinkConsent(for account: NativeAccountKey) -> Bool {
        guard profileID != nil else { return false }
        do { try loadState(createIfMissing: false) } catch { return false }
        return hasEnabledIntent(for: account)
    }

    private var presentedAccount: NativeAccountKey? {
        if let session = connection?.connected, connection?.hostedSession?.credentialKey == session.credentialKey {
            return session.key
        }
        return connection?.serverEndedAccount
    }

    private func hasEnabledIntent(for account: NativeAccountKey) -> Bool {
        guard let state, !secureStateLost, state.enabled,
              profileID != nil, state.owner == profileID else { return false }
        let binding = NativeDeviceLinkRelay.accountBinding(for: account)
        if let saved = state.enabledAccount {
            return NativeDeviceLinkRelay.accountBinding(for: saved) == binding
        }
        // Build 500 saved the switch without its account. Only a saved link
        // or pending unlink for this owner establishes whose switch it was.
        let origin = account.issuer.rawValue
        return state.links.values.contains {
            $0.confirmed && ($0.localOwner ?? state.owner) == profileID &&
                $0.material.origin == origin && $0.material.accountBinding == binding
        } || state.revocations.contains {
            $0.attachForUnlink == true && $0.origin == origin && $0.account == binding
        }
    }

    func refreshProjects() async {
        if let projectRefresh { await projectRefresh.value; return }
        guard let loadProjects else { return }
        let request = UUID()
        projectsRequest = request
        let refresh = Task { [weak self] in
            let loaded = try? await loadProjects()
            let choices = loaded ?? []
            guard let self, !Task.isCancelled, self.projectsRequest == request else { return }
            self.projectRefresh = nil
            self.rememberedProjectIDs = loaded.map { Set($0.map(\.id)) }
            let previousNames = self.projectNames
            self.projectNames = Dictionary(choices.filter(\.isEligible).map { ($0.id, $0.name) },
                                           uniquingKeysWith: { first, _ in first })
            self.unavailableProjectNames = Dictionary(choices.filter { !$0.isEligible }.map { ($0.id, $0.name) },
                                                      uniquingKeysWith: { first, _ in first })
            self.refreshPresentation()
            for id in previousNames.keys where self.projectNames[id] == nil {
                self.endChatAccess?(.project(id))
            }
            // Pending admissions classify their own failed refresh without ever starting.
            for run in self.runs.values where run.handle != nil && !self.mayContinue(run) {
                self.complete(run, reason: .stopped, cancel: true)
            }
            if previousNames != self.projectNames { self.libraryMayHaveChanged() }
        }
        projectRefresh = refresh
        await refresh.value
    }

    func refreshAuthorization() {
        // The pending retry checks the same live grant before it restores routing.
        if receiveStorageRecovery != nil { return }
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
        stopReceiveStorageRecovery()
        enableRequest = UUID()
        runAdmissionNotice = nil
        let request = enableRequest
        if !enabled {
            isEnabling = false
            suppressResume()
            cancelPairing()
            try? change { $0.enabled = false }
            isEnabled = false
            endLibraryFeeds()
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
        guard let account = connection.connected?.key else { return }
        let owner = profileID
        isEnabling = true
        statusMessage = nil
        connection.authorizeDeviceLink { [weak self, weak connection] result in
            guard let self, self.enableRequest == request else { return }
            self.isEnabling = false
            guard connection === self.connection, self.profileID == owner,
                  connection?.connected?.key == account else { return }
            guard case .success = result, connection?.hostedSession?.deviceLinkRelay() != nil else {
                self.statusMessage = "Linked phones need account approval."
                return
            }
            do { try self.change { $0.enabled = true; $0.enabledAccount = account } }
            catch { return }
            self.localSuppression?.removeObject(forKey: Self.suppressResumeKey)
            _ = self.localSuppression?.synchronize()
            self.refreshAuthorization()
        }
    }

#if !FUSION_RELEASE_BUILD
    // The reference endpoint tests inject an already-authorized loopback session
    // and an in-memory vault. The app always goes through setEnabled.
    func useFixture(relay: any NativeDeviceLinkRelaying,
                    sharingOwner: LocalProfileID? = nil,
                    projects: @escaping @MainActor () async throws -> [ProjectChoice],
                    models: @escaping @MainActor () -> ModelCatalog = { .empty },
                    library: Library = .none,
                    start: @escaping StartRun) throws {
        self.library = library
        isFixture = true
        try loadState()
        if let sharingOwner {
            guard state?.owner == nil || state?.owner == sharingOwner else { throw HostError.wrongScope }
            profileID = sharingOwner
            projectSharingBindingID = UUID()
        }
        loadProjects = projects
        loadModels = models
        startRun = start
        try change {
            $0.enabled = true
            if let sharingOwner { $0.owner = sharingOwner }
        }
        connect(relay)
    }

    func disconnectFixture() {
        stopReceiveStorageRecovery()
        suspendConnection()
    }
#endif

    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    /// Used on a dedicated host instance whose storage belongs to the paired Mac
    /// application. The normal phone host and relay never adopt these records.
    func bindMacApplication(scope: MacApplicationScope, owner: LocalProfileID, peerName: String,
                            sharedProjects: Set<String>?, actions: NativeMacRemoteActions = .all,
                            isCurrent: @escaping @MainActor () -> Bool,
                            write: @escaping @MainActor (NativeDeviceLinkBody, UInt64?, @escaping @MainActor () -> Bool) async throws -> Void,
                            projects: @escaping @MainActor () async throws -> [ProjectChoice],
                            models: @escaping @MainActor () -> ModelCatalog, library: Library,
                            start: @escaping StartRun) throws {
        guard !isFixture, connection == nil, relay == nil, macApplication == nil, isCurrent(),
              (sharedProjects?.count ?? 0) <= Self.maximumSharedProjects else { throw HostError.wrongScope }
        try loadState()
        guard let state, state.owner == nil || state.owner == owner,
              state.links.keys.allSatisfy({ $0 == scope.linkID }) else { throw HostError.wrongScope }
        if let prior = state.links[scope.linkID] {
            guard prior.session == scope.binding.sessionID, prior.localOwner == owner,
                  hasScope(prior, binding: scope.binding, owner: owner),
                  prior.material.peerPublicKey == scope.peerKey,
                  prior.material.localPublicKey == scope.localKey,
                  prior.quarantined != true else { throw HostError.wrongScope }
        }

        let material: NativeDeviceLinkMaterial
        if let prior = state.links[scope.linkID] { material = prior.material }
        else {
            // These keys protect only the existing host outbox on disk. The peer
            // writer seals its own frame with the separately negotiated keys.
            material = try .init(origin: scope.binding.issuer.rawValue, accountBinding: scope.binding.accountBinding,
                linkId: scope.linkID, localPublicKey: scope.localKey, peerPublicKey: scope.peerKey,
                sendKey: NativeDeviceLinkCrypto.randomBytes(count: 32), receiveKey: NativeDeviceLinkCrypto.randomBytes(count: 32))
        }
        profileID = owner
        self.library = library
        loadProjects = projects
        loadModels = models
        startRun = start
        macApplication = .init(scope: scope, actions: actions, isCurrent: isCurrent, write: write)
        do {
            try change {
                $0.owner = owner
                $0.enabled = true
                if $0.links[scope.linkID] == nil {
                    $0.links[scope.linkID] = .init(material: material, session: scope.binding.sessionID,
                        date: Date(), localOwner: owner, name: peerName, confirmed: true)
                }
            }
            if let sharedProjects { try updateMacShares(sharedProjects) }
        } catch {
            macApplication = nil
            throw error
        }
        verifiedLinks.insert(scope.linkID)
        connected = true
        // Wait for the remote Mac's first application request before announcing
        // the computer name or offering any catalog data.
        awayLinks.insert(scope.linkID)
        drainMacInbox()
    }

    var macSharedProjectIDs: Set<String> {
        guard macApplication?.isCurrent() == true else { return [] }
        return state?.projects ?? []
    }

    func updateMacShares(_ projects: Set<String>) throws {
        guard macApplication?.isCurrent() == true, projects.count <= Self.maximumSharedProjects,
              let state else { throw HostError.wrongScope }
        let removed = state.projects.subtracting(projects)
        if !removed.isEmpty { _ = try removeSavedProjectShares(removed) }
        if state.projects != projects { try change { $0.projects = projects } }
        libraryMayHaveChanged()
    }

    func setMacApplicationOnline(_ online: Bool) {
        guard let mac = macApplication else { return }
        let id = mac.scope.linkID
        if online, mac.isCurrent() {
            connected = true
            peerPresenceByLink[id] = .online
            peerReturned(id)
            drainMacInbox()
            drain(id)
        } else {
            awayLinks.insert(id)
            peerPresenceByLink[id] = .offline
        }
    }

    func closeMacApplication(revoked: Bool) {
        guard let mac = macApplication else { return }
        invalidateUnsentMacCatalog()
        macInboxTask?.cancel()
        macInboxTask = nil
        for run in runs.values where run.linkID == mac.scope.linkID { disconnectMacRun(run) }
        if revoked {
            try? change {
                $0.macInbox = nil
                $0.macAdmissions = nil
                $0.enabled = false
            }
            removeLink(mac.scope.linkID, notifyRelay: false)
        } else {
            let unstarted = Set((state?.macInbox ?? []).compactMap { item -> String? in
                guard let body = item.body,
                      let parsed = try? NativeDeviceLinkBody.parse(NativeDeviceLinkWire.parseObject(Data(body.utf8)))
                else { return nil }
                switch parsed {
                case .start(let id, _, _, _, _, _), .startInChat(let id, _, _, _, _, _, _),
                     .startProjectless(let id, _, _, _, _, _): return id
                default: return nil
                }
            }).subtracting(state?.links[mac.scope.linkID]?.admittedRuns ?? [])
            if (try? change({ $0.macInbox = nil; $0.enabled = false })) != nil {
                for runID in unstarted.sorted() { enqueue(.finished(runId: runID, reason: .stopped), linkID: mac.scope.linkID) }
            }
        }
        closeTransport()
        macApplication = nil
    }

    /// The transport calls this synchronously before sending its receipt.
    func receiveMacApplication(_ opened: NativeDeviceLinkEnvelope.Opened, digest: Data) throws {
        guard let mac = macApplication, linkCanContinue(mac.scope.linkID),
              verifiedLinks.contains(mac.scope.linkID), digest.count == 32 else { throw HostError.wrongScope }
        if state?.macAdmissions?.contains(digest) == true { return }
        let item: MacInboxItem
        switch opened {
        case .message(let body) where body.originatesFromPhone:
            item = .init(digest: digest, body: try body.json())
        case .startExpired(let runID):
            item = .init(digest: digest, expiredRunID: runID)
        default: throw HostError.wrongScope
        }
        try change {
            var inbox = $0.macInbox ?? []
            guard inbox.count < 32,
                  inbox.reduce(item.body?.utf8.count ?? 0, { $0 + ($1.body?.utf8.count ?? 0) }) < 384_000 else {
                throw HostError.queueFull
            }
            inbox.append(item)
            $0.macInbox = inbox
            $0.macAdmissions = Array(($0.macAdmissions ?? []).suffix(127)) + [digest]
        }
        peerPresenceByLink[mac.scope.linkID] = .online
        peerReturned(mac.scope.linkID)
        publishComputerName(mac.scope.linkID)
        drainMacInbox()
    }

    private func drainMacInbox() {
        guard macInboxTask == nil, let id = macApplication?.scope.linkID, linkCanContinue(id) else { return }
        macInboxTask = Task { [weak self] in
            guard let self else { return }
            defer { self.macInboxTask = nil }
            while !Task.isCancelled, self.linkCanContinue(id), let first = self.state?.macInbox?.first {
                if let run = first.expiredRunID {
                    self.enqueue(.error(runId: run, code: .startExpired), linkID: id)
                } else if let body = first.body,
                          let parsed = try? NativeDeviceLinkBody.parse(NativeDeviceLinkWire.parseObject(Data(body.utf8))) {
                    // Keep a newer first-page read in the durable inbox while
                    // a previous page owns the single transport writer.
                    if case .history(.read) = parsed, self.pages[id] != nil { return }
                    await self.dispatch(parsed, linkID: id)
                }
                guard !Task.isCancelled, self.linkCanContinue(id), self.state?.macInbox?.first?.digest == first.digest,
                      (try? self.change({ $0.macInbox?.removeFirst() })) != nil else { return }
            }
        }
    }
    #endif

    func setCeiling(_ mode: NativeDeviceLinkMode) {
        if state == nil { try? loadState() }
        guard (try? change({ $0.ceiling = mode })) != nil else { return }
        for run in runs.values where run.mode.rank > mode.rank { complete(run, reason: .stopped, cancel: true) }
    }

    func setProjectAllowed(_ id: String, allowed: Bool) {
        guard projectNames[id] != nil else { return }
        // Shares of folders that are no longer remembered go with the next change.
        let forgotten = rememberedProjectIDs.map { (state?.projects ?? []).subtracting($0) } ?? []
        if allowed {
            try? change {
                $0.projects.subtract(forgotten)
                if $0.projects.count < Self.maximumSharedProjects { $0.projects.insert(id) }
            }
            libraryMayHaveChanged()
        } else {
            _ = try? removeSavedProjectShares(forgotten.union([id]))
        }
    }

    func projectSharingSnapshot() -> ProjectSharingSnapshot? {
        guard let profileID, let state, state.owner == profileID, !secureStateLost else { return nil }
        return .init(profileID: profileID, savedIDs: state.projects,
                     canAddProject: state.projects.count < Self.maximumSharedProjects, bindingID: projectSharingBindingID,
                     credential: connection?.connected?.credentialKey, account: presentedAccount)
    }

    @discardableResult
    func revokeSavedProjectShares(_ ids: Set<String>, matching snapshot: ProjectSharingSnapshot) throws -> Set<String> {
        guard projectSharingSnapshot() == snapshot else { throw HostError.wrongScope }
        return try removeSavedProjectShares(ids)
    }

    private func removeSavedProjectShares(_ ids: Set<String>) throws -> Set<String> {
        guard let state, !secureStateLost else { throw HostError.unavailable }
        let removed = state.projects.intersection(ids)
        guard !removed.isEmpty else { return [] }
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        invalidateUnsentMacCatalog()
        #endif
        var damaged: [String] = []
        try change {
            $0.projects.subtract(removed)
            for (id, link) in $0.links {
                #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
                if isMacApplication {
                    $0.links[id]?.macWithdrawnRuns = withdrawnMacRuns(for: link, removing: removed)
                }
                #endif
                if let outbox = outbox(of: link, id: id, without: removed) {
                    $0.links[id]?.outbox = outbox
                } else if link.quarantined != true {
                    // Its text could still leave. The link stays, but sends nothing more.
                    $0.links[id]?.quarantined = true
                    $0.links[id]?.quarantineReason = .outboundFailure
                    damaged.append(id)
                }
            }
        }
        damaged.forEach(pauseLink)
        withdrawFromLibraryFeeds(removed)
        // An in-flight grant lookup can outlast an off/on toggle. Invalidate its
        // probe even when the request has not yet resolved its specific grant.
        for link in Array(historyPeers.keys) { resetHistory(link) }
        for id in removed.sorted() {
            dropUnsentReplies(project: id)
            for run in runs.values where run.project == id {
                if isMacApplication { disconnectMacRun(run) }
                else { complete(run, reason: .stopped, cancel: true) }
            }
            endChatAccess?(.project(id))
        }
        return removed
    }

    func renamePhone(_ id: String, name: String) {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.utf8.count <= 96,
              !cleaned.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let link = state?.links[id], link.confirmed, isPresented(link) else { return }
        try? change { $0.links[id]?.name = cleaned }
    }

    func forgetPhone(_ id: String) {
        unlink(id)
    }

    func unlink(_ id: String) {
        stopReceiveStorageRecovery()
        guard let link = state?.links[id], link.confirmed, isPresented(link) else { return }
        removeLink(id, notifyRelay: true)
    }

    func beginPairing() {
        guard isEnabled, ceremony != nil else { return }
        dismissRelinkNotice()
        cancelPairing()
        ceremony?.resetFailures()
        retriedOfferAfterReconnect = false
        if needsLinkConsent {
            refreshAuthorization()
            requestPairingConsent()
        } else {
            beginOfferPreparation()
        }
    }

    func canPairAgain(_ phoneID: String) -> Bool {
        #if !FUSION_RELEASE_BUILD && (FUSION_VISUAL_QA_PROFILE || DEBUG)
        if isPreview, isEnabled, let phone = phones.first(where: { $0.id == phoneID }) {
            return phone.connectionStatus == .needsPairing ||
                (phone.connectionStatus == .offline &&
                 Double(now()) / 1_000 - (phone.lastSeenAt ?? phone.linkedAt).timeIntervalSince1970 > 86_400)
        }
        #endif
        guard authorizationIsCurrent(), let relay, let link = state?.links[phoneID],
              link.confirmed, isPresented(link), hasScope(link, over: relay),
              let phone = phones.first(where: { $0.id == phoneID }) else { return false }
        return phone.connectionStatus == .needsPairing ||
            (phone.connectionStatus == .offline &&
             Double(now()) / 1_000 - (link.lastSeen ?? link.date).timeIntervalSince1970 > 86_400)
    }

    @discardableResult
    func beginPairing(replacing phoneID: String) -> Bool {
        guard canPairAgain(phoneID), let link = state?.links[phoneID], ceremony != nil else { return false }
        beginPairing()
        guard isEnabled, ceremonyRequested else { return false }
        replacement = Replacement(id: phoneID, origin: link.material.origin,
                                  account: link.material.accountBinding,
                                  owner: link.localOwner ?? state?.owner, peerKey: link.material.peerPublicKey)
        return true
    }

    /// A sheet retry retains the selected phone; a fresh generic invitation does not.
    func restartPairing() {
        let target = replacement
        if let target, let state, !replacementIsCurrent(target, in: state) {
            cancelPairing()
            pairingState = .failed(.verification)
            return
        }
        beginPairing()
        if isEnabled, ceremonyRequested { replacement = target }
    }

    private func replacementIsCurrent(_ target: Replacement, in record: State) -> Bool {
        guard !target.cancelled, let old = record.links[target.id], old.confirmed,
              old.material.origin == target.origin, old.material.accountBinding == target.account,
              old.material.peerPublicKey == target.peerKey,
              (old.localOwner ?? record.owner) == target.owner,
              let relay, authorizationIsCurrent(), hasScope(old, over: relay) else { return false }
        return true
    }

    private func requestPairingConsent() {
        guard let connection, let account = connection.connected?.key else {
            endPairing(as: .failed(.permissionRequired))
            return
        }
        let request = pairingRequest
        let owner = profileID
        pairingState = .preparing
        isRequestingPairingConsent = true
        connection.authorizeDeviceLink { [weak self, weak connection] result in
            guard let self, self.pairingRequest == request else { return }
            self.isRequestingPairingConsent = false
            guard self.isEnabled, connection === self.connection, self.profileID == owner,
                  connection?.connected?.key == account else {
                self.cancelPairing()
                return
            }
            guard case .success = result, connection?.hostedSession?.canUseDeviceLinkRelay == true else {
                self.endPairing(as: .failed(.permissionRequired))
                return
            }
            // A new consent session can replace the transport. Start the deadline
            // only after that replacement, which also fences the previous request.
            self.pairingState = .idle
            self.refreshAuthorization()
            self.beginOfferPreparation()
        }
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

    func cancelPairing() {
        // Cancellation must survive a late relay confirmation and process restart.
        let pending = (state?.links ?? [:]).filter {
            !$0.value.confirmed && $0.value.replacement != nil && isPresented($0.value)
        }
        if !pending.isEmpty {
            // Deny first in independent local storage: a failed protected-store
            // transaction must never turn Cancel into a recoverable pairing.
            retainLinkDigests(Set(pending.keys.map(suppressionDigest)), in: Self.cancelledReplacementsKey)
            try? change { record in
                for (id, _) in pending {
                    record.links[id]?.replacement?.cancelled = true
                }
            }
        }
        replacement = nil
        endPairing(as: .idle)
        for (id, _) in pending { retirePairingOffer(id) }
    }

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
        if !owned.isEmpty || !provisional.isEmpty { restartPairing() }
    }

    private func endPairing(as next: PairingState) {
        pairingRequest = UUID()
        isRequestingPairingConsent = false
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
    private static let cancelledReplacementsKey = "deviceLink.cancelledReplacementDigests"

    private func replacementWasCancelled(_ id: String) -> Bool {
        localSuppression?.stringArray(forKey: Self.cancelledReplacementsKey)?.contains(suppressionDigest(id)) == true
    }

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
        let cancelled = Set(localSuppression?.stringArray(forKey: Self.cancelledReplacementsKey) ?? [])
        let disabled = localSuppression?.bool(forKey: Self.suppressResumeKey) == true
        let hasDuplicates = !Self.duplicateLinkMerges(in: state).isEmpty
        if disabled || !unlinked.isEmpty || !revoked.isEmpty || !quarantined.isEmpty || !cancelled.isEmpty || !state.approvals.isEmpty || hasDuplicates {
            try change { record in
                if disabled { record.enabled = false }
                for (id, link) in state.links {
                    let digest = suppressionDigest(id)
                    if cancelled.contains(digest), !link.confirmed, link.replacement != nil {
                        record.links[id]?.replacement?.cancelled = true
                    }
                    if unlinked.contains(digest) || revoked.contains(digest) {
                        record.links.removeValue(forKey: id)
                        if unlinked.contains(digest), !revoked.contains(digest),
                           !record.revocations.contains(where: { $0.id == id }) {
                            record.revocations.append(.init(account: link.material.accountBinding,
                                origin: link.material.origin, id: id, attachForUnlink: link.confirmed))
                        }
                    } else if quarantined.contains(digest) {
                        record.links[id]?.quarantined = true
                        record.links[id]?.quarantineReason = .storageUncertain
                    }
                }
                _ = Self.collapseDuplicates(in: &record)
                record.approvals.removeAll()
            }
            retainLinkDigests([], in: Self.suppressedLinksKey, removing: unlinked)
            retainLinkDigests([], in: Self.revokedLinksKey, removing: revoked)
            retainLinkDigests([], in: Self.quarantinedLinksKey, removing: quarantined)
            retainLinkDigests([], in: Self.cancelledReplacementsKey, removing: cancelled)
            var stoppedRuns: Set<RunKey> = []
            for approval in state.approvals {
                enqueue(.approvalResult(runId: approval.runID, approvalId: approval.id.uuidString.lowercased(), allow: false),
                        linkID: approval.linkID)
                if stoppedRuns.insert(.init(linkID: approval.linkID, id: approval.runID)).inserted {
                    enqueue(.finished(runId: approval.runID, reason: .stopped), linkID: approval.linkID)
                }
            }
        }
        // A crash may have lost the suppression preferences after a failed receive.
        // The first uncommitted position on a restored link still gets a chance to arrive.
        receiveReplayCandidates = Set(self.state?.links.compactMap { id, link in
            link.confirmed && link.quarantined != true ? id : nil
        } ?? [])
        refreshPresentation()
    }

    private func store(_ newValue: State) throws {
        let data = try JSONEncoder().encode(newValue)
        try storage.replace(data, expected: persisted)
        persisted = data
        state = newValue
    }

    private func change(recoveringReceiveFor linkID: String? = nil, afterSave: () -> Void = {},
                        _ body: (inout State) throws -> Void) throws {
        guard var next = state, !secureStateLost else { throw HostError.unavailable }
        try body(&next)
        do { try store(next) }
        catch {
            let recovery = (error as? NativeDeviceLinkStorageError) == .unavailable
                ? linkID.flatMap(receiveRecoveryContext) : nil
            // Never keep routing with a cached counter after durable ownership is lost.
            // A restart can display the record, but only deliberate unlink removes its keys.
            suppressResume()
            let unfinished = state?.links.filter { !$0.value.confirmed && $0.value.replacement != nil }.keys.map(suppressionDigest) ?? []
            retainLinkDigests(Set(unfinished), in: Self.cancelledReplacementsKey)
            let known = state?.links.filter { $0.value.confirmed }.keys.map(suppressionDigest) ?? []
            retainLinkDigests(Set(known), in: Self.quarantinedLinksKey)
            secureStateLost = true
            isEnabled = false
            state = nil
            persisted = nil
            suspendConnection()
            statusMessage = Self.receiveStorageBlockedNotice
            if let recovery { startReceiveStorageRecovery(recovery) }
            throw error
        }
        afterSave()
        refreshPresentation()
    }

    private static let receiveStorageBlockedNotice = "Secure storage could not be updated. Restart Fusion to reconnect."

    private func receiveRecoveryContext(_ id: String) -> ReceiveStorageRecovery? {
        guard let record = persisted, let state, let relay, let owner = profileID,
              state.owner == owner, state.enabled, state.approvals.isEmpty, state.revocations.isEmpty,
              state.links.values.allSatisfy(\.confirmed), let link = state.links[id],
              (link.localOwner ?? state.owner) == owner, link.quarantined != true,
              linkCanContinue(id), isFixture || grantID != nil,
              localSuppression?.bool(forKey: Self.suppressResumeKey) != true,
              !hasReceiveRecoveryTombstones,
              localSuppression?.stringArray(forKey: Self.quarantinedLinksKey)?.isEmpty != false else { return nil }
        return ReceiveStorageRecovery(record: record, linkID: id, relay: relay, owner: owner, grant: grantID,
            sharingBinding: projectSharingBindingID, quarantinedDigests: Set(state.links.keys.map(suppressionDigest)),
            supportsProjectless: projectlessPeers.contains(id),
            supportsProjectlessCatalog: projectlessCatalogPeers.contains(id))
    }

    private var hasReceiveRecoveryTombstones: Bool {
        [Self.suppressedLinksKey, Self.revokedLinksKey, Self.cancelledReplacementsKey].contains {
            localSuppression?.stringArray(forKey: $0)?.isEmpty == false
        }
    }

    private func stillOwnsReceiveRecovery(_ recovery: ReceiveStorageRecovery) -> Bool {
        guard !Task.isCancelled, secureStateLost, profileID == recovery.owner,
              projectSharingBindingID == recovery.sharingBinding,
              !hasReceiveRecoveryTombstones else { return false }
        if let localSuppression {
            let marked = Set(localSuppression.stringArray(forKey: Self.quarantinedLinksKey) ?? [])
            guard localSuppression.bool(forKey: Self.suppressResumeKey),
                  marked == recovery.quarantinedDigests else { return false }
        }
        if isFixture { return true }
        guard let hosted = connection?.hostedSession, let credential = connection?.connected?.credentialKey,
              hosted.credentialKey == credential, hosted.deviceLinkGrantID == recovery.grant else { return false }
        return hosted.deviceLinkRelay()?.binding == recovery.relay.binding
    }

    private func startReceiveStorageRecovery(_ recovery: ReceiveStorageRecovery) {
        statusMessage = "Secure storage is temporarily unavailable. Reconnecting linked phones…"
        receiveStorageRecovery = Task { [weak self] in
            guard let self else { return }
            await self.retryReceiveStorage(recovery)
        }
    }

    private func stopReceiveStorageRecovery() {
        guard let receiveStorageRecovery else { return }
        receiveStorageRecovery.cancel()
        self.receiveStorageRecovery = nil
        statusMessage = Self.receiveStorageBlockedNotice
    }

    private func retryReceiveStorage(_ recovery: ReceiveStorageRecovery) async {
        let deadline = ContinuousClock.now + .seconds(30)
        defer {
            if !Task.isCancelled {
                receiveStorageRecovery = nil
                if secureStateLost { statusMessage = Self.receiveStorageBlockedNotice }
            }
        }
        for _ in 0..<30 {
            do {
                try await sleep(.seconds(1))
                guard ContinuousClock.now < deadline, stillOwnsReceiveRecovery(recovery),
                      try storage.load() == recovery.record else { return }
                // The vault must accept writes again and still match the old revision.
                try storage.replace(recovery.record, expected: recovery.record)
                let links = try await recovery.relay.links()
                guard ContinuousClock.now < deadline, stillOwnsReceiveRecovery(recovery),
                      links.contains(where: { $0.linkID == recovery.linkID }),
                      let record = try storage.load(), record == recovery.record else { return }
                // Certify the same revision again after the asynchronous relay check.
                try storage.replace(record, expected: recovery.record)
                let restored = try JSONDecoder().decode(State.self, from: record)
                let pairing = try NativeDeviceLinkPairing(identity: restored.identity)
                state = restored
                persisted = record
                ceremony = pairing
                secureStateLost = false
                retainLinkDigests([], in: Self.quarantinedLinksKey, removing: recovery.quarantinedDigests)
                localSuppression?.removeObject(forKey: Self.suppressResumeKey)
                _ = localSuppression?.synchronize()
                receiveReplayCandidates.formUnion(restored.links.keys)
                if recovery.supportsProjectless { projectlessPeers.insert(recovery.linkID) }
                if recovery.supportsProjectlessCatalog { projectlessCatalogPeers.insert(recovery.linkID) }
                statusMessage = nil
                refreshPresentation()
                connect(recovery.relay, refresh: true)
                return
            } catch NativeDeviceLinkStorageError.unavailable {
                continue
            } catch {
                return
            }
        }
    }

    private func refreshPresentation() {
        if let state, !secureStateLost {
            isEnabled = (isFixture || isMacApplication) ? state.enabled : presentedAccount.map(hasEnabledIntent(for:)) ?? false
            ceiling = state.ceiling
        }
        availableProjects = projectNames.map { ProjectChoice(
            id: $0.key, name: $0.value, isAllowed: state?.projects.contains($0.key) == true
        ) }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        let projectSharing = projectSharingSnapshot()
        if presentedProjectSharing != projectSharing { presentedProjectSharing = projectSharing }
        let savedProjectIDs = projectSharing?.savedIDs ?? []
        unavailableSharedProjects = unavailableProjectNames.compactMap { id, name in
            guard savedProjectIDs.contains(id), projectNames[id] == nil else { return nil }
            return ProjectChoice(id: id, name: name, isAllowed: true, isEligible: false)
        }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        if isFixture {
            pendingUnlinkCount = (state?.revocations ?? []).filter { $0.attachForUnlink == true }.count
        } else if let account = presentedAccount, state?.owner == profileID {
            pendingUnlinkCount = (state?.revocations ?? []).filter {
                $0.attachForUnlink == true && $0.origin == account.issuer.rawValue &&
                    $0.account == NativeDeviceLinkRelay.accountBinding(for: account)
            }.count
        } else { pendingUnlinkCount = 0 }
        let presented: [(id: String, link: Link)] = (state?.links ?? [:])
            .filter { $0.value.confirmed && isPresented($0.value) }
            .map { (id: $0.key, link: $0.value) }
            .sorted { ($0.link.date, $0.id) < ($1.link.date, $1.id) }
        let labels = Self.displayNames(for: presented.map(\.link.name))
        phones = zip(presented, labels).map { entry, displayName in
            let (id, link) = entry
            let status: String?
            let connectionStatus: Phone.ConnectionStatus
            if link.receiveRecovery?.needsPairing == true {
                status = "Pair again"
                connectionStatus = .needsPairing
            } else if link.quarantined == true {
                status = "Pairing needs repair"
                connectionStatus = .needsPairing
            } else if connection?.serverEndedAccount != nil && connection?.connected == nil {
                status = "Sign in again to reconnect"
                connectionStatus = .offline
            } else if !isEnabled {
                status = "Paused"
                connectionStatus = .offline
            } else if connected && verifiedLinks.contains(id) {
                status = nil
                connectionStatus = .online
            } else {
                status = "Reconnecting…"
                connectionStatus = .offline
            }
            return Phone(id: id, name: link.name, displayName: displayName,
                         linkedAt: link.date, lastSeenAt: link.lastSeen,
                         status: status, connectionStatus: connectionStatus)
        }
        let showsNote = isEnabled && !phones.isEmpty && (showsLibraryNote || !library.wasExplained())
        if showsLibraryNote != showsNote { showsLibraryNote = showsNote }
    }

    /// Nil while the shared folders are not read yet.
    var sharedProjectNames: [String]? {
        let shared = availableProjects.filter(\.isAllowed).map(\.name)
        return rememberedProjectIDs == nil && state?.projects.isEmpty == false ? nil : shared
    }

    func libraryNoteWasSeen() {
        guard showsLibraryNote else { return }
        library.explain()
    }

    func dismissLibraryNote() {
        libraryNoteWasSeen()
        showsLibraryNote = false
    }

    func pairingTextWasSeen(offerID: String) {
        guard activePairingOffer?.id == offerID else { return }
        explainedOffers.insert(offerID)
    }

    func dismissRelinkNotice() {
        relinkNoticeTask?.cancel()
        relinkNoticeTask = nil
        relinkNotice = nil
    }

    private func showRelinkNotice() {
        relinkNoticeTask?.cancel()
        relinkNotice = "Same phone, re-linked"
        let generation = UUID()
        relinkNoticeTask = Task { [weak self] in
            do { try await self?.sleep(.seconds(4)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            _ = generation
            self.relinkNotice = nil
            self.relinkNoticeTask = nil
        }
    }

    private static func identityKey(for link: Link, defaultOwner: LocalProfileID?) -> DeviceIdentityKey {
        DeviceIdentityKey(origin: link.material.origin, accountBinding: link.material.accountBinding,
                          identity: link.material.peerIdentity ?? link.material.peerPublicKey,
                          owner: link.localOwner ?? defaultOwner)
    }

    private static func duplicateLinkMerges(in state: State) -> [(keep: String, drop: [String])] {
        var groups: [DeviceIdentityKey: [(id: String, link: Link)]] = [:]
        for (id, link) in state.links where link.confirmed {
            groups[identityKey(for: link, defaultOwner: state.owner), default: []].append((id, link))
        }
        return groups.values.compactMap { entries in
            guard entries.count > 1 else { return nil }
            let sorted = entries.sorted { lhs, rhs in
                let lhsWorking = lhs.link.quarantined != true
                let rhsWorking = rhs.link.quarantined != true
                if lhsWorking != rhsWorking { return lhsWorking }
                let lhsSeen = lhs.link.lastSeen ?? lhs.link.date
                let rhsSeen = rhs.link.lastSeen ?? rhs.link.date
                if lhsSeen != rhsSeen { return lhsSeen > rhsSeen }
                if lhs.link.date != rhs.link.date { return lhs.link.date > rhs.link.date }
                return lhs.id > rhs.id
            }
            return (keep: sorted[0].id, drop: sorted.dropFirst().map(\.id))
        }
    }

    @discardableResult
    private static func collapseDuplicates(in state: inout State, preferring preferredID: String? = nil) -> [String] {
        var dropped: [String] = []
        let merges: [(keep: String, drop: [String])]
        if let preferredID, let preferred = state.links[preferredID], preferred.confirmed {
            let key = identityKey(for: preferred, defaultOwner: state.owner)
            let others = state.links.compactMap { id, link -> String? in
                guard id != preferredID, link.confirmed,
                      identityKey(for: link, defaultOwner: state.owner) == key else { return nil }
                return id
            }
            merges = others.isEmpty ? [] : [(keep: preferredID, drop: others)]
        } else {
            merges = duplicateLinkMerges(in: state)
        }
        for merge in merges {
            guard var keeper = state.links[merge.keep] else { continue }
            let orderedDrops = merge.drop.sorted { lhs, rhs in
                let lWorking = state.links[lhs]?.quarantined != true
                let rWorking = state.links[rhs]?.quarantined != true
                if lWorking != rWorking { return lWorking }
                let lDate = state.links[lhs]?.lastSeen ?? state.links[lhs]?.date ?? .distantPast
                let rDate = state.links[rhs]?.lastSeen ?? state.links[rhs]?.date ?? .distantPast
                return lDate > rDate
            }
            for oldID in orderedDrops {
                guard let old = state.links.removeValue(forKey: oldID) else { continue }
                if keeper.name == "Phone", old.name != "Phone" {
                    keeper.name = old.name
                }
                for (chatKey, threadID) in old.threads where keeper.threads[chatKey] == nil {
                    keeper.threads[chatKey] = threadID
                }
                state.approvals.removeAll { $0.linkID == oldID }
                if !state.revocations.contains(where: { $0.id == oldID }) {
                    state.revocations.append(.init(account: old.material.accountBinding,
                                                   origin: old.material.origin, id: oldID, attachForUnlink: true))
                }
                dropped.append(oldID)
            }
            state.links[merge.keep] = keeper
        }
        return dropped
    }

    private func isPresented(_ link: Link) -> Bool {
        if isFixture { return relay.map { hasScope(link, over: $0) } ?? true }
        guard let profileID, (link.localOwner ?? state?.owner) == profileID,
              let account = presentedAccount else { return false }
        return link.material.origin == account.issuer.rawValue &&
            link.material.accountBinding == NativeDeviceLinkRelay.accountBinding(for: account)
    }

    private var isMacApplication: Bool {
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        macApplication != nil
        #else
        false
        #endif
    }

    private var transportBinding: NativeDeviceLinkBinding? {
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if let macApplication { return macApplication.scope.binding }
        #endif
        return relay?.binding
    }

    private func hasScope(_ link: Link, binding: NativeDeviceLinkBinding, owner: LocalProfileID?) -> Bool {
        (isFixture || owner != nil && (link.localOwner ?? state?.owner) == owner) &&
            link.material.accountBinding == binding.accountBinding &&
            link.material.origin == binding.issuer.rawValue
    }

    private func hasScope(_ link: Link, over relay: any NativeDeviceLinkRelaying) -> Bool {
        hasScope(link, binding: relay.binding, owner: profileID)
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

        streamBackoff.reset()
        let id = UUID()
        listenerID = id
        listener?.cancel()
        listener = Task { [weak self] in
            while !Task.isCancelled, self?.listenerID == id, self?.isEnabled == true,
                  let stream = self?.streamID {
                var cleanRollover = false
                do {
                    try await next.receive { [weak self] event in
                        try await self?.receive(event, from: next, listenerID: id, stream: stream)
                    }
                    cleanRollover = self?.connected == true
                } catch HostError.attachmentMoved {
                    guard !Task.isCancelled, let self, self.listenerID == id, self.streamID == stream else { return }
                    self.resetStream(); self.streamBackoff.reset(); continue
                } catch {
                    guard !Task.isCancelled, let self, self.listenerID == id, self.streamID == stream else { return }
                    if let failure = error as? NativeDeviceLinkRelayError,
                       case .http(let status, _) = failure, status == 401 || status == 403 || status == 404 {
                        self.suspendConnection(); self.statusMessage = "The account no longer allows linked phones."
                        return
                    }
                }
                guard !Task.isCancelled, let self, self.listenerID == id, self.streamID == stream else { return }
                self.resetStream()
                do { try await self.sleep(cleanRollover ? self.streamBackoff.cleanRolloverDelay() : self.streamBackoff.nextDelay()) }
                catch { return }
            }
        }
    }

    func peerPresence(for linkID: String) -> PeerPresence {
        peerPresenceByLink[linkID] ?? .unknown
    }

    private func resetStream() {
        streamID = UUID()
        connected = false
        verifiedLinks.removeAll()
        peerPresenceByLink.removeAll()
        awayTimeout?.cancel()
        attachingLinks.removeAll()
        pages.removeAll()
        historyPeers.removeAll()
        historyCursors.removeAll()
        sendTasks.values.forEach { $0.cancel() }
        sendTasks.removeAll()
        refreshPresentation()
    }

    private func suspendConnection(deliveringStoppedRuns: Bool = false) {
        projectlessPeers.removeAll()
        projectlessCatalogPeers.removeAll()
        let stoppedLinks = Set((runs.values + finishingRuns).map(\.linkID))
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
        endFinishingRuns()
        for id in pages.keys { endPage(id) }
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
        peerPresenceByLink.removeAll()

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
        receiveFailures.removeAll()
        receiveReplayCandidates.removeAll()
        for replay in receiveReplays.values { replay.expiry?.cancel() }
        receiveReplays.removeAll()
        resetStream()
    }

    private func receive(_ event: NativeDeviceLinkEvent, from relay: any NativeDeviceLinkRelaying,
                         listenerID: UUID, stream: UUID) async throws {
        guard ownsTransport(relay, listener: listenerID, stream: stream) else { return }
        switch event {
        case .ready:
            try await reconcile(relay, listener: listenerID, stream: stream)
        case .presence(let linkID, let connected):
            guard self.connected, verifiedLinks.contains(linkID), linkCanContinue(linkID) else { return }
            peerPresenceByLink[linkID] = connected ? .online : .offline
            if connected { peerReturned(linkID) } else {
                awayLinks.insert(linkID)
                resetHistory(linkID)
            }
        case .presenceReset:
            peerPresenceByLink.removeAll()
        case .claimed(let delivery, let linkID):
            if ceremony?.activeOfferID == linkID ||
                state?.links[linkID].map({ !$0.confirmed && $0.session == relay.binding.sessionID && hasScope($0, over: relay) }) == true {
                try await relay.acknowledge(id: delivery)
            }
        case .linked(let delivery, let linkID):
            guard let link = state?.links[linkID], link.session == relay.binding.sessionID,
                  hasScope(link, over: relay), link.quarantined != true,
                  link.proofSent || link.confirmed else { return }
            if link.replacement?.cancelled == true || replacementWasCancelled(linkID) {
                retirePairingOffer(linkID)
                try await relay.acknowledge(id: delivery)
                return
            }
            if !link.confirmed {
                do { try markPairingLinked(linkID) }
                catch HostError.wrongScope {
                    try await relay.acknowledge(id: delivery)
                    return
                }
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
                } catch NativeDeviceLinkWireError.invalidIdentity {
                    endPairing(as: .failed(.verification))
                    return
                } catch {
                    failPairing(linkID)
                    return
                }
                try await relay.acknowledge(id: delivery)
            } else {
                try await receivePhoneFrames(wire, delivery: delivery, linkID: linkID,
                                             relay: relay, listener: listenerID, stream: stream)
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
        streamBackoff.reset()
        refreshPresentation()
        for (id, link) in state?.links ?? [:] where !link.confirmed &&
            link.session == relay.binding.sessionID && hasScope(link, over: relay) {
            if link.replacement?.cancelled == true || replacementWasCancelled(id) { retirePairingOffer(id) }
            else { resumePairProof(id: id, over: relay) }
        }
        expireUnreportedAbsences()
        for id in verifiedLinks {
            // Text that waited for the connection need not wait for its timer as well.
            replyIsDue.insert(id)
            sealWaitingEnds(id)
            publishComputerName(id)
            drain(id)
            sendPage(id)
            sendReplyPiece(id)
            scheduleLibraryChange(id)
        }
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
              let link = state?.links[id], link.confirmed, link.canVerifyForReceive,
              hasScope(link, over: relay) else { return }
        let currentSession = link.session == relay.binding.sessionID
        if currentSession, listed, link.attachmentPinned == true {
            verifyLink(id)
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
                      state?.links[id]?.canVerifyForReceive == true, Self.legacyAttachmentUnavailable(error) {
                verifyLink(id)
            } else {
                clearLinkVerification(id)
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
        if retained.canVerifyForReceive, retained.quarantined != true || listed { verifyLink(id) }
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
                    now: self.now(), includeComputerIdentityQR: true) else { throw HostError.unavailable }
                self.activePairingOffer = (display.offerId, display.expiresAt)
                self.pairingState = .offer(PairingPresentation(id: display.offerId, qrPayload: display.qrPayload,
                    identityQRPayload: display.identityQRPayload, code: display.code, expiresAt: Date(timeIntervalSince1970: Double(display.expiresAt) / 1_000)))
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
            try change { record in
                if let replacement, !replacementIsCurrent(replacement, in: record) { throw HostError.wrongScope }
                var link = Link(material: material, session: relay.binding.sessionID,
                                date: Date(timeIntervalSince1970: Double(now()) / 1_000), localOwner: profileID,
                                proof: proof, receivedDigests: pairingDigests)
                link.replacement = replacement
                record.links[id] = link
            }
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
        var superseded: [String] = []
        let timestamp = Date(timeIntervalSince1970: Double(now()) / 1_000)
        guard let relay, authorizationIsCurrent(), let pending = state?.links[id],
              pending.session == relay.binding.sessionID, hasScope(pending, over: relay) else { throw HostError.wrongScope }
        if let target = pending.replacement, let record = state {
            let key = Self.identityKey(for: pending, defaultOwner: record.owner)
            let conflicts = record.links.contains { otherID, other in
                otherID != id && otherID != target.id && other.confirmed &&
                    Self.identityKey(for: other, defaultOwner: record.owner) == key
            }
            guard !replacementWasCancelled(id), replacementIsCurrent(target, in: record), !conflicts else {
                retainLinkDigests([suppressionDigest(id)], in: Self.cancelledReplacementsKey)
                try change { $0.links[id]?.replacement?.cancelled = true }
                if activePairingOffer?.id == id { endPairing(as: .failed(.verification)) }
                else { retirePairingOffer(id) }
                throw HostError.wrongScope
            }
        }
        try change(afterSave: {
            // Record the pairing explanation before the newly confirmed phone can show the note.
            if explainedOffers.remove(id) != nil, state?.links[id]?.localOwner == profileID { library.explain() }
        }) { record in
            if let target = pending.replacement {
                guard replacementIsCurrent(target, in: record), var newLink = record.links[id],
                      let old = record.links[target.id] else { throw HostError.wrongScope }
                // Explicit intent cannot consume a different phone that proves an existing pin.
                let key = Self.identityKey(for: newLink, defaultOwner: record.owner)
                guard !record.links.contains(where: { otherID, other in
                    otherID != id && otherID != target.id && other.confirmed &&
                        Self.identityKey(for: other, defaultOwner: record.owner) == key
                }) else { throw HostError.wrongScope }
                newLink.name = old.name
                newLink.threads = old.threads
                newLink.date = old.date
                newLink.replacement = nil
                record.links[id] = newLink
                record.links.removeValue(forKey: target.id)
                record.approvals.removeAll { $0.linkID == target.id }
                if !record.revocations.contains(where: { $0.id == target.id }) {
                    record.revocations.append(.init(account: target.account, origin: target.origin,
                                                    id: target.id, attachForUnlink: true))
                }
                superseded = [target.id]
            }
            record.links[id]?.confirmed = true
            record.links[id]?.proof = nil
            record.links[id]?.lastSeen = timestamp
            record.issuedOffers?.removeValue(forKey: id)
            record.revocations.removeAll { $0.id == id && $0.pairingSession != nil }
            if pending.replacement == nil { superseded = Self.collapseDuplicates(in: &record, preferring: id) }
        }
        for oldID in superseded {
            forgetProjectlessCapability(oldID)
            clearLinkVerification(oldID)
            endLibraryFeed(oldID)
            attachingLinks.removeValue(forKey: oldID)
            sendTasks[oldID]?.cancel()
            sendTasks[oldID] = nil
            for run in runs.values where run.linkID == oldID { complete(run, reason: .stopped, cancel: true) }
            endChatAccess?(.link(oldID))
        }
        verifyLink(id)
        if activePairingOffer?.id == id || timedOutPairingID == id {
            expiryTask?.cancel()
            expiryTask = nil
            activePairingOffer = nil
            timedOutPairingID = nil
            pairingState = .linked
            replacement = nil
        }
        refreshPresentation()
        if !superseded.isEmpty {
            showRelinkNotice()
            retryRevocations()
        } else {
            dismissRelinkNotice()
        }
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
            var backoff = NativeDeviceLinkReconnectBackoff(unitRandom: self.unitRandom)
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
                    do { try await self.sleep(backoff.nextDelay()) } catch { return }
                }
            }
        }
    }

    // The relay serializes its callbacks. The expiry timer shares that ordering for each link.
    private func enterPhoneReceive(_ linkID: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if phoneReceiveWaiters[linkID] == nil {
                phoneReceiveWaiters[linkID] = []
                continuation.resume()
            } else {
                phoneReceiveWaiters[linkID]?.append(continuation)
            }
        }
    }

    private func leavePhoneReceive(_ linkID: String) {
        guard let next = phoneReceiveWaiters[linkID]?.first else {
            phoneReceiveWaiters[linkID] = nil
            return
        }
        phoneReceiveWaiters[linkID]?.removeFirst()
        next.resume()
    }

    private func receivePhoneFrames(_ wire: String, delivery: String, linkID: String,
                                    relay: any NativeDeviceLinkRelaying, listener: UUID, stream: UUID) async throws {
        await enterPhoneReceive(linkID)
        defer { leavePhoneReceive(linkID) }

        guard try await drainExpiredReceiveReplay(linkID, relay: relay, listener: listener, stream: stream),
              ownsTransport(relay, listener: listener, stream: stream),
              let accepted = try await openFrame(wire, delivery: delivery, linkID: linkID, stream: stream) else { return }
        var settled = accepted + [delivery]
        while ownsTransport(relay, listener: listener, stream: stream),
              let counter = state?.links[linkID]?.receiveCounter,
              let waiting = receiveReplays[linkID]?.waiting[counter] {
            guard let accepted = try await openFrame(waiting.wire, delivery: waiting.id, linkID: linkID,
                                                     stream: stream),
                  let committed = state?.links[linkID]?.receiveCounter, committed > counter else { break }
            settled += accepted + [waiting.id]
        }
        try await acknowledgePhoneFrames(settled, linkID: linkID, relay: relay, listener: listener, stream: stream)
    }

    private func acknowledgePhoneFrames(_ deliveries: [String], linkID: String,
                                        relay: any NativeDeviceLinkRelaying, listener: UUID, stream: UUID) async throws {
        for delivery in deliveries {
            guard ownsTransport(relay, listener: listener, stream: stream),
                  let link = state?.links[linkID], hasScope(link, over: relay),
                  link.session == relay.binding.sessionID else { return }
            try await relay.acknowledge(id: delivery)
        }
    }

    private func finishReceiveReplay(_ id: String) {
        receiveReplayCandidates.remove(id)
        receiveReplays.removeValue(forKey: id)?.expiry?.cancel()
    }

    private static let receiveReplayExpiredNotice = "A phone message may need to be sent again."

    private func expireReceiveReplay(_ id: String, deadline: ContinuousClock.Instant) async {
        await enterPhoneReceive(id)
        defer { leavePhoneReceive(id) }

        guard !Task.isCancelled, receiveReplays[id]?.deadline == deadline else { return }
        receiveReplays[id]?.expiry = nil
        guard let relay else { return }
        // A failed save stops routing in change(). A failed ACK leaves the relay's
        // delivery intact so it can be repeated using the committed receipt.
        _ = try? await drainExpiredReceiveReplay(id, relay: relay, listener: listenerID, stream: streamID)
    }

    private func drainExpiredReceiveReplay(_ id: String, relay: any NativeDeviceLinkRelaying,
                                           listener: UUID, stream: UUID) async throws -> Bool {
        guard ownsTransport(relay, listener: listener, stream: stream) else { return false }
        guard let replay = receiveReplays[id], replay.expiry == nil || .now >= replay.deadline else { return true }
        replay.expiry?.cancel()
        receiveReplays[id]?.expiry = nil
        // Keep each held delivery until openFrame commits it. If dispatch or the
        // transport stops, later deliveries remain available for the next reader.
        receiveReplayCandidates.remove(id)
        for counter in replay.waiting.keys.sorted() {
            guard ownsTransport(relay, listener: listener, stream: stream),
                  let waiting = receiveReplays[id]?.waiting[counter],
                  let accepted = try await openFrame(waiting.wire, delivery: waiting.id, linkID: id,
                                                     stream: stream, recoveringExpiredReplay: true),
                  receiveReplays[id]?.waiting[counter] == nil else { return false }
            try await acknowledgePhoneFrames(accepted + [waiting.id], linkID: id, relay: relay,
                                             listener: listener, stream: stream)
        }
        return true
    }

    private func holdReceiveFrame(_ wire: String, delivery: String, counter: UInt64, linkID: String) -> Bool {
        guard receiveReplayCandidates.contains(linkID) else { return false }
        if receiveReplays[linkID] == nil {
            let deadline = ContinuousClock.now + ReceiveReplay.wait
            let expiry = Task { [weak self] in
                guard let self, (try? await self.sleep(ReceiveReplay.wait)) != nil, !Task.isCancelled else { return }
                await self.expireReceiveReplay(linkID, deadline: deadline)
            }
            receiveReplays[linkID] = ReceiveReplay(deadline: deadline, expiry: expiry)
        }
        if let replay = receiveReplays[linkID], replay.waiting[counter] == nil,
           replay.waiting.count < ReceiveReplay.limit {
            receiveReplays[linkID]?.waiting[counter] = .init(id: delivery, wire: wire)
        }
        // The relay still owns the ahead delivery until a receive transaction commits.
        return true
    }

    private func openFrame(_ wire: String, delivery: String, linkID: String, stream: UUID,
                           recoveringExpiredReplay: Bool = false) async throws -> [String]? {
        guard connected, verifiedLinks.contains(linkID), authorizationIsCurrent(), let relay,
              let link = state?.links[linkID], link.confirmed, link.canVerifyForReceive,
              link.session == relay.binding.sessionID, hasScope(link, over: relay) else { return nil }
        let digest = Data(SHA256.hash(data: Data(wire.utf8)))
        if link.receivedDigests.contains(digest) || link.receiveRecovery?.discardedIDs.contains(delivery) == true {
            return []
        }
        guard link.receiveCounter < .max else {
            try recordReceiveIssue(.receiveCounterExhausted, linkID: linkID, needsPairing: true)
            return nil
        }
        let frame: NativeDeviceLinkEnvelope.ForwardOpened
        let receivedAt = now()
        let passed = link.receiveRecovery?.hasPassed(digest) == true
        if receiveFailures[linkID]?.previouslyFailed(delivery, digest: digest, in: stream, at: receivedAt, passed: passed) == true {
            try recordReceiveIssue(.frameNotAuthenticated, linkID: linkID,
                                   needsPairing: receiveFailures[linkID]?.needsPairing == true)
            return nil
        }
        do {
            frame = try NativeDeviceLinkEnvelope.openForward(wire, expectedCounter: link.receiveCounter,
                                                              now: receivedAt, material: link.material)
        } catch {
            receiveFailures[linkID, default: .init()].record(delivery, digest: digest, in: stream, at: receivedAt, passed: passed)
            try recordReceiveIssue(.frameNotAuthenticated, linkID: linkID,
                                   needsPairing: receiveFailures[linkID]?.needsPairing == true)
            return nil
        }
        let skipped = frame.counter - link.receiveCounter
        let recovered = skipped > 0
        // Build 500 did not distinguish receive failures from other quarantines.
        // Only a verified link with an authenticated forward gap can clear that mark.
        guard recovered || link.quarantined != true else { return nil }
        if recovered, link.quarantined != true,
           holdReceiveFrame(wire, delivery: delivery, counter: frame.counter, linkID: linkID) { return nil }
        var discarded = receiveFailures[linkID]?.superseded(in: stream, skipped: skipped) ?? []
        let failed = receiveFailures[linkID]?.digests ?? []
        let skippedStart: String?
        switch frame.opened {
        case .message(.start(let id, _, _, _, _, _)), .message(.startInChat(let id, _, _, _, _, _, _)),
             .message(.startProjectless(let id, _, _, _, _, _)), .startExpired(let id):
            skippedStart = recovered ? id : nil
        default:
            skippedStart = nil
        }
        try change(recoveringReceiveFor: linkID) { state in
            guard var current = state.links[linkID], current.receiveCounter == link.receiveCounter
            else { throw HostError.wrongScope }
            current.receiveCounter = frame.counter + 1
            current.lastSeen = Date(timeIntervalSince1970: Double(receivedAt) / 1_000)
            current.receivedDigests.append(digest)
            current.receivedDigests = Array(current.receivedDigests.suffix(64))
            if current.receiveRecovery != nil || !failed.isEmpty {
                var recovery = current.receiveRecovery ?? .init()
                recovery.progressed(discarding: discarded, failed: failed)
                current.receiveRecovery = recovery
            }
            if recovered {
                current.receiveIssue = .counterGapRecovered
                current.quarantined = nil
                if let skippedStart, current.admittedRuns.count < 4096 {
                    current.admittedRuns.insert(skippedStart)
                }
            }
            state.links[linkID] = current
        }
        if let waiting = receiveReplays[linkID]?.waiting.removeValue(forKey: frame.counter),
           waiting.id != delivery, waiting.wire == wire {
            discarded.append(waiting.id)
        }
        if receiveReplays[linkID]?.waiting.isEmpty != false { finishReceiveReplay(linkID) }
        receiveFailures[linkID] = nil
        traffic[linkID, default: .init()].recordShortMessage(at: receivedAt)
        if recovered {
            let interrupted = runs.values.filter { $0.linkID == linkID }
            if interrupted.isEmpty {
                if statusMessage != Self.receiveReplayExpiredNotice {
                    statusMessage = "The phone reconnected after some messages were missed."
                }
            } else {
                let message = "Phone requests stopped because some messages were missed. Start a new request from your phone."
                statusMessage = message
                runAdmissionNotice = message
            }
            if recoveringExpiredReplay { statusMessage = Self.receiveReplayExpiredNotice }
            for run in interrupted {
                run.pendingReply = ""
                complete(run, reason: .stopped, cancel: true)
            }
            publishComputerName(linkID)
            drain(linkID)
            if let skippedStart {
                if !link.admittedRuns.contains(skippedStart) {
                    enqueueRunError(runID: skippedStart, code: .startExpired, linkID: linkID)
                }
                return discarded
            }
        }
        switch frame.opened {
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
        return discarded
    }

    private func recordReceiveIssue(_ issue: NativeDeviceLinkReceiveIssue, linkID: String, needsPairing: Bool) throws {
        let enteringRepair = needsPairing && state?.links[linkID]?.receiveRecovery?.needsPairing != true
        guard state?.links[linkID]?.receiveIssue != issue || enteringRepair else { return }
        try change { state in
            guard var link = state.links[linkID] else { return }
            link.receiveIssue = issue
            if enteringRepair {
                var recovery = link.receiveRecovery ?? .init()
                recovery.needsPairing = true
                link.receiveRecovery = recovery
            }
            state.links[linkID] = link
        }
    }

    private func dispatch(_ body: NativeDeviceLinkBody, linkID: String) async {
        guard connected, verifiedLinks.contains(linkID), linkCanContinue(linkID) else { return }
        defer { deviceIsBack(linkID) }
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if let actions = macApplication?.actions {
            switch body {
            case .start(let id, _, _, _, _, _) where !actions.contains(.newChat):
                enqueue(.error(runId: id, code: .deviceOff), linkID: linkID)
                return
            case .startInChat(let id, _, _, _, _, _, _) where !actions.contains(.send),
                 .startProjectless(let id, _, _, _, _, _) where !actions.contains(.send):
                enqueue(.error(runId: id, code: .deviceOff), linkID: linkID)
                return
            case .stop where !actions.contains(.stop),
                 .decision where !actions.contains(.approve),
                 .listModels where !actions.contains(.send):
                return
            default: break
            }
        }
        #endif
        switch body {
        case .listProjects(let requestID):
            // An older version of the device's app asks this way, and it knows none of the list messages.
            if NativeDeviceLinkWire.isModelDiscoveryRequest(requestID) { endLibraryFeed(linkID) }
            let generation = listenerID
            let stream = streamID
            await refreshProjects()
            guard listenerID == generation, streamID == stream, connected,
                  verifiedLinks.contains(linkID), linkCanContinue(linkID) else { return }
            let projects = availableProjects.filter(\.isAllowed).prefix(48).map {
                NativeDeviceLinkBody.Project(id: $0.id, name: $0.name)
            }
            if NativeDeviceLinkWire.isRequest(requestID, prefix: NativeDeviceLinkWire.projectlessProbe) {
                if library.isReady(), projectlessCatalogPeers.contains(linkID) {
                    projectlessPeers.insert(linkID)
                    var features = ["models", NativeDeviceLinkWire.projectlessFeature]
                    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
                    if macApplication?.actions.contains(.newChat) == true {
                        features.append(NativeDeviceLinkWire.newProjectlessChatFeature)
                    }
                    #endif
                    enqueue(.catalogOffer(requestId: requestID, projects: Array(projects), features: features),
                            linkID: linkID, advertisesModels: true)
                } else {
                    enqueue(.projects(requestId: requestID, projects: projects, supportsModels: false), linkID: linkID)
                }
                return
            }
            if NativeDeviceLinkWire.isHistoryRequest(requestID) {
                if sendsEarlierMessages, library.isReady(), library.historyVersion != nil, library.readHistory != nil {
                    resetHistory(linkID)
                    let includesOrigin = NativeDeviceLinkWire.isHistoryOriginRequest(requestID)
                    historyPeers[linkID] = .init(time: now(), includesOrigin: includesOrigin)
                    var features = ["models", NativeLinkedHistoryMessage.feature]
                    if includesOrigin { features.append(NativeLinkedHistoryMessage.originFeature) }
                    enqueue(.catalogOffer(requestId: requestID, projects: Array(projects), features: features), linkID: linkID)
                } else {
                    enqueue(.projects(requestId: requestID, projects: projects, supportsModels: false), linkID: linkID)
                }
                return
            }
            if NativeDeviceLinkWire.isCatalogRequest(requestID) {
                offerLibrary(requestID: requestID, projects: Array(projects), linkID: linkID)
                return
            }
            resetHistory(linkID)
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
        case .startInChat(let runID, let chatID, let projectID, let threadID, let mode, let prompt, let modelID):
            guard let thread = UUID(uuidString: threadID) else { return }
            admit(runID: runID, chatID: chatID, project: projectID, mode: mode, prompt: prompt, linkID: linkID,
                  modelID: modelID, namedThread: thread)
        case .startProjectless(let runID, let chatID, let threadID, let mode, let prompt, let modelID):
            if let threadID, let thread = UUID(uuidString: threadID) {
                admit(runID: runID, chatID: chatID, project: nil, mode: mode, prompt: prompt, linkID: linkID,
                      modelID: modelID, namedThread: thread)
                return
            }
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            if threadID == nil, macApplication?.actions.contains(.newChat) == true {
                admit(runID: runID, chatID: chatID, project: nil, mode: mode, prompt: prompt, linkID: linkID,
                      modelID: modelID, createsProjectlessChat: true)
                return
            }
            #endif
            enqueue(.error(runId: runID, code: .deviceOff), linkID: linkID)
        case .catalog(let message):
            await answerLibrary(message, linkID: linkID)
        case .history(.read(let query, let before)):
            await answerHistory(query, before: before, linkID: linkID)
        case .stop(let runID):
            stopRun(runID, linkID: linkID)
        case .decision(let runID, let approvalID, let allow):
            if let id = UUID(uuidString: approvalID) {
                _ = reserveDecision(key: .init(linkID: linkID, id: runID), approvalID: id, requested: allow, fromPhone: true)
            }
        default: break
        }
    }

    private func stopRun(_ runID: String, linkID: String) {
        let key = RunKey(linkID: linkID, id: runID)
        if let run = runs[key] {
            complete(run, reason: .stopped, cancel: true)
            return
        }
        guard let link = state?.links[linkID], link.admittedRuns.contains(runID),
              !finishingRuns.contains(where: { $0.key == key }),
              link.sendCounter > UInt64(link.outbox.count) else { return }

        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if isMacApplication, link.macTerminalRuns?.contains(runID) == true { return }
        #endif
        let first = link.sendCounter - UInt64(link.outbox.count)
        for (index, frame) in link.outbox.enumerated() {
            var hasTerminal = false
            // Inspect the saved body regardless of age. Returning nil leaves the sealed frame untouched.
            do {
                _ = try NativeDeviceLinkEnvelope.rewrite(frame, counter: first + UInt64(index),
                                                         material: link.material) { body in
                    switch body {
                    case .finished(let id, _), .error(let id, _): hasTerminal = id == runID
                    default: break
                    }
                    return nil
                }
            } catch {
                // The writer still owns the queue. Do not add a terminal we cannot rule out duplicating.
                return
            }
            if hasTerminal { return }
        }
        enqueue(.finished(runId: runID, reason: .stopped), linkID: linkID)
    }

    private func verifyLink(_ id: String) {
        verifiedLinks.insert(id)
        publishComputerName(id)
    }

    private func peerReturned(_ linkID: String) {
        guard awayLinks.remove(linkID) != nil, verifiedLinks.contains(linkID) else { return }
        replyIsDue.insert(linkID)
        sealWaitingEnds(linkID)
        sendPage(linkID)
        sendReplyPiece(linkID)
        deviceIsBack(linkID)
    }

    /// The server reports every link right after the stream opens. One that no longer does so must
    /// not hold a reply forever.
    private func expireUnreportedAbsences() {
        awayTimeout?.cancel()
        awayLinks.formIntersection(state?.links.keys.map { $0 } ?? [])
        guard !awayLinks.isEmpty else { return }
        awayTimeout = Task { [weak self] in
            guard let self, (try? await self.sleep(.seconds(20))) != nil, !Task.isCancelled, self.connected else { return }
            for id in self.awayLinks where self.peerPresence(for: id) == .unknown { self.peerReturned(id) }
        }
    }

    private func clearLinkVerification(_ id: String) {
        historyPeers[id] = nil
        historyCursors[id] = nil
        if let page = pages.removeValue(forKey: id) {
            page.task?.cancel()
            if page.task != nil { sendTasks[id] = nil }
        }
        verifiedLinks.remove(id)
        peerPresenceByLink.removeValue(forKey: id)
    }

    private func publishComputerName(_ id: String) {
        guard connected, verifiedLinks.contains(id), linkCanContinue(id), let link = state?.links[id],
              let body = names?.announcement(lastDigest: link.lastComputerNameDigest,
                                             canEnqueue: link.sendCounter < .max && link.outboxHasCapacity) else { return }
        enqueue(body, linkID: id)
    }

    /// False only when the outbox is full. The caller then still has the message and tries again.
    @discardableResult
    private func enqueue(_ body: NativeDeviceLinkBody, linkID: String, advertisesModels: Bool = false) -> Bool {
        guard let link = state?.links[linkID], link.confirmed, link.quarantined != true else { return true }
        var storedBody = body
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        let catalogFallback = macApplication != nil ? Self.macCatalogFallback(for: body) : nil
        if let catalogFallback { storedBody = catalogFallback }
        #endif
        do {
            try change { state in
                guard var link = state.links[linkID], link.sendCounter < .max else { throw HostError.counterExhausted }
                guard link.hasRoom(for: body) else { throw HostError.queueFull }
                let wire = try NativeDeviceLinkEnvelope.seal(storedBody, counter: link.sendCounter, timestamp: now(),
                                                              material: link.material)
                link.sendCounter += 1
                link.outbox.append(wire)
                #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
                if isMacApplication {
                    let terminalID: String? = switch body {
                    case .finished(let id, _): id
                    case .error(let id, let code) where code != .deliveryUnconfirmed: id
                    default: nil
                    }
                    if let terminalID, link.admittedRuns.contains(terminalID) {
                        link.macTerminalRuns = (link.macTerminalRuns ?? []).union([terminalID])
                    }
                }
                #endif
                if let digest = body.computerNameDigest { link.lastComputerNameDigest = digest }
                if advertisesModels { link.supportsModels = true }
                state.links[linkID] = link
            }
        } catch HostError.queueFull {
            statusMessage = "Linked phone messages are waiting for space. Try again after the phone reconnects."
            return false
        } catch {
            quarantine(linkID, reason: .outboundFailure)
            return true
        }
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if catalogFallback != nil { unsentMacCatalog[link.sendCounter] = body }
        #endif
        if case .reply = body {} else {
            traffic[linkID, default: .init()].queuedShortMessage(at: now())
            refusalWaits[linkID]?.cancel()
        }
        drain(linkID)
        return true
    }

    /// Sends one page once. It is never saved and never tried again, so it cannot leave after the
    /// project is no longer shared, after a restart, or from an older version of the app.
    /// Its number is saved as used first: a number must never be used for two different texts.
    private func sendEarlierMessages(scope: HistoryScope, linkID: String,
                                     isCurrent: @escaping @MainActor () -> Bool,
                                     completed: @escaping @MainActor (Bool) -> Void,
                                     read: @escaping @MainActor () async throws -> NativeDeviceLinkBody?) -> Bool {
        guard pages[linkID] == nil, maySendPage(scope: scope, linkID: linkID) else { return false }
        pages[linkID] = Page(scope: scope, read: read, isCurrent: isCurrent, completed: completed)
        sendPage(linkID)
        return true
    }

    func isSendingEarlierMessages(to linkID: String) -> Bool { pages[linkID] != nil }

    private func resetHistory(_ linkID: String) {
        historyPeers[linkID] = nil
        historyCursors[linkID] = nil
        endPage(linkID)
    }

    private func canAnswerHistory(_ linkID: String, probe: HistoryProbe) -> Bool {
        sendsEarlierMessages && library.isReady() && connected && verifiedLinks.contains(linkID)
            && !awayLinks.contains(linkID) && linkCanContinue(linkID)
            && historyPeers[linkID] == probe && (isMacApplication || (0...60_000).contains(now() - probe.time))
    }

    private func historyScope(_ query: NativeLinkedHistoryMessage.Query, thread: UUID) async -> HistoryScope? {
        guard let shared = state?.projects, let sources = await library.load(shared),
              isFixture || sources.profile == profileID, let state else { return nil }
        guard let projectID = query.projectID else {
            return NativeLinkedLibraryCatalog.containsProjectlessHistoryChat(thread, sources: sources) ? .projectless : nil
        }
        guard let ids = try? NativeLinkedLibraryIDs(installIdentity: state.identity),
              let grant = NativeLinkedLibraryCatalog.historyGrant(projectID: projectID, threadID: thread, ids: ids,
                                                                  sources: sources, sharedProjectIDs: state.projects) else { return nil }
        return .project(grant.legacyProjectID)
    }

    private func historyScopeIsAvailable(_ scope: HistoryScope) -> Bool {
        switch scope {
        case .project(let id): return state?.projects.contains(id) == true && projectNames[id] != nil
        case .projectless: return library.isReady()
        }
    }

    private func answerHistory(_ query: NativeLinkedHistoryMessage.Query, before: String?, linkID: String) async {
        guard let probe = historyPeers[linkID], canAnswerHistory(linkID, probe: probe),
              let thread = UUID(uuidString: query.threadID) else { return }
        if let page = pages[linkID] {
            if let before, page.offeredToken == before, page.followUp == nil {
                pages[linkID]?.followUp = query
            }
            return
        }
        let generation = streamID
        let scope = await historyScope(query, thread: thread)
        guard streamID == generation, canAnswerHistory(linkID, probe: probe) else { return }
        guard let scope, let version = library.historyVersion?(thread) else {
            enqueue(.history(.refused(query, .chatUnavailable)), linkID: linkID)
            return
        }
        let previous = historyCursors.removeValue(forKey: linkID)
        let position: NativeLinkedHistoryMessage.Position
        if let before {
            guard let previous, previous.token == before, previous.scope == scope,
                  previous.query.projectID == query.projectID, previous.query.threadID == query.threadID,
                  previous.version == version else {
                enqueue(.history(.refused(query, .refreshRequired)), linkID: linkID)
                return
            }
            position = previous.position
        } else {
            position = .init(storage: nil)
        }

        let token = UUID().uuidString.lowercased()
        var candidate: HistoryCursor?
        var preparedRefusal = false
        let stillAuthorized: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.streamID == generation && self.canAnswerHistory(linkID, probe: probe)
                && self.historyScopeIsAvailable(scope)
        }
        let admitted = sendEarlierMessages(scope: scope, linkID: linkID, isCurrent: { [weak self] in
            stillAuthorized() && (preparedRefusal || self?.library.historyVersion?(thread) == version)
        }, completed: { [weak self] accepted in
            guard let self, accepted, stillAuthorized() else { return }
            self.historyCursors[linkID] = candidate
        }) { [weak self] in
            guard let self, stillAuthorized(), let reader = self.library.readHistory else { return nil }
            candidate = nil
            preparedRefusal = false
            let chunk: NativeChatLogicalHistoryPage
            do {
                chunk = try await reader(thread, version, position.storage)
            } catch {
                guard !Task.isCancelled, stillAuthorized() else { return nil }
                guard await self.historyScope(query, thread: thread) == scope, stillAuthorized() else { return nil }
                preparedRefusal = true
                return .history(.refused(query, self.library.historyVersion?(thread) == version ? .notReady : .refreshRequired))
            }
            guard !Task.isCancelled, stillAuthorized(),
                  await self.historyScope(query, thread: thread) == scope, stillAuthorized() else { return nil }
            guard self.library.historyVersion?(thread) == version else {
                preparedRefusal = true
                return .history(.refused(query, .refreshRequired))
            }
            let viewer = probe.includesOrigin ? self.historyOriginScope(linkID) : nil
            let page = try NativeLinkedHistoryMessage.makePage(query, chunk: chunk, from: position, token: token,
                                                               viewer: viewer)
            candidate = page.next.map { .init(token: token, scope: scope, query: query,
                                               version: version, position: $0) }
            return .history(page.message)
        }
        if !admitted, canAnswerHistory(linkID, probe: probe) { enqueue(.history(.refused(query, .notReady)), linkID: linkID) }
    }

    private func historyOriginScope(_ linkID: String) -> NativeLinkedPhoneOrigin.Scope? {
        guard linkCanContinue(linkID), let profileID, let link = state?.links[linkID],
              (link.localOwner ?? state?.owner) == profileID else { return nil }
        return .init(ownerID: profileID, issuer: link.material.origin,
                     accountBinding: link.material.accountBinding, linkID: linkID)
    }

    private func maySendPage(scope: HistoryScope, linkID: String) -> Bool {
        guard sendsEarlierMessages, let state, let link = state.links[linkID], link.confirmed, link.quarantined != true,
              link.sendCounter < .max, (link.lostPages ?? 0) < Self.maximumLostPages else { return false }
        return historyScopeIsAvailable(scope)
    }

    /// Waits until nothing else is leaving on this link and the device is there.
    private func sendPage(_ linkID: String) {
        guard let page = pages[linkID], page.task == nil, sendTasks[linkID] == nil, connected,
              verifiedLinks.contains(linkID), !awayLinks.contains(linkID), let binding = transportBinding,
              let link = state?.links[linkID], link.outbox.isEmpty, link.session == binding.sessionID,
              hasScope(link, binding: binding, owner: profileID) else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            var accepted = false
            defer {
                // A page that lost its place has no say over the next message.
                if let current = self.pages[linkID], current.id == page.id, current.task != nil {
                    self.pages[linkID] = nil
                    self.sendTasks[linkID] = nil
                    page.completed(accepted)
                    if accepted, let query = current.followUp, let before = current.offeredToken {
                        Task { [weak self] in await self?.answerHistory(query, before: before, linkID: linkID) }
                    }
                    if self.stoppedDeliveryTimeout != nil, self.sendTasks.isEmpty { self.closeTransport() }
                    else { self.drain(linkID); self.sendReplyPiece(linkID) }
                    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
                    self.drainMacInbox()
                    #endif
                }
            }
            guard !Task.isCancelled, self.maySendPage(scope: page.scope, linkID: linkID),
                  let body = try? await page.read(), !Task.isCancelled, self.pages[linkID]?.id == page.id,
                  self.maySendPage(scope: page.scope, linkID: linkID), page.isCurrent(),
                  let link = self.state?.links[linkID] else { return }
            // A message that came during the read has the lower number. It leaves first, then the page is read again.
            guard link.outbox.isEmpty else {
                self.pages[linkID]?.task = nil
                self.sendTasks[linkID] = nil
                self.drain(linkID)
                return
            }
            let counter = link.sendCounter
            guard let frame = try? NativeDeviceLinkEnvelope.seal(body, counter: counter, timestamp: self.now(),
                                                                 material: link.material),
                  (try? self.change {
                      $0.links[linkID]?.sendCounter = counter + 1
                      $0.links[linkID]?.lostPages = (link.lostPages ?? 0) + 1
                  }) != nil, !Task.isCancelled, self.pages[linkID]?.id == page.id, page.isCurrent() else { return }
            if case .history(.page(_, _, let next)) = body { self.pages[linkID]?.offeredToken = next }
            guard (try? await self.writeTransport(link: link, frame: frame, counter: counter, ephemeralPage: true)) != nil,
                  !Task.isCancelled,
                  self.pages[linkID]?.id == page.id else { return }
            accepted = true
            try? self.change { $0.links[linkID]?.lostPages = nil }
            self.relayAcceptedFrame()
        }
        pages[linkID]?.task = task
        sendTasks[linkID] = task
    }

    /// The page can be with the relay already. Otherwise it no longer leaves.
    private func endPage(_ linkID: String) {
        guard let page = pages[linkID] else { return }
        if let task = page.task { task.cancel() }
        else {
            pages[linkID] = nil
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            drainMacInbox()
            #endif
        }
    }

    /// Takes the text of unshared projects out of the messages that are already sealed. Messages leave one
    /// at a time, so only the first can have been sent. The others keep their numbers, and with them
    /// the order and the link. A run from before a restart can be of any project, so its text goes too.
    /// Nil when a waiting message cannot be read: nobody knows then what it would tell.
    private func outbox(of link: Link, id: String, without projects: Set<String>) -> [String]? {
        guard link.outbox.count > 1 else { return link.outbox }
        guard link.sendCounter > UInt64(link.outbox.count) else { return nil }
        let first = link.sendCounter - UInt64(link.outbox.count)
        var changedRuns: Set<String> = []
        func isRemoved(_ run: String) -> Bool {
            runProjects[.init(linkID: id, id: run)].map(projects.contains) ?? true
        }
        return try? link.outbox.enumerated().map { index, frame in
            guard index > 0 else { return frame }
            return try NativeDeviceLinkEnvelope.rewrite(frame, counter: first + UInt64(index),
                                                                material: link.material) { body in
                switch body {
                case .reply(let run, _) where isRemoved(run):
                    changedRuns.insert(run)
                    return .reply(runId: run, text: " ")
                case .approval(let run, let approval, _, let deadline) where isRemoved(run):
                    return .approval(runId: run, approvalId: approval, summary: "No longer shared", deadline: deadline)
                case .finished(let run, .complete) where changedRuns.contains(run):
                    return .finished(runId: run, reason: .stopped)
                case .catalogOffer(let request, let offered, let features):
                    return .catalogOffer(requestId: request, projects: offered.filter { !projects.contains($0.id) },
                                         features: features)
                case .catalog(.page(let page)):
                    return .catalog(.refused(requestID: page.requestID, .notReady))
                case .catalog(.chatsPage(let request, _, _, _)):
                    return .catalog(.refused(requestID: request, .notReady))
                case .catalog(.changed(let change)):
                    // An unknown epoch makes the device ask for the whole list.
                    return .catalog(.changed(.init(epoch: UUID().uuidString.lowercased(), from: change.from,
                                                   revision: change.revision)))
                default: return nil
                }
            } ?? frame
        }
    }

    /// Text that waits here has not left. The device is told that the reply was stopped.
    private func dropUnsentReplies(project: String) {
        for run in runs.values where run.project == project { run.pendingReply = "" }
        for run in finishingRuns where run.project == project && !run.pendingReply.isEmpty {
            run.pendingReply = ""
            run.closing = run.closing?.map {
                if case .finished(let id, _) = $0 { .finished(runId: id, reason: .stopped) } else { $0 }
            }
            sealEnd(run)
        }
    }

    private func drain(_ id: String) {
        guard sendTasks[id] == nil, connected, verifiedLinks.contains(id), let binding = transportBinding,
              let link = state?.links[id], link.confirmed, link.quarantined != true, link.session == binding.sessionID,
              hasScope(link, binding: binding, owner: profileID), !link.outbox.isEmpty else { return }
        if isMacApplication, awayLinks.contains(id) { return }
        let generation = listenerID
        let stream = streamID
        sendTasks[id] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.listenerID == generation, self.streamID == stream {
                    self.sendTasks[id] = nil
                    if self.stoppedDeliveryTimeout != nil, self.sendTasks.isEmpty { self.closeTransport() }
                    else {
                        self.sendPage(id)
                        self.sendReplyPiece(id)
                        self.scheduleLibraryChange(id)
                    }
                }
            }
            var backoff = NativeDeviceLinkReconnectBackoff(unitRandom: self.unitRandom)
            while !Task.isCancelled, self.listenerID == generation, self.streamID == stream,
                  self.connected, self.verifiedLinks.contains(id), let link = self.state?.links[id],
                  let wire = link.outbox.first {
                do {
                    if self.isMacApplication, self.awayLinks.contains(id) { return }
                    if self.isMacApplication, link.sendCounter <= UInt64(link.outbox.count) {
                        throw HostError.counterExhausted
                    }
                    try await self.writeTransport(link: link, frame: wire,
                                                  counter: link.sendCounter - min(link.sendCounter, UInt64(link.outbox.count)))
                    guard !Task.isCancelled, self.listenerID == generation, self.streamID == stream,
                          self.verifiedLinks.contains(id), self.state?.links[id]?.outbox.first == wire else { return }
                    try self.change { $0.links[id]?.outbox.removeFirst(); $0.links[id]?.lostPages = nil }
                    self.sealWaitingEnds(id)
                    if self.state?.links[id]?.outbox.isEmpty == true {
                        self.traffic[id]?.queueIsEmpty()
                        self.publishComputerName(id)
                    }
                    backoff.reset()
                    self.relayAcceptedFrame()
                } catch {
                    guard !Task.isCancelled, self.listenerID == generation, self.streamID == stream,
                          self.state?.links[id]?.outbox.first == wire else { return }
                    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
                    if self.isMacApplication, error as? NativeMacPeerRecoveryFailure == .hostDeliveryUnconfirmed {
                        do { try self.retireUnconfirmedMacFrame(wire, link: link); backoff.reset(); continue }
                        catch { self.quarantine(id, reason: .outboundFailure); return }
                    }
                    #endif
                    if Self.authoritativeRevocation(error) {
                        self.removeLink(id, notifyRelay: false)
                        return
                    }
                    guard Self.isTransient(error) else {
                        if Self.isAmbiguousAuthorizationFailure(error) { self.pauseLink(id) }
                        else { self.quarantine(id, reason: .outboundFailure) }
                        return
                    }
                    let delay: Duration
                    if case .http(429, _) = error as? NativeDeviceLinkRelayError {
                        // The text gives way to the account's other Macs in both cases.
                        self.replySlowdown = min(self.replySlowdown * 2, 8)
                        self.replySlowdownChanged = self.now()
                        delay = self.traffic[id]?.shortMessageWaits(now: self.now()) == true
                            ? NativeDeviceLinkTraffic.shortMessageRetry : self.replyInterval(id)
                        await self.waitAfterRefusal(delay, linkID: id)
                        continue
                    }
                    delay = backoff.nextDelay()
                    do { try await self.sleep(delay) } catch { return }
                }
            }
        }
    }

    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    private func invalidateUnsentMacCatalog() {
        unsentMacCatalog.removeAll()
        macCatalogEpoch = UUID()
    }

    /// A catalog answer is a snapshot for a particular read. Only a reply
    /// containing no shared names or chat data belongs in this durable queue.
    private static func macCatalogFallback(for body: NativeDeviceLinkBody) -> NativeDeviceLinkBody? {
        switch body {
        case .projects(let request, let projects, let supportsModels) where !projects.isEmpty:
            return .projects(requestId: request, projects: [], supportsModels: supportsModels)
        case .catalogOffer(let request, let projects, let features) where !projects.isEmpty:
            return .catalogOffer(requestId: request, projects: [], features: features)
        case .catalog(.page(let page)) where !page.projects.isEmpty || !page.chats.isEmpty:
            return .catalog(.refused(requestID: page.requestID, .notReady))
        case .catalog(.chatsPage(let request, _, let chats, _)) where !chats.isEmpty:
            return .catalog(.refused(requestID: request, .notReady))
        case .catalog(.changed(let change)) where !change.projects.isEmpty || !change.chats.isEmpty:
            return .catalog(.changed(.init(epoch: UUID().uuidString.lowercased(), from: change.from, revision: change.revision)))
        default:
            return nil
        }
    }

    private func withdrawnMacRuns(for link: Link, removing projects: Set<String>) -> Set<String> {
        let linkID = link.material.linkId
        var withdrawn = link.macWithdrawnRuns ?? []
        for (key, project) in runProjects where key.linkID == linkID && projects.contains(project) {
            if link.admittedRuns.contains(key.id) { withdrawn.insert(key.id) }
        }
        // After a restart a staged head may belong to an unknown run. Fence
        // its original body for safe receipt or retirement instead of editing it.
        if let first = link.outbox.first, link.sendCounter > UInt64(link.outbox.count),
           let body = try? macApplicationBody(first, counter: link.sendCounter - UInt64(link.outbox.count), link: link),
           let id = body.macRunIdentifier, link.admittedRuns.contains(id),
           runProjects[.init(linkID: linkID, id: id)] == nil {
            withdrawn.insert(id)
        }
        return withdrawn
    }

    private func retireUnconfirmedMacFrame(_ frame: String, link: Link) throws {
        let id = link.material.linkId
        let counter = link.sendCounter - UInt64(link.outbox.count)
        let missing = try macApplicationBody(frame, counter: counter, link: link)
        let runID = missing.macRunIdentifier
        let isRecoveryNotice: Bool = if case .error(_, .deliveryUnconfirmed) = missing { true } else { false }
        try change { state in
            guard var current = state.links[id], current.outbox.first == frame else { throw HostError.wrongScope }
            current.outbox.removeFirst()
            if let runID {
                guard current.sendCounter < .max else { throw HostError.counterExhausted }
                let notice = NativeDeviceLinkBody.error(runId: runID, code: .deliveryUnconfirmed)
                current.outbox.append(try NativeDeviceLinkEnvelope.seal(notice, counter: current.sendCounter,
                    timestamp: now(), material: current.material))
                current.sendCounter += 1
            }
            state.links[id] = current
        }
        if !isRecoveryNotice, let runID, let run = runs[.init(linkID: id, id: runID)] {
            complete(run, reason: .stopped, cancel: true)
        }
        sealWaitingEnds(id)
    }

    private func macApplicationBody(_ frame: String, counter: UInt64, link: Link) throws -> NativeDeviceLinkBody {
        var body: NativeDeviceLinkBody?
        _ = try NativeDeviceLinkEnvelope.rewrite(frame, counter: counter, material: link.material) {
            body = $0
            return nil
        }
        guard let body else { throw HostError.unavailable }
        return body
    }
    #endif

    private func writeTransport(link: Link, frame: String, counter: UInt64, ephemeralPage: Bool = false) async throws {
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if let macApplication {
            guard macApplication.scope.linkID == link.material.linkId, macApplication.isCurrent() else {
                throw HostError.wrongScope
            }
            if let catalog = unsentMacCatalog.removeValue(forKey: counter) {
                let epoch = macCatalogEpoch
                try await macApplication.write(catalog, nil) { [weak self] in
                    macApplication.isCurrent() && self?.macCatalogEpoch == epoch
                }
            } else {
                let body = try macApplicationBody(frame, counter: counter, link: link)
                let runID: String? = switch body {
                case .reply(let id, _), .approval(let id, _, _, _): id
                default: nil
                }
                try await macApplication.write(body, ephemeralPage ? nil : counter) { [weak self] in
                    guard let self, macApplication.isCurrent(), self.linkCanContinue(macApplication.scope.linkID) else { return false }
                    guard let runID else { return true }
                    return self.state?.links[macApplication.scope.linkID]?.macWithdrawnRuns?.contains(runID) != true
                }
            }
            return
        }
        #endif
        guard let relay else { throw HostError.unavailable }
        try await relay.send(linkID: link.material.linkId, frame: frame)
    }

    /// Ends early when a short message joins the queue. The caller checks whether its own task goes on.
    private func waitAfterRefusal(_ delay: Duration, linkID: String) async {
        let wait = Task { try await self.sleep(delay) }
        refusalWaits[linkID] = wait
        await withTaskCancellationHandler { _ = await wait.result } onCancel: { wait.cancel() }
        if refusalWaits[linkID] == wait { refusalWaits[linkID] = nil }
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

    private func quarantine(_ id: String, reason: LinkQuarantineReason) {
        guard let link = state?.links[id], link.quarantined != true else { return }
        try? change {
            $0.links[id]?.quarantined = true
            $0.links[id]?.quarantineReason = reason
        }
        pauseLink(id)
    }

    private func pauseLink(_ id: String) {
        clearLinkVerification(id)
        sendTasks[id]?.cancel()
        sendTasks[id] = nil
        for run in runs.values where run.linkID == id { complete(run, reason: .stopped, cancel: true) }
        endChatAccess?(.link(id))
        refreshPresentation()
    }

    private func removeLink(_ id: String, notifyRelay: Bool) {
        guard let link = state?.links[id] else { return }
        forgetProjectlessCapability(id)
        endLibraryFeed(id)
        finishReceiveReplay(id)
        receiveFailures[id] = nil
        traffic[id] = nil
        clearLinkVerification(id)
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
        let cutoff = link.flatMap { link -> Int64? in
            if link.replacement?.cancelled == true || replacementWasCancelled(id) { return nil }
            return (offer?.expiresAt ?? Int64(link.date.timeIntervalSince1970 * 1_000) + 300_000) + 10_000
        }
        try? change {
            if let index = $0.revocations.firstIndex(where: { $0.id == id }) {
                if link?.replacement?.cancelled == true || replacementWasCancelled(id) { $0.revocations[index].notBefore = nil }
            } else {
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
            if state?.links[revocation.id] != nil,
               state?.links[revocation.id]?.replacement?.cancelled != true,
               !replacementWasCancelled(revocation.id) {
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
            var backoff = NativeDeviceLinkReconnectBackoff(unitRandom: self.unitRandom)
            while !Task.isCancelled {
                guard self.relay?.binding == relay.binding, self.authorizationIsCurrent() else { return }
                var progressed = false
                for revocation in self.pendingRevocations(over: relay) {
                    if await self.submitRevocation(revocation, over: relay) { progressed = true }
                }
                if progressed { backoff.reset() }
                if self.ceremonyRequested,
                   !self.pendingRevocations(over: relay).contains(where: { self.blocksOffer($0) }) {
                    self.offer()
                }
                if self.pendingRevocations(over: relay).isEmpty {
                    self.offer()
                    return
                }
                guard self.relay?.binding == relay.binding else { return }
                do { try await self.sleep(backoff.nextDelay()) } catch { return }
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
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if let macApplication { return isEnabled && macApplication.isCurrent() }
        #endif
        guard isEnabled, let relay else { return false }
        return isFixture || (profileID != nil && connection?.hostedSession?.deviceLinkRelay()?.binding == relay.binding)
    }

    func linkCanContinue(_ id: String) -> Bool {
        guard authorizationIsCurrent(), let binding = transportBinding, let link = state?.links[id], link.confirmed,
              link.quarantined != true, link.session == binding.sessionID else { return false }
        return hasScope(link, binding: binding, owner: profileID)
    }

    func mayUse(project: String, mode: NativeDeviceLinkMode) -> Bool {
        authorizationIsCurrent() && state?.projects.contains(project) == true &&
            projectNames[project] != nil && mode.rank <= ceiling.rank
    }

    private func mayContinue(_ run: Run) -> Bool {
        if let project = run.project { return mayUse(project: project, mode: run.mode) }
        return authorizationIsCurrent() && library.isReady() && run.mode == .askForApproval
    }

    func admit(runID: String, chatID: String, project: String?, mode: NativeDeviceLinkMode,
               prompt: String, linkID: String, modelID: String?, namedThread: UUID? = nil,
               createsProjectlessChat: Bool = false) {
        guard verifiedLinks.contains(linkID), linkCanContinue(linkID), let link = state?.links[linkID],
              !link.admittedRuns.contains(runID) else { return }
        guard isEnabled else { enqueue(.error(runId: runID, code: .deviceOff), linkID: linkID); return }
        guard mode.rank <= ceiling.rank, project != nil || mode == .askForApproval else {
            enqueue(.error(runId: runID, code: .approvalModeForbidden), linkID: linkID); return
        }
        if let project {
            guard state?.projects.contains(project) == true else {
                enqueue(.error(runId: runID, code: .projectUnavailable), linkID: linkID); return
            }
        } else {
            guard namedThread != nil || createsProjectlessChat, projectlessPeers.contains(linkID), library.isReady() else {
                enqueue(.error(runId: runID, code: .deviceOff), linkID: linkID); return
            }
        }
        guard let startRun else { enqueue(.error(runId: runID, code: .deviceOff), linkID: linkID); return }
        guard !runs.values.contains(where: {
            $0.linkID == linkID && $0.project == project && (project == nil || $0.chatID == chatID)
        }) else {
            enqueue(.error(runId: runID, code: .runBusy), linkID: linkID); return
        }
        guard link.admittedRuns.count < 4096 else {
            statusMessage = "The linked phone reached its saved request limit."
            enqueueRunError(runID: runID, code: .runBusy, linkID: linkID)
            return
        }
        guard (try? change({ $0.links[linkID]?.admittedRuns.insert(runID) })) != nil else { return }
        // A colon cannot appear in a wire identifier, so this cannot collide with a legacy key.
        let mappingKey = (project ?? "") + ":" + chatID
        let previousThread = link.threads[mappingKey]
        let mappedThread = namedThread ?? previousThread
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        let allowsReviewedDelete = macApplication?.actions.contains(.approve) == true
        #else
        let allowsReviewedDelete = false
        #endif
        let request = NativePhoneRunRequest(id: runID, chatID: chatID, projectID: project, mode: mode,
                                            prompt: prompt, threadID: mappedThread,
                                            legacyThreadID: mappedThread == nil ? link.threads[chatID] : nil,
                                            linkID: linkID, modelID: modelID, namesChat: namedThread != nil,
                                            historyOriginScope: historyOriginScope(linkID),
                                            allowsReviewedDelete: allowsReviewedDelete,
                                            createsProjectlessChat: createsProjectlessChat && mappedThread == nil)
        let key = RunKey(linkID: linkID, id: runID)
        let current = Run(key: key, project: project, chatID: chatID, mode: mode)
        runs[key] = current
        runProjects[key] = project ?? ""
        current.task = Task { [weak self, weak current] in
            guard let self, let current else { return }
            if project != nil { await self.refreshProjects() }
            guard self.runs[key] === current else { return }
            guard self.mayContinue(current) else {
                self.rejectRun(current, failure: .init(project == nil ? .deviceOff : .projectUnavailable))
                return
            }
            if let modelID, self.loadModels?().models.contains(where: { $0.id == modelID }) != true {
                self.rejectRun(current, failure: .init(.modelUnavailable))
                return
            }

            let valid: @MainActor () -> Bool = { [weak self, weak current] in
                guard let self, let current, !Task.isCancelled else { return false }
                return self.runs[key] === current &&
                    self.mayContinue(current) && self.linkCanContinue(linkID)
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
                    if modelID != nil || namedThread != nil, self.state?.links[linkID]?.threads[mappingKey] == handle.threadID {
                        // An explicit route can disappear during the final admission check.
                        // Keep the previous chat binding if the prepared handle never starts.
                        try? self.change { state in
                            state.links[linkID]?.threads[mappingKey] = previousThread
                            if link.threads[chatID] == handle.threadID {
                                state.links[linkID]?.threads[chatID] = handle.threadID
                            }
                        }
                    }
                    handle.stop()
                    throw error
                }
                current.handle = handle
                if let namedThread { self.forgetOtherChatIDs(of: namedThread, keeping: mappingKey, linkID: linkID) }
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
                // Only a device that named a chat knows this code.
                let isKnown = failure.reason != .chatUnavailable || namedThread != nil
                self.rejectRun(current, failure: isKnown ? failure : .init(.projectUnavailable, localNotice: failure.localNotice))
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
        scheduleLibraryChange(current.linkID)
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
            waitForReplyTurn(current.linkID)
        case .approval(let nativeID, let summary):
            guard current.project != nil else {
                complete(current, reason: .failed, cancel: true)
                return
            }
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
        guard let current = runs[key], let project = current.project, let handle = current.handle,
              let index = state?.approvals.firstIndex(where: {
                  $0.id == approvalID && $0.linkID == key.linkID && $0.runID == key.id && $0.choice == nil
              }), let approval = state?.approvals[index] else { return false }
        let allow = requested && now() < approval.deadline && mayUse(project: project, mode: current.mode)
        guard (try? change({ $0.approvals[index].choice = allow })) != nil else { return false }
        current.approvalTasks.removeValue(forKey: approvalID)?.cancel()
        if fromPhone || requested != allow { handle.decide(approval.nativeID, allow) }
        return !fromPhone && requested == allow
    }

    private func disconnectMacRun(_ run: Run) {
        let detach = run.handle?.detachFromMac
        detach?()
        run.pendingReply = ""
        complete(run, reason: .stopped, cancel: detach == nil)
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
        var closing: [NativeDeviceLinkBody] = []
        let pending = state?.approvals.filter { $0.linkID == current.linkID && $0.runID == current.id } ?? []
        if !pending.isEmpty {
            try? change { $0.approvals.removeAll(where: { pending.contains($0) }) }
            closing = pending.map {
                .approvalResult(runId: current.id, approvalId: $0.id.uuidString.lowercased(), allow: false)
            }
        }
        closing.append(.finished(runId: current.id, reason: reason))
        current.closing = closing
        finishingRuns.append(current)
        sealEnd(current)
        if current.closing?.isEmpty == false { waitForReplyTurn(current.linkID) }
    }

    /// The last piece and the end of a reply do not wait for the interval. Longer text takes its turns first.
    private func sealEnd(_ run: Run) {
        // A device ignores messages older than two minutes. Text for one that is away stays here.
        guard run.closing != nil, !awayLinks.contains(run.linkID) else { return }
        let (piece, rest) = Self.nextPiece(run.pendingReply)
        guard rest.isEmpty else { return }
        guard piece.isEmpty || enqueue(.reply(runId: run.id, text: piece), linkID: run.linkID) else { return }
        run.pendingReply = ""
        while let next = run.closing?.first {
            guard enqueue(next, linkID: run.linkID) else { return }
            run.closing?.removeFirst()
        }
        finishingRuns.removeAll { $0 === run }
        scheduleLibraryChange(run.linkID)
    }

    /// An end that found no room is tried again after a frame left, and after a reconnect.
    private func sealWaitingEnds(_ linkID: String) {
        for run in finishingRuns where run.linkID == linkID { sealEnd(run) }
    }

    private func replyInterval(_ linkID: String) -> Duration {
        let all = runs.values.filter { $0.handle != nil } + finishingRuns
        let normal = Self.replyInterval(chatsOnLink: all.filter { $0.linkID == linkID }.count, allChats: all.count)
        return replySlowdown == 1 ? normal : max(normal, min(normal * replySlowdown, .seconds(10)))
    }

    private func relayAcceptedFrame() {
        guard replySlowdown > 1, now() - replySlowdownChanged >= 60_000 else { return }
        replySlowdown /= 2
        replySlowdownChanged = now()
    }

    private func waitingReplies(_ linkID: String) -> [Run] {
        (finishingRuns + runs.values.filter { !$0.pendingReply.isEmpty }).filter { $0.linkID == linkID }
    }

    /// The chats of a link share its interval, so the link sends one piece at a time.
    private func waitForReplyTurn(_ linkID: String) {
        guard replyTimers[linkID] == nil, !replyIsDue.contains(linkID) else { return }
        let wait = max(replyInterval(linkID) / max(1, waitingReplies(linkID).count),
                       traffic[linkID]?.replyPause(now: now()) ?? .zero)
        replyTimers[linkID] = Task { [weak self] in
            guard let self else { return }
            let slept: Void? = try? await self.sleep(wait)
            self.replyTimers[linkID] = nil
            guard slept != nil else { return }
            self.replyIsDue.insert(linkID)
            self.sendReplyPiece(linkID)
        }
    }

    /// Seals the next piece only when no sealed frame is left on this link. An approval or a stop
    /// therefore waits for at most the one frame that is already leaving.
    private func sendReplyPiece(_ linkID: String) {
        guard replyIsDue.contains(linkID) else { return }
        guard let link = state?.links[linkID] else {
            replyIsDue.remove(linkID)
            finishingRuns.removeAll { $0.linkID == linkID }
            return
        }
        // A stopped chat ends first. The others take turns.
        guard let run = waitingReplies(linkID).min(by: {
            ($0.wasStopped ? 0 : 1, $0.lastTurn) < ($1.wasStopped ? 0 : 1, $1.lastTurn)
        }) else { replyIsDue.remove(linkID); return }
        guard connected, verifiedLinks.contains(linkID), !awayLinks.contains(linkID),
              sendTasks[linkID] == nil, link.outbox.isEmpty else { return }
        replyIsDue.remove(linkID)
        replyTurn += 1
        run.lastTurn = replyTurn
        let (piece, rest) = Self.nextPiece(run.pendingReply)
        if piece.isEmpty || enqueue(.reply(runId: run.id, text: piece), linkID: linkID) { run.pendingReply = rest }
        if rest.isEmpty { sealEnd(run) }
        if !waitingReplies(linkID).isEmpty { waitForReplyTurn(linkID) }
    }

    /// The connection is closing. What did not fit cannot leave any more, so the phone is told that
    /// the reply is incomplete.
    private func endFinishingRuns() {
        let ending = finishingRuns
        finishingRuns.removeAll()
        for run in ending {
            for body in run.closing ?? [] {
                if case .finished(let id, let reason) = body, !run.pendingReply.isEmpty, reason == .complete {
                    enqueue(.finished(runId: id, reason: .failed), linkID: run.linkID)
                } else { enqueue(body, linkID: run.linkID) }
            }
        }
    }

    private static func nextPiece(_ text: String) -> (piece: String, rest: String) {
        let scalars = text.unicodeScalars
        var piece = String.UnicodeScalarView(), bytes = 0, end = scalars.startIndex
        while end < scalars.endIndex {
            let scalar = scalars[end]
            if allowedText(scalar) {
                bytes += UTF8.width(scalar)
                guard bytes <= 4096 else { break }
                piece.append(scalar)
            }
            end = scalars.index(after: end)
        }
        return (String(piece), String(scalars[end...]))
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

// MARK: - The library list of linked devices

extension NativeDeviceLinkHost {
    /// A chat, a folder or an activity may have changed. Devices with an open list hear of it later, combined.
    func libraryMayHaveChanged() {
        for id in libraryFeeds.keys {
            changedLibraryFeeds.insert(id)
            scheduleLibraryChange(id)
        }
    }

    private func forgetProjectlessCapability(_ linkID: String) {
        projectlessPeers.remove(linkID)
        projectlessCatalogPeers.remove(linkID)
    }

    private func endLibraryFeed(_ linkID: String) {
        libraryFeeds[linkID] = nil
        changedLibraryFeeds.remove(linkID)
        libraryTimers.removeValue(forKey: linkID)?.cancel()
    }

    private func endLibraryFeeds() { Array(libraryFeeds.keys).forEach(endLibraryFeed) }

    private func offerLibrary(requestID: String, projects: [NativeDeviceLinkBody.Project], linkID: String) {
        let offers = library.isReady()
        if !offers { endLibraryFeed(linkID) } else if libraryFeeds[linkID] == nil { libraryFeeds[linkID] = .init() }
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        if offers && macApplication?.actions.contains(.send) != false { projectlessCatalogPeers.insert(linkID) }
        #else
        if offers { projectlessCatalogPeers.insert(linkID) }
        #endif
        enqueue(.catalogOffer(requestId: requestID, projects: projects,
                              features: offers ? ["models", NativeDeviceLinkWire.catalogFeature] : ["models"]),
                linkID: linkID, advertisesModels: true)
    }

    private func answerLibrary(_ message: NativeLinkedCatalogMessage, linkID: String) async {
        let requestID: String
        switch message {
        case .list(let id, _, _), .chats(let id, _, _): requestID = id
        case .stop: libraryFeeds[linkID]?.close(); return
        default: return
        }
        let generation = listenerID, stream = streamID
        let sources = await librarySources(for: linkID)
        guard listenerID == generation, streamID == stream, connected, verifiedLinks.contains(linkID),
              linkCanContinue(linkID) else { return }
        // Only a device that knows the list can ask, so it also knows this answer.
        guard let sources, let state, let link = state.links[linkID], var feed = libraryFeeds[linkID],
              let ids = try? NativeLinkedLibraryIDs(installIdentity: state.identity) else {
            enqueue(.catalog(.refused(requestID: requestID, .notReady)), linkID: linkID)
            return
        }
        // The shared folders are read after the wait. One that was unshared meanwhile is not in the answer.
        switch message {
        case .list(_, let known, let page):
            let catalog = Self.catalog(ids: ids, sources: sources, sharedProjectIDs: state.projects)
            let answer = feed.answer(requestID: requestID, known: known, page: page,
                                     rows: .init(catalog, linkedChatIDs: Self.chatIDs(of: link)), hostID: ids.hostID, now: now())
            libraryFeeds[linkID] = feed
            enqueue(.catalog(answer), linkID: linkID)
        case .chats(_, let projectID, let before):
            let cursor = before.flatMap(NativeLinkedLibraryCatalog.Cursor.init(text:))
            guard let found = NativeLinkedLibraryCatalog.chats(in: projectID, before: cursor,
                limit: NativeLinkedCatalogMessage.maximumChatsPerRequest, ids: ids, sources: sources,
                sharedProjectIDs: state.projects) else {
                enqueue(.catalog(.refused(requestID: requestID, .projectUnavailable)), linkID: linkID)
                return
            }
            guard before == nil || cursor != nil else {
                enqueue(.catalog(.refused(requestID: requestID, .notReady)), linkID: linkID)
                return
            }
            let rows = NativeLinkedLibraryFeed.Rows.chats(found.rows, linkedChatIDs: Self.chatIDs(of: link))
            enqueue(.catalog(.chatsPage(requestID: requestID, projectID: projectID, chats: rows, next: found.next?.text)),
                    linkID: linkID)
        default: return
        }
    }

    private func librarySources(for linkID: String) async -> NativeLinkedLibraryCatalog.Sources? {
        guard libraryFeeds[linkID] != nil, library.isReady(), let shared = state?.projects else { return nil }
        return await library.load(shared)
    }

    private static func catalog(ids: NativeLinkedLibraryIDs, sources: NativeLinkedLibraryCatalog.Sources,
                                sharedProjectIDs: Set<String>) -> NativeLinkedLibraryCatalog {
        .build(ids: ids, profile: sources.profile, currentProjects: sources.projects, sharedProjectIDs: sharedProjectIDs,
               chatHeads: sources.chatHeads, activityByThreadID: sources.activityByThreadID)
    }

    /// The chat IDs of this one device. IDs of another link must never be in its list.
    private static func chatIDs(of link: Link) -> [UUID: String] {
        var result: [UUID: String] = [:]
        // Keys with a project come last and win over those from before projects were saved with them.
        let keys = link.threads.keys.sorted { ($0.contains(":") ? 1 : 0, $0) < ($1.contains(":") ? 1 : 0, $1) }
        for key in keys {
            guard let thread = link.threads[key] else { continue }
            result[thread] = key.split(separator: ":", maxSplits: 1).last.map(String.init)
        }
        return result
    }

    /// The device's latest chat ID for a chat counts.
    private func forgetOtherChatIDs(of thread: UUID, keeping key: String, linkID: String) {
        guard let threads = state?.links[linkID]?.threads,
              threads.contains(where: { $0.value == thread && $0.key != key }) else { return }
        try? change { $0.links[linkID]?.threads = threads.filter { $0.value != thread || $0.key == key } }
    }

    /// Without presence, a device counts as there for two minutes after its last message. A suspended
    /// app would otherwise collect changes in the relay's queue and leave no room for replies.
    private func deviceIsThere(_ linkID: String) -> Bool {
        guard connected, verifiedLinks.contains(linkID), !awayLinks.contains(linkID), linkCanContinue(linkID) else { return false }
        switch peerPresence(for: linkID) {
        case .online: return true
        case .offline: return false
        case .unknown:
            guard let seen = state?.links[linkID]?.lastSeen else { return false }
            return now() - Int64(seen.timeIntervalSince1970 * 1_000) <= 120_000
        }
    }

    private func hasRun(on linkID: String) -> Bool {
        runs.values.contains { $0.linkID == linkID } || finishingRuns.contains { $0.linkID == linkID }
    }

    private func deviceIsBack(_ linkID: String) {
        guard var feed = libraryFeeds[linkID] else { return }
        if feed.hasUnconfirmedRemoval, deviceIsThere(linkID) {
            let removal = feed.repeatedRemoval(now: now())
            libraryFeeds[linkID] = feed
            if let removal { enqueue(.catalog(removal), linkID: linkID) }
        }
        scheduleLibraryChange(linkID)
    }

    /// Runs after the share was removed and saved. It does not wait for the interval or for a running chat.
    private func withdrawFromLibraryFeeds(_ projects: Set<String>) {
        for (id, var feed) in libraryFeeds {
            let removal = feed.unshare(legacyProjectIDs: projects, deviceIsThere: deviceIsThere(id), now: now())
            libraryFeeds[id] = feed
            if let removal { enqueue(.catalog(removal), linkID: id) }
        }
    }

    /// A change is read and sealed only when it is its turn, so no old ones collect.
    private func scheduleLibraryChange(_ linkID: String) {
        guard changedLibraryFeeds.contains(linkID), libraryTimers[linkID] == nil, !hasRun(on: linkID), deviceIsThere(linkID),
              let delay = libraryFeeds[linkID]?.changeDelay(at: now()) else { return }
        libraryTimers[linkID] = Task { [weak self] in
            guard let self else { return }
            // Several changes often come together, for example at the end of a reply.
            let slept: Void? = try? await self.sleep(.milliseconds(max(delay, 1_500)))
            guard slept != nil, !Task.isCancelled else { return }
            await self.sendLibraryChange(linkID)
        }
    }

    private func mayChangeLibrary(_ linkID: String) -> Bool {
        !hasRun(on: linkID) && deviceIsThere(linkID) && sendTasks[linkID] == nil && state?.links[linkID]?.outbox.isEmpty == true
    }

    private func sendLibraryChange(_ linkID: String) async {
        guard let epoch = libraryFeeds[linkID]?.epoch else { return }
        guard mayChangeLibrary(linkID) else { libraryTimers[linkID] = nil; return }
        changedLibraryFeeds.remove(linkID)
        let sources = await librarySources(for: linkID)
        guard !Task.isCancelled, var feed = libraryFeeds[linkID], feed.epoch == epoch else { return }
        libraryTimers[linkID] = nil
        guard let sources, mayChangeLibrary(linkID), let state, let link = state.links[linkID],
              let ids = try? NativeLinkedLibraryIDs(installIdentity: state.identity) else {
            changedLibraryFeeds.insert(linkID)
            return
        }
        let rows = NativeLinkedLibraryFeed.Rows(Self.catalog(ids: ids, sources: sources, sharedProjectIDs: state.projects),
                                                linkedChatIDs: Self.chatIDs(of: link))
        let change = feed.change(to: rows, now: now())
        libraryFeeds[linkID] = feed
        if !feed.isUpToDate(with: rows) { changedLibraryFeeds.insert(linkID) }
        if let change { enqueue(.catalog(change), linkID: linkID) } else { scheduleLibraryChange(linkID) }
    }
}

extension NativeDeviceLinkHost {
    /// Each chat gets a piece this often. Slow enough for the relay's limit of 48 messages a minute for one
    /// link and 128 for the account, with room left for stops, approvals and other devices.
    static func replyInterval(chatsOnLink: Int, allChats: Int) -> Duration {
        .milliseconds(max(1600, 1500 * chatsOnLink, 750 * allChats))
    }
}

#if !FUSION_RELEASE_BUILD && (FUSION_VISUAL_QA_PROFILE || DEBUG)
extension NativeDeviceLinkHost {
    static func preview(isEnabled: Bool = true, phones: [Phone] = [], relinkNotice: String? = nil) -> NativeDeviceLinkHost {
        let host = NativeDeviceLinkHost(storage: InMemoryDeviceLinkPreviewStorage())
        host.isEnabled = isEnabled
        host.isPreview = true
        host.phones = phones
        host.relinkNotice = relinkNotice
        return host
    }
}
#endif

#if !FUSION_RELEASE_BUILD && (FUSION_VISUAL_QA_PROFILE || DEBUG)
private final class InMemoryDeviceLinkPreviewStorage: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    private var data: Data?
    func load() throws -> Data? { data }
    func save(_ data: Data) throws { self.data = data }
    func replace(_ data: Data, expected: Data?) throws { self.data = data }
    func delete() throws { data = nil }
}
#endif
